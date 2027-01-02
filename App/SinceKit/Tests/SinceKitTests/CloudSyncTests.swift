import CloudKit
import Foundation
import GRDB
import PDFKit
import SwiftUI
import XCTest
import SinceCore
@testable import SinceAnalysis
@testable import SinceMeetings
@testable import SinceKit

@MainActor final class CloudSyncTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: "cloud-sync-\(UUID().uuidString)")
    private let sec: Int64 = 1_000_000

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    // MARK: - Test Rigs

    private struct MacRig {
        let dir: URL
        let db: AppDatabase
        let store: MeetingStore
        let defaults: UserDefaults
        let suiteName: String

        func close() async throws {
            defaults.removePersistentDomain(forName: suiteName)
            try await store.close()
        }
    }

    private func makeMac(_ name: String) async throws -> MacRig {
        let dir = root.appending(path: name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase(url: dir.appending(path: "since.sqlite"))
        let store = try await MeetingStore.open(in: EngineDirectory(root: dir.appending(path: "Recordings")))
        let suite = "cloud-sync-\(name)-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return MacRig(dir: dir, db: db, store: store, defaults: defaults, suiteName: suite)
    }

    private func recordAndProcess(
        in rig: MacRig,
        recordingID: UUID = UUID(),
        calendarMeeting: CalendarMeeting? = nil,
        startedAt: Date = Date(timeIntervalSince1970: 1_798_538_400),
        callApp: String? = "Zoom",
        syncEligible: Bool,
        lines: [(voice: Int?, startSec: Int64, endSec: Int64, text: String)]
    ) async throws -> (recordingID: UUID, noteID: UUID) {
        let durationSec = (lines.map(\.endSec).max() ?? 8) + 2
        let durationUS = durationSec * sec
        let totalFrames = Int(durationUS * 3 / 125)
        let samples = [Int16](repeating: 350, count: totalFrames)
        let writer = try await rig.store.createRecording(id: recordingID)
        var frame = 0
        while frame < totalFrames {
            let count = min(24_000, totalFrames - frame)
            let startUS = Int64(frame) * 125 / 3
            _ = try await writer.accept(Array(samples[frame..<frame + count]), channel: .mic, startUS: startUS)
            _ = try await writer.accept(Array(samples[frame..<frame + count]), channel: .remote, startUS: startUS)
            frame += count
        }
        _ = try await writer.close(endUS: durationUS)

        let micWords = lines.filter { $0.voice == nil }.map {
            TimedWord(text: $0.text, span: Span($0.startSec * sec, $0.endSec * sec)!)
        }
        let remoteWords = lines.filter { $0.voice != nil }.map {
            TimedWord(text: $0.text, span: Span($0.startSec * sec, $0.endSec * sec)!)
        }
        let activities = lines.compactMap { line -> Activity? in
            guard let voice = line.voice else { return nil }
            return Activity(group: voice, span: Span(line.startSec * sec, line.endSec * sec)!)
        }
        let queue = ProcessingQueue(
            store: rig.store,
            transcribe: { track, _ in (track.channel == .mic ? micWords : remoteWords, 0) },
            diarize: { _, _, _ in activities },
            voiceNamingEnabled: false
        )
        try await queue.process(meeting: recordingID)
        let run = try await rig.store.analysisRun(for: recordingID)

        try await rig.db.beginRecording(
            recordingID,
            for: calendarMeeting,
            at: startedAt,
            callApp: callApp,
            syncEligible: syncEligible,
            syncAccountHash: syncEligible ? FakeCloudTransport.defaultAccountHash : nil
        )
        try await rig.db.attachRecording(recordingID)
        let review = try await rig.store.review(run.key)
        let people = try await rig.db.writer.read { try AppDatabase.recordingPeople($0) }
        let transcript = try await RecordingTranscript(review: review, names: people.names, showVoiceNames: true).text()
        try await rig.db.updateRecording(recordingID, status: .ready, seconds: Int(durationSec), text: transcript)
        return (recordingID, RecordingNote.id(recordingID))
    }

    private func makeCalendarMeeting(
        externalID: String,
        title: String,
        start: Date,
        participants: [CalendarParticipant] = [
            CalendarParticipant(email: "nora.lin@example.test", name: "Nora Lin", declined: false, organizer: true),
            CalendarParticipant(email: "owen.park@example.test", name: "Owen Park", declined: false, organizer: false)
        ]
    ) -> CalendarMeeting {
        let event = CalendarEvent(
            calendarItemExternalID: externalID,
            occurrenceStart: start,
            calendarID: "cal-team",
            calendarTitle: "Team",
            title: title,
            start: start,
            end: start.addingTimeInterval(1800),
            isAllDay: false,
            isDeclined: false,
            hasRecurrenceRules: false,
            isDetached: false,
            attendees: participants.map(\.name),
            participants: participants,
            ownerEmails: ["nora.lin@example.test"]
        )
        return CalendarMeeting(event: event)
    }

    private func appRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: - AC1: Nothing is sent while toggle is off

    func testAC1NothingUploadedOrFetchedWhenToggleIsOff() async throws {
        let macA = try await makeMac("ac1-a")
        defer { Task { try? await macA.close() } }

        let server = FakeCloudServer()
        let factoryCalls = LockedCounter()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")

        let service = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: {
                factoryCalls.increment()
                return transport
            }
        )

        // Start a meeting while sync is off.
        let (_, note1) = try await recordAndProcess(
            in: macA,
            calendarMeeting: makeCalendarMeeting(
                externalID: "cal-ac1-1",
                title: "Quiet Local Meeting",
                start: Date(timeIntervalSince1970: 1_798_538_400)
            ),
            syncEligible: false,
            lines: [(nil, 0, 3, "Local notes only")]
        )

        await service.recordingBecameReady(noteID: note1)
        await service.systemDidWake()
        await service.syncNow()
        await service.waitForIdle()

        XCTAssertEqual(factoryCalls.value, 0, "CloudKit transport must not even be created while sync is off")
        let saveCount1 = await transport.saveCalls.count
        let fetchCount1 = await transport.fetchCalls.count
        XCTAssertEqual(saveCount1, 0)
        XCTAssertEqual(fetchCount1, 0)

        // Even if a meeting was started while sync was ON and then sync was turned OFF before processing finished,
        // nothing may be uploaded while the switch is OFF.
        let (_, note2) = try await recordAndProcess(
            in: macA,
            calendarMeeting: makeCalendarMeeting(
                externalID: "cal-ac1-2",
                title: "Paused Pending Meeting",
                start: Date(timeIntervalSince1970: 1_798_542_000)
            ),
            syncEligible: true,
            lines: [(nil, 0, 3, "Should wait until sync is back on")]
        )
        await service.recordingBecameReady(noteID: note2)
        await service.syncNow()
        await service.waitForIdle()

        XCTAssertEqual(factoryCalls.value, 0)
        let saveCount2 = await transport.saveCalls.count
        let serverCount = await server.recordCount()
        XCTAssertEqual(saveCount2, 0)
        XCTAssertEqual(serverCount, 0)
    }

    // MARK: - AC2: Pre-toggle meeting stays local; post-toggle meeting syncs once to another Mac

    func testAC2PreToggleMeetingStaysLocalPostToggleMeetingSyncsOnceToAnotherMac() async throws {
        let macA = try await makeMac("ac2-a")
        let macB = try await makeMac("ac2-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600)
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600)
        )

        // Meeting 1: started BEFORE sync is enabled.
        let (_, preNoteID) = try await recordAndProcess(
            in: macA,
            calendarMeeting: makeCalendarMeeting(
                externalID: "cal-before",
                title: "Earlier Design Sync",
                start: Date(timeIntervalSince1970: 1_798_530_000)
            ),
            startedAt: Date(timeIntervalSince1970: 1_798_530_000),
            syncEligible: false,
            lines: [(nil, 0, 3, "Recorded before enabling sync")]
        )

        // Enable sync on both Macs: pre-toggle meeting migrates automatically as an archive meeting.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        let preSyncRecord = try XCTUnwrap(try macA.db.syncMeeting(preNoteID))
        XCTAssertTrue(preSyncRecord.archive, "Pre-toggle meeting must migrate with archive = true")
        XCTAssertEqual(preSyncRecord.stage, .synced)

        // Meeting 2: started AFTER sync is enabled.
        let (_, postNoteID) = try await recordAndProcess(
            in: macA,
            calendarMeeting: makeCalendarMeeting(
                externalID: "cal-after",
                title: "Release Readiness Check",
                start: Date(timeIntervalSince1970: 1_798_540_000)
            ),
            startedAt: Date(timeIntervalSince1970: 1_798_540_000),
            syncEligible: true,
            lines: [
                (nil, 0, 3, "Morning everyone"),
                (1, 4, 8, "Ready to ship the text sync")
            ]
        )

        await serviceA.recordingBecameReady(noteID: postNoteID)
        await serviceA.waitForIdle()

        // Repeat triggers on Mac A must NOT upload either meeting a second time.
        await serviceA.recordingBecameReady(noteID: postNoteID)
        await serviceA.systemDidWake()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let saveCalls = await transportA.saveCalls
        let postTextSaves = saveCalls.filter { $0.metadata.noteID == postNoteID && $0.metadata.audio.isEmpty }
        let postAudioSaves = saveCalls.filter { $0.metadata.noteID == postNoteID && !$0.metadata.audio.isEmpty }
        let preTextSaves = saveCalls.filter { $0.metadata.noteID == preNoteID && $0.metadata.audio.isEmpty }
        let preAudioSaves = saveCalls.filter { $0.metadata.noteID == preNoteID && !$0.metadata.audio.isEmpty }
        XCTAssertEqual(preTextSaves.count, 1, "Pre-toggle archive meeting text must upload exactly once")
        XCTAssertEqual(preAudioSaves.count, 1, "Pre-toggle archive meeting audio must publish exactly once")
        XCTAssertEqual(postTextSaves.map(\.metadata.noteID), [postNoteID], "Post-toggle meeting text must upload exactly once")
        XCTAssertEqual(postTextSaves.first?.metadata.revision, 1)
        XCTAssertEqual(postAudioSaves.map(\.metadata.noteID), [postNoteID], "Post-toggle meeting audio link must publish exactly once")
        XCTAssertEqual(postAudioSaves.first?.metadata.revision, 2)
        XCTAssertEqual(postAudioSaves.first?.metadata.audio.count, 2)
        XCTAssertEqual(try macA.db.syncMeeting(postNoteID)?.stage, .synced)
        XCTAssertEqual(try macA.db.syncMeeting(postNoteID)?.archive, false)

        // Mac B fetches and receives both the migrated archive meeting and the new meeting.
        await serviceB.systemDidWake()
        await serviceB.waitForIdle()

        let receivedArchive = try XCTUnwrap(try macB.db.note(preNoteID), "Pre-toggle archive meeting must appear on Mac B")
        XCTAssertEqual(receivedArchive.title, "Earlier Design Sync")
        let received = try XCTUnwrap(try macB.db.note(postNoteID), "Post-toggle meeting must appear on Mac B")
        XCTAssertEqual(received.title, "Release Readiness Check")
        XCTAssertEqual(received.transcriptStatus, .ready)
        XCTAssertTrue(received.transcript.contains("Morning everyone"))
        XCTAssertTrue(received.transcript.contains("Ready to ship the text sync"))
        let isReceived = try await macB.db.isReceivedSyncMeeting(postNoteID)
        XCTAssertTrue(isReceived)

        // Mac B must never re-upload a received meeting.
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        let receiverSaves = await transportB.saveCalls.count
        XCTAssertEqual(receiverSaves, 0)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - AC3: Toggle off and on does not create duplicates or alter local data

    func testAC3ToggleOffAndOnCreatesNoDuplicates() async throws {
        let macA = try await makeMac("ac3-a")
        let macB = try await makeMac("ac3-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600)
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600)
        )

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        let (_, noteID) = try await recordAndProcess(
            in: macA,
            calendarMeeting: makeCalendarMeeting(
                externalID: "cal-ac3",
                title: "Weekly Operations Review",
                start: Date(timeIntervalSince1970: 1_798_545_000)
            ),
            startedAt: Date(timeIntervalSince1970: 1_798_545_000),
            syncEligible: true,
            lines: [(nil, 0, 4, "Reviewing weekly checklists")]
        )
        await serviceA.recordingBecameReady(noteID: noteID)
        await serviceA.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        // Cycle OFF -> ON twice on both Macs, including full re-delivery from server.
        for _ in 0..<2 {
            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()
        }

        let ac3SavesA = await transportA.saveCalls.count
        let ac3SavesB = await transportB.saveCalls.count
        XCTAssertEqual(ac3SavesA, 2, "Cycling toggle must not re-upload already synced meeting beyond text rev 1 + audio rev 2")
        XCTAssertEqual(ac3SavesB, 0)

        let countA = try await macA.db.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM notes") }
        let countB = try await macB.db.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM notes") }
        let syncCountB = try await macB.db.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM syncMeetings") }
        XCTAssertEqual(countA, 1)
        XCTAssertEqual(countB, 1, "No duplicate notes on receiving Mac")
        XCTAssertEqual(syncCountB, 1)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - U8: Queue ordering (newest first) + crash recovery of `.uploading` stage

    func testQueueUploadsNewestMeetingsFirstAndRecoversInterruptedUploading() async throws {
        let macA = try await makeMac("u8-order")
        defer { Task { try? await macA.close() } }

        let oldest = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_500_000),
            syncEligible: true,
            lines: [(nil, 0, 2, "Oldest")]
        )
        let middle = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_510_000),
            syncEligible: true,
            lines: [(nil, 0, 2, "Middle")]
        )
        let newest = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_520_000),
            syncEligible: true,
            lines: [(nil, 0, 2, "Newest")]
        )
        // Simulate crash mid-upload on the middle meeting.
        try await macA.db.updateSyncMeetingStage(middle.noteID, stage: .uploading)

        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        let service = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transport },
            pollInterval: .seconds(3600)
        )

        await service.setEnabled(true)
        await service.waitForIdle()

        let saveCalls = await transport.saveCalls
        let textOrder = saveCalls.filter { $0.metadata.audio.isEmpty }.map(\.metadata.noteID)
        let audioOrder = saveCalls.filter { !$0.metadata.audio.isEmpty }.map(\.metadata.noteID)
        XCTAssertEqual(textOrder, [newest.noteID, middle.noteID, oldest.noteID], "Text uploads must drain newest-first before audio")
        XCTAssertEqual(audioOrder, [newest.noteID, middle.noteID, oldest.noteID], "Audio uploads must drain newest-first")
        for id in [oldest.noteID, middle.noteID, newest.noteID] {
            XCTAssertEqual(try macA.db.syncMeeting(id)?.stage, .synced)
        }
        await service.setEnabled(false)
    }

    // MARK: - U2 & U6: Manual-mode retries, serverRecordChanged rebase, audio zone exclusion, and CKRecord encryption

    func testNetworkRetryAndRateLimitBackoffSurfaceWaitReasonAndRecover() async throws {
        let macA = try await makeMac("u2-retry")
        defer { Task { try? await macA.close() } }

        let (_, noteID) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_550_000),
            syncEligible: true,
            lines: [(nil, 0, 3, "Retry test line")]
        )

        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        await transport.queueSaveErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.networkUnavailable.rawValue, category: .networkTransient),
            CloudSyncTransportError(domain: "ck", code: CKError.requestRateLimited.rawValue, category: .rateLimited, retryAfterSeconds: 0.02)
        ])

        let statusHistory = LockedBox<[String?]>([])
        let sleepDelays = LockedBox<[Duration]>([])
        let service = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transport },
            pollInterval: .seconds(3600),
            retryBaseSeconds: 0.01,
            retryMaxSeconds: 0.05,
            sleep: { duration in
                sleepDelays.mutate { $0.append(duration) }
                if duration >= .seconds(60) {
                    try await Task.sleep(for: duration)
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            },
            onStatusChange: { status in
                statusHistory.mutate { $0.append(status.waitReason) }
            }
        )

        await service.setEnabled(true)
        let deadline = ContinuousClock.now + .seconds(5)
        while (try macA.db.syncMeeting(noteID)?.stage) != .synced && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await service.waitForIdle()

        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .synced)
        let retrySaveCount = await transport.saveCalls.count
        XCTAssertEqual(retrySaveCount, 4, "2 transient errors + rev 1 text + rev 2 audio")
        let statuses = statusHistory.value
        XCTAssertTrue(statuses.contains(CloudSyncStatus.waitingForNetworkMessage), "Expected network wait reason in \(statuses)")
        XCTAssertTrue(statuses.contains(CloudSyncStatus.waitingForICloudMessage), "Expected rate-limit wait reason in \(statuses)")
        let finalReason = await service.currentStatus().waitReason
        XCTAssertNil(finalReason, "Wait reason must clear after successful retry")

        await service.setEnabled(false)
    }

    func testConflictRebasePreservesServerArchiveAndAdvancesRevision() async throws {
        let macA = try await makeMac("u6-conflict")
        defer { Task { try? await macA.close() } }

        let (_, noteID) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_555_000),
            syncEligible: true,
            lines: [(nil, 0, 3, "Conflict resolution test")]
        )

        // Create a server CKRecord containing unknown future fields to prove U6 preservation.
        let serverCKRecord = CKRecord(recordType: CloudSyncSchema.meetingRecordType,
                                      recordID: CloudSyncSchema.meetingRecordID(for: noteID))
        let existingMeta = SyncMeetingMetadata(
            noteID: noteID,
            format: 1,
            minReader: 1,
            revision: 4,
            writer: "prior-writer",
            contentSHA256: "older-sha",
            audio: [SyncAudioRef(channel: "mic", recordName: "\(noteID.uuidString)-mic-0123456789abcdef", sha256: "0123456789abcdef", bytes: 1024, frames: 24000)]
        )
        try CloudSyncSchema.apply(metadata: existingMeta, contentAssetURL: nil, to: serverCKRecord)
        serverCKRecord["futurePlainField"] = "keep-plain" as NSString
        serverCKRecord.encryptedValues["futureEncryptedField"] = "keep-encrypted" as NSString
        let serverArchive = try XCTUnwrap(CloudSyncSchema.archiveServerRecord(serverCKRecord))

        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        await transport.queueSaveConflict(CloudSyncIncomingRecord(
            recordName: noteID.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            metadata: existingMeta,
            compressedContent: nil,
            serverRecordArchive: serverArchive
        ))

        let service = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transport },
            pollInterval: .seconds(3600)
        )
        await service.setEnabled(true)
        await service.waitForIdle()

        let saves = await transport.saveCalls
        XCTAssertEqual(saves.count, 3, "Initial conflict + rebased text rev 5 + verified audio rev 6")
        XCTAssertEqual(saves[1].metadata.revision, 5)
        XCTAssertEqual(saves[1].metadata.baseRevision, 4)
        XCTAssertEqual(saves[1].metadata.baseWriter, "prior-writer")
        XCTAssertEqual(saves[1].metadata.audio, existingMeta.audio, "Rebase must preserve existing audio references")
        XCTAssertEqual(saves[1].serverRecordArchive, serverArchive)
        XCTAssertEqual(saves[2].metadata.revision, 6)
        XCTAssertEqual(saves[2].metadata.audio.count, 2)
        let deletedOldAudio = await transport.deleteAudioCalls
        XCTAssertEqual(deletedOldAudio, [existingMeta.audio[0].recordName], "Superseded server audio must be deleted after rev 6 saves")

        // Verify unarchiving & re-applying preserves unknown fields on CKRecord.
        let unarchived = try XCTUnwrap(CloudSyncSchema.unarchiveServerRecord(serverArchive))
        try CloudSyncSchema.apply(metadata: saves[1].metadata, contentAssetURL: nil, to: unarchived)
        XCTAssertEqual(unarchived["futurePlainField"] as? String, "keep-plain")
        XCTAssertEqual(unarchived.encryptedValues["futureEncryptedField"] as? String, "keep-encrypted")
        // Verify scalar Meeting fields are ONLY in encryptedValues, never unencrypted record keys (U4).
        for key in ["format", "minReader", "revision", "writer", "baseRevision", "baseWriter", "contentSHA256", "audio"] {
            XCTAssertNil(unarchived[key], "Scalar field '\(key)' must not be stored unencrypted")
        }

        await service.setEnabled(false)
    }

    func testAudioZoneIsExcludedFromFetchOptionsAndIgnoredIfDelivered() async throws {
        let options = CloudSyncZones.contentFetchOptions()
        if case .allExcluding(let excluded) = options.scope {
            XCTAssertTrue(excluded.contains(CloudSyncZones.audioZoneID))
        } else {
            XCTFail("Expected .allExcluding([audioZoneID]) fetch scope")
        }

        let macB = try await makeMac("u2-audio-zone")
        defer { Task { try? await macB.close() } }

        let server = FakeCloudServer()
        let fakeID = UUID()
        await server.put(CloudSyncIncomingRecord(
            recordName: fakeID.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.audioZoneName,
            metadata: SyncMeetingMetadata(noteID: fakeID, writer: "mac-a", contentSHA256: "abc"),
            compressedContent: Data([1, 2, 3])
        ))
        let transport = FakeCloudTransport(server: server, clientID: "mac-b")
        let service = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transport },
            pollInterval: .seconds(3600)
        )
        await service.setEnabled(true)
        await service.waitForIdle()
        XCTAssertNil(try macB.db.note(fakeID))
        await service.setEnabled(false)
    }

    // MARK: - AC4: Empty container build launches without CloudKit and hides sync row in General Settings

    func testAC4ConfigurationValidationAndGeneralSettingsRowVisibility() throws {
        // Empty, unresolved, malformed, Debug, unit-test, and dev-bundle configs must all resolve to nil.
        for bad in ["", "   \n ", "$(ICLOUD_CONTAINER)", "com.example.since", "iCloud.", "iCloud..bad", "iCloud.bad.", "iCloud.has space"] {
            XCTAssertNil(
                CloudSyncConfiguration.resolve(
                    infoDictionary: [CloudSyncConfiguration.containerIdentifierKey: bad],
                    bundleIdentifier: "com.example.since",
                    isDebug: false,
                    isUnitTesting: false
                ),
                "Should reject container '\(bad)'"
            )
        }
        XCTAssertNil(CloudSyncConfiguration.resolve(
            infoDictionary: [CloudSyncConfiguration.containerIdentifierKey: "iCloud.com.example.since"],
            bundleIdentifier: "com.example.since",
            isDebug: true,
            isUnitTesting: false
        ))
        XCTAssertNil(CloudSyncConfiguration.resolve(
            infoDictionary: [CloudSyncConfiguration.containerIdentifierKey: "iCloud.com.example.since"],
            bundleIdentifier: "com.example.since",
            isDebug: false,
            isUnitTesting: true
        ))
        XCTAssertNil(CloudSyncConfiguration.resolve(
            infoDictionary: [CloudSyncConfiguration.containerIdentifierKey: "iCloud.com.example.since"],
            bundleIdentifier: "io.darkdepot.since.dev",
            isDebug: false,
            isUnitTesting: false
        ))
        let valid = CloudSyncConfiguration.resolve(
            infoDictionary: [CloudSyncConfiguration.containerIdentifierKey: "iCloud.com.example.since"],
            bundleIdentifier: "com.example.since",
            isDebug: false,
            isUnitTesting: false,
            hasCloudKitEntitlement: { $0 == "iCloud.com.example.since" }
        )
        XCTAssertEqual(valid, CloudSyncConfiguration(containerIdentifier: "iCloud.com.example.since"))

        // Missing matching CloudKit entitlement must disable cloud sync even when Info.plist sets ICLOUD_CONTAINER.
        XCTAssertNil(CloudSyncConfiguration.resolve(
            infoDictionary: [CloudSyncConfiguration.containerIdentifierKey: "iCloud.com.example.since"],
            bundleIdentifier: "com.example.since",
            isDebug: false,
            isUnitTesting: false,
            hasCloudKitEntitlement: { _ in false }
        ))

        // GeneralSettingsModel with iCloudSyncAvailable == false hides the row and forces toggle off.
        let suiteOff = "cloud-sync-ui-off-\(UUID().uuidString)"
        let defaultsOff = try XCTUnwrap(UserDefaults(suiteName: suiteOff))
        defer { defaultsOff.removePersistentDomain(forName: suiteOff) }
        defaultsOff.set(true, forKey: GeneralSettingsModel.iCloudSyncEnabledKey)
        let hiddenModel = GeneralSettingsModel(defaults: defaultsOff, login: FakeCloudLoginController(), iCloudSyncAvailable: false)
        XCTAssertFalse(hiddenModel.iCloudSyncAvailable)
        XCTAssertFalse(hiddenModel.iCloudSyncEnabled)
        hiddenModel.iCloudSyncEnabled = true
        XCTAssertFalse(hiddenModel.iCloudSyncEnabled)

        for scheme in [ColorScheme.light, .dark] {
            let text = try renderGeneralText(hiddenModel, scheme: scheme)
            XCTAssertFalse(text.contains("Sync with iCloud"), "Row must be hidden when container is empty: \(text)")
            XCTAssertTrue(text.contains("Open at login"))
        }

        // GeneralSettingsModel with iCloudSyncAvailable == true defaults to OFF and displays single-line wait reasons.
        let suiteOn = "cloud-sync-ui-on-\(UUID().uuidString)"
        let defaultsOn = try XCTUnwrap(UserDefaults(suiteName: suiteOn))
        defer { defaultsOn.removePersistentDomain(forName: suiteOn) }
        let visibleModel = GeneralSettingsModel(defaults: defaultsOn, login: FakeCloudLoginController(), iCloudSyncAvailable: true)
        XCTAssertTrue(visibleModel.iCloudSyncAvailable)
        XCTAssertFalse(visibleModel.iCloudSyncEnabled, "Toggle must default to OFF (R1)")

        for scheme in [ColorScheme.light, .dark] {
            let offText = try renderGeneralText(visibleModel, scheme: scheme)
            XCTAssertTrue(offText.contains("Sync with iCloud"), offText)
            XCTAssertTrue(offText.contains("New meetings sync across your Macs."), offText)
        }

        visibleModel.iCloudSyncEnabled = true
        visibleModel.iCloudSyncWaitReason = CloudSyncStatus.waitingForNetworkMessage
        let waitingText = try renderGeneralText(visibleModel, scheme: .light)
        XCTAssertTrue(waitingText.contains("Waiting for network"), waitingText)

        visibleModel.iCloudSyncWaitReason = CloudSyncStatus.updateRequiredMessage
        let updateText = try renderGeneralText(visibleModel, scheme: .dark)
        XCTAssertTrue(updateText.contains("Update Since"), updateText)
    }

    // MARK: - AC5: Open-source repository has no container ID or team ID

    func testAC5RepositoryBuildFilesContainNoContainerOrTeamID() throws {
        let root = appRoot()

        let xcconfig = try String(contentsOf: root.appendingPathComponent("Config/Base.xcconfig"), encoding: .utf8)
        let settings = Dictionary(uniqueKeysWithValues: xcconfig.components(separatedBy: .newlines).compactMap { line -> (String, String)? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("//"), let eq = trimmed.firstIndex(of: "=") else { return nil }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
            let value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            return (key, value)
        })
        XCTAssertEqual(settings["ICLOUD_CONTAINER"], "", "ICLOUD_CONTAINER must be empty in public Base.xcconfig")
        XCTAssertEqual(settings["DEVELOPMENT_TEAM"], "", "DEVELOPMENT_TEAM must be empty in public Base.xcconfig")
        XCTAssertEqual(settings["SINCE_ENT_"], "SinceApp/Since.entitlements")
        XCTAssertEqual(settings["SINCE_ENT_EMPTY_ONLY"], "$(SINCE_ENT_$(ICLOUD_CONTAINER:identifier))")
        XCTAssertEqual(settings["SINCE_RELEASE_ENTITLEMENTS"], "$(SINCE_ENT_EMPTY_ONLY:default=SinceApp/Since-iCloud.entitlements)")

        let infoData = try Data(contentsOf: root.appendingPathComponent("SinceApp/Info.plist"))
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any])
        XCTAssertEqual(info[CloudSyncConfiguration.containerIdentifierKey] as? String, "$(ICLOUD_CONTAINER)")

        // Default Since.entitlements stays free of iCloud and push entitlements so open-source builds need no Apple capabilities.
        let baseEntData = try Data(contentsOf: root.appendingPathComponent("SinceApp/Since.entitlements"))
        let baseEnt = try XCTUnwrap(PropertyListSerialization.propertyList(from: baseEntData, format: nil) as? [String: Any])
        XCTAssertNil(baseEnt["com.apple.developer.icloud-container-identifiers"])
        XCTAssertNil(baseEnt["com.apple.developer.icloud-services"])
        XCTAssertNil(baseEnt["com.apple.developer.aps-environment"])

        // Release iCloud entitlements file lives separately and uses $(ICLOUD_CONTAINER) with zero hardcoded IDs.
        let cloudEntData = try Data(contentsOf: root.appendingPathComponent("SinceApp/Since-iCloud.entitlements"))
        let cloudEnt = try XCTUnwrap(PropertyListSerialization.propertyList(from: cloudEntData, format: nil) as? [String: Any])
        XCTAssertEqual(cloudEnt["com.apple.developer.icloud-container-identifiers"] as? [String], ["$(ICLOUD_CONTAINER)"])
        XCTAssertEqual(cloudEnt["com.apple.developer.icloud-services"] as? [String], ["CloudKit"])
        XCTAssertEqual(cloudEnt["com.apple.developer.aps-environment"] as? String, "production")
        XCTAssertNil(cloudEnt["com.apple.developer.team-identifier"])

        let pbxproj = try String(contentsOf: root.appendingPathComponent("Since.xcodeproj/project.pbxproj"), encoding: .utf8)
        let strippedPbxproj = pbxproj.replacingOccurrences(of: "Since-iCloud.entitlements", with: "")
        XCTAssertFalse(strippedPbxproj.contains("iCloud."), "project.pbxproj must not hardcode any iCloud container ID")
        XCTAssertFalse(pbxproj.contains("DEVELOPMENT_TEAM ="), "project.pbxproj must not hardcode any team ID")
        XCTAssertTrue(pbxproj.contains("Since-iCloud.entitlements"))
        XCTAssertTrue(pbxproj.contains("CODE_SIGN_ENTITLEMENTS = SinceApp/Since.entitlements;"))
        XCTAssertTrue(pbxproj.contains(#"CODE_SIGN_ENTITLEMENTS = "$(SINCE_RELEASE_ENTITLEMENTS)";"#))
    }

    // MARK: - AC6: Logs contain no meeting titles, participant names, or meeting IDs

    func testAC6LogsContainNoTitlesNamesOrMeetingIdentifiers() async throws {
        let macA = try await makeMac("ac6-a")
        let macB = try await makeMac("ac6-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let secretTitle = "Horizon Acquisition Strategy"
        let secretPerson1 = "Nora Lin"
        let secretPerson2 = "Owen Park"
        let secretEmail = "owen.park@example.test"
        let secretContainer = "iCloud.com.example.since"

        let (recID, noteID) = try await recordAndProcess(
            in: macA,
            calendarMeeting: makeCalendarMeeting(
                externalID: "cal-ac6",
                title: secretTitle,
                start: Date(timeIntervalSince1970: 1_798_560_000)
            ),
            startedAt: Date(timeIntervalSince1970: 1_798_560_000),
            syncEligible: true,
            lines: [(nil, 0, 3, "Confidential budget details for Horizon")]
        )

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        await transportA.queueSaveErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.networkFailure.rawValue, category: .networkTransient)
        ])
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        await server.put(CloudSyncIncomingRecord(
            recordName: "unknown-1",
            recordType: "FutureSpace"
        ))

        let logs = LockedBox<[String]>([])
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            retryBaseSeconds: 0.01,
            sleep: { _ in try await Task.sleep(for: .milliseconds(5)) },
            log: { event in logs.mutate { $0.append(event.formattedLine) } }
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            log: { event in logs.mutate { $0.append(event.formattedLine) } }
        )

        await serviceA.setEnabled(true)
        let deadline = ContinuousClock.now + .seconds(5)
        while (try macA.db.syncMeeting(noteID)?.stage) != .synced && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)

        let writerID = try macA.db.syncStateValue(forKey: CloudSyncService.writerIDKey).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let emitted = logs.value
        XCTAssertGreaterThanOrEqual(emitted.count, 6, "Expected log events across upload, retry, fetch, and unknown skip")

        let forbidden = [
            secretTitle, "Horizon", secretPerson1, secretPerson2, secretEmail,
            noteID.uuidString, recID.uuidString, writerID, secretContainer,
            "unknown-1", "FutureSpace"
        ].filter { !$0.isEmpty }

        for line in emitted {
            for token in forbidden {
                XCTAssertFalse(line.localizedCaseInsensitiveContains(token), "Log line leaked '\(token)': \(line)")
            }
        }
    }

    // MARK: - AC7: Unknown record types skipped; new format triggers one-time full zone re-fetch

    func testAC7UnknownTypeSkippedAndFormatUpgradeRefetchesZoneFromStartOnce() async throws {
        let macSource = try await makeMac("ac7-source")
        let macB = try await makeMac("ac7-receiver")
        defer { Task { try? await macSource.close(); try? await macB.close() } }

        let (_, noteV1) = try await recordAndProcess(
            in: macSource,
            calendarMeeting: makeCalendarMeeting(
                externalID: "cal-v1",
                title: "Format One Sync",
                start: Date(timeIntervalSince1970: 1_798_565_000)
            ),
            startedAt: Date(timeIntervalSince1970: 1_798_565_000),
            syncEligible: true,
            lines: [(nil, 0, 3, "Version one meeting")]
        )
        let (_, noteV2) = try await recordAndProcess(
            in: macSource,
            calendarMeeting: makeCalendarMeeting(
                externalID: "cal-v2",
                title: "Format Two Sync",
                start: Date(timeIntervalSince1970: 1_798_570_000)
            ),
            startedAt: Date(timeIntervalSince1970: 1_798_570_000),
            syncEligible: true,
            lines: [(nil, 0, 3, "Version two meeting")]
        )

        let transfer = SyncMeetingTransfer(database: macSource.db, store: macSource.store)
        let pkgV1 = try await transfer.exportPackage(noteID: noteV1, writer: "writer-src", revision: 1)
        var pkgV2 = try await transfer.exportPackage(noteID: noteV2, writer: "writer-src", revision: 1)
        // Re-encode content with format=2, minReader=2 to simulate a future Since release.
        let decodedV2 = try SyncMeetingContent.decompress(try XCTUnwrap(pkgV2.compressedContent))
        let futureContent = SyncMeetingContent(format: 2, minReader: 2, app: decodedV2.app, recording: decodedV2.recording)
        let (futureCompressed, futureSHA) = try futureContent.compressed()
        pkgV2.metadata.format = 2
        pkgV2.metadata.minReader = 2
        pkgV2.metadata.contentSHA256 = futureSHA
        pkgV2.compressedContent = futureCompressed

        let server = FakeCloudServer()
        await server.put(CloudSyncIncomingRecord(recordName: "space-99", recordType: "Space"))
        await server.put(CloudSyncIncomingRecord(
            recordName: noteV1.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            metadata: pkgV1.metadata,
            compressedContent: pkgV1.compressedContent
        ))
        await server.put(CloudSyncIncomingRecord(
            recordName: noteV2.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            metadata: pkgV2.metadata,
            compressedContent: pkgV2.compressedContent
        ))

        // Step 1: Mac B runs app v1 (supports format 1 and only "Meeting").
        let transportV1 = FakeCloudTransport(server: server, clientID: "mac-b")
        let logsV1 = LockedBox<[CloudSyncLogEvent]>([])
        let serviceV1 = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportV1 },
            pollInterval: .seconds(3600),
            supportedFormat: 1,
            supportedRecordTypes: [CloudSyncSchema.meetingRecordType],
            log: { event in logsV1.mutate { $0.append(event) } }
        )

        await serviceV1.setEnabled(true)
        await serviceV1.waitForIdle()

        XCTAssertNotNil(try macB.db.note(noteV1), "Format 1 meeting must be imported")
        XCTAssertNil(try macB.db.note(noteV2), "Format 2 meeting must not be applied by v1 reader")
        let v1Reason = await serviceV1.currentStatus().waitReason
        XCTAssertEqual(v1Reason, CloudSyncStatus.updateRequiredMessage)
        XCTAssertTrue(logsV1.value.contains(where: { $0.kind == .fetchSkippedUnknownType && $0.count == 1 }))

        // A second fetch on v1 does NOT reset the zone token and still sees no new records.
        await serviceV1.syncNow()
        await serviceV1.waitForIdle()
        let v1Fetches = await transportV1.fetchCalls
        XCTAssertEqual(v1Fetches, [false, false])
        await serviceV1.setEnabled(false)

        // Step 2: Mac B upgrades to app v2 (supports format 2) on the SAME database.
        let transportV2 = FakeCloudTransport(server: server, clientID: "mac-b")
        // Seed cursor as already up to date with server so ONLY a resetState=true re-fetch can deliver noteV2!
        await transportV2.seedCursorToLatest()

        let serviceV2 = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportV2 },
            pollInterval: .seconds(3600),
            supportedFormat: 2,
            supportedRecordTypes: [CloudSyncSchema.meetingRecordType]
        )

        await serviceV2.setEnabled(true)
        await serviceV2.waitForIdle()

        XCTAssertNotNil(try macB.db.note(noteV2), "Upgraded v2 app must re-fetch zone from start and import format 2 meeting")
        let v2Reason = await serviceV2.currentStatus().waitReason
        XCTAssertNil(v2Reason, "'Update Since' must clear after upgraded fetch")

        // Next fetch on v2 must be incremental (resetState == false): full re-fetch runs only once.
        await serviceV2.syncNow()
        await serviceV2.waitForIdle()
        let v2Fetches = await transportV2.fetchCalls
        XCTAssertEqual(v2Fetches, [true, false])
        await serviceV2.setEnabled(false)

        // Step 3: Upgrading to support a new record type ("Space") also triggers one-time full zone re-fetch.
        let transportV3 = FakeCloudTransport(server: server, clientID: "mac-b")
        await transportV3.seedCursorToLatest()
        let serviceV3 = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportV3 },
            pollInterval: .seconds(3600),
            supportedFormat: 2,
            supportedRecordTypes: [CloudSyncSchema.meetingRecordType, "Space"]
        )
        await serviceV3.setEnabled(true)
        await serviceV3.waitForIdle()
        await serviceV3.syncNow()
        await serviceV3.waitForIdle()
        let v3Fetches = await transportV3.fetchCalls
        XCTAssertEqual(v3Fetches, [true, false])
        await serviceV3.setEnabled(false)
    }

    // MARK: - MeetingRecording live wiring: syncEligible & onRecordingReady

    func testMeetingRecordingWiringMarksSyncEligibleOnlyWhenEnabledAndFiresOnReady() async throws {
        let mac = try await makeMac("rec-wire")
        defer { Task { try? await mac.close() } }

        let models = SpeechModels(inspect: { [] }, prepare: { _ in })
        let prefs = RecordingPreferences(defaults: mac.defaults)
        let settings = RecordingSettings(root: mac.dir, preferences: prefs, models: models)
        var syncOn = false
        var readyNoteIDs: [UUID] = []

        let controller = MeetingRecording(
            database: mac.db,
            settings: settings,
            request: {
                RecordingDevices(
                    microphones: [.init(id: 1, uid: "mic", name: "Test Mic")],
                    outputs: [],
                    microphoneAccess: .allowed,
                    macAccess: 0
                )
            },
            capture: { _, store, id in
                let writer = try await store.createRecording(id: id)
                _ = try await writer.accept([Int16](repeating: 300, count: 24_000), channel: .mic, startUS: 0)
                return TestCapture(writer: writer)
            }
        )
        controller.isSyncEnabled = { syncOn }
        controller.onRecordingReady = { readyNoteIDs.append($0) }

        let queue = ProcessingQueue(
            store: mac.store,
            transcribe: { track, _ in
                track.channel == .mic ? ([TimedWord(text: "Hello", span: Span(0, 1_000_000)!)], 0) : ([], 0)
            },
            diarize: { _, _, _ in [] },
            voiceNamingEnabled: false
        )

        let readyExp = expectation(description: "controller ready")
        let runTask = Task {
            await controller.run(store: mac.store, queue: queue) {
                readyExp.fulfill()
            }
        }
        await fulfillment(of: [readyExp], timeout: 5)

        // 1. Start while sync is OFF.
        syncOn = false
        let startedOff = await controller.start(at: Date(timeIntervalSince1970: 1_798_580_000), callApp: "Zoom") { nil }
        let recOff = try XCTUnwrap(startedOff)
        _ = await controller.stop()
        try await queue.process(meeting: recOff)
        try await controller.reconcile(recOff, in: mac.store)
        XCTAssertNil(try mac.db.syncMeeting(RecordingNote.id(recOff)), "Recording started while sync OFF must not enqueue")

        // 2. Start while sync is ON.
        syncOn = true
        let startedOn = await controller.start(at: Date(timeIntervalSince1970: 1_798_581_000), callApp: "Zoom") { nil }
        let recOn = try XCTUnwrap(startedOn)
        _ = await controller.stop()
        try await queue.process(meeting: recOn)
        try await controller.reconcile(recOn, in: mac.store)

        let enqueued = try XCTUnwrap(try mac.db.syncMeeting(RecordingNote.id(recOn)))
        XCTAssertEqual(enqueued.origin, .own)
        XCTAssertEqual(enqueued.stage, .pending)
        XCTAssertTrue(readyNoteIDs.contains(RecordingNote.id(recOn)), "reconcile must notify onRecordingReady")

        runTask.cancel()
        await runTask.value
    }

    func testPeriodicPollLoopFetchesOnScheduleAndStopsWhenDisabled() async throws {
        let macB = try await makeMac("poll-b")
        defer { Task { try? await macB.close() } }

        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-b")
        let pollSleeps = LockedCounter()

        let service = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transport },
            pollInterval: .milliseconds(20),
            sleep: { duration in
                pollSleeps.increment()
                try await Task.sleep(for: duration)
            }
        )

        XCTAssertEqual(CloudSyncService.defaultPollInterval, .seconds(300), "Default poll interval must be 5 minutes (U2)")
        await service.setEnabled(true)
        let deadline = ContinuousClock.now + .seconds(5)
        while (await transport.fetchCalls.count) < 3 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await service.setEnabled(false)
        await service.waitForIdle()

        let fetchesAfterDisable = await transport.fetchCalls.count
        XCTAssertGreaterThanOrEqual(fetchesAfterDisable, 3, "Poll loop must trigger periodic fetches")
        XCTAssertGreaterThanOrEqual(pollSleeps.value, 2)

        try await Task.sleep(for: .milliseconds(60))
        let fetchesLater = await transport.fetchCalls.count
        XCTAssertEqual(fetchesLater, fetchesAfterDisable, "No fetches may occur after disabling")
    }

    func testAppModelConfigureCloudSyncWiresToggleAndStatusWithoutTouchingCloudKitWhenUnconfigured() async throws {
        let mac = try await makeMac("model-wire")
        defer { Task { try? await mac.close() } }

        let model = AppModel(
            source: StubPlaudSource(),
            database: mac.db,
            preferences: StubFeedPreferences()
        )
        let factoryCalls = LockedCounter()

        // 1. Empty configuration (nil): factory is never invoked.
        let hiddenGeneral = GeneralSettingsModel(defaults: mac.defaults, login: FakeCloudLoginController(), iCloudSyncAvailable: false)
        model.configureCloudSync(hiddenGeneral, configuration: nil) { config, db, store, status, imported in
            factoryCalls.increment()
            return CloudSyncService(database: db, recordingStore: store, transportFactory: { FakeCloudTransport(server: FakeCloudServer(), clientID: "unused") }, onStatusChange: status, onMeetingImported: imported)
        }
        XCTAssertEqual(factoryCalls.value, 0)

        // 2. Configured container: toggle OFF -> ON starts sync and propagates wait reason to GeneralSettingsModel.
        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-model")
        await transport.queueSaveErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.networkUnavailable.rawValue, category: .networkTransient)
        ])
        let (_, noteID) = try await recordAndProcess(
            in: mac,
            startedAt: Date(timeIntervalSince1970: 1_798_585_000),
            syncEligible: true,
            lines: [(nil, 0, 3, "Model wiring test")]
        )
        let visibleGeneral = GeneralSettingsModel(defaults: mac.defaults, login: FakeCloudLoginController(), iCloudSyncAvailable: true)
        XCTAssertFalse(visibleGeneral.iCloudSyncEnabled)
        model.configureCloudSync(visibleGeneral, configuration: CloudSyncConfiguration(containerIdentifier: "iCloud.com.example.since")) { _, db, _, status, imported in
            factoryCalls.increment()
            return CloudSyncService(
                database: db,
                recordingStore: { mac.store },
                transportFactory: { transport },
                pollInterval: .seconds(3600),
                retryBaseSeconds: 0.02,
                sleep: { _ in try await Task.sleep(for: .milliseconds(15)) },
                onStatusChange: status,
                onMeetingImported: imported
            )
        }
        XCTAssertEqual(factoryCalls.value, 1)
        let savesBeforeToggle = await transport.saveCalls.count
        XCTAssertEqual(savesBeforeToggle, 0)

        visibleGeneral.iCloudSyncEnabled = true
        let deadline = ContinuousClock.now + .seconds(5)
        while (try mac.db.syncMeeting(noteID)?.stage) != .synced && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try mac.db.syncMeeting(noteID)?.stage, .synced)
        visibleGeneral.iCloudSyncEnabled = false
    }

    // MARK: - Review Round 1 Regressions

    func testFetchCheckpointRollsBackWhenDisabledMidImportSoRemainingMeetingsReplay() async throws {
        let macSource = try await makeMac("r1-src")
        let macB = try await makeMac("r1-dst")
        defer { Task { try? await macSource.close(); try? await macB.close() } }

        let (_, note1) = try await recordAndProcess(
            in: macSource,
            startedAt: Date(timeIntervalSince1970: 1_798_600_000),
            syncEligible: true,
            lines: [(nil, 0, 3, "First meeting in batch")]
        )
        let (_, note2) = try await recordAndProcess(
            in: macSource,
            startedAt: Date(timeIntervalSince1970: 1_798_601_000),
            syncEligible: true,
            lines: [(nil, 0, 3, "Second meeting in batch")]
        )

        let transfer = SyncMeetingTransfer(database: macSource.db, store: macSource.store)
        let pkg1 = try await transfer.exportPackage(noteID: note1, writer: "writer-src", revision: 1)
        let pkg2 = try await transfer.exportPackage(noteID: note2, writer: "writer-src", revision: 1)

        let server = FakeCloudServer()
        await server.put(CloudSyncIncomingRecord(
            recordName: note1.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            metadata: pkg1.metadata,
            compressedContent: pkg1.compressedContent
        ))
        await server.put(CloudSyncIncomingRecord(
            recordName: note2.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            metadata: pkg2.metadata,
            compressedContent: pkg2.compressedContent
        ))

        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        var serviceRef: CloudSyncService?
        let disabledAfterFirst = LockedCounter()
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            onMeetingImported: { importedID in
                if importedID == note1 && disabledAfterFirst.value == 0 {
                    disabledAfterFirst.increment()
                    if let svc = serviceRef {
                        Task { await svc.setEnabled(false) }
                    }
                }
            }
        )
        serviceRef = serviceB

        // Hold a write lock briefly or let setEnabled(false) cancel before second import completes.
        // Even if the Task runs during note2's async import, either note2 wasn't imported and checkpoint rolled back,
        // or if we explicitly disable after note1 we verify note2 is NEVER lost on re-enable.
        await serviceB.setEnabled(true)
        let waitDeadline = ContinuousClock.now + .seconds(5)
        while disabledAfterFirst.value == 0 && ContinuousClock.now < waitDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await serviceB.setEnabled(false)
        await serviceB.waitForIdle()

        // Re-enable sync: whether note2 was skipped or partially raced, both meetings MUST end up imported!
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        XCTAssertNotNil(try macB.db.note(note1))
        XCTAssertNotNil(try macB.db.note(note2), "Second meeting must never be lost when sync is disabled mid-import")
        let commits = await transportB.commitCalls
        XCTAssertGreaterThanOrEqual(commits, 1)
        await serviceB.setEnabled(false)
    }

    func testFetchCheckpointRollsBackOnLocalStoreFailureAndReplaysOnNextPass() async throws {
        let macSource = try await makeMac("r1-err-src")
        let macB = try await makeMac("r1-err-dst")
        defer { Task { try? await macSource.close(); try? await macB.close() } }

        let (_, note1) = try await recordAndProcess(
            in: macSource,
            startedAt: Date(timeIntervalSince1970: 1_798_605_000),
            syncEligible: true,
            lines: [(nil, 0, 3, "Meeting to replay after store error")]
        )
        let transfer = SyncMeetingTransfer(database: macSource.db, store: macSource.store)
        let pkg1 = try await transfer.exportPackage(noteID: note1, writer: "writer-src", revision: 1)

        let server = FakeCloudServer()
        await server.put(CloudSyncIncomingRecord(
            recordName: note1.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            metadata: pkg1.metadata,
            compressedContent: pkg1.compressedContent
        ))

        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let returnNilStore = LockedBox<Bool>(true)
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { returnNilStore.value ? nil : macB.store },
            expectsRecordingStore: false,
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            retryBaseSeconds: 0.01
        )

        // First fetch: store is nil so importing a Since recording fails with recordingStoreRequired -> rollback!
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        XCTAssertNil(try macB.db.note(note1))
        let rollbacksAfterFirst = await transportB.rollbackCalls
        let commitsAfterFirst = await transportB.commitCalls
        XCTAssertGreaterThanOrEqual(rollbacksAfterFirst, 1, "Failed local import must roll back fetch checkpoint")
        XCTAssertEqual(commitsAfterFirst, 0, "Checkpoint must not be committed when local import failed")

        // Restore store and sync again -> record replays and imports cleanly!
        returnNilStore.mutate { $0 = false }
        await serviceB.setEnabled(false)
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        XCTAssertNotNil(try macB.db.note(note1), "Rolled-back meeting must replay once local store is available")
        let commitsAfterSecond = await transportB.commitCalls
        XCTAssertEqual(commitsAfterSecond, 1)
        await serviceB.setEnabled(false)
    }

    func testDisablingDuringUploadPreparationDoesNotCallTransport() async throws {
        let macA = try await makeMac("r1-disable-race")
        defer { Task { try? await macA.close() } }

        let (_, noteID) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_610_000),
            syncEligible: true,
            lines: [(nil, 0, 3, "Must not transmit after toggle off")]
        )

        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        let enteredStoreGate = expectation(description: "entered recordingStore gate")
        let releaseGate = LockedBox<CheckedContinuation<Void, Never>?>(nil)

        let service = CloudSyncService(
            database: macA.db,
            recordingStore: {
                enteredStoreGate.fulfill()
                await withCheckedContinuation { cont in
                    releaseGate.mutate { $0 = cont }
                }
                return macA.store
            },
            transportFactory: { transport },
            pollInterval: .seconds(3600)
        )

        await service.setEnabled(true)
        await fulfillment(of: [enteredStoreGate], timeout: 5)

        // User turns sync OFF while the upload pass is suspended mid-preparation.
        await service.setEnabled(false)
        releaseGate.mutate { cont in
            cont?.resume()
            cont = nil
        }
        await service.waitForIdle()

        let saveCount = await transport.saveCalls.count
        XCTAssertEqual(saveCount, 0, "Transport saveMeeting must never be invoked after sync is disabled")
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .pending)
    }

    func testAppModelReconfiguresCloudSyncAfterDatabaseRecovery() async throws {
        let mac = try await makeMac("r1-db-recover")
        defer { Task { try? await mac.close() } }

        var shouldFailOpen = true
        let model = AppModel(
            source: StubPlaudSource(),
            databaseResult: .failure(CardReadError.invalid("Temporary disk failure")),
            preferences: StubFeedPreferences(),
            databaseOpener: {
                if shouldFailOpen { throw CardReadError.invalid("Temporary disk failure") }
                return mac.db
            },
            includeLiveRecordingSettings: false,
            defaults: mac.defaults,
            disablesBackgroundWork: true
        )

        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-recover")
        let factoryCalls = LockedCounter()
        let general = GeneralSettingsModel(defaults: mac.defaults, login: FakeCloudLoginController(), iCloudSyncAvailable: true)
        general.iCloudSyncEnabled = true

        // Initial configure runs while database == nil.
        model.configureCloudSync(general, configuration: CloudSyncConfiguration(containerIdentifier: "iCloud.com.example.since")) { _, db, _, status, imported in
            factoryCalls.increment()
            return CloudSyncService(
                database: db,
                recordingStore: { mac.store },
                transportFactory: { transport },
                pollInterval: .seconds(3600),
                onStatusChange: status,
                onMeetingImported: imported
            )
        }
        XCTAssertEqual(factoryCalls.value, 0, "Cannot create CloudSyncService before database opens")

        // Enqueue a ready meeting in the DB, then recover database observation.
        let (_, noteID) = try await recordAndProcess(
            in: mac,
            startedAt: Date(timeIntervalSince1970: 1_798_615_000),
            syncEligible: true,
            lines: [(nil, 0, 3, "Recovered DB meeting")]
        )
        shouldFailOpen = false
        model.retryDatabaseObservation()

        XCTAssertEqual(factoryCalls.value, 1, "Database recovery must reconfigure CloudSyncService")
        let deadline = ContinuousClock.now + .seconds(5)
        while (try mac.db.syncMeeting(noteID)?.stage) != .synced && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try mac.db.syncMeeting(noteID)?.stage, .synced)
        general.iCloudSyncEnabled = false
    }

    func testServerRetryAfterIsNotTruncatedAndBlocksEarlyTriggersUntilDeadline() async throws {
        let macA = try await makeMac("r1-retry-after")
        defer { Task { try? await macA.close() } }

        let (_, noteID) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_620_000),
            syncEligible: true,
            lines: [(nil, 0, 3, "Rate limit respect test")]
        )

        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        await transport.queueSaveErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.requestRateLimited.rawValue, category: .rateLimited, retryAfterSeconds: 600)
        ])

        let clock = LockedBox<Date>(Date(timeIntervalSince1970: 1_798_620_000))
        let requestedSleeps = LockedBox<[Duration]>([])
        let sleepGate = LockedBox<CheckedContinuation<Void, Error>?>(nil)
        let sleepCalled = expectation(description: "retry sleep scheduled")

        let service = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transport },
            pollInterval: .seconds(3600),
            retryBaseSeconds: 5.0,
            retryMaxSeconds: 300.0,
            now: { clock.value },
            sleep: { duration in
                if duration == .seconds(600) {
                    requestedSleeps.mutate { $0.append(duration) }
                    sleepCalled.fulfill()
                    try await withCheckedThrowingContinuation { cont in
                        sleepGate.mutate { $0 = cont }
                    }
                } else {
                    try await Task.sleep(for: .seconds(3600))
                }
            }
        )

        await service.setEnabled(true)
        await fulfillment(of: [sleepCalled], timeout: 5)

        XCTAssertEqual(requestedSleeps.value, [.seconds(600)], "Server Retry-After (600s) must NOT be truncated to retryMaxSeconds (300s)")
        let savesBeforeDeadline = await transport.saveCalls.count
        XCTAssertEqual(savesBeforeDeadline, 1)

        // Advance clock to t + 100s (still inside the 600s Retry-After window) and fire wake/recordingReady/syncNow.
        clock.mutate { $0 = $0.addingTimeInterval(100) }
        await service.recordingBecameReady(noteID: noteID)
        await service.systemDidWake()
        await service.syncNow()
        await service.waitForIdle()

        let savesDuringCooldown = await transport.saveCalls.count
        XCTAssertEqual(savesDuringCooldown, 1, "No transport calls may happen before server Retry-After deadline")

        // Advance clock past the 600s deadline and release the scheduled retry timer.
        clock.mutate { $0 = $0.addingTimeInterval(505) }
        sleepGate.mutate { cont in
            cont?.resume()
            cont = nil
        }

        let deadline = ContinuousClock.now + .seconds(5)
        while (try macA.db.syncMeeting(noteID)?.stage) != .synced && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await service.waitForIdle()

        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .synced)
        let savesAfterDeadline = await transport.saveCalls.count
        XCTAssertEqual(savesAfterDeadline, 3, "1 failed before cooldown + rev 1 text + rev 2 audio after cooldown")
        await service.setEnabled(false)
    }

    func testReenableBeforeCancelledFetchRollbackStillDeliversRemainingMeeting() async throws {
        let macSource = try await makeMac("r2-race-src")
        let macB = try await makeMac("r2-race-dst")
        defer { Task { try? await macSource.close(); try? await macB.close() } }

        let (_, noteA) = try await recordAndProcess(
            in: macSource,
            startedAt: Date(timeIntervalSince1970: 1_798_630_000),
            syncEligible: true,
            lines: [(nil, 0, 3, "Meeting A")]
        )
        let (_, noteB) = try await recordAndProcess(
            in: macSource,
            startedAt: Date(timeIntervalSince1970: 1_798_631_000),
            syncEligible: true,
            lines: [(nil, 0, 3, "Meeting B")]
        )
        let (_, noteC) = try await recordAndProcess(
            in: macSource,
            startedAt: Date(timeIntervalSince1970: 1_798_632_000),
            syncEligible: true,
            lines: [(nil, 0, 3, "Meeting C")]
        )

        let transfer = SyncMeetingTransfer(database: macSource.db, store: macSource.store)
        let pkgA = try await transfer.exportPackage(noteID: noteA, writer: "writer-src", revision: 1)
        let pkgB = try await transfer.exportPackage(noteID: noteB, writer: "writer-src", revision: 1)
        let pkgC = try await transfer.exportPackage(noteID: noteC, writer: "writer-src", revision: 1)

        let server = FakeCloudServer()
        await server.put(CloudSyncIncomingRecord(
            recordName: noteA.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            metadata: pkgA.metadata,
            compressedContent: pkgA.compressedContent
        ))
        await server.put(CloudSyncIncomingRecord(
            recordName: noteB.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            metadata: pkgB.metadata,
            compressedContent: pkgB.compressedContent
        ))

        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        // Delay rollback slightly so a non-serialized re-enable would race ahead of Pass 1's rollback.
        await transportB.setRollbackDelay(.milliseconds(40))

        var serviceRef: CloudSyncService?
        let toggledMidBatch = LockedCounter()
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            onMeetingImported: { importedID in
                if importedID == noteA && toggledMidBatch.value == 0 {
                    toggledMidBatch.increment()
                    if let svc = serviceRef {
                        Task {
                            await server.put(CloudSyncIncomingRecord(
                                recordName: noteC.uuidString,
                                recordType: CloudSyncSchema.meetingRecordType,
                                metadata: pkgC.metadata,
                                compressedContent: pkgC.compressedContent
                            ))
                            await svc.setEnabled(false)
                            // Immediately re-enable BEFORE Pass 1's delayed rollback completes!
                            await svc.setEnabled(true)
                        }
                    }
                }
            }
        )
        serviceRef = serviceB

        await serviceB.setEnabled(true)
        let waitDeadline = ContinuousClock.now + .seconds(5)
        while (try macB.db.note(noteC)) == nil && ContinuousClock.now < waitDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        await serviceB.waitForIdle()

        XCTAssertNotNil(try macB.db.note(noteA), "Meeting A must be imported")
        XCTAssertNotNil(try macB.db.note(noteB), "Meeting B must NOT be skipped when re-enabling before rollback finishes")
        XCTAssertNotNil(try macB.db.note(noteC), "Meeting C must also be imported")
        await serviceB.setEnabled(false)
    }

    // MARK: - Audio Sync (U4, U9, U10, U11, R4, AE1, AC1–AC4)

    private func recordAndProcessTone(
        in rig: MacRig,
        recordingID: UUID = UUID(),
        title: String = "Audio Sync Standup",
        startedAt: Date = Date(timeIntervalSince1970: 1_798_700_000),
        syncEligible: Bool = true,
        durationSeconds: Int64 = 4
    ) async throws -> (recordingID: UUID, noteID: UUID) {
        let durationUS = durationSeconds * sec
        let totalFrames = Int(durationUS * 3 / 125)
        func tone(hz: Double, amplitude: Double) -> [Int16] {
            (0..<totalFrames).map { i in
                let v = sin(2.0 * .pi * hz * Double(i) / 24_000.0) * amplitude
                return Int16(max(-32767.0, min(32767.0, v.rounded())))
            }
        }
        let micSamples = tone(hz: 440, amplitude: 8_000)
        let remoteSamples = tone(hz: 660, amplitude: 9_000)
        let writer = try await rig.store.createRecording(id: recordingID)
        var frame = 0
        while frame < totalFrames {
            let count = min(24_000, totalFrames - frame)
            let startUS = Int64(frame) * 125 / 3
            _ = try await writer.accept(Array(micSamples[frame..<frame + count]), channel: .mic, startUS: startUS)
            _ = try await writer.accept(Array(remoteSamples[frame..<frame + count]), channel: .remote, startUS: startUS)
            frame += count
        }
        _ = try await writer.close(endUS: durationUS)

        let micWords = [TimedWord(text: "Quick update from Nora", span: Span(0, 2 * sec)!)]
        let remoteWords = [TimedWord(text: "Confirmed from Owen", span: Span(2 * sec, 4 * sec)!)]
        let activities = [Activity(group: 1, span: Span(2 * sec, 4 * sec)!)]
        let queue = ProcessingQueue(
            store: rig.store,
            transcribe: { track, _ in (track.channel == .mic ? micWords : remoteWords, 0) },
            diarize: { _, _, _ in activities },
            voiceNamingEnabled: false
        )
        try await queue.process(meeting: recordingID)
        let run = try await rig.store.analysisRun(for: recordingID)

        let meeting = makeCalendarMeeting(externalID: "cal-\(recordingID.uuidString)", title: title, start: startedAt)
        try await rig.db.beginRecording(recordingID, for: meeting, at: startedAt, callApp: "Zoom", syncEligible: syncEligible)
        try await rig.db.attachRecording(recordingID)
        let review = try await rig.store.review(run.key)
        let people = try await rig.db.writer.read { try AppDatabase.recordingPeople($0) }
        let transcript = try await RecordingTranscript(review: review, names: people.names, showVoiceNames: true).text()
        try await rig.db.updateRecording(recordingID, status: .ready, seconds: Int(durationSeconds), text: transcript)
        return (recordingID, RecordingNote.id(recordingID))
    }

    func testAudioSchemaEncryptsScalarFieldsAndDownloadsPlayableAudioEndToEnd() async throws {
        let macA = try await makeMac("audio-e2e-a")
        let macB = try await makeMac("audio-e2e-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        // U4: Verify Audio CKRecord stores all scalar fields in encryptedValues only.
        let dummyFile = root.appending(path: "schema-audio.m4a")
        try Data([0x01, 0x02, 0x03, 0x04]).write(to: dummyFile)
        let sampleSHA = String(repeating: "a", count: 64)
        let sampleMeta = CloudSyncAudioMetadata(format: 1, sha256: sampleSHA, bytes: 4, frames: 24_000)
        let sampleRecordName = SyncAudioRef.recordName(noteID: UUID(), channel: "mic", sha256: sampleSHA)
        let audioCKRecord = CloudSyncSchema.makeAudioRecord(recordName: sampleRecordName, metadata: sampleMeta, fileURL: dummyFile)
        XCTAssertEqual(audioCKRecord.recordID.zoneID, CloudSyncZones.audioZoneID)
        for key in ["format", "sha256", "bytes", "frames"] {
            XCTAssertNil(audioCKRecord[key], "Audio field '\(key)' must be in encryptedValues, not plaintext")
            XCTAssertNotNil(audioCKRecord.encryptedValues[key], "Audio field '\(key)' must exist in encryptedValues")
        }
        XCTAssertTrue(audioCKRecord["file"] is CKAsset)
        XCTAssertEqual(CloudSyncSchema.decodeAudioMetadata(from: audioCKRecord), sampleMeta)

        // End-to-end verified upload on Mac A -> download & playback readiness on Mac B.
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let logs = LockedBox<[String]>([])
        let verifiedClock = Date(timeIntervalSince1970: 1_798_705_000)

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            now: { verifiedClock },
            log: { event in logs.mutate { $0.append(event.formattedLine) } }
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            availableDiskBytes: { _ in 10_000_000_000 },
            log: { event in logs.mutate { $0.append(event.formattedLine) } }
        )

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        let (recordingID, noteID) = try await recordAndProcessTone(
            in: macA,
            title: "Secret Budget Sync",
            syncEligible: true
        )
        await serviceA.recordingBecameReady(noteID: noteID)
        await serviceA.waitForIdle()

        // U10: Text rev 1 uploaded first (audio: []), then Audio uploaded & readback-verified, then rev 2 published audio.
        let savesA = await transportA.saveCalls
        XCTAssertEqual(savesA.count, 2)
        XCTAssertEqual(savesA[0].metadata.revision, 1)
        XCTAssertTrue(savesA[0].metadata.audio.isEmpty)
        XCTAssertEqual(savesA[1].metadata.revision, 2)
        XCTAssertEqual(savesA[1].metadata.audio.count, 2)
        let audioSavesA = await transportA.saveAudioCalls
        let audioReadbacksA = await transportA.fetchAudioCalls
        XCTAssertEqual(audioSavesA.count, 2)
        XCTAssertEqual(audioReadbacksA.count, 2)

        for ch in [Channel.mic, .remote] {
            let fetchedA = try await macA.store.packedAudio(for: recordingID, channel: ch)
            let packedA = try XCTUnwrap(fetchedA)
            XCTAssertEqual(packedA.state, .ready)
            XCTAssertEqual(packedA.verifiedAt, verifiedClock.timeIntervalSince1970, "verifiedAt must be written after readback match")
        }

        // Mac B fetches Meeting rev 2, downloads both tracks, verifies SHA-256, and installs ready m4a files.
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        let audioFetchesB = await transportB.fetchAudioCalls
        XCTAssertEqual(audioFetchesB.count, 2)
        for ch in [Channel.mic, .remote] {
            let fetchedB = try await macB.store.packedAudio(for: recordingID, channel: ch)
            let packedB = try XCTUnwrap(fetchedB)
            XCTAssertEqual(packedB.state, .ready)
            XCTAssertTrue(FileManager.default.fileExists(atPath: packedB.file.path))
            try await macB.store.verifyPackedAudio(recordingID, channel: ch)
            let decoded = try await macB.store.samples(recordingID, channel: ch, range: Span(0, 1 * sec)!)
            XCTAssertEqual(decoded.count, 24_000)
            XCTAssertTrue(decoded.contains { abs(Int($0)) > 1_000 }, "Received \(ch.rawValue) track must decode audible audio")
        }

        // U15: Verify zero private data, titles, names, IDs, or recordNames leak into logs.
        let joinedLogs = logs.value.joined(separator: "\n")
        for forbidden in ["Secret Budget Sync", "Nora", "Owen", noteID.uuidString, recordingID.uuidString] + audioSavesA {
            XCTAssertFalse(joinedLogs.contains(forbidden), "Private value leaked to sync log: \(forbidden)")
        }

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - AC1: Interruption at any point of upload or download ends with full file and no duplicates

    func testAudioSyncInterruptedUploadAndDownloadCompleteWithoutDuplicates() async throws {
        let macA = try await makeMac("audio-ac1-a")
        let macB = try await makeMac("audio-ac1-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let netError = CloudSyncTransportError(domain: "ck", code: CKError.networkFailure.rawValue, category: .networkTransient)

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            retryBaseSeconds: 0.01,
            retryMaxSeconds: 0.02,
            sleep: { duration in
                if duration >= .seconds(60) {
                    try await Task.sleep(for: duration)
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
        )

        let (recordingID, noteID) = try await recordAndProcessTone(in: macA, syncEligible: true)

        // Inject failures across every sender step:
        // 1) saveAudio failure on mic, 2) readback fetchAudio failure on mic,
        // 3) saveAudio failure on remote (after mic already got verifiedAt),
        // 4) saveMeeting rev 2 failure (after both tracks verified).
        await transportA.queueSaveAudioErrors([netError])
        await transportA.queueFetchAudioErrors([netError])
        let rev2FailedOnce = LockedCounter()
        await transportA.setSaveMeetingHook { outgoing in
            if outgoing.metadata.revision == 2 && !outgoing.metadata.audio.isEmpty && rev2FailedOnce.value == 0 {
                rev2FailedOnce.increment()
                throw netError
            }
        }

        await serviceA.setEnabled(true)
        let deadlineA = ContinuousClock.now + .seconds(5)
        while (try macA.db.syncMeeting(noteID)?.stage) != .synced && ContinuousClock.now < deadlineA {
            try await Task.sleep(for: .milliseconds(10))
        }
        await serviceA.waitForIdle()
        await transportA.setSaveMeetingHook(nil)

        XCTAssertEqual(rev2FailedOnce.value, 1, "Rev 2 saveMeeting failure must actually have been exercised")
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .synced)
        let serverAudioCountAfterPhase1 = await server.audioCount()
        XCTAssertEqual(serverAudioCountAfterPhase1, 2, "Retrying interrupted uploads must reuse deterministic recordNames with zero duplicates")

        // Also test interruption right between track 1 verified and track 2 upload + rev 2 saveMeeting failure.
        let (rec2, note2) = try await recordAndProcessTone(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_710_000),
            syncEligible: true
        )
        let saveAudioCounter = LockedCounter()
        await transportA.setSaveAudioHook { _ in
            saveAudioCounter.increment()
            if saveAudioCounter.value == 2 {
                // Fail remote upload AFTER mic already uploaded and got verifiedAt!
                throw netError
            }
        }
        await serviceA.recordingBecameReady(noteID: note2)
        let deadlineA2 = ContinuousClock.now + .seconds(5)
        while (try macA.db.syncMeeting(note2)?.stage) != .synced && ContinuousClock.now < deadlineA2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        await serviceA.waitForIdle()
        await transportA.setSaveAudioHook(nil)

        XCTAssertEqual(try macA.db.syncMeeting(note2)?.stage, .synced)
        let serverAudioTotal = await server.audioCount()
        XCTAssertEqual(serverAudioTotal, 4, "Exactly 2 Audio records per meeting on server, zero duplicates")
        for id in [recordingID, rec2] {
            for ch in [Channel.mic, .remote] {
                let verifiedAt = try await macA.store.packedAudio(for: id, channel: ch)?.verifiedAt
                XCTAssertNotNil(verifiedAt)
            }
        }

        // Now interrupt receiver download on Mac B:
        // 1) network drop on first fetchAudio, 2) disable sync mid-download on second fetchAudio, then re-enable.
        let serviceBBox = LockedBox<CloudSyncService?>(nil)
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            retryBaseSeconds: 0.01,
            retryMaxSeconds: 0.02,
            availableDiskBytes: { _ in 10_000_000_000 },
            sleep: { duration in
                if duration >= .seconds(60) {
                    try await Task.sleep(for: duration)
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
        )
        serviceBBox.mutate { $0 = serviceB }
        await transportB.queueFetchAudioErrors([netError])
        let toggledMidDownload = LockedCounter()
        await transportB.setFetchAudioHook { _ in
            if toggledMidDownload.value == 0 {
                toggledMidDownload.increment()
                if let svc = serviceBBox.value {
                    Task {
                        await svc.setEnabled(false)
                        await svc.setEnabled(true)
                    }
                    try? await Task.sleep(for: .milliseconds(30))
                }
            }
        }
        await serviceB.setEnabled(true)

        let deadlineB = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadlineB {
            let p1m = try? await macB.store.packedAudio(for: recordingID, channel: .mic)?.state
            let p1r = try? await macB.store.packedAudio(for: recordingID, channel: .remote)?.state
            let p2m = try? await macB.store.packedAudio(for: rec2, channel: .mic)?.state
            let p2r = try? await macB.store.packedAudio(for: rec2, channel: .remote)?.state
            if p1m == .ready && p1r == .ready && p2m == .ready && p2r == .ready { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        await serviceB.waitForIdle()
        await transportB.setFetchAudioHook(nil)
        XCTAssertEqual(toggledMidDownload.value, 1, "Mid-download toggle-off/on must have been exercised")

        for id in [recordingID, rec2] {
            for ch in [Channel.mic, .remote] {
                let fetched = try await macB.store.packedAudio(for: id, channel: ch)
                let packed = try XCTUnwrap(fetched)
                XCTAssertEqual(packed.state, .ready)
                try await macB.store.verifyPackedAudio(id, channel: ch)
                let samples = try await macB.store.samples(id, channel: ch, range: Span(0, 1 * sec)!)
                XCTAssertEqual(samples.count, 24_000)
            }
            // No leftover hidden temp files in the meeting folder.
            let dir = macB.store.storageRoot.appending(path: "Meetings").appending(path: id.uuidString)
            let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            XCTAssertFalse(files.contains { $0.hasSuffix(".tmp.m4a") }, "No leftover temporary files allowed: \(files)")
        }
        let noteCountB = try await macB.db.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM notes") }
        XCTAssertEqual(noteCountB, 2, "Zero duplicate meetings on Mac B")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - AC2: Corrupted file never gets verifiedAt and never plays

    func testAudioSyncCorruptedReadbackAndCorruptedDownloadNeverVerifyOrPlay() async throws {
        let macA = try await makeMac("audio-ac2-a")
        let macB = try await makeMac("audio-ac2-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        // Part 1: Sender readback receives corrupted bytes -> verifiedAt MUST stay nil and Meeting MUST NOT link audio.
        await transportA.setCorruptAllAudioFetches { data in
            var bad = data
            if !bad.isEmpty { bad[bad.count / 2] ^= 0xFF }
            return bad
        }

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            retryBaseSeconds: 3600,
            retryMaxSeconds: 3600
        )
        let (recordingID, noteID) = try await recordAndProcessTone(in: macA, syncEligible: true)
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .audioPending, "Meeting must stay audioPending when readback checksum fails")
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.audioRefs, [], "Corrupted audio must NOT be published into Meeting")
        let fetchedMicA = try await macA.store.packedAudio(for: recordingID, channel: .mic)
        let micPackedA = try XCTUnwrap(fetchedMicA)
        XCTAssertNil(micPackedA.verifiedAt, "Corrupted readback must NEVER write verifiedAt")

        // Meanwhile on Mac B, text Rev 1 arrived without audio -> playback must report audio not downloaded.
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            retryBaseSeconds: 3600,
            retryMaxSeconds: 3600,
            availableDiskBytes: { _ in 10_000_000_000 }
        )
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        XCTAssertNotNil(try macB.db.note(noteID), "Text must arrive before audio (U10)")
        do {
            try await serviceB.downloadAudioOnDemand(recordingID: recordingID, channel: .mic)
            XCTFail("Expected audioNotDownloaded while Meeting has no audio refs yet")
        } catch let error as MeetingAudioError {
            XCTAssertEqual(error, .audioNotDownloaded)
        }

        // Now clear sender corruption so Mac A verifies and publishes Rev 2 cleanly.
        await transportA.setCorruptAllAudioFetches(nil)
        await serviceA.setEnabled(false)
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .synced)
        let verifiedMicA = try await macA.store.packedAudio(for: recordingID, channel: .mic)?.verifiedAt
        let verifiedRemoteA = try await macA.store.packedAudio(for: recordingID, channel: .remote)?.verifiedAt
        XCTAssertNotNil(verifiedMicA)
        XCTAssertNotNil(verifiedRemoteA)

        // Part 2: Receiver download receives corrupted bytes -> must NOT mark ready, must NOT write m4a, must NOT play!
        await transportB.setCorruptAllAudioFetches { data in
            var bad = data
            if !bad.isEmpty { bad[bad.count - 1] ^= 0x55 }
            return bad
        }
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        for ch in [Channel.mic, .remote] {
            let fetchedB = try await macB.store.packedAudio(for: recordingID, channel: ch)
            let packedB = try XCTUnwrap(fetchedB)
            XCTAssertEqual(packedB.state, .remote, "Corrupted download must keep state == .remote")
            XCTAssertNil(packedB.verifiedAt)
            XCTAssertFalse(FileManager.default.fileExists(atPath: packedB.file.path), "Corrupted m4a must not be installed")
            do {
                _ = try await macB.store.samples(recordingID, channel: ch, range: Span(0, 1 * sec)!)
                XCTFail("Corrupted track must not be playable")
            } catch let error as MeetingAudioError {
                XCTAssertEqual(error, .audioNotDownloaded)
            }
        }

        // On-demand download with corrupted bytes also fails with invalidPackedAudio and never plays.
        do {
            try await serviceB.downloadAudioOnDemand(recordingID: recordingID, channel: .remote)
            XCTFail("Corrupted on-demand download must throw invalidPackedAudio")
        } catch let error as MeetingAudioError {
            XCTAssertEqual(error, .invalidPackedAudio)
        }
        let remoteStateAfterCorrupt = try await macB.store.packedAudio(for: recordingID, channel: .remote)?.state
        XCTAssertEqual(remoteStateAfterCorrupt, .remote)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - AC3 / AE1: < 1 GB free space keeps text available and downloads audio on play press

    func testAudioSyncLowDiskSpaceDefersAutoDownloadAndDownloadsOnPlayPress() async throws {
        let macA = try await makeMac("audio-ac3-a")
        let macB = try await makeMac("audio-ac3-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600)
        )
        // Mac B has 500 MB free (< 1 GB reserve).
        let freeSpace = LockedBox<Int64>(500_000_000)
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            availableDiskBytes: { _ in freeSpace.value }
        )

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        let (recordingID, noteID) = try await recordAndProcessTone(in: macA, title: "Low Disk Meeting", syncEligible: true)
        await serviceA.recordingBecameReady(noteID: noteID)
        await serviceA.waitForIdle()

        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Text arrived immediately and is readable, while ZERO audio auto-downloads ran.
        let noteB = try XCTUnwrap(try macB.db.note(noteID))
        XCTAssertEqual(noteB.title, "Low Disk Meeting")
        XCTAssertEqual(noteB.transcriptStatus, .ready)
        XCTAssertTrue(noteB.transcript.contains("Quick update from Nora"))
        XCTAssertTrue(noteB.transcript.contains("Confirmed from Owen"))
        let autoDownloadsBeforePlay = await transportB.fetchAudioCalls.count
        XCTAssertEqual(autoDownloadsBeforePlay, 0, "Audio must NOT auto-download when free space < 1 GB")
        let remoteStateBeforePlay = try await macB.store.packedAudio(for: recordingID, channel: .remote)?.state
        let micStateBeforePlay = try await macB.store.packedAudio(for: recordingID, channel: .mic)?.state
        XCTAssertEqual(remoteStateBeforePlay, .remote)
        XCTAssertEqual(micStateBeforePlay, .remote)

        // Boundary check: even when free space is just barely above 1 GB BEFORE download, if downloading
        // `ref.bytes` would leave < 1 GB remaining, auto-download must still be deferred (R4).
        let remoteRef = try XCTUnwrap(try macB.db.syncMeeting(noteID)?.audioRefs.first(where: { $0.channel == "remote" }))
        freeSpace.mutate { $0 = CloudSyncService.minimumFreeDiskBytes + remoteRef.bytes - 1 }
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        let autoDownloadsAtBoundary = await transportB.fetchAudioCalls.count
        XCTAssertEqual(autoDownloadsAtBoundary, 0, "Auto-download must defer when remaining space after download < 1 GB")

        // User presses Play on a remote line through MeetingRecording + RecordingPlayback -> downloads on demand!
        let modelsB = SpeechModels(inspect: { [] }, prepare: { _ in })
        let prefsB = RecordingPreferences(defaults: macB.defaults)
        let recSettings = RecordingSettings(root: macB.dir, preferences: prefsB, models: modelsB)
        let controller = MeetingRecording(database: macB.db, settings: recSettings)
        let runTask = Task { await controller.run(store: macB.store) }
        defer { runTask.cancel() }
        let storeDeadline = ContinuousClock.now + .seconds(5)
        while controller.store == nil && ContinuousClock.now < storeDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        controller.ensureAudioAvailable = { recID, ch in
            try await serviceB.downloadAudioOnDemand(recordingID: recID, channel: ch)
        }

        // Calling ensureAudioReady (invoked by RecordingPlayback.toggle on Play press) downloads remote track on demand!
        try await controller.ensureAudioReady(for: recordingID, channel: .remote)

        let downloadsAfterPlay = await transportB.fetchAudioCalls
        XCTAssertEqual(downloadsAfterPlay.count, 1)
        XCTAssertEqual(downloadsAfterPlay.first, remoteRef.recordName)
        let fetchedRemoteB = try await macB.store.packedAudio(for: recordingID, channel: .remote)
        let remotePackedB = try XCTUnwrap(fetchedRemoteB)
        XCTAssertEqual(remotePackedB.state, .ready)
        let playedSamples = try await macB.store.samples(recordingID, channel: .remote, range: Span(2 * sec, 3 * sec)!)
        XCTAssertEqual(playedSamples.count, 24_000)
        XCTAssertTrue(playedSamples.contains { abs(Int($0)) > 1_000 })
        // Unplayed mic track stays deferred (.remote) until requested.
        let micStateAfterPlay = try await macB.store.packedAudio(for: recordingID, channel: .mic)?.state
        XCTAssertEqual(micStateAfterPlay, .remote)

        // Repeated polls after download do NOT re-download already-verified ready tracks.
        freeSpace.mutate { $0 = 10_000_000_000 }
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        let downloadsAfterAutoFill = await transportB.fetchAudioCalls
        XCTAssertEqual(downloadsAfterAutoFill.count, 2, "Only missing mic track downloads once space returns; ready remote track is not re-downloaded")
        await serviceB.syncNow()
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        let downloadsAfterRepeatedPolls = await transportB.fetchAudioCalls
        XCTAssertEqual(downloadsAfterRepeatedPolls.count, 2, "Repeated polls must not re-fetch already verified tracks")

        runTask.cancel()
        await runTask.value
        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testRecordingPlaybackShowsNotDownloadedMessageWhenReceivedMeetingLacksAudio() async throws {
        let macA = try await makeMac("audio-playback-msg-a")
        let macB = try await makeMac("audio-playback-msg-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        // Upload text Rev 1 only (corrupt readback blocks audio Rev 2).
        await transportA.setCorruptAllAudioFetches { data in Data(data.reversed()) }
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            retryBaseSeconds: 3600,
            retryMaxSeconds: 3600
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            availableDiskBytes: { _ in 10_000_000_000 }
        )

        let (recordingID, _) = try await recordAndProcessTone(in: macA, syncEligible: true)
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        let modelsB = SpeechModels(inspect: { [] }, prepare: { _ in })
        let prefsB = RecordingPreferences(defaults: macB.defaults)
        let recSettings = RecordingSettings(root: macB.dir, preferences: prefsB, models: modelsB)
        let controller = MeetingRecording(database: macB.db, settings: recSettings)
        let readyExp = expectation(description: "playback controller ready")
        let runTask = Task {
            await controller.run(store: macB.store) { readyExp.fulfill() }
        }
        defer { runTask.cancel() }
        await fulfillment(of: [readyExp], timeout: 5)
        controller.ensureAudioAvailable = { recID, ch in
            try await serviceB.downloadAudioOnDemand(recordingID: recID, channel: ch)
        }

        let transcript = try await controller.transcript(for: recordingID)
        let firstLine = try XCTUnwrap(transcript.lines.first)
        let player = RecordingPlayback()
        defer { player.close() }
        player.toggle(firstLine, in: transcript, controller: controller) {
            RecordingDevices(
                microphones: [],
                outputs: [.init(id: 0, uid: "default-out", name: "Default Output")],
                microphoneAccess: .allowed,
                macAccess: 0
            )
        }

        let deadline = ContinuousClock.now + .seconds(5)
        while player.error == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(player.error, "Audio is not downloaded yet.")

        runTask.cancel()
        await runTask.value
        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - U10: Old Audio record deleted ONLY after new Meeting version is saved (with crash recovery)

    func testAudioSyncDeletesSupersededAudioAfterNewMeetingVersionAndSurvivesCrash() async throws {
        let macA = try await makeMac("audio-delete-old")
        defer { Task { try? await macA.close() } }

        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        let service = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transport },
            pollInterval: .seconds(3600),
            retryBaseSeconds: 3600,
            retryMaxSeconds: 3600
        )

        let (recordingID, noteID) = try await recordAndProcessTone(in: macA, syncEligible: true, durationSeconds: 4)
        await service.setEnabled(true)
        await service.waitForIdle()

        let v1Refs = try XCTUnwrap(try macA.db.syncMeeting(noteID)?.audioRefs)
        XCTAssertEqual(v1Refs.count, 2)
        let v1Names = Set(v1Refs.map { $0.recordName })
        let serverNamesV1 = await server.audioRecordNames()
        XCTAssertEqual(serverNamesV1, v1Names)

        // Append a 2-second continuation to produce genuinely different packed audio (v2),
        // and simulate a network drop on the first deleteAudio call so crash recovery is proven too.
        let contID = UUID()
        let contFrames = 2 * 24_000
        let contSamples = (0..<contFrames).map { i in Int16((sin(2.0 * .pi * 520.0 * Double(i) / 24_000.0) * 7_000.0).rounded()) }
        let contWriter = try await macA.store.createRecording(id: contID)
        _ = try await contWriter.accept(Array(contSamples[0..<24_000]), channel: .mic, startUS: 0)
        _ = try await contWriter.accept(Array(contSamples[0..<24_000]), channel: .remote, startUS: 0)
        _ = try await contWriter.accept(Array(contSamples[24_000..<48_000]), channel: .mic, startUS: 1 * sec)
        _ = try await contWriter.accept(Array(contSamples[24_000..<48_000]), channel: .remote, startUS: 1 * sec)
        _ = try await contWriter.close(endUS: 2 * sec)
        try await macA.store.appendRecording(contID, to: recordingID, at: 4 * sec)
        let secUS = sec
        let queue = ProcessingQueue(
            store: macA.store,
            transcribe: { track, _ in
                ([TimedWord(text: track.channel == .mic ? "Updated mic" : "Updated remote", span: Span(0, 2 * secUS)!)], 0)
            },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 2 * secUS)!)] },
            voiceNamingEnabled: false
        )
        try await queue.process(meeting: recordingID)

        // Fail the first deleteAudio call to simulate crash/network loss right after new Meeting rev saved.
        // Calling recordingBecameReady(noteID:) (just like MeetingRecording.reconcile does after continuation)
        // must automatically re-enqueue the synced meeting without manual stage mutation.
        let netError = CloudSyncTransportError(domain: "ck", code: CKError.networkFailure.rawValue, category: .networkTransient)
        await transport.queueDeleteAudioErrors([netError])

        await service.recordingBecameReady(noteID: noteID)
        await service.waitForIdle()

        // New Meeting rev is already synced with v2 refs, while v1 deletions remain durably queued in syncAudioDeletions!
        let v2Refs = try XCTUnwrap(try macA.db.syncMeeting(noteID)?.audioRefs)
        let v2Names = Set(v2Refs.map { $0.recordName })
        XCTAssertEqual(v2Names.count, 2)
        XCTAssertTrue(v1Names.isDisjoint(with: v2Names), "Updated audio must produce new content-addressed recordNames")
        let pendingDeletesAfterCrash = try await macA.db.pendingAudioDeletions()
        XCTAssertEqual(Set(pendingDeletesAfterCrash), v1Names, "Interrupted deletions must stay durably queued")

        // Next sync pass drains remaining deletions and leaves only v2 records on server.
        await service.setEnabled(false)
        await service.setEnabled(true)
        await service.waitForIdle()

        let remainingDeletes = try await macA.db.pendingAudioDeletions()
        XCTAssertTrue(remainingDeletes.isEmpty)
        let serverNamesV2 = await server.audioRecordNames()
        XCTAssertEqual(serverNamesV2, v2Names, "Old Audio records must be deleted after new Meeting version saves")

        await service.setEnabled(false)
    }

    // MARK: - AC4: Active call recording is not interrupted and receives zero new gaps

    func testAudioSyncPausesDuringActiveCallRecordingWithoutInterruptingOrDroppingSamples() async throws {
        let macA = try await makeMac("audio-ac4-a")
        defer { Task { try? await macA.close() } }

        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        let service = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transport },
            pollInterval: .seconds(3600)
        )

        // Create a closed meeting queued for sync (will need packing + audio upload).
        let (_, queuedNoteID) = try await recordAndProcessTone(in: macA, title: "Deferred While Calling", syncEligible: true)

        await service.setEnabled(true)
        await service.waitForIdle()
        // Reset stage to pending to test deferral during an active live call.
        try await macA.db.updateSyncMeetingStage(queuedNoteID, stage: .pending)
        let savesBeforeCall = await transport.saveCalls.count
        let audioSavesBeforeCall = await transport.saveAudioCalls.count

        // Start a live call recording and notify CloudSyncService (mirrors MeetingRecording.start).
        await service.setRecordingActive(true)
        let liveID = UUID()
        let liveRecorder = try await macA.store.createRecording(id: liveID)

        // Stream 3 seconds of continuous mic + remote PCM while firing sync triggers concurrently.
        let chunkFrames = 4_800 // 200 ms chunks
        let chunkSamples = (0..<chunkFrames).map { i in Int16((sin(2.0 * .pi * 330.0 * Double(i) / 24_000.0) * 6_000.0).rounded()) }
        let totalChunks = 15 // 3 seconds
        for idx in 0..<totalChunks {
            let startUS = Int64(idx * chunkFrames) * 125 / 3
            let micAdmission = try await liveRecorder.accept(chunkSamples, channel: .mic, startUS: startUS)
            let remoteAdmission = try await liveRecorder.accept(chunkSamples, channel: .remote, startUS: startUS)
            XCTAssertEqual(micAdmission, .accepted)
            XCTAssertEqual(remoteAdmission, .accepted)
            if idx == 3 {
                await service.recordingBecameReady(noteID: queuedNoteID)
            } else if idx == 7 {
                await service.systemDidWake()
            } else if idx == 11 {
                await service.syncNow()
            }
        }

        // Verify zero sync uploads ran during the active call.
        let savesDuringCall = await transport.saveCalls.count
        let audioSavesDuringCall = await transport.saveAudioCalls.count
        XCTAssertEqual(savesDuringCall, savesBeforeCall, "Sync must not upload while a call is recording")
        XCTAssertEqual(audioSavesDuringCall, audioSavesBeforeCall, "Audio packing/upload must not run while a call is recording")

        // Close live recording and assert clean save with ZERO gaps on both channels.
        let savedLive = try await liveRecorder.close(endUS: 3 * sec)
        XCTAssertEqual(savedLive.outcome, .saved)
        for ch in [Channel.mic, .remote] {
            let track = try XCTUnwrap(savedLive.tracks.first(where: { $0.channel == ch }))
            XCTAssertTrue(track.gaps.isEmpty, "Active call must receive zero new gaps on \(ch.rawValue)")
            XCTAssertEqual(track.parts.reduce(0) { $0 + $1.sampleCount }, totalChunks * chunkFrames)
        }

        // End recording active state -> deferred sync resumes and completes automatically.
        await service.setRecordingActive(false)
        let resumeDeadline = ContinuousClock.now + .seconds(5)
        while (try macA.db.syncMeeting(queuedNoteID)?.stage) != .synced && ContinuousClock.now < resumeDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        await service.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(queuedNoteID)?.stage, .synced)

        // Also verify MeetingRecording.start / stop wires onRecordingActiveChanged(true -> false).
        let activeTransitions = LockedBox<[Bool]>([])
        let modelsA = SpeechModels(inspect: { [] }, prepare: { _ in })
        let prefsA = RecordingPreferences(defaults: macA.defaults)
        let recSettings = RecordingSettings(root: macA.dir, preferences: prefsA, models: modelsA)
        let controller = MeetingRecording(
            database: macA.db,
            settings: recSettings,
            request: {
                RecordingDevices(
                    microphones: [.init(id: 11, uid: "mic-ac4", name: "Built-in Mic")],
                    outputs: [],
                    microphoneAccess: .allowed,
                    macAccess: 0
                )
            },
            capture: { _, store, id in
                let writer = try await store.createRecording(id: id)
                _ = try await writer.accept([Int16](repeating: 300, count: 24_000), channel: .mic, startUS: 0)
                return TestCapture(writer: writer)
            }
        )
        controller.onRecordingActiveChanged = { active in
            activeTransitions.mutate { $0.append(active) }
            await service.setRecordingActive(active)
        }
        let readyExp = expectation(description: "ac4 controller ready")
        let runTask = Task {
            await controller.run(store: macA.store) {
                readyExp.fulfill()
            }
        }
        defer { runTask.cancel() }
        await fulfillment(of: [readyExp], timeout: 5)
        let started = await controller.start(at: Date(timeIntervalSince1970: 1_798_720_000), callApp: "Zoom") { nil }
        XCTAssertNotNil(started)
        XCTAssertEqual(activeTransitions.value, [true])
        _ = await controller.stop()
        XCTAssertEqual(activeTransitions.value, [true, false])

        runTask.cancel()
        await runTask.value
        await service.setEnabled(false)
    }

    func testOwnRev1FetchedBackAfterCrashStillUploadsAudio() async throws {
        let macA = try await makeMac("audio-crash-rev1")
        defer { Task { try? await macA.close() } }

        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        let (recordingID, noteID) = try await recordAndProcessTone(in: macA, syncEligible: true)

        // Simulate crash AFTER server saved Rev 1 (audio: []) but BEFORE Mac A persisted audioPending locally.
        let transfer = SyncMeetingTransfer(database: macA.db, store: macA.store)
        let rev1 = try await transfer.exportPackage(noteID: noteID, writer: "writer-a", revision: 1, audio: [])
        await server.put(CloudSyncIncomingRecord(
            recordName: noteID.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            metadata: rev1.metadata,
            compressedContent: rev1.compressedContent
        ))
        try await macA.db.updateSyncMeetingStage(noteID, stage: .uploading)

        let service = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transport },
            pollInterval: .seconds(3600)
        )
        await service.setEnabled(true)
        await service.waitForIdle()

        let sync = try XCTUnwrap(try macA.db.syncMeeting(noteID))
        XCTAssertEqual(sync.stage, .synced)
        XCTAssertEqual(sync.audioRefs.count, 2, "Audio must NOT be dropped after fetching own Rev 1 post-crash")
        for ch in [Channel.mic, .remote] {
            let verified = try await macA.store.packedAudio(for: recordingID, channel: ch)?.verifiedAt
            XCTAssertNotNil(verified)
        }
        await service.setEnabled(false)
    }

    func testSetRecordingActiveCancelsBackgroundUploadWithoutBlockingCallStart() async throws {
        let macA = try await makeMac("audio-nonblock-start")
        defer { Task { try? await macA.close() } }

        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        let (_, noteID) = try await recordAndProcessTone(in: macA, syncEligible: true)

        let startedAudioUpload = expectation(description: "audio upload started")
        await transport.setSaveAudioHook { _ in
            startedAudioUpload.fulfill()
            // Simulate a long blocking upload that only finishes if cancelled or after 30s.
            try await Task.sleep(for: .seconds(30))
        }

        let service = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transport },
            pollInterval: .seconds(3600)
        )
        await service.setEnabled(true)
        await fulfillment(of: [startedAudioUpload], timeout: 5)

        let t0 = ContinuousClock.now
        await service.setRecordingActive(true)
        let elapsed = ContinuousClock.now - t0
        XCTAssertLessThan(elapsed, .milliseconds(500), "Recording start must NEVER block waiting for background audio transfer")

        await transport.setSaveAudioHook(nil)
        await service.setRecordingActive(false)
        await service.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .synced)
        await service.setEnabled(false)
    }

    func testBrokenMeetingInAudioPendingDoesNotBlockHealthyMeetingsBehindIt() async throws {
        let macA = try await makeMac("audio-isolate-broken")
        defer { Task { try? await macA.close() } }

        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")

        let (healthyRec, healthyNote) = try await recordAndProcessTone(
            in: macA,
            title: "Healthy Older Meeting",
            startedAt: Date(timeIntervalSince1970: 1_798_700_000),
            syncEligible: true
        )
        let (brokenRec, brokenNote) = try await recordAndProcessTone(
            in: macA,
            title: "Broken Newer Meeting",
            startedAt: Date(timeIntervalSince1970: 1_798_710_000),
            syncEligible: true
        )
        // Remove the newer meeting's audio folder so packing fails locally while text already synced.
        try FileManager.default.removeItem(
            at: macA.store.storageRoot.appending(path: "Meetings").appending(path: brokenRec.uuidString)
        )

        let service = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transport },
            pollInterval: .seconds(3600),
            retryBaseSeconds: 3600,
            retryMaxSeconds: 3600
        )
        await service.setEnabled(true)
        await service.waitForIdle()

        XCTAssertEqual(try macA.db.syncMeeting(brokenNote)?.stage, .audioPending)
        XCTAssertEqual(try macA.db.syncMeeting(healthyNote)?.stage, .synced, "Healthy meeting behind broken one must still upload audio")
        let healthyVerified = try await macA.store.packedAudio(for: healthyRec, channel: .remote)?.verifiedAt
        XCTAssertNotNil(healthyVerified)
        await service.setEnabled(false)
    }

    func testEncryptedDataResetOnSecondTrackReverifiesAllTracksInNewZone() async throws {
        let macA = try await makeMac("audio-zone-reset")
        defer { Task { try? await macA.close() } }

        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        let (recordingID, noteID) = try await recordAndProcessTone(in: macA, syncEligible: true)

        let saveAudioCounter = LockedCounter()
        await transport.setSaveAudioHook { _ in
            saveAudioCounter.increment()
            if saveAudioCounter.value == 2 {
                // Track 1 (mic) already uploaded & verified; Track 2 (remote) hits encryptedDataReset!
                await server.clearAllAudio()
                throw CloudSyncTransportError(domain: "ck", code: CKError.zoneNotFound.rawValue, category: .encryptedDataReset)
            }
        }

        let service = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transport },
            pollInterval: .seconds(3600)
        )
        await service.setEnabled(true)
        await service.waitForIdle()
        await transport.setSaveAudioHook(nil)

        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .synced)
        let allSaves = await transport.saveAudioCalls
        XCTAssertEqual(allSaves.count, 4, "Track 1 + failed Track 2 + re-uploaded Track 1 + Track 2 in new zone")
        let serverNames = await server.audioRecordNames()
        let publishedNames = Set((try macA.db.syncMeeting(noteID)?.audioRefs ?? []).map(\.recordName))
        XCTAssertEqual(serverNames, publishedNames, "Every published audio ref must exist in the newly created zone")
        for ch in [Channel.mic, .remote] {
            let verified = try await macA.store.packedAudio(for: recordingID, channel: ch)?.verifiedAt
            XCTAssertNotNil(verified)
        }
        await service.setEnabled(false)
    }

    func testAudioDownloadPaginationReachesMeetingsBeyondFirstHundredAndCleansStaleTempFiles() async throws {
        let macA = try await makeMac("audio-page-a")
        let macB = try await makeMac("audio-page-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        // Test stale temp file cleanup in $TMPDIR (Finding 8).
        let tempTestDir = root.appending(path: "stale-audio-tmp")
        try FileManager.default.createDirectory(at: tempTestDir, withIntermediateDirectories: true)
        let deadTemp = tempTestDir.appending(path: ".since-sync-audio-pid999999-\(UUID().uuidString).tmp.m4a")
        let liveTemp = tempTestDir.appending(path: ".since-sync-audio-pid\(getpid())-\(UUID().uuidString).tmp.m4a")
        try Data("stale".utf8).write(to: deadTemp)
        try Data("live".utf8).write(to: liveTemp)
        CloudSyncSchema.cleanStaleTempAudioFiles(in: tempTestDir, keeping: "other")
        XCTAssertFalse(FileManager.default.fileExists(atPath: deadTemp.path), "Dead-PID temp audio file must be swept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveTemp.path), "Live-PID temp audio file must be preserved")

        // Seed 102 received meetings in Mac B where the 102nd (oldest) is the real synced meeting with audio.
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let (oldestRec, oldestNote) = try await recordAndProcessTone(
            in: macA,
            title: "Meeting #102",
            startedAt: Date(timeIntervalSince1970: 1_798_000_000),
            syncEligible: true
        )
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600)
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        // Insert 101 newer placeholder received rows in Mac B's since.sqlite (with empty local recordings)
        // so the oldest synced meeting sits at position 102 in `ORDER BY sortTime DESC`.
        let dummyRef = SyncAudioRef(channel: "mic", recordName: "dummy-mic", sha256: String(repeating: "f", count: 64), bytes: 10, frames: 0)
        try await macB.db.writer.write { db in
            for i in 0..<101 {
                let recID = UUID()
                let nID = RecordingNote.id(recID)
                let ts = AppDatabase.timestamp(Date(timeIntervalSince1970: 1_799_000_000 + Double(i * 60)))
                try db.execute(sql: """
                    INSERT INTO notes(id, plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256)
                    VALUES (?, ?, 'Newer Placeholder', ?, 10, 'ready', 'text', '')
                    """, arguments: [nID.uuidString, RecordingNote.source(recID), ts])
                let syncRec = SyncMeetingRecord(
                    noteID: nID,
                    accountHash: FakeCloudTransport.defaultAccountHash,
                    origin: .received,
                    revision: 1,
                    writer: "writer-x",
                    baseRevision: nil,
                    baseWriter: nil,
                    contentSHA256: "abc",
                    format: 1,
                    minReader: 1,
                    stage: .synced,
                    deletedAt: nil,
                    lastAccepted: nil,
                    sortTime: ts,
                    updatedAt: ts,
                    audioRefs: [dummyRef]
                )
                try AppDatabase.saveSyncMeeting(syncRec, in: db)
            }
        }

        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            availableDiskBytes: { _ in 10_000_000_000 }
        )
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        XCTAssertNotNil(try macB.db.note(oldestNote))
        for ch in [Channel.mic, .remote] {
            let state = try await macB.store.packedAudio(for: oldestRec, channel: ch)?.state
            XCTAssertEqual(state, .ready, "Meeting #102 beyond first 100 must still be downloaded via keyset pagination")
        }

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - Late Updates, Person Renames, Coalescing, Audio Re-packing & Received Menu Rules

    private func makeClockedMac(_ name: String, clock: LockedBox<Date>) async throws -> MacRig {
        let dir = root.appending(path: name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase(url: dir.appending(path: "since.sqlite"), syncClock: { clock.value })
        let store = try await MeetingStore.open(in: EngineDirectory(root: dir.appending(path: "Recordings")))
        let suite = "cloud-sync-\(name)-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return MacRig(dir: dir, db: db, store: store, defaults: defaults, suiteName: suite)
    }

    private func recordAndProcessToneLines(
        in rig: MacRig,
        recordingID: UUID = UUID(),
        calendarMeeting: CalendarMeeting? = nil,
        startedAt: Date = Date(timeIntervalSince1970: 1_798_538_400),
        callApp: String? = "Zoom",
        syncEligible: Bool,
        syncAccountHash: String? = FakeCloudTransport.defaultAccountHash,
        durationSeconds: Int64 = 10,
        lines: [(voice: Int?, startSec: Int64, endSec: Int64, text: String)]
    ) async throws -> (recordingID: UUID, noteID: UUID) {
        let durationUS = durationSeconds * sec
        let totalFrames = Int(durationUS * 3 / 125)
        let micSamples = (0..<totalFrames).map { i in Int16((sin(2.0 * .pi * 440.0 * Double(i) / 24_000.0) * 8_000.0).rounded()) }
        let remoteSamples = (0..<totalFrames).map { i in Int16((sin(2.0 * .pi * 660.0 * Double(i) / 24_000.0) * 7_500.0).rounded()) }
        let writer = try await rig.store.createRecording(id: recordingID)
        var frame = 0
        while frame < totalFrames {
            let count = min(24_000, totalFrames - frame)
            let startUS = Int64(frame) * 125 / 3
            _ = try await writer.accept(Array(micSamples[frame..<frame + count]), channel: .mic, startUS: startUS)
            _ = try await writer.accept(Array(remoteSamples[frame..<frame + count]), channel: .remote, startUS: startUS)
            frame += count
        }
        _ = try await writer.close(endUS: durationUS)

        let micWords = lines.filter { $0.voice == nil }.map {
            TimedWord(text: $0.text, span: Span($0.startSec * sec, $0.endSec * sec)!)
        }
        let remoteWords = lines.filter { $0.voice != nil }.map {
            TimedWord(text: $0.text, span: Span($0.startSec * sec, $0.endSec * sec)!)
        }
        let activities = lines.compactMap { line -> Activity? in
            guard let voice = line.voice else { return nil }
            return Activity(group: voice, span: Span(line.startSec * sec, line.endSec * sec)!)
        }
        let queue = ProcessingQueue(
            store: rig.store,
            transcribe: { track, _ in (track.channel == .mic ? micWords : remoteWords, 0) },
            diarize: { _, _, _ in activities },
            voiceNamingEnabled: false
        )
        try await queue.process(meeting: recordingID)
        let run = try await rig.store.analysisRun(for: recordingID)

        try await rig.db.beginRecording(
            recordingID,
            for: calendarMeeting,
            at: startedAt,
            callApp: callApp,
            syncEligible: syncEligible,
            syncAccountHash: syncEligible ? syncAccountHash : nil
        )
        try await rig.db.attachRecording(recordingID)
        let review = try await rig.store.review(run.key)
        let people = try await rig.db.writer.read { try AppDatabase.recordingPeople($0) }
        let transcript = try await RecordingTranscript(review: review, names: people.names, showVoiceNames: true).text()
        try await rig.db.updateRecording(recordingID, status: .ready, seconds: Int(durationSeconds), text: transcript)
        return (recordingID, RecordingNote.id(recordingID))
    }

    private func makeRecordingController(for rig: MacRig) -> MeetingRecording {
        let models = SpeechModels(inspect: { [] }, prepare: { _ in })
        let prefs = RecordingPreferences(defaults: rig.defaults)
        let settings = RecordingSettings(root: rig.dir, preferences: prefs, models: models)
        return MeetingRecording(database: rig.db, settings: settings)
    }

    func testLateSpeakerNameTitleSummaryTrimSplitAndReprocessReachOtherMacOneVersionEach() async throws {
        let day0 = Date(timeIntervalSince1970: 1_798_540_000)
        let clock = LockedBox(day0)
        let macA = try await makeClockedMac("late-ac1-a", clock: clock)
        let macB = try await makeClockedMac("late-ac1-b", clock: clock)
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        await serviceA.setEnabled(true)
        await serviceB.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.waitForIdle()

        let (recID, noteID) = try await recordAndProcessToneLines(
            in: macA,
            startedAt: day0,
            syncEligible: true,
            durationSeconds: 10,
            lines: [
                (nil, 0, 2, "Opening check in"),
                (1, 2, 4, "First agenda item"),
                (nil, 5, 7, "Second half starts here"),
                (1, 7, 9, "Wrapping up second half")
            ]
        )
        await serviceA.recordingBecameReady(noteID: noteID)
        await serviceA.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.revision, 2)
        XCTAssertEqual(try macB.db.syncMeeting(noteID)?.revision, 2)
        let initialPackedMic = try await macA.store.packedAudio(for: recID, channel: .mic)
        let initialPackedRemote = try await macA.store.packedAudio(for: recID, channel: .remote)
        let initialVerifiedMic = try XCTUnwrap(initialPackedMic?.verifiedAt)
        let initialVerifiedRemote = try XCTUnwrap(initialPackedRemote?.verifiedAt)
        XCTAssertEqual(initialVerifiedMic, day0.timeIntervalSince1970, accuracy: 1.0)
        XCTAssertEqual(initialVerifiedRemote, day0.timeIntervalSince1970, accuracy: 1.0)

        let controllerA = makeRecordingController(for: macA)
        controllerA.onRecordingReady = { readyNoteID in
            Task { await serviceA.recordingBecameReady(noteID: readyNoteID) }
        }
        let controllerTask = Task { await controllerA.run(store: macA.store) }
        defer { controllerTask.cancel() }
        for _ in 0..<200 where controllerA.store == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(controllerA.store)

        // 1. Speaker signature -> exactly 1 new version (Rev 3), no audio re-encode.
        let savesBeforeName = await transportA.saveCalls.count
        let audioSavesBeforeName = await transportA.saveAudioCalls.count
        let owen = try macA.db.savePerson(email: "owen.park@example.test", PersonChanges(name: "Owen Park")).person
        let transcript1 = try await controllerA.transcript(for: recID)
        try await controllerA.edit(.assign(owen.id, to: .group(1)), in: transcript1)
        try await controllerA.reconcile(recID, in: macA.store)
        await serviceA.syncNow()
        await serviceB.syncNow()

        let savesAfterName = await transportA.saveCalls.count
        let audioSavesAfterName = await transportA.saveAudioCalls.count
        XCTAssertEqual(savesAfterName, savesBeforeName + 1)
        XCTAssertEqual(audioSavesAfterName, audioSavesBeforeName)
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.revision, 3)
        XCTAssertEqual(try macB.db.syncMeeting(noteID)?.revision, 3)
        XCTAssertTrue(try XCTUnwrap(try macB.db.note(noteID)?.transcript).contains("Owen Park"))
        let verifiedAfterName = try await macA.store.packedAudio(for: recID, channel: .mic)?.verifiedAt
        XCTAssertEqual(verifiedAfterName, initialVerifiedMic)

        // 2. Manual title edit -> exactly 1 new version (Rev 4), no audio re-encode.
        let savesBeforeTitle = await transportA.saveCalls.count
        try macA.db.updateCard(noteID, title: "Quarterly Sync")
        await serviceA.syncNow()
        await serviceB.syncNow()

        let savesAfterTitle = await transportA.saveCalls.count
        let audioSavesAfterTitle = await transportA.saveAudioCalls.count
        XCTAssertEqual(savesAfterTitle, savesBeforeTitle + 1)
        XCTAssertEqual(audioSavesAfterTitle, audioSavesBeforeName)
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.revision, 4)
        XCTAssertEqual(try macB.db.note(noteID)?.title, "Quarterly Sync")

        // 3. Summary edit -> exactly 1 new version (Rev 5), no audio re-encode.
        let savesBeforeSummary = await transportA.saveCalls.count
        _ = try await macA.db.setSummary(id: noteID, markdown: "Ship late sync updates next week.")
        await serviceA.syncNow()
        await serviceB.syncNow()

        let savesAfterSummary = await transportA.saveCalls.count
        let audioSavesAfterSummary = await transportA.saveAudioCalls.count
        XCTAssertEqual(savesAfterSummary, savesBeforeSummary + 1)
        XCTAssertEqual(audioSavesAfterSummary, audioSavesBeforeName)
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.revision, 5)
        XCTAssertEqual(try macB.db.summary(noteID)?.body, "Ship late sync updates next week.")

        // 4. Trim tail at day + 5 -> re-packs & verifies audio, resets 7-day verifiedAt clock, 1 new version (Rev 6).
        let day5 = day0.addingTimeInterval(5 * 86_400)
        clock.mutate { $0 = day5 }
        let audioBeforeTrim = Set(try XCTUnwrap(try macA.db.syncMeeting(noteID)?.audioRefs).map(\.recordName))
        let savesBeforeTrim = await transportA.saveCalls.count
        _ = try await controllerA.editRecording(recID, .trim(.after, at: 8 * sec), now: day5)
        await serviceA.syncNow()
        await serviceB.syncNow()

        let savesAfterTrim = await transportA.saveCalls.count
        XCTAssertEqual(savesAfterTrim, savesBeforeTrim + 1, "Trim must publish text + new audio in ONE revision")
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.revision, 6)
        XCTAssertEqual(try macB.db.syncMeeting(noteID)?.revision, 6)
        let audioAfterTrim = Set(try XCTUnwrap(try macA.db.syncMeeting(noteID)?.audioRefs).map(\.recordName))
        XCTAssertTrue(audioBeforeTrim.isDisjoint(with: audioAfterTrim), "Trimmed audio must publish new content-addressed records")
        let trimmedPackedMic = try await macA.store.packedAudio(for: recID, channel: .mic)
        let trimmedPackedRemote = try await macA.store.packedAudio(for: recID, channel: .remote)
        let verifiedAfterTrimMic = try XCTUnwrap(trimmedPackedMic?.verifiedAt)
        let verifiedAfterTrimRemote = try XCTUnwrap(trimmedPackedRemote?.verifiedAt)
        XCTAssertEqual(verifiedAfterTrimMic, day5.timeIntervalSince1970, accuracy: 1.0, "7-day clock must restart after trim")
        XCTAssertEqual(verifiedAfterTrimRemote, day5.timeIntervalSince1970, accuracy: 1.0, "7-day clock must restart after trim")
        let trimmedStateBMic = try await macB.store.packedAudio(for: recID, channel: .mic)?.state
        let trimmedStateBRemote = try await macB.store.packedAudio(for: recID, channel: .remote)?.state
        XCTAssertEqual(trimmedStateBMic, .ready)
        XCTAssertEqual(trimmedStateBRemote, .ready)

        // 5. Split at day + 6 -> source advances by 1 version (Rev 7) with fresh verifiedAt; second half arrives on Mac B.
        let day6 = day0.addingTimeInterval(6 * 86_400)
        clock.mutate { $0 = day6 }
        let savesBeforeSplit = await transportA.saveCalls.count
        let secondRecID = try await controllerA.editRecording(recID, .split(at: 4 * sec), now: day6)
        let secondNoteID = RecordingNote.id(secondRecID)
        await serviceA.syncNow()
        await serviceB.syncNow()

        let sourceSavesForSplit = await transportA.saveCalls.dropFirst(savesBeforeSplit).filter { $0.metadata.noteID == noteID }
        XCTAssertEqual(sourceSavesForSplit.count, 1, "Split must update source in ONE new revision")
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.revision, 7)
        XCTAssertEqual(try macB.db.syncMeeting(noteID)?.revision, 7)
        let splitPackedMic = try await macA.store.packedAudio(for: recID, channel: .mic)
        let verifiedAfterSplitMic = try XCTUnwrap(splitPackedMic?.verifiedAt)
        XCTAssertEqual(verifiedAfterSplitMic, day6.timeIntervalSince1970, accuracy: 1.0, "7-day clock must restart after split")

        XCTAssertNotNil(try macB.db.note(secondNoteID), "Second half of split must arrive on Mac B")
        XCTAssertEqual(try macB.db.syncMeeting(secondNoteID)?.origin, .received)
        XCTAssertTrue(try XCTUnwrap(try macB.db.note(secondNoteID)?.transcript).contains("Second half starts here"))
        let splitSecondStateBMic = try await macB.store.packedAudio(for: secondRecID, channel: .mic)?.state
        let splitSecondStateBRemote = try await macB.store.packedAudio(for: secondRecID, channel: .remote)?.state
        XCTAssertEqual(splitSecondStateBMic, .ready)
        XCTAssertEqual(splitSecondStateBRemote, .ready)

        // 6. Reprocessing on Mac A -> new AnalysisRun arrives on Mac B in ONE new version (Rev 8) without re-encoding audio.
        let savesBeforeReprocess = await transportA.saveCalls.count
        let audioSavesBeforeReprocess = await transportA.saveAudioCalls.count
        let runBeforeReprocess = try await macB.store.analysisRun(for: recID).id
        let secUS = sec
        let reprocessQueue = ProcessingQueue(
            store: macA.store,
            transcribe: { track, _ in
                if track.channel == .mic {
                    return ([TimedWord(text: "Opening check in", span: Span(0, 2 * secUS)!)], 0)
                }
                return ([TimedWord(text: "First agenda item", span: Span(2 * secUS, 4 * secUS)!)], 0)
            },
            diarize: { _, _, _ in [Activity(group: 2, span: Span(2 * secUS, 4 * secUS)!)] },
            voiceNamingEnabled: false
        )
        let trial = try await macA.store.createTrial(for: recID, mode: .recordingDefault)
        try await reprocessQueue.processTrial(trial)
        _ = try await macA.store.publishTrial(trial)
        try await controllerA.reconcile(recID, in: macA.store)
        await serviceA.waitForIdle()
        await serviceA.syncNow()
        await serviceB.syncNow()

        let sourceSavesForReprocess = await transportA.saveCalls.dropFirst(savesBeforeReprocess).filter { $0.metadata.noteID == noteID }
        let audioSavesAfterReprocess = await transportA.saveAudioCalls.count
        XCTAssertEqual(sourceSavesForReprocess.count, 1, "Reprocessing must upload in ONE new revision")
        XCTAssertEqual(audioSavesAfterReprocess, audioSavesBeforeReprocess, "Reprocessing unchanged audio must not re-upload audio")
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.revision, 8)
        XCTAssertEqual(try macB.db.syncMeeting(noteID)?.revision, 8)
        let runAfterReprocess = try await macB.store.analysisRun(for: recID).id
        XCTAssertNotEqual(runAfterReprocess, runBeforeReprocess, "Reprocessed run must arrive on Mac B")
        XCTAssertEqual(runAfterReprocess, trial.runID)
        let verifiedAfterReprocessMic = try await macA.store.packedAudio(for: recID, channel: .mic)?.verifiedAt
        XCTAssertEqual(verifiedAfterReprocessMic, verifiedAfterSplitMic)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testPersonRenameMarksAllSyncedMeetingsAndPreservesLocalEditsOnReceivingMac() async throws {
        let clock = LockedBox(Date(timeIntervalSince1970: 1_798_550_000))
        let macA = try await makeClockedMac("rename-person-a", clock: clock)
        let macB = try await makeClockedMac("rename-person-b", clock: clock)
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        await serviceA.setEnabled(true)
        await serviceB.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.waitForIdle()

        let maya = try macA.db.savePerson(email: "maya.sato@example.test", PersonChanges(name: "Maya")).person

        // Meeting 1: synced, Maya is assigned ONLY as a voice speaker in recordings.sqlite (no calendar event).
        let (rec1, note1) = try await recordAndProcessToneLines(
            in: macA,
            startedAt: clock.value,
            syncEligible: true,
            durationSeconds: 6,
            lines: [(nil, 0, 2, "Hello"), (1, 2, 4, "Design update"), (2, 4, 6, "Second voice")]
        )
        let run1 = try await macA.store.analysisRun(for: rec1)
        try await macA.store.assign(.new(maya.displayName), to: .group(1), in: run1.key, externalID: maya.id.uuidString)
        let review1 = try await macA.store.review(run1.key)
        let names1 = try await macA.db.writer.read { try AppDatabase.recordingPeople($0).names }
        let text1 = try await RecordingTranscript(review: review1, names: names1, showVoiceNames: true).text()
        try await macA.db.updateRecording(rec1, status: .ready, seconds: 6, text: text1)

        // Meeting 2: synced, Maya is ONLY a calendar invitee (not assigned to a voice turn).
        let cal2 = makeCalendarMeeting(
            externalID: "cal-person-rename-2",
            title: "Architecture Chat",
            start: clock.value.addingTimeInterval(3600),
            participants: [
                CalendarParticipant(email: "nora.lin@example.test", name: "Nora Lin", declined: false, organizer: true),
                CalendarParticipant(email: "maya.sato@example.test", name: "Maya", declined: false, organizer: false)
            ]
        )
        let (_, note2) = try await recordAndProcessToneLines(
            in: macA,
            calendarMeeting: cal2,
            startedAt: clock.value.addingTimeInterval(3600),
            syncEligible: true,
            durationSeconds: 4,
            lines: [(nil, 0, 2, "Calendar meeting audio")]
        )

        // Meeting 3: pre-sync `local:*` recording, also mentions Maya — migrates automatically as archive
        // and updates when Maya is renamed.
        let (rec3, note3) = try await recordAndProcessToneLines(
            in: macA,
            startedAt: clock.value.addingTimeInterval(-7200),
            syncEligible: false,
            durationSeconds: 4,
            lines: [(1, 0, 2, "Old local recording")]
        )
        let run3 = try await macA.store.analysisRun(for: rec3)
        try await macA.store.assign(.new(maya.displayName), to: .group(1), in: run3.key, externalID: maya.id.uuidString)

        await serviceA.syncNow()
        await serviceB.syncNow()

        XCTAssertEqual(try macB.db.person(maya.id)?.name, "Maya")
        XCTAssertTrue(try XCTUnwrap(try macB.db.note(note1)?.transcript).contains("**Maya**"))
        XCTAssertNotNil(try macB.db.note(note2))
        XCTAssertEqual(try macA.db.syncMeeting(note3)?.archive, true)
        XCTAssertNotNil(try macB.db.note(note3))

        // Rename Maya -> "Maya Sato" on Mac A: all three synced meetings (1, 2, and archive-migrated 3) mark dirty & upload 1 new rev each.
        let savesBeforeRename = await transportA.saveCalls.count
        _ = try macA.db.updatePerson(maya.id, PersonChanges(name: "Maya Sato"))
        await serviceA.syncNow()
        await serviceB.syncNow()

        let renameSaves = await transportA.saveCalls.dropFirst(savesBeforeRename)
        XCTAssertEqual(Set(renameSaves.map(\.metadata.noteID)), [note1, note2, note3])
        XCTAssertEqual(renameSaves.count, 3, "Each affected synced meeting (including archive-migrated meeting 3) uploads once")
        XCTAssertEqual(try macB.db.person(maya.id)?.name, "Maya Sato")
        XCTAssertTrue(try XCTUnwrap(try macB.db.note(note1)?.transcript).contains("**Maya Sato**"))
        XCTAssertTrue(try XCTUnwrap(try macB.db.note(note3)?.transcript).contains("**Maya Sato**"))

        // AC3: User on Mac B locally edits title, summary, and person name.
        try macB.db.rename(note1, to: "Local Title B")
        _ = try await macB.db.setSummary(id: note1, markdown: "Local Summary B")
        _ = try macB.db.updatePerson(maya.id, PersonChanges(name: "Maya Local"))

        // Mac A changes title, summary, person name, AND assigns voice 2 to a new person Liam Brooks.
        let liam = try macA.db.savePerson(email: "liam.brooks@example.test", PersonChanges(name: "Liam Brooks")).person
        try macA.db.rename(note1, to: "Remote Title A")
        _ = try await macA.db.setSummary(id: note1, markdown: "Remote Summary A")
        _ = try macA.db.updatePerson(maya.id, PersonChanges(name: "Maya Final"))
        try await macA.store.assign(.new(liam.displayName), to: .group(2), in: run1.key, externalID: liam.id.uuidString)
        let review1b = try await macA.store.review(run1.key)
        let names1b = try await macA.db.writer.read { try AppDatabase.recordingPeople($0).names }
        let text1b = try await RecordingTranscript(review: review1b, names: names1b, showVoiceNames: true).text()
        try await macA.db.updateRecording(rec1, status: .ready, seconds: 6, text: text1b)

        await serviceA.syncNow()
        await serviceB.syncNow()

        // Mac B preserves all of its local edits while receiving untouched speaker 2 ("Liam Brooks").
        XCTAssertEqual(try macB.db.note(note1)?.title, "Local Title B")
        XCTAssertEqual(try macB.db.summary(note1)?.body, "Local Summary B")
        XCTAssertEqual(try macB.db.person(maya.id)?.name, "Maya Local")
        let transcriptB = try XCTUnwrap(try macB.db.note(note1)?.transcript)
        XCTAssertTrue(transcriptB.contains("**Maya Local**"), "Local person name must be preserved in transcript")
        XCTAssertFalse(transcriptB.contains("**Maya Final**"))
        XCTAssertTrue(transcriptB.contains("**Liam Brooks**"), "Untouched remote speaker update must still arrive")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testBurstOfEditsWithinOneMinuteCoalescesIntoSingleUploadAndRevertedEditsUploadNothing() async throws {
        let start = Date(timeIntervalSince1970: 1_798_560_000)
        let clock = LockedBox(start)
        let macA = try await makeClockedMac("coalesce-a", clock: clock)
        let macB = try await makeClockedMac("coalesce-b", clock: clock)
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let logsA = LockedBox<[CloudSyncLogEvent]>([])

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            editCoalesceSeconds: CloudSyncService.defaultEditCoalesceSeconds,
            now: { clock.value },
            log: { event in logsA.mutate { $0.append(event) } }
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        macA.db.setSyncDirtyNotifier { Task { await serviceA.localMeetingsChanged() } }
        defer { macA.db.setSyncDirtyNotifier(nil) }

        await serviceA.setEnabled(true)
        await serviceB.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.waitForIdle()

        let (recID, noteID) = try await recordAndProcessToneLines(
            in: macA,
            startedAt: start,
            syncEligible: true,
            durationSeconds: 6,
            lines: [(nil, 0, 2, "Start"), (1, 2, 5, "Status update")]
        )
        await serviceA.recordingBecameReady(noteID: noteID)
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.revision, 2)
        let savesBeforeBurst = await transportA.saveCalls.count

        let owen = try macA.db.savePerson(email: "owen.burst@example.test", PersonChanges(name: "Owen")).person
        let run = try await macA.store.analysisRun(for: recID)

        // t + 0s: Edit 1 (title)
        try macA.db.updateCard(noteID, title: "Draft 1")
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        let savesAt0 = await transportA.saveCalls.count
        XCTAssertEqual(savesAt0, savesBeforeBurst)

        // t + 15s: Edit 2 (speaker assignment)
        clock.mutate { $0 = start.addingTimeInterval(15) }
        try await macA.store.assign(.new(owen.displayName), to: .group(1), in: run.key, externalID: owen.id.uuidString)
        _ = try await macA.db.markOwnSyncMeetingDirty(noteID)
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        let savesAt15 = await transportA.saveCalls.count
        XCTAssertEqual(savesAt15, savesBeforeBurst)

        // t + 35s: Edit 3 (summary)
        clock.mutate { $0 = start.addingTimeInterval(35) }
        _ = try await macA.db.setSummary(id: noteID, markdown: "Summary after burst.")
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        let savesAt35 = await transportA.saveCalls.count
        XCTAssertEqual(savesAt35, savesBeforeBurst)

        // t + 55s: Edit 4 (title again + person rename)
        clock.mutate { $0 = start.addingTimeInterval(55) }
        try macA.db.updateCard(noteID, title: "Final Sprint Sync")
        _ = try macA.db.updatePerson(owen.id, PersonChanges(name: "Owen Park"))
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        let savesAt55 = await transportA.saveCalls.count
        XCTAssertEqual(savesAt55, savesBeforeBurst, "All edits within 60s must stay coalesced")

        // t + 60s: Coalesce window completes -> ONE single upload carrying all 4 edits.
        clock.mutate { $0 = start.addingTimeInterval(60) }
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        let savesAt60 = await transportA.saveCalls.count
        XCTAssertEqual(savesAt60, savesBeforeBurst + 1, "Burst within one minute must produce ONE upload")
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.revision, 3)

        await serviceB.syncNow()
        await serviceB.waitForIdle()
        XCTAssertEqual(try macB.db.note(noteID)?.title, "Final Sprint Sync")
        XCTAssertEqual(try macB.db.summary(noteID)?.body, "Summary after burst.")
        XCTAssertEqual(try macB.db.person(owen.id)?.name, "Owen Park")
        XCTAssertTrue(try XCTUnwrap(try macB.db.note(noteID)?.transcript).contains("**Owen Park**"))

        // U6: Reverting an edit back to the exact synced content uploads NOTHING.
        let savesBeforeRevert = await transportA.saveCalls.count
        clock.mutate { $0 = start.addingTimeInterval(120) }
        try macA.db.updateCard(noteID, title: "Temporary Title")
        try macA.db.updateCard(noteID, title: "Final Sprint Sync")
        clock.mutate { $0 = start.addingTimeInterval(185) }
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let savesAfterRevert = await transportA.saveCalls.count
        XCTAssertEqual(savesAfterRevert, savesBeforeRevert, "Identical content must never be uploaded")
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .synced)
        XCTAssertTrue(logsA.value.contains(where: { $0.kind == .uploadSkippedUnchanged }))

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testOpeningMeetingWithoutChangesUploadsNothing() async throws {
        let clock = LockedBox(Date(timeIntervalSince1970: 1_798_570_000))
        let macA = try await makeClockedMac("ac4-open-a", clock: clock)
        defer { Task { try? await macA.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        macA.db.setSyncDirtyNotifier { Task { await serviceA.localMeetingsChanged() } }
        defer { macA.db.setSyncDirtyNotifier(nil) }

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        let owen = try macA.db.savePerson(email: "owen.open@example.test", PersonChanges(name: "Owen Park")).person
        let (recID, noteID) = try await recordAndProcessToneLines(
            in: macA,
            startedAt: clock.value,
            syncEligible: true,
            durationSeconds: 4,
            lines: [(nil, 0, 2, "Opening"), (1, 2, 4, "Reply")]
        )
        await serviceA.recordingBecameReady(noteID: noteID)
        await serviceA.waitForIdle()

        let savesAfterInitial = await transportA.saveCalls.count
        let audioSavesAfterInitial = await transportA.saveAudioCalls.count
        XCTAssertEqual(savesAfterInitial, 2)

        // Open the meeting in AppModel, load transcript, inspect trim state, reconcile, and edit unsynced fields.
        let controller = makeRecordingController(for: macA)
        let runTask = Task { await controller.run(store: macA.store) }
        defer { runTask.cancel() }
        for _ in 0..<200 where controller.store == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let model = AppModel(
            source: StubPlaudSource(),
            databaseResult: .success(macA.db),
            preferences: StubFeedPreferences(),
            timeZone: .gmt,
            recordings: controller
        )
        model.selectedID = noteID
        _ = try await controller.transcript(for: recID)
        await model.refreshTrimSource(for: recID)
        try await controller.reconcile(recID, in: macA.store)

        // Unsynced metadata (description, icon, person role) must NOT mark the meeting dirty or trigger upload.
        try macA.db.updateCard(noteID, description: "Local description only", icon: .emoji("📌"))
        _ = try macA.db.updatePerson(owen.id, PersonChanges(role: "Staff Engineer"))
        await serviceA.recordingBecameReady(noteID: noteID)
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let savesAfterOpen = await transportA.saveCalls.count
        let audioSavesAfterOpen = await transportA.saveAudioCalls.count
        XCTAssertEqual(savesAfterOpen, savesAfterInitial, "Opening a meeting without synced changes must upload nothing")
        XCTAssertEqual(audioSavesAfterOpen, audioSavesAfterInitial)

        await serviceA.setEnabled(false)
    }

    func testReceivedMeetingHidesTrimAndSplitMenuWhileOwnMeetingShowsThem() async throws {
        let clock = LockedBox(Date(timeIntervalSince1970: 1_798_580_000))
        let macA = try await makeClockedMac("ac5-menu-a", clock: clock)
        let macB = try await makeClockedMac("ac5-menu-b", clock: clock)
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        await serviceA.setEnabled(true)
        await serviceB.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.waitForIdle()

        let (recID, noteID) = try await recordAndProcessToneLines(
            in: macA,
            startedAt: clock.value,
            syncEligible: true,
            durationSeconds: 6,
            lines: [(nil, 0, 2, "Own opener"), (1, 2, 5, "Speaker line")]
        )
        await serviceA.recordingBecameReady(noteID: noteID)
        await serviceA.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        let controllerA = makeRecordingController(for: macA)
        let taskA = Task { await controllerA.run(store: macA.store) }
        defer { taskA.cancel() }

        let controllerB = makeRecordingController(for: macB)
        let taskB = Task { await controllerB.run(store: macB.store) }
        defer { taskB.cancel() }

        for _ in 0..<200 where controllerA.store == nil || controllerB.store == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let modelA = AppModel(
            source: StubPlaudSource(),
            databaseResult: .success(macA.db),
            preferences: StubFeedPreferences(),
            timeZone: .gmt,
            recordings: controllerA
        )
        let modelB = AppModel(
            source: StubPlaudSource(),
            databaseResult: .success(macB.db),
            preferences: StubFeedPreferences(),
            timeZone: .gmt,
            recordings: controllerB
        )
        modelA.refreshFeed(now: clock.value, timeZone: .gmt)
        modelB.refreshFeed(now: clock.value, timeZone: .gmt)

        for _ in 0..<200 where modelA.feedItems.first(where: { $0.id == noteID }) == nil
            || modelB.feedItems.first(where: { $0.id == noteID }) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let noteA = try XCTUnwrap(modelA.feedItems.first(where: { $0.id == noteID }))
        let noteB = try XCTUnwrap(modelB.feedItems.first(where: { $0.id == noteID }))
        XCTAssertEqual(noteA.recording?.isReceivedSync, false)
        XCTAssertEqual(noteB.recording?.isReceivedSync, true)

        modelA.selectedID = noteID
        modelB.selectedID = noteID
        let transcriptA = try await controllerA.transcript(for: recID)
        let transcriptB = try await controllerB.transcript(for: recID)

        // Received meeting hides trim/split EVEN BEFORE refreshTrimSource runs.
        XCTAssertEqual(modelB.trimAvailability(for: noteB), .hidden)
        XCTAssertNil(modelB.trimMenuItem(for: noteB, transcript: transcriptB))

        await modelA.refreshTrimSource(for: recID)
        await modelB.refreshTrimSource(for: recID)

        // Own meeting shows trim/split in both «…» menu and line context menu.
        XCTAssertEqual(modelA.trimAvailability(for: noteA), .available)
        let menuItemA = try XCTUnwrap(modelA.trimMenuItem(for: noteA, transcript: transcriptA))
        XCTAssertEqual(menuItemA.title, "Trim or split…")
        XCTAssertTrue(menuItemA.enabled)
        let lineA = try XCTUnwrap(transcriptA.lines.first)
        let lineItemsA = RecordingLine.menuItems(
            line: lineA,
            trim: TranscriptTrim(availability: modelA.trimAvailability(for: noteA), editorOpen: false) { _ in },
            editing: false,
            play: {},
            copy: {},
            changeSpeaker: {}
        )
        XCTAssertTrue(lineItemsA.contains(where: { $0.title == "New meeting starts here" }))
        XCTAssertTrue(lineItemsA.contains(where: { $0.title == "Cut everything before" }))
        XCTAssertTrue(lineItemsA.contains(where: { $0.title == "Cut everything after" }))

        // Received meeting hides trim/split in «…» menu, edit actions, and line context menu.
        XCTAssertEqual(modelB.trimAvailability(for: noteB), .hidden)
        XCTAssertNil(modelB.trimMenuItem(for: noteB, transcript: transcriptB))
        XCTAssertTrue(modelB.recordingEditActions(for: noteB).isEmpty)
        let lineB = try XCTUnwrap(transcriptB.lines.first)
        let lineItemsB = RecordingLine.menuItems(
            line: lineB,
            trim: TranscriptTrim(availability: modelB.trimAvailability(for: noteB), editorOpen: false) { _ in },
            editing: false,
            play: {},
            copy: {},
            changeSpeaker: {}
        )
        XCTAssertFalse(lineItemsB.contains(where: { $0.title == "New meeting starts here" }))
        XCTAssertFalse(lineItemsB.contains(where: { $0.title == "Cut everything before" }))
        XCTAssertFalse(lineItemsB.contains(where: { $0.title == "Cut everything after" }))

        // Backend also rejects trim/split on received meetings.
        do {
            _ = try await controllerB.editRecording(recID, .split(at: 3 * sec))
            XCTFail("Received recording must reject split")
        } catch CardReadError.invalid(let reason) {
            XCTAssertEqual(reason, TrimRules.foreignReason)
        }

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testConcurrentEditDuringInFlightUploadIsPreservedAndAutomaticCoalesceTimerFlushesBurst() async throws {
        let macA = try await makeMac("concurrent-coalesce-a")
        let macB = try await makeMac("concurrent-coalesce-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0.12
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0
        )
        macA.db.setSyncDirtyNotifier { Task { await serviceA.localMeetingsChanged() } }
        defer { macA.db.setSyncDirtyNotifier(nil) }

        await serviceA.setEnabled(true)
        await serviceB.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.waitForIdle()

        let (_, noteID) = try await recordAndProcessToneLines(
            in: macA,
            syncEligible: true,
            durationSeconds: 4,
            lines: [(nil, 0, 2, "Opening"), (1, 2, 4, "Reply")]
        )
        await serviceA.recordingBecameReady(noteID: noteID)
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.revision, 2)
        let savesBeforeBurst = await transportA.saveCalls.count

        // Trigger a burst of 3 edits without calling syncNow(): automatic coalesce timer must flush ONCE.
        let injectedConcurrentEdit = LockedCounter()
        await transportA.setSaveMeetingHook { outgoing in
            if outgoing.metadata.revision == 3 && injectedConcurrentEdit.value == 0 {
                injectedConcurrentEdit.increment()
                try macA.db.updateCard(noteID, title: "Concurrent Title During Rev 3")
            }
        }

        try macA.db.updateCard(noteID, title: "Burst Edit 1")
        try macA.db.updateCard(noteID, title: "Burst Edit 2")
        _ = try await macA.db.setSummary(id: noteID, markdown: "Burst summary")

        // Wait for both the coalesced Rev 3 upload AND the concurrent-edit Rev 4 follow-up to complete automatically.
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let row = try macA.db.syncMeeting(noteID), row.revision == 4 && row.stage == .synced {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        await serviceA.waitForIdle()

        let savesAfter = await transportA.saveCalls.count
        XCTAssertEqual(savesAfter, savesBeforeBurst + 2, "One upload for the 3-edit burst (Rev 3) + one for the concurrent edit during Rev 3 (Rev 4)")
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.revision, 4)

        await serviceB.syncNow()
        await serviceB.waitForIdle()
        XCTAssertEqual(try macB.db.note(noteID)?.title, "Concurrent Title During Rev 3")
        XCTAssertEqual(try macB.db.summary(noteID)?.body, "Burst summary")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testClearedLocalPersonNameLegacyV31UpgradeAndFirstImportLocalNameTranscript() async throws {
        let clock = LockedBox(Date(timeIntervalSince1970: 1_798_590_000))
        let macA = try await makeClockedMac("review-fixes-a", clock: clock)
        let macB = try await makeClockedMac("review-fixes-b", clock: clock)
        defer { Task { try? await macA.close(); try? await macB.close() } }

        // Pre-create Owen on Mac B with a custom local name before first import.
        let preLocalOwen = try macB.db.savePerson(email: "owen.pre@example.test", PersonChanges(name: "Owen Local")).person

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        await serviceA.setEnabled(true)
        await serviceB.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.waitForIdle()

        let maya = try macA.db.savePerson(email: "maya.clear@example.test", PersonChanges(name: "Maya")).person
        let owenA = try macA.db.savePerson(email: "owen.pre@example.test", PersonChanges(name: "Owen Remote")).person
        let nina = try macA.db.savePerson(email: "nina.v31@example.test", PersonChanges(name: "Nina")).person
        // Calendar invites use short names ("Liam", "Tara", "Zoe"), while Mac A's directory has full names.
        let liam = try macA.db.savePerson(email: "liam.v31@example.test", PersonChanges(name: "Liam Sato")).person
        let tara = try macA.db.savePerson(email: "tara.v31@example.test", PersonChanges(name: "Tara Sato")).person
        let zoe = try macA.db.savePerson(email: "zoe.v31@example.test", PersonChanges(name: "Zoe Sato")).person

        let cal = makeCalendarMeeting(
            externalID: "cal-review-fixes",
            title: "Review Fixes Call",
            start: clock.value,
            participants: [
                CalendarParticipant(email: "nora.lin@example.test", name: "Nora Lin", declined: false, organizer: true),
                CalendarParticipant(email: "maya.clear@example.test", name: "Maya", declined: false, organizer: false),
                CalendarParticipant(email: "nina.v31@example.test", name: "Nina", declined: false, organizer: false),
                CalendarParticipant(email: "liam.v31@example.test", name: "Liam", declined: false, organizer: false),
                CalendarParticipant(email: "tara.v31@example.test", name: "Tara", declined: false, organizer: false),
                CalendarParticipant(email: "zoe.v31@example.test", name: "Zoe", declined: false, organizer: false)
            ]
        )
        let (recID, noteID) = try await recordAndProcessToneLines(
            in: macA,
            calendarMeeting: cal,
            startedAt: clock.value,
            syncEligible: true,
            durationSeconds: 8,
            lines: [
                (nil, 0, 2, "Opening"),
                (1, 2, 4, "Owen line"),
                (2, 4, 6, "Maya line"),
                (3, 6, 8, "Nina line")
            ]
        )
        let run = try await macA.store.analysisRun(for: recID)
        try await macA.store.assign(.new(owenA.displayName), to: .group(1), in: run.key, externalID: owenA.id.uuidString)
        try await macA.store.assign(.new(maya.displayName), to: .group(2), in: run.key, externalID: maya.id.uuidString)
        try await macA.store.assign(.new(nina.displayName), to: .group(3), in: run.key, externalID: nina.id.uuidString)
        let review = try await macA.store.review(run.key)
        let names = try await macA.db.writer.read { try AppDatabase.recordingPeople($0).names }
        let text = try await RecordingTranscript(review: review, names: names, showVoiceNames: true).text()
        try await macA.db.updateRecording(recID, status: .ready, seconds: 8, text: text)

        await serviceA.syncNow()
        await serviceB.syncNow()

        // First import immediately stores local person name in notes.transcript (for search & MCP).
        let firstTranscriptB = try XCTUnwrap(try macB.db.note(noteID)?.transcript)
        XCTAssertEqual(try macB.db.person(preLocalOwen.id)?.name, "Owen Local")
        XCTAssertTrue(firstTranscriptB.contains("**Owen Local**"), "First import must use Mac B's local name in stored transcript")
        XCTAssertFalse(firstTranscriptB.contains("**Owen Remote**"))
        XCTAssertEqual(try macB.db.person(maya.id)?.name, "Maya")
        XCTAssertEqual(try macB.db.person(nina.id)?.name, "Nina")
        XCTAssertEqual(try macB.db.person(liam.id)?.name, "Liam Sato")
        XCTAssertEqual(try macB.db.person(tara.id)?.name, "Tara Sato")
        XCTAssertEqual(try macB.db.person(zoe.id)?.name, "Zoe Sato")

        // Simulate Mac B having received Rev 1 on legacy v31 (lastAccepted.peopleNames == nil).
        if var syncRowB = try macB.db.syncMeeting(noteID), var acceptedB = syncRowB.lastAccepted {
            acceptedB.peopleNames = nil
            syncRowB = SyncMeetingRecord(
                noteID: syncRowB.noteID,
                accountHash: syncRowB.accountHash,
                origin: syncRowB.origin,
                revision: syncRowB.revision,
                writer: syncRowB.writer,
                baseRevision: syncRowB.baseRevision,
                baseWriter: syncRowB.baseWriter,
                contentSHA256: syncRowB.contentSHA256,
                format: syncRowB.format,
                minReader: syncRowB.minReader,
                stage: syncRowB.stage,
                deletedAt: syncRowB.deletedAt,
                lastAccepted: acceptedB,
                sortTime: syncRowB.sortTime,
                updatedAt: syncRowB.updatedAt,
                audioRefs: syncRowB.audioRefs
            )
            try await macB.db.saveSyncMeeting(syncRowB)
        }

        // Before upgrading from v31 -> v32, user on Mac B:
        // - clears Maya's name (signed speaker with visible email) to ""
        // - locally shortens Tara (calendar-only participant) from "Tara Sato" to invite name "Tara"
        // - clears Zoe's name (calendar-only participant) to ""
        // - leaves Nina (speaker) and Liam (calendar-only participant with directory name != invite name) untouched.
        clock.mutate { $0.addTimeInterval(15) }
        _ = try macB.db.updatePerson(maya.id, PersonChanges(name: ""), at: clock.value)
        _ = try macB.db.updatePerson(tara.id, PersonChanges(name: "Tara"), at: clock.value)
        _ = try macB.db.updatePerson(zoe.id, PersonChanges(name: ""), at: clock.value)

        // After upgrading to v32:
        // 1) Mac A changes only the title (Maya & Zoe still have original names in payload).
        clock.mutate { $0.addTimeInterval(15) }
        try macA.db.updateCard(noteID, title: "Updated Title Only")
        await serviceA.syncNow()
        await serviceB.syncNow()

        XCTAssertEqual(try macB.db.note(noteID)?.title, "Updated Title Only")
        XCTAssertEqual(try macB.db.person(maya.id)?.name, "", "Legacy v31 cleared speaker name must not be restored by title-only sync")
        XCTAssertEqual(try macB.db.person(zoe.id)?.name, "", "Legacy v31 cleared calendar attendee name must not be restored")
        let transcriptAfterV31Clear = try XCTUnwrap(try macB.db.note(noteID)?.transcript)
        XCTAssertTrue(transcriptAfterV31Clear.contains("**maya.clear@example.test**"))
        XCTAssertFalse(transcriptAfterV31Clear.contains("**Maya**"))

        // Isolated pair for legacy v31 rename propagation directly on the very first post-upgrade sync
        // (no other v32 meeting on the server can mask the legacy path).
        let macA2 = try await makeClockedMac("review-fixes-a2", clock: clock)
        let macB2 = try await makeClockedMac("review-fixes-b2", clock: clock)
        defer { Task { try? await macA2.close(); try? await macB2.close() } }
        let preLocalOwen2 = try macB2.db.savePerson(email: "owen.pre@example.test", PersonChanges(name: "Owen Local"), at: clock.value.addingTimeInterval(-60)).person
        let server2 = FakeCloudServer()
        let transportA2 = FakeCloudTransport(server: server2, clientID: "mac-a2")
        let transportB2 = FakeCloudTransport(server: server2, clientID: "mac-b2")
        let serviceA2 = CloudSyncService(
            database: macA2.db,
            recordingStore: { macA2.store },
            transportFactory: { transportA2 },
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        let serviceB2 = CloudSyncService(
            database: macB2.db,
            recordingStore: { macB2.store },
            transportFactory: { transportB2 },
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        await serviceA2.setEnabled(true)
        await serviceB2.setEnabled(true)
        await serviceA2.waitForIdle()
        await serviceB2.waitForIdle()

        let owenA2 = try macA2.db.savePerson(email: "owen.pre@example.test", PersonChanges(name: "Owen Remote"), at: clock.value).person
        let nina2 = try macA2.db.savePerson(email: "nina.v31@example.test", PersonChanges(name: "Nina"), at: clock.value).person
        let liam2 = try macA2.db.savePerson(email: "liam.v31@example.test", PersonChanges(name: "Liam Sato"), at: clock.value).person
        let tara2 = try macA2.db.savePerson(email: "tara.v31@example.test", PersonChanges(name: "Tara Sato"), at: clock.value).person
        let cal2 = makeCalendarMeeting(
            externalID: "cal-review-fixes-v31-rename",
            title: "V31 Upgrade Rename Call",
            start: clock.value,
            participants: [
                CalendarParticipant(email: "nora.lin@example.test", name: "Nora Lin", declined: false, organizer: true),
                CalendarParticipant(email: "nina.v31@example.test", name: "Nina", declined: false, organizer: false),
                CalendarParticipant(email: "liam.v31@example.test", name: "Liam", declined: false, organizer: false),
                CalendarParticipant(email: "tara.v31@example.test", name: "Tara", declined: false, organizer: false)
            ]
        )
        let (recID2, noteID2) = try await recordAndProcessToneLines(
            in: macA2,
            calendarMeeting: cal2,
            startedAt: clock.value,
            syncEligible: true,
            durationSeconds: 6,
            lines: [(nil, 0, 2, "Start"), (1, 2, 4, "Owen line"), (2, 4, 6, "Nina line")]
        )
        let run2 = try await macA2.store.analysisRun(for: recID2)
        try await macA2.store.assign(.new(owenA2.displayName), to: .group(1), in: run2.key, externalID: owenA2.id.uuidString)
        try await macA2.store.assign(.new(nina2.displayName), to: .group(2), in: run2.key, externalID: nina2.id.uuidString)
        let review2 = try await macA2.store.review(run2.key)
        let names2 = try await macA2.db.writer.read { try AppDatabase.recordingPeople($0).names }
        let text2 = try await RecordingTranscript(review: review2, names: names2, showVoiceNames: true).text()
        try await macA2.db.updateRecording(recID2, status: .ready, seconds: 6, text: text2)

        await serviceA2.syncNow()
        await serviceB2.syncNow()

        if var syncRowB2 = try macB2.db.syncMeeting(noteID2), var acceptedB2 = syncRowB2.lastAccepted {
            acceptedB2.peopleNames = nil
            syncRowB2 = SyncMeetingRecord(
                noteID: syncRowB2.noteID,
                accountHash: syncRowB2.accountHash,
                origin: syncRowB2.origin,
                revision: syncRowB2.revision,
                writer: syncRowB2.writer,
                baseRevision: syncRowB2.baseRevision,
                baseWriter: syncRowB2.baseWriter,
                contentSHA256: syncRowB2.contentSHA256,
                format: syncRowB2.format,
                minReader: syncRowB2.minReader,
                stage: syncRowB2.stage,
                deletedAt: syncRowB2.deletedAt,
                lastAccepted: acceptedB2,
                sortTime: syncRowB2.sortTime,
                updatedAt: syncRowB2.updatedAt,
                audioRefs: syncRowB2.audioRefs
            )
            try await macB2.db.saveSyncMeeting(syncRowB2)
        }

        // On Mac B2 (still v31): locally shorten Tara from "Tara Sato" to calendar invite name "Tara".
        // Leave Liam ("Liam Sato", calendar-only, invite says "Liam") and Nina ("Nina", speaker) untouched.
        clock.mutate { $0.addTimeInterval(15) }
        _ = try macB2.db.updatePerson(tara2.id, PersonChanges(name: "Tara"), at: clock.value)

        // Mac A2 renames Nina (speaker), Liam (calendar-only, directory name != invite name),
        // Tara (locally shortened on Mac B2 to invite name), and Owen (pre-existing local name on Mac B2).
        clock.mutate { $0.addTimeInterval(15) }
        _ = try macA2.db.updatePerson(nina2.id, PersonChanges(name: "Nina Park"), at: clock.value)
        _ = try macA2.db.updatePerson(liam2.id, PersonChanges(name: "Liam Park"), at: clock.value)
        _ = try macA2.db.updatePerson(tara2.id, PersonChanges(name: "Tara Park"), at: clock.value)
        _ = try macA2.db.updatePerson(owenA2.id, PersonChanges(name: "Owen Final"), at: clock.value)
        await serviceA2.syncNow()
        await serviceB2.syncNow()

        XCTAssertEqual(try macB2.db.person(nina2.id)?.name, "Nina Park", "Legacy v31 untouched speaker must receive rename")
        XCTAssertEqual(try macB2.db.person(liam2.id)?.name, "Liam Park", "Legacy v31 calendar participant must update even when directory name differed from invite")
        XCTAssertEqual(try macB2.db.person(tara2.id)?.name, "Tara", "Legacy v31 locally shortened name matching invite must NOT be overwritten (AC3)")
        XCTAssertEqual(try macB2.db.person(preLocalOwen2.id)?.name, "Owen Local", "Pre-existing local person must stay untouched")

        // Subsequent rename of Liam continues to propagate cleanly after v32 baseline is stored.
        clock.mutate { $0.addTimeInterval(15) }
        _ = try macA2.db.updatePerson(liam2.id, PersonChanges(name: "Liam Kim"), at: clock.value)
        await serviceA2.syncNow()
        await serviceB2.syncNow()
        XCTAssertEqual(try macB2.db.person(liam2.id)?.name, "Liam Kim", "Subsequent rename after v31 upgrade must keep updating")

        // And on v32+, clearing Nina's name on Mac B2 is preserved on subsequent updates.
        clock.mutate { $0.addTimeInterval(15) }
        _ = try macB2.db.updatePerson(nina2.id, PersonChanges(name: ""), at: clock.value)
        try macA2.db.updateCard(noteID2, title: "V32 Title After Clear")
        await serviceA2.syncNow()
        await serviceB2.syncNow()
        XCTAssertEqual(try macB2.db.person(nina2.id)?.name, "", "v32 cleared person name must stay cleared")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
        await serviceA2.setEnabled(false)
        await serviceB2.setEnabled(false)
    }

    func testLegacyV31NonCalendarSpeakerAndVoiceNamePreservedThroughCloudSync() async throws {
        let day0 = Date(timeIntervalSince1970: 1_798_594_000)
        let clock = LockedBox(day0)
        let macA = try await makeClockedMac("legacy-noncal-a", clock: clock)
        let macB = try await makeClockedMac("legacy-noncal-b", clock: clock)
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        await serviceA.setEnabled(true)
        await serviceB.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.waitForIdle()

        // Non-calendar meeting: meetingPeople is empty, so recordingSpeakerBaseline is required.
        let maya = try macA.db.savePerson(email: "maya.noncal@example.test", PersonChanges(name: "Maya"), at: clock.value).person
        let sam = try macA.db.savePerson(email: "sam.noncal@example.test", PersonChanges(name: "Sam"), at: clock.value).person
        let nina = try macA.db.savePerson(email: "nina.noncal@example.test", PersonChanges(name: "Nina"), at: clock.value).person
        let owen = try macA.db.savePerson(email: "owen.noncal@example.test", PersonChanges(name: "Owen"), at: clock.value).person

        let (recID, noteID) = try await recordAndProcessToneLines(
            in: macA,
            calendarMeeting: nil,
            startedAt: clock.value,
            syncEligible: true,
            durationSeconds: 10,
            lines: [
                (nil, 0, 2, "Opening"),
                (1, 2, 4, "Maya line"),
                (2, 4, 6, "Sam line"),
                (3, 6, 8, "Nina line"),
                (4, 8, 10, "Owen line")
            ]
        )
        let run = try await macA.store.analysisRun(for: recID)
        try await macA.store.assign(.new(maya.displayName), to: .group(1), in: run.key, externalID: maya.id.uuidString)
        try await macA.store.assign(.new(nina.displayName), to: .group(3), in: run.key, externalID: nina.id.uuidString)
        try await macA.store.disk.db.write { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO voiceNames(run, voice, externalID) VALUES (?, 2, ?);
                INSERT OR REPLACE INTO voiceNames(run, voice, externalID) VALUES (?, 4, ?);
                """, arguments: [run.key.runID.uuidString, sam.id.uuidString, run.key.runID.uuidString, owen.id.uuidString])
        }
        let review = try await macA.store.review(run.key)
        let names = try await macA.db.writer.read { try AppDatabase.recordingPeople($0).names }
        let text = try await RecordingTranscript(review: review, names: names, showVoiceNames: true).text()
        try await macA.db.updateRecording(recID, status: .ready, seconds: 10, text: text)

        await serviceA.syncNow()
        await serviceB.syncNow()

        // Simulate legacy v31 lastAccepted (peopleNames == nil + legacy v24 recording hashes) preserved in syncMeetings.
        let syncRowB = try XCTUnwrap(try macB.db.syncMeeting(noteID))
        var acceptedB = try XCTUnwrap(syncRowB.lastAccepted)
        let snapshotB = try await macB.store.exportSyncRecording(recID)
        let legacyV24 = try await macB.store.disk.db.read { db in
            try MeetingDatabase.legacyV24Fingerprints(for: snapshotB, in: db)
        }
        acceptedB.peopleNames = nil
        acceptedB.recordingContentSHA256 = legacyV24.contentSHA256
        acceptedB.recordingAssignmentsSHA256 = legacyV24.assignmentsSHA256
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let legacyJSON = try XCTUnwrap(String(data: try encoder.encode(acceptedB), encoding: .utf8))
        try await macB.db.writer.write { db in
            try db.execute(
                sql: "UPDATE syncMeetings SET lastAccepted = ? WHERE noteID = ?",
                arguments: [legacyJSON, noteID.uuidString]
            )
        }

        // Mac B clears Maya (same timestamp) and Sam (voiceNames-only, later timestamp).
        _ = try macB.db.updatePerson(maya.id, PersonChanges(name: ""), at: clock.value)
        clock.mutate { $0.addTimeInterval(15) }
        _ = try macB.db.updatePerson(sam.id, PersonChanges(name: ""), at: clock.value)

        // Mac A updates card title and renames untouched Nina and Owen.
        clock.mutate { $0.addTimeInterval(15) }
        try macA.db.updateCard(noteID, title: "Non-Calendar Legacy Sync")
        _ = try macA.db.updatePerson(nina.id, PersonChanges(name: "Nina Sato"), at: clock.value)
        _ = try macA.db.updatePerson(owen.id, PersonChanges(name: "Owen Brooks"), at: clock.value)
        await serviceA.syncNow()
        await serviceB.syncNow()

        XCTAssertEqual(try macB.db.note(noteID)?.title, "Non-Calendar Legacy Sync")
        XCTAssertEqual(try macB.db.person(maya.id)?.name, "")
        XCTAssertEqual(try macB.db.person(sam.id)?.name, "")
        XCTAssertEqual(try macB.db.person(nina.id)?.name, "Nina Sato")
        XCTAssertEqual(try macB.db.person(owen.id)?.name, "Owen Brooks")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testUndoSplitSecondPartDoesNotResurrectOnOriginMacAfterFetch() async throws {
        let day0 = Date(timeIntervalSince1970: 1_798_595_000)
        let clock = LockedBox(day0)
        let macA = try await makeClockedMac("undo-split-a", clock: clock)
        let macB = try await makeClockedMac("undo-split-b", clock: clock)
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        await serviceA.setEnabled(true)
        await serviceB.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.waitForIdle()

        let (recID, noteID) = try await recordAndProcessToneLines(
            in: macA,
            startedAt: day0,
            syncEligible: true,
            durationSeconds: 8,
            lines: [
                (nil, 0, 2, "Part one line"),
                (1, 2, 4, "Part one reply"),
                (nil, 4, 6, "Part two line"),
                (1, 6, 8, "Part two reply")
            ]
        )
        await serviceA.syncNow()
        await serviceB.syncNow()

        let controllerA = makeRecordingController(for: macA)
        let taskA = Task { await controllerA.run(store: macA.store) }
        defer { taskA.cancel() }
        for _ in 0..<200 where controllerA.store == nil {
            try await Task.sleep(for: .milliseconds(10))
        }

        // Split synced meeting and upload both halves to server (without Mac A fetching them back yet).
        let secondRecID = try await controllerA.editRecording(recID, .split(at: 4 * sec), now: day0.addingTimeInterval(10))
        let secondNoteID = RecordingNote.id(secondRecID)
        await serviceA.localMeetingsChanged()
        await serviceA.waitForIdle()
        await serviceB.syncNow()
        XCTAssertNotNil(try macB.db.note(secondNoteID))

        // Undo split on Mac A BEFORE Mac A fetches server changes.
        _ = try await controllerA.editRecording(recID, .undoSplit, now: day0.addingTimeInterval(20))
        XCTAssertNil(try macA.db.note(secondNoteID))

        // Now Mac A runs a full fetch + upload sync pass: server returns `secondNoteID`, which must NOT resurrect on Mac A.
        await serviceA.syncNow()
        XCTAssertNil(try macA.db.note(secondNoteID), "Merged-away second half must never resurrect on origin Mac")
        XCTAssertNil(try macA.db.syncMeeting(secondNoteID))

        // Meanwhile merged source reaches Mac B cleanly.
        await serviceB.syncNow()
        let mergedTranscriptB = try XCTUnwrap(try macB.db.note(noteID)?.transcript)
        XCTAssertTrue(mergedTranscriptB.contains("Part one line"))
        XCTAssertTrue(mergedTranscriptB.contains("Part two line"))

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testAppModelCloudSyncNotifierDoesNotCreateRetainCycle() async throws {
        let mac = try await makeMac("notifier-weak")
        defer { Task { try? await mac.close() } }

        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-weak")
        weak var weakService: CloudSyncService?

        do {
            let settings = GeneralSettingsModel(defaults: mac.defaults, login: FakeCloudLoginController(), iCloudSyncAvailable: true)
            let model = AppModel(source: StubPlaudSource(), database: mac.db, preferences: StubFeedPreferences())
            let config = CloudSyncConfiguration(containerIdentifier: "example.sync.container")
            model.configureCloudSync(settings, configuration: config) { _, db, storeProvider, status, imported in
                let service = CloudSyncService(
                    database: db,
                    recordingStore: storeProvider,
                    transportFactory: { transport },
                    onStatusChange: status,
                    onMeetingImported: imported
                )
                weakService = service
                return service
            }
            XCTAssertNotNil(weakService)
        }
        // Without clearing wireRecordingCloudSync, releasing AppModel must allow CloudSyncService to deallocate.
        for _ in 0..<50 where weakService != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(weakService, "AppDatabase.syncDirtyNotifier must not strongly retain CloudSyncService")
    }

    func testOfflineAndUnconfirmedAccountEditsUploadOnceToOwnAccountAndNeverToForeignAccount() async throws {
        let day0 = Date(timeIntervalSince1970: 1_798_620_000)
        let clock = LockedBox(day0)
        let mac = try await makeClockedMac("acct-edit-src", clock: clock)
        let macReceiverA = try await makeClockedMac("acct-edit-rx-a", clock: clock)
        defer { Task { try? await mac.close(); try? await macReceiverA.close() } }

        let accountA = CloudSyncAccountIdentity.hash(recordName: "_account-edits-a")
        let accountB = CloudSyncAccountIdentity.hash(recordName: "_account-edits-b")
        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()

        let transport = FakeCloudTransport(
            server: serverA,
            clientID: "mac-src",
            accountState: .available(accountHash: accountA)
        )
        let transportRxA = FakeCloudTransport(
            server: serverA,
            clientID: "mac-rx-a",
            accountState: .available(accountHash: accountA)
        )

        let service = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transport },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 60,
            now: { clock.value }
        )
        let serviceRxA = CloudSyncService(
            database: macReceiverA.db,
            recordingStore: { macReceiverA.store },
            transportFactory: { transportRxA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            now: { clock.value }
        )

        await service.setEnabled(true)
        await serviceRxA.setEnabled(true)
        await service.waitForIdle()
        await serviceRxA.waitForIdle()

        // Part 1: Record and sync Meeting A in Account A with a signed voice speaker.
        let person = try mac.db.savePerson(email: "kira.acct@example.test", PersonChanges(name: "Kira"), at: clock.value).person
        let (recA, noteA) = try await recordAndProcessToneLines(
            in: mac,
            startedAt: clock.value,
            syncEligible: true,
            syncAccountHash: accountA,
            durationSeconds: 8,
            lines: [(nil, 0, 2, "Opening A"), (1, 2, 4, "Kira line"), (nil, 4, 8, "Closing A")]
        )
        let runA = try await mac.store.analysisRun(for: recA)
        try await mac.store.assign(.new(person.displayName), to: .group(1), in: runA.key, externalID: person.id.uuidString)
        let reviewA = try await mac.store.review(runA.key)
        let namesA = try await mac.db.writer.read { try AppDatabase.recordingPeople($0).names }
        let textA = try await RecordingTranscript(review: reviewA, names: namesA, showVoiceNames: true).text()
        try await mac.db.updateRecording(recA, status: .ready, seconds: 8, text: textA)

        await service.syncNow()
        await serviceRxA.syncNow()
        XCTAssertEqual(try macReceiverA.db.person(person.id)?.name, "Kira")
        let savesAfterInitialA = await transport.saveCalls.count

        // Sign out of iCloud (no active account): edit Meeting A title + rename Kira while signed out.
        await transport.setAccountState(.signedOut)
        await service.handleAccountEvent(.signOut(previousAccountHash: accountA))
        await service.waitForIdle()

        clock.mutate { $0.addTimeInterval(10) }
        try mac.db.updateCard(noteA, title: "Edited Offline Title")
        _ = try mac.db.updatePerson(person.id, PersonChanges(name: "Kira Novak"), at: clock.value)
        await service.localMeetingsChanged()
        await service.waitForIdle()
        let savesWhileSignedOut = await transport.saveCalls.count
        XCTAssertEqual(savesWhileSignedOut, savesAfterInitialA, "Signed-out edits must not upload")
        XCTAssertEqual(try mac.db.syncMeeting(noteA)?.accountHash, accountA)

        // Switch to foreign Account B: Account A's pending edits must NEVER leak into Account B.
        clock.mutate { $0.addTimeInterval(70) }
        await transport.setAccountState(.available(accountHash: accountB), server: serverB)
        await service.handleAccountEvent(.switchAccounts(previousAccountHash: accountA, currentAccountHash: accountB))
        await service.waitForIdle()
        await service.syncNow()

        let serverBRecords = await serverB.recordNames()
        XCTAssertTrue(serverBRecords.isEmpty, "Account A's dirty edits must never upload to foreign Account B")
        XCTAssertEqual(try mac.db.syncMeeting(noteA)?.accountHash, accountA)
        XCTAssertEqual(try mac.db.syncMeeting(noteA)?.stage, .pending)

        // Return to Account A: the offline edits must upload ONCE to Account A and reach Mac Receiver A.
        await transport.setAccountState(.available(accountHash: accountA), server: serverA)
        await service.handleAccountEvent(.switchAccounts(previousAccountHash: accountB, currentAccountHash: accountA))
        await service.waitForIdle()
        await service.syncNow()

        let savesForNoteAAfterReturn = await transport.saveCalls.filter { $0.metadata.noteID == noteA }.count
        XCTAssertEqual(savesForNoteAAfterReturn, savesAfterInitialA + 1, "Offline edit burst must upload exactly once to own Account A")
        await serviceRxA.syncNow()
        XCTAssertEqual(try macReceiverA.db.note(noteA)?.title, "Edited Offline Title")
        XCTAssertEqual(try macReceiverA.db.person(person.id)?.name, "Kira Novak")
        XCTAssertTrue((try macReceiverA.db.note(noteA)?.transcript ?? "").contains("**Kira Novak**"))

        // Part 2: Meeting recorded and edited (title + summary + split) BEFORE account confirmation.
        await service.setEnabled(false)
        await service.waitForIdle()
        await transport.setAccountState(.temporarilyUnavailable, server: serverA)
        await service.setEnabled(true)
        await service.waitForIdle()

        clock.mutate { $0.addTimeInterval(10) }
        let (recPending, notePending) = try await recordAndProcessToneLines(
            in: mac,
            startedAt: clock.value,
            syncEligible: true,
            syncAccountHash: nil, // unconfirmed session account -> pendingSyncAccountHash
            durationSeconds: 8,
            lines: [(nil, 0, 4, "Pending first part"), (nil, 4, 8, "Pending second part")]
        )
        XCTAssertEqual(try mac.db.syncMeeting(notePending)?.accountHash, AppDatabase.pendingSyncAccountHash)

        // Edit title, split, and add summary while account is still unconfirmed.
        try mac.db.updateCard(notePending, title: "Edited Before Account Confirm")

        let controller = makeRecordingController(for: mac)
        let ctrlTask = Task { await controller.run(store: mac.store) }
        defer { ctrlTask.cancel() }
        for _ in 0..<200 where controller.store == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let splitSecondRec = try await controller.editRecording(recPending, .split(at: 4 * sec), now: clock.value)
        let splitSecondNote = RecordingNote.id(splitSecondRec)
        _ = try await mac.db.setSummary(id: notePending, markdown: "Pre-confirm summary")
        XCTAssertEqual(
            try mac.db.syncMeeting(splitSecondNote)?.accountHash,
            AppDatabase.pendingSyncAccountHash,
            "Split second half must inherit pending-account binding before account confirmation"
        )

        let savesBeforeConfirm = await transport.saveCalls.count
        await service.syncNow()
        let savesWhileUnconfirmed = await transport.saveCalls.count
        XCTAssertEqual(savesWhileUnconfirmed, savesBeforeConfirm, "Unconfirmed account must not upload")

        // Confirm Account A and advance past coalesce window: both halves are claimed by Account A and upload once.
        clock.mutate { $0.addTimeInterval(70) }
        await transport.setAccountState(.available(accountHash: accountA), server: serverA)
        await service.syncNow()

        XCTAssertEqual(try mac.db.syncMeeting(notePending)?.accountHash, accountA)
        XCTAssertEqual(try mac.db.syncMeeting(splitSecondNote)?.accountHash, accountA)
        // First upload sends Rev 1 (text) + Rev 2 (with verified audio) = 2 saveMeeting calls per new recording,
        // and no duplicate text upload on a second syncNow().
        let pendingSavesAfterFirstSync = await transport.saveCalls.filter { $0.metadata.noteID == notePending }.count
        let secondSavesAfterFirstSync = await transport.saveCalls.filter { $0.metadata.noteID == splitSecondNote }.count
        XCTAssertEqual(pendingSavesAfterFirstSync, 2)
        XCTAssertEqual(secondSavesAfterFirstSync, 2)

        await service.syncNow()
        let pendingSavesAfterSecondSync = await transport.saveCalls.filter { $0.metadata.noteID == notePending }.count
        let secondSavesAfterSecondSync = await transport.saveCalls.filter { $0.metadata.noteID == splitSecondNote }.count
        XCTAssertEqual(pendingSavesAfterSecondSync, pendingSavesAfterFirstSync)
        XCTAssertEqual(secondSavesAfterSecondSync, secondSavesAfterFirstSync)

        await serviceRxA.syncNow()
        XCTAssertEqual(try macReceiverA.db.note(notePending)?.title, "Edited Before Account Confirm")
        XCTAssertEqual(try macReceiverA.db.summary(notePending)?.body, "Pre-confirm summary")
        XCTAssertNotNil(try macReceiverA.db.note(splitSecondNote))

        // Switching to foreign Account B afterwards must NEVER upload either half into Account B.
        await transport.setAccountState(.available(accountHash: accountB), server: serverB)
        await service.handleAccountEvent(.switchAccounts(previousAccountHash: accountA, currentAccountHash: accountB))
        await service.waitForIdle()
        await service.syncNow()
        let serverBFinalRecords = await serverB.recordNames()
        XCTAssertTrue(serverBFinalRecords.isEmpty, "Claimed Account A meetings must never leak into Account B")

        await service.setEnabled(false)
        await serviceRxA.setEnabled(false)
    }

    // MARK: - Helpers

    private func renderGeneralText(_ model: GeneralSettingsModel, scheme: ColorScheme) throws -> String {
        let view = GeneralScreen(model: model).padding(.top, 18).frame(width: 700).environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: view)
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 700, height: 700)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            throw XCTSkip("PDF context unavailable")
        }
        renderer.render { size, draw in
            box = CGRect(origin: .zero, size: size)
            ctx.beginPDFPage(nil)
            draw(ctx)
            ctx.endPDFPage()
            ctx.closePDF()
        }
        let doc = try XCTUnwrap(PDFDocument(data: data as Data))
        return doc.string ?? ""
    }

    // MARK: - Sync Queue Priority, Temp File Sweep, and Zero-WAV Launch Checks

    func testNewMeetingTextUploadsRightAfterCurrentAudioTrackWithTenQueuedTracksAndRespectsPauseAndAccountSwitch() async throws {
        let start = Date(timeIntervalSince1970: 1_798_600_000)
        let clock = LockedBox(start)
        let macA = try await makeClockedMac("queue-priority-a", clock: clock)
        let macB = try await makeClockedMac("queue-priority-b", clock: clock)
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        // Seed 5 own meetings with 2 audio tracks each (= 10 tracks) already past Rev 1 text upload
        // and sitting in `audioPending`, plus 1 already-synced meeting to verify edit coalescing.
        let writerID = "writer-queue-priority"
        try macA.db.setSyncStateValue(Data(writerID.utf8), forKey: CloudSyncService.writerIDKey)
        let transferA = SyncMeetingTransfer(database: macA.db, store: macA.store)
        var queuedNotes: [UUID] = []
        for idx in 0..<5 {
            let ts = start.addingTimeInterval(Double(idx * 60))
            let (_, noteID) = try await recordAndProcessTone(
                in: macA,
                title: "Queued Audio Meeting \(idx + 1)",
                startedAt: ts,
                syncEligible: true,
                durationSeconds: 2
            )
            let rev1 = try await transferA.exportPackage(noteID: noteID, writer: writerID, revision: 1)
            await server.put(CloudSyncIncomingRecord(
                recordName: noteID.uuidString,
                recordType: CloudSyncSchema.meetingRecordType,
                zoneName: CloudSyncZones.contentZoneName,
                metadata: rev1.metadata,
                compressedContent: rev1.compressedContent
            ))
            try await macA.db.saveSyncMeeting(SyncMeetingRecord(
                noteID: noteID,
                accountHash: FakeCloudTransport.defaultAccountHash,
                origin: .own,
                revision: 1,
                writer: writerID,
                baseRevision: nil,
                baseWriter: nil,
                contentSHA256: rev1.metadata.contentSHA256,
                format: 1,
                minReader: 1,
                stage: .audioPending,
                deletedAt: nil,
                lastAccepted: nil,
                sortTime: AppDatabase.timestamp(ts),
                updatedAt: AppDatabase.timestamp(ts),
                audioRefs: []
            ))
            queuedNotes.append(noteID)
        }

        // Also create an already-synced meeting whose late edit must still respect the 60s coalesce window.
        let (_, coalescedNoteID) = try await recordAndProcessTone(
            in: macA,
            title: "Coalesced Meeting",
            startedAt: start.addingTimeInterval(-3600),
            syncEligible: true,
            durationSeconds: 2
        )
        let coalescedPkg = try await transferA.exportPackage(noteID: coalescedNoteID, writer: writerID, revision: 1)
        try await macA.db.saveSyncMeeting(SyncMeetingRecord(
            noteID: coalescedNoteID,
            accountHash: FakeCloudTransport.defaultAccountHash,
            origin: .own,
            revision: 1,
            writer: writerID,
            baseRevision: nil,
            baseWriter: nil,
            contentSHA256: coalescedPkg.metadata.contentSHA256,
            format: 1,
            minReader: 1,
            stage: .synced,
            deletedAt: nil,
            lastAccepted: nil,
            sortTime: AppDatabase.timestamp(start.addingTimeInterval(-3600)),
            updatedAt: AppDatabase.timestamp(start),
            audioRefs: []
        ))

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 60,
            now: { clock.value }
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            now: { clock.value }
        )

        // Pre-record the 6th meeting that will become ready mid-upload of Track 1 (of 10).
        let (urgentRecID, urgentNoteID) = try await recordAndProcessTone(
            in: macA,
            title: "Urgent New Meeting",
            startedAt: start.addingTimeInterval(600),
            syncEligible: false,
            durationSeconds: 2
        )
        _ = urgentRecID

        let audioUploadsCompleted = LockedCounter()
        let audioUploadsWhenUrgentSaved = LockedBox<Int?>(nil)
        let inFlightTransportOps = LockedCounter()
        let maxConcurrentOps = LockedBox<Int>(0)
        let urgentEnqueued = LockedBox(false)

        await transportA.setSaveAudioHook { _ in
            inFlightTransportOps.increment()
            maxConcurrentOps.mutate { $0 = max($0, inFlightTransportOps.value) }
            audioUploadsCompleted.increment()
            if audioUploadsCompleted.value == 1, !urgentEnqueued.value {
                urgentEnqueued.mutate { $0 = true }
                // New meeting finishes while track 1 of 10 is uploading, AND an already-synced
                // meeting receives a fresh edit (within 60s coalesce window).
                try await macA.db.saveSyncMeeting(SyncMeetingRecord(
                    noteID: urgentNoteID,
                    accountHash: FakeCloudTransport.defaultAccountHash,
                    origin: .own,
                    revision: 0,
                    writer: "",
                    baseRevision: nil,
                    baseWriter: nil,
                    contentSHA256: "",
                    format: 1,
                    minReader: 1,
                    stage: .pending,
                    deletedAt: nil,
                    lastAccepted: nil,
                    sortTime: AppDatabase.timestamp(start.addingTimeInterval(600)),
                    updatedAt: AppDatabase.timestamp(start),
                    audioRefs: []
                ))
                try macA.db.rename(coalescedNoteID, to: "Coalesced Draft")
                await serviceA.recordingBecameReady(noteID: urgentNoteID)
            }
            inFlightTransportOps.mutateDecrement()
        }

        await transportA.setSaveMeetingHook { outgoing in
            inFlightTransportOps.increment()
            maxConcurrentOps.mutate { $0 = max($0, inFlightTransportOps.value) }
            if outgoing.metadata.noteID == urgentNoteID, outgoing.metadata.revision == 1 {
                audioUploadsWhenUrgentSaved.mutate { $0 = audioUploadsCompleted.value }
            }
            inFlightTransportOps.mutateDecrement()
        }

        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()

        // AC1: New meeting's text MUST upload immediately after track 1 (not after track 2 or all 10 tracks).
        XCTAssertEqual(audioUploadsWhenUrgentSaved.value, 1,
                       "New meeting text must upload immediately after the current audio track finishes")
        XCTAssertEqual(maxConcurrentOps.value, 1, "Server operations must remain strictly serialized")

        // Coalesced edit must NOT have bypassed its 60s window during interleaved text draining.
        let coalescedSaves = await transportA.saveCalls.filter { $0.metadata.noteID == coalescedNoteID }
        XCTAssertTrue(coalescedSaves.isEmpty, "Coalesced late edit must wait for its 60s window")

        // All 10 original queued tracks + 2 tracks of the new meeting (= 12 tracks total) finish cleanly.
        let totalAudioUploads = await transportA.saveAudioCalls.count
        XCTAssertEqual(totalAudioUploads, 12)
        for noteID in queuedNotes + [urgentNoteID] {
            XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .synced)
        }

        // Mac B receives the urgent meeting text cleanly.
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()
        XCTAssertEqual(try macB.db.note(urgentNoteID)?.title, "Urgent New Meeting")

        // Verify pause (`setRecordingActive`) and account switch during interleaved queue preserve safety.
        let (_, pausedNoteID) = try await recordAndProcessTone(
            in: macA,
            title: "Meeting During Pause",
            startedAt: start.addingTimeInterval(900),
            syncEligible: false,
            durationSeconds: 2
        )
        try await macA.db.saveSyncMeeting(SyncMeetingRecord(
            noteID: pausedNoteID,
            accountHash: FakeCloudTransport.defaultAccountHash,
            origin: .own,
            revision: 0,
            writer: "",
            baseRevision: nil,
            baseWriter: nil,
            contentSHA256: "",
            format: 1,
            minReader: 1,
            stage: .pending,
            deletedAt: nil,
            lastAccepted: nil,
            sortTime: AppDatabase.timestamp(start.addingTimeInterval(900)),
            updatedAt: AppDatabase.timestamp(start),
            audioRefs: []
        ))
        await serviceA.setRecordingActive(true)
        await serviceA.recordingBecameReady(noteID: pausedNoteID)
        await serviceA.waitForIdle()
        let savesWhilePaused = await transportA.saveCalls.filter { $0.metadata.noteID == pausedNoteID }
        XCTAssertTrue(savesWhilePaused.isEmpty, "Active call recording must pause sync immediately")

        // Switching accounts must not upload Account A's pending meeting to Account B's server.
        let serverAccountB = FakeCloudServer()
        let hashB = CloudSyncAccountIdentity.hash(recordName: "_second-account-queue-test")
        await transportA.setAccountState(.available(accountHash: hashB), server: serverAccountB)
        await serviceA.handleAccountEvent(.switchAccounts(
            previousAccountHash: FakeCloudTransport.defaultAccountHash,
            currentAccountHash: hashB
        ))
        await serviceA.setRecordingActive(false)
        await serviceA.waitForIdle()
        let leakedToB = await serverAccountB.recordNames()
        XCTAssertFalse(leakedToB.contains(pausedNoteID.uuidString),
                       "Account A meeting must never upload to Account B after account switch")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testStartupSweepsCrashedTextAndAudioTempFilesWhilePreservingLiveProcessAndUnrelatedFiles() async throws {
        let mac = try await makeMac("temp-sweep")
        defer { Task { try? await mac.close() } }

        let tempDir = root.appending(path: "isolated-sync-tmp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // Create live-process files FIRST so helper-side cleanup runs before seeding crashed files.
        let liveTextTemp = try CloudSyncSchema.writeTempAssetFile(Data("live-text".utf8), in: tempDir)
        XCTAssertTrue(liveTextTemp.lastPathComponent.hasPrefix(".since-sync-asset-pid\(getpid())-"))
        let sourceAudio = tempDir.appending(path: "source-sample.m4a")
        try Data("audio-bytes".utf8).write(to: sourceAudio)
        let liveAudioTemp = try CloudSyncSchema.copyToTempAudioFile(from: sourceAudio, in: tempDir)

        // Seed crashed files AFTER live helpers ran so we prove startup itself sweeps them:
        // - dead-PID text & audio files (swept immediately)
        // - old legacy PID-less text asset (> 1 hour old -> swept)
        // - fresh legacy PID-less text asset (simulating concurrent older build -> preserved!)
        let nowDate = Date()
        let deadTextTemp = tempDir.appending(path: ".since-sync-asset-pid999999-\(UUID().uuidString).zlib")
        let legacyOldTextTemp = tempDir.appending(path: ".since-sync-asset-\(UUID().uuidString).zlib")
        let legacyFreshTextTemp = tempDir.appending(path: ".since-sync-asset-\(UUID().uuidString).zlib")
        let deadAudioTemp = tempDir.appending(path: ".since-sync-audio-pid999999-\(UUID().uuidString).tmp.m4a")
        try Data("crashed-text".utf8).write(to: deadTextTemp)
        try Data("legacy-old".utf8).write(to: legacyOldTextTemp)
        try FileManager.default.setAttributes(
            [.modificationDate: nowDate.addingTimeInterval(-(CloudSyncSchema.legacyTempAssetGraceSeconds + 120))],
            ofItemAtPath: legacyOldTextTemp.path
        )
        try Data("legacy-fresh".utf8).write(to: legacyFreshTextTemp)
        try Data("crashed-audio".utf8).write(to: deadAudioTemp)

        // Unrelated files, symlinks, and directories must never be deleted.
        let unrelatedAssetName = tempDir.appending(path: ".since-sync-asset-backup.zlib")
        let unrelatedOther = tempDir.appending(path: "user-temp.tmp")
        let symlinkTarget = tempDir.appending(path: "keep-target.txt")
        let symlinkDisguised = tempDir.appending(path: ".since-sync-asset-pid999999-\(UUID().uuidString).zlib")
        let directoryDisguised = tempDir.appending(path: ".since-sync-audio-pid999999-\(UUID().uuidString).tmp.m4a")
        try Data("keep".utf8).write(to: unrelatedAssetName)
        try Data("keep".utf8).write(to: unrelatedOther)
        try Data("important".utf8).write(to: symlinkTarget)
        try FileManager.default.createSymbolicLink(at: symlinkDisguised, withDestinationURL: symlinkTarget)
        try FileManager.default.createDirectory(at: directoryDisguised, withIntermediateDirectories: true)

        let fm = FileManager.default
        // Confirm all seeded crash files exist BEFORE startup runs.
        XCTAssertTrue(fm.fileExists(atPath: deadTextTemp.path))
        XCTAssertTrue(fm.fileExists(atPath: legacyOldTextTemp.path))
        XCTAssertTrue(fm.fileExists(atPath: legacyFreshTextTemp.path))
        XCTAssertTrue(fm.fileExists(atPath: deadAudioTemp.path))

        // Next launch with sync disabled still cleans crashed files without touching CloudKit.
        let transportCreated = LockedCounter()
        let serviceDisabledLaunch = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: {
                transportCreated.increment()
                return FakeCloudTransport(server: FakeCloudServer(), clientID: "unused")
            },
            tempDirectory: tempDir,
            now: { nowDate }
        )
        await serviceDisabledLaunch.setEnabled(false, trigger: .startup)
        XCTAssertEqual(transportCreated.value, 0, "Disabled startup must not construct CloudKit transport")

        XCTAssertFalse(fm.fileExists(atPath: deadTextTemp.path), "Dead-PID text temp file must be swept on startup")
        XCTAssertFalse(fm.fileExists(atPath: legacyOldTextTemp.path), "Stale legacy text temp file must be swept on startup")
        XCTAssertFalse(fm.fileExists(atPath: deadAudioTemp.path), "Dead-PID audio temp file must be swept on startup")

        XCTAssertTrue(fm.fileExists(atPath: legacyFreshTextTemp.path), "Fresh legacy text temp file from a live older build must stay intact")
        XCTAssertTrue(fm.fileExists(atPath: liveTextTemp.path), "Live-PID text temp file must stay intact")
        XCTAssertTrue(fm.fileExists(atPath: liveAudioTemp.path), "Live-PID audio temp file must stay intact")
        XCTAssertTrue(fm.fileExists(atPath: unrelatedAssetName.path), "Unrelated file must stay intact")
        XCTAssertTrue(fm.fileExists(atPath: unrelatedOther.path), "Foreign temp file must stay intact")
        XCTAssertTrue(fm.fileExists(atPath: symlinkTarget.path), "Symlink target must stay intact")
        XCTAssertNotNil(try? fm.destinationOfSymbolicLink(atPath: symlinkDisguised.path), "Symlink must not be unlinked")
        XCTAssertTrue(fm.fileExists(atPath: directoryDisguised.path), "Directory must not be removed")

        // Also verify startup with sync enabled sweeps newly created dead-PID files.
        let deadText2 = tempDir.appending(path: ".since-sync-asset-pid999998-\(UUID().uuidString).zlib")
        let deadAudio2 = tempDir.appending(path: ".since-sync-audio-pid999998-\(UUID().uuidString).tmp.m4a")
        try Data("crashed-2".utf8).write(to: deadText2)
        try Data("crashed-2".utf8).write(to: deadAudio2)

        let server = FakeCloudServer()
        let serviceEnabledLaunch = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { FakeCloudTransport(server: server, clientID: "mac") },
            pollInterval: .seconds(3600),
            tempDirectory: tempDir,
            now: { nowDate }
        )
        await serviceEnabledLaunch.setEnabled(true, trigger: .startup)
        await serviceEnabledLaunch.waitForIdle()
        XCTAssertFalse(fm.fileExists(atPath: deadText2.path))
        XCTAssertFalse(fm.fileExists(atPath: deadAudio2.path))
        XCTAssertTrue(fm.fileExists(atPath: liveTextTemp.path))
        XCTAssertTrue(fm.fileExists(atPath: liveAudioTemp.path))

        await serviceEnabledLaunch.setEnabled(false)
    }

    func testLaunchWithSyncedUnchangedNewMeetingsReadsZeroWAVsWhileUnsentEditsUpload() async throws {
        let start = Date(timeIntervalSince1970: 1_798_650_000)
        let clock = LockedBox(start)
        let macA = try await makeClockedMac("zero-wav-launch-a", clock: clock)
        let macB = try await makeClockedMac("zero-wav-launch-b", clock: clock)
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA1 = FakeCloudTransport(server: server, clientID: "mac-a-1")
        let serviceA1 = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA1 },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            now: { clock.value }
        )

        let (unchangedRec, unchangedNote) = try await recordAndProcessToneLines(
            in: macA,
            startedAt: start,
            syncEligible: true,
            durationSeconds: 4,
            lines: [(nil, 0, 2, "Opening note"), (1, 2, 4, "Unchanged reply")]
        )
        let (editedNoteRec, editedNoteID) = try await recordAndProcessToneLines(
            in: macA,
            startedAt: start.addingTimeInterval(60),
            syncEligible: true,
            durationSeconds: 4,
            lines: [(nil, 0, 2, "Second meeting"), (1, 2, 4, "Needs title edit")]
        )
        let (speakerRec, speakerNoteID) = try await recordAndProcessToneLines(
            in: macA,
            startedAt: start.addingTimeInterval(120),
            syncEligible: true,
            durationSeconds: 4,
            lines: [(nil, 0, 2, "Third meeting"), (1, 2, 4, "Needs speaker edit")]
        )
        // Fourth meeting simulates a meeting already synced by an older build (no `recording_digest` key yet)
        // where the user reassigns voice 1 to another person with the same display name before crashing.
        let (upgradeRec, upgradeNoteID) = try await recordAndProcessToneLines(
            in: macA,
            startedAt: start.addingTimeInterval(180),
            syncEligible: true,
            durationSeconds: 4,
            lines: [(nil, 0, 2, "Fourth meeting"), (1, 2, 4, "Pre-upgrade speaker edit")]
        )
        let sameNameA = try macA.db.savePerson(email: "alex.one@example.test", PersonChanges(name: "Alex Chen")).person
        let sameNameB = try macA.db.savePerson(email: "alex.two@example.test", PersonChanges(name: "Alex Chen")).person
        let upgradeRun = try await macA.store.analysisRun(for: upgradeRec)
        try await macA.store.assign(.new(sameNameA.displayName), to: .group(1), in: upgradeRun.key, externalID: sameNameA.id.uuidString)
        _ = editedNoteRec

        await serviceA1.setEnabled(true, trigger: .startup)
        await serviceA1.waitForIdle()
        for id in [unchangedNote, editedNoteID, speakerNoteID, upgradeNoteID] {
            XCTAssertEqual(try macA.db.syncMeeting(id)?.stage, .synced)
            XCTAssertEqual(try macA.db.syncMeeting(id)?.revision, 2)
        }
        await serviceA1.setEnabled(false)

        // Before closing:
        // 1. Make ALL WAV files AND local M4A copies of `unchangedRec` unreadable (chmod 000).
        //    If launch reconciliation called `exportPackage`/`unreadableParts` (the old path),
        //    BOTH `PartFile.inspect` on WAV and `hasIntactLocalPacked()` on M4A would fail,
        //    changing `contentSHA256` and triggering a spurious re-upload.
        let unchangedRecording = try await macA.store.recording(unchangedRec)
        var lockedUnchangedFiles = unchangedRecording.tracks.flatMap(\.parts).map(\.file)
        for ch in [Channel.mic, .remote] {
            if let packed = try await macA.store.packedAudio(for: unchangedRec, channel: ch) {
                lockedUnchangedFiles.append(packed.file)
            }
        }
        XCTAssertGreaterThanOrEqual(lockedUnchangedFiles.count, 4)
        for file in lockedUnchangedFiles {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        }
        defer {
            for file in lockedUnchangedFiles {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            }
        }

        // 2. Edit `editedNoteID` title + summary while sync is stopped (not yet in iCloud).
        try macA.db.rename(editedNoteID, to: "Edited Before Quit")
        _ = try await macA.db.setSummary(id: editedNoteID, markdown: "Summary saved before close")

        // 3. Simulate a crash right after writing a speaker assignment to `recordings.sqlite`
        //    (before `markOwnSyncMeetingDirty` ran in `since.sqlite`), so `stage` is still `.synced`.
        let speakerPerson = try macA.db.savePerson(
            email: "liam.launch@example.test",
            PersonChanges(name: "Liam Launch")
        ).person
        let speakerRun = try await macA.store.analysisRun(for: speakerRec)
        try await macA.store.assign(
            .new(speakerPerson.displayName),
            to: .group(1),
            in: speakerRun.key,
            externalID: speakerPerson.id.uuidString
        )
        XCTAssertEqual(try macA.db.syncMeeting(speakerNoteID)?.stage, .synced)

        // 4. Simulate pre-upgrade meeting without `recording_digest` where voice 1 was reassigned
        //    to another person with the same display name (before `markOwnSyncMeetingDirty`).
        try macA.db.setSyncStateValue(nil, forKey: "recording_digest:\(upgradeNoteID.uuidString)")
        try await macA.store.assign(
            .new(sameNameB.displayName),
            to: .group(1),
            in: upgradeRun.key,
            externalID: sameNameB.id.uuidString
        )
        XCTAssertEqual(try macA.db.syncMeeting(upgradeNoteID)?.stage, .synced)

        // Simulate next launch with a fresh CloudSyncService and launch reconciliation callbacks.
        let transportA2 = FakeCloudTransport(server: server, clientID: "mac-a-2")
        await transportA2.seedCursorToLatest()
        let serviceA2 = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA2 },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        await serviceA2.setEnabled(true, trigger: .startup)
        await serviceA2.recordingBecameReady(noteID: unchangedNote)
        await serviceA2.recordingBecameReady(noteID: editedNoteID)
        await serviceA2.recordingBecameReady(noteID: speakerNoteID)
        await serviceA2.recordingBecameReady(noteID: upgradeNoteID)
        await serviceA2.waitForIdle()

        // AC5: Unchanged synced meeting was NOT re-uploaded and read zero WAV/M4A bytes.
        let savesOnLaunch = await transportA2.saveCalls
        XCTAssertFalse(savesOnLaunch.contains { $0.metadata.noteID == unchangedNote },
                       "Unchanged synced new meeting must not read WAVs or re-upload on launch")
        XCTAssertEqual(try macA.db.syncMeeting(unchangedNote)?.revision, 2)
        XCTAssertEqual(try macA.db.syncMeeting(unchangedNote)?.stage, .synced)

        // AC5: All unsent edits (since.sqlite edit, recordings.sqlite edit, AND pre-upgrade edit without digest) uploaded!
        XCTAssertTrue(savesOnLaunch.contains { $0.metadata.noteID == editedNoteID },
                      "Unsaved title/summary edit made before close must upload on launch")
        XCTAssertTrue(savesOnLaunch.contains { $0.metadata.noteID == speakerNoteID },
                      "Unsaved recording-side speaker edit made before close must upload on launch")
        XCTAssertTrue(savesOnLaunch.contains { $0.metadata.noteID == upgradeNoteID },
                      "Unsaved pre-upgrade speaker edit without stored recording_digest must still upload on launch")

        // Verify Mac B receives all three edits.
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            now: { clock.value }
        )
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()

        XCTAssertEqual(try macB.db.note(editedNoteID)?.title, "Edited Before Quit")
        XCTAssertEqual(try macB.db.summary(editedNoteID)?.body, "Summary saved before close")
        let speakerRunB = try await macB.store.analysisRun(for: speakerRec)
        let speakerReviewB = try await macB.store.review(speakerRunB.key)
        XCTAssertEqual(speakerReviewB.groupNames[1]?.externalID, speakerPerson.id.uuidString)
        let upgradeRunB = try await macB.store.analysisRun(for: upgradeRec)
        let upgradeReviewB = try await macB.store.review(upgradeRunB.key)
        XCTAssertEqual(upgradeReviewB.groupNames[1]?.externalID, sameNameB.id.uuidString)

        await serviceA2.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testPermanentPerMeetingTextFailureInDrainDoesNotBlockAudioUploadsOrDownloads() async throws {
        let start = Date(timeIntervalSince1970: 1_798_660_000)
        let clock = LockedBox(start)
        let macA = try await makeClockedMac("drain-isolate-a", clock: clock)
        let macB = try await makeClockedMac("drain-isolate-b", clock: clock)
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            now: { clock.value }
        )

        // Mac B uploads a meeting with audio so Mac A has a received meeting whose audio must download.
        let (remoteRecID, remoteNoteID) = try await recordAndProcessTone(
            in: macB,
            title: "Remote Peer Meeting",
            startedAt: start.addingTimeInterval(-300),
            syncEligible: true,
            durationSeconds: 2
        )
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()
        XCTAssertEqual(try macB.db.syncMeeting(remoteNoteID)?.stage, .synced)

        // On Mac A, seed:
        // 1. Two own meetings in `audioPending` (4 tracks total) ready to upload audio.
        let writerA = "writer-drain-isolate-a"
        try macA.db.setSyncStateValue(Data(writerA.utf8), forKey: CloudSyncService.writerIDKey)
        let transferA = SyncMeetingTransfer(database: macA.db, store: macA.store)
        var audioNotes: [UUID] = []
        for idx in 0..<2 {
            let ts = start.addingTimeInterval(Double(idx * 60))
            let (_, noteID) = try await recordAndProcessTone(
                in: macA,
                title: "Audio Upload Meeting \(idx + 1)",
                startedAt: ts,
                syncEligible: true,
                durationSeconds: 2
            )
            let rev1 = try await transferA.exportPackage(noteID: noteID, writer: writerA, revision: 1)
            await server.put(CloudSyncIncomingRecord(
                recordName: noteID.uuidString,
                recordType: CloudSyncSchema.meetingRecordType,
                zoneName: CloudSyncZones.contentZoneName,
                metadata: rev1.metadata,
                compressedContent: rev1.compressedContent
            ))
            try await macA.db.saveSyncMeeting(SyncMeetingRecord(
                noteID: noteID,
                accountHash: FakeCloudTransport.defaultAccountHash,
                origin: .own,
                revision: 1,
                writer: writerA,
                baseRevision: nil,
                baseWriter: nil,
                contentSHA256: rev1.metadata.contentSHA256,
                format: 1,
                minReader: 1,
                stage: .audioPending,
                deletedAt: nil,
                lastAccepted: nil,
                sortTime: AppDatabase.timestamp(ts),
                updatedAt: AppDatabase.timestamp(ts),
                audioRefs: []
            ))
            audioNotes.append(noteID)
        }

        // 2. One meeting already pending at pass start whose text upload ALWAYS fails permanently.
        let (_, alwaysFailNoteID) = try await recordAndProcessTone(
            in: macA,
            title: "Always Failing Text Meeting",
            startedAt: start.addingTimeInterval(240),
            syncEligible: false,
            durationSeconds: 2
        )
        try await macA.db.saveSyncMeeting(SyncMeetingRecord(
            noteID: alwaysFailNoteID,
            accountHash: FakeCloudTransport.defaultAccountHash,
            origin: .own,
            revision: 0,
            writer: "",
            baseRevision: nil,
            baseWriter: nil,
            contentSHA256: "",
            format: 1,
            minReader: 1,
            stage: .pending,
            deletedAt: nil,
            lastAccepted: nil,
            sortTime: AppDatabase.timestamp(start.addingTimeInterval(240)),
            updatedAt: AppDatabase.timestamp(start),
            audioRefs: []
        ))

        // 3. Two meetings queued mid-audio-upload (after track 1): one that always fails permanently
        //    inside `drainReadyTextUploads`, and one healthy meeting right behind it in the same drain.
        let (_, midDrainFailNoteID) = try await recordAndProcessTone(
            in: macA,
            title: "Mid-Drain Failing Meeting",
            startedAt: start.addingTimeInterval(360),
            syncEligible: false,
            durationSeconds: 2
        )
        let (_, midDrainGoodNoteID) = try await recordAndProcessTone(
            in: macA,
            title: "Mid-Drain Healthy Meeting",
            startedAt: start.addingTimeInterval(300),
            syncEligible: false,
            durationSeconds: 2
        )

        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let logsA = LockedBox<[CloudSyncLogEvent]>([])
        let alwaysFailAttempts = LockedCounter()
        let midDrainFailAttempts = LockedCounter()
        let audioUploads = LockedCounter()
        let injectedMidQueue = LockedBox(false)

        await transportA.setSaveMeetingHook { outgoing in
            if outgoing.metadata.noteID == alwaysFailNoteID {
                alwaysFailAttempts.increment()
                throw CloudSyncTransportError(domain: "ck", code: CKError.invalidArguments.rawValue, category: .other)
            }
            if outgoing.metadata.noteID == midDrainFailNoteID {
                midDrainFailAttempts.increment()
                throw CloudSyncTransportError(domain: "ck", code: CKError.invalidArguments.rawValue, category: .other)
            }
        }

        await transportA.setSaveAudioHook { _ in
            audioUploads.increment()
            if audioUploads.value == 1, !injectedMidQueue.value {
                injectedMidQueue.mutate { $0 = true }
                // Insert newer failing meeting + older healthy meeting so the drain hits the failing one first.
                try await macA.db.saveSyncMeeting(SyncMeetingRecord(
                    noteID: midDrainFailNoteID,
                    accountHash: FakeCloudTransport.defaultAccountHash,
                    origin: .own,
                    revision: 0,
                    writer: "",
                    baseRevision: nil,
                    baseWriter: nil,
                    contentSHA256: "",
                    format: 1,
                    minReader: 1,
                    stage: .pending,
                    deletedAt: nil,
                    lastAccepted: nil,
                    sortTime: AppDatabase.timestamp(start.addingTimeInterval(360)),
                    updatedAt: AppDatabase.timestamp(start),
                    audioRefs: []
                ))
                try await macA.db.saveSyncMeeting(SyncMeetingRecord(
                    noteID: midDrainGoodNoteID,
                    accountHash: FakeCloudTransport.defaultAccountHash,
                    origin: .own,
                    revision: 0,
                    writer: "",
                    baseRevision: nil,
                    baseWriter: nil,
                    contentSHA256: "",
                    format: 1,
                    minReader: 1,
                    stage: .pending,
                    deletedAt: nil,
                    lastAccepted: nil,
                    sortTime: AppDatabase.timestamp(start.addingTimeInterval(300)),
                    updatedAt: AppDatabase.timestamp(start),
                    audioRefs: []
                ))
            }
        }

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            availableDiskBytes: { _ in 10_000_000_000 },
            now: { clock.value },
            log: { event in logsA.mutate { $0.append(event) } }
        )
        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()

        // Both pre-queued audio meetings uploaded all their audio tracks and reached `.synced`.
        for noteID in audioNotes {
            XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .synced,
                           "Healthy audio upload must complete despite a permanently failing text meeting")
            XCTAssertEqual(try macA.db.syncMeeting(noteID)?.audioRefs.count, 2)
        }

        // Healthy meeting queued behind the mid-drain failing meeting also uploaded its text and audio.
        XCTAssertEqual(try macA.db.syncMeeting(midDrainGoodNoteID)?.stage, .synced,
                       "Drain must continue to the next ready meeting after a per-meeting failure")

        // Received meeting's audio downloaded cleanly in both channels.
        XCTAssertNotNil(try macA.db.note(remoteNoteID))
        for ch in [Channel.mic, .remote] {
            let state = try await macA.store.packedAudio(for: remoteRecID, channel: ch)?.state
            XCTAssertEqual(state, .ready, "Received meeting audio must download despite a failing own text meeting")
        }

        // Failing meetings remain `.pending` for future passes and were NOT retried after every track.
        XCTAssertEqual(try macA.db.syncMeeting(alwaysFailNoteID)?.stage, .pending)
        XCTAssertEqual(try macA.db.syncMeeting(midDrainFailNoteID)?.stage, .pending)
        XCTAssertLessThanOrEqual(midDrainFailAttempts.value, 2,
                                 "Failing drain item must not retry after every track within a pass")
        XCTAssertLessThanOrEqual(alwaysFailAttempts.value, 2,
                                 "Already-failed text meeting must not retry after every track within a pass")
        XCTAssertTrue(logsA.value.contains(where: { $0.kind == .uploadFailed && $0.errorCategory == .other }),
                      "Per-meeting drain failure must emit a classified .uploadFailed log")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testNestedDrainDuringTrimmedUploadUsesFreshRevisionAndQuotaDuringDownloadKeepsCooldown() async throws {
        let start = Date(timeIntervalSince1970: 1_798_670_000)
        let clock = LockedBox(start)
        let macA = try await makeClockedMac("nested-rev-a", clock: clock)
        let macB = try await makeClockedMac("nested-rev-b", clock: clock)
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            quotaRetrySeconds: 3600,
            now: { clock.value }
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            now: { clock.value }
        )

        // Sync meeting A (newer, will have audio edit) and meeting B (older, will have title edits).
        let (recA, noteA) = try await recordAndProcessTone(
            in: macA, title: "Meeting A", startedAt: start.addingTimeInterval(120), syncEligible: true, durationSeconds: 4
        )
        let (_, noteB) = try await recordAndProcessTone(
            in: macA, title: "Meeting B", startedAt: start, syncEligible: true, durationSeconds: 2
        )
        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(noteA)?.revision, 2)
        XCTAssertEqual(try macA.db.syncMeeting(noteB)?.revision, 2)

        // Prepare both pending edits before running one pass:
        // - Meeting A gets a continuation (changed audio -> performUploads runs uploadAudioForMeeting(A)).
        // - Meeting B gets a title edit (published inside nested drainReadyTextUploads after A's track 1).
        let contID = UUID()
        let contFrames = 2 * 24_000
        let contSamples = (0..<contFrames).map { i in Int16((sin(2.0 * .pi * 510.0 * Double(i) / 24_000.0) * 6_000.0).rounded()) }
        let writer = try await macA.store.createRecording(id: contID)
        _ = try await writer.accept(Array(contSamples[0..<24_000]), channel: .mic, startUS: 0)
        _ = try await writer.accept(Array(contSamples[0..<24_000]), channel: .remote, startUS: 0)
        _ = try await writer.accept(Array(contSamples[24_000..<48_000]), channel: .mic, startUS: 1 * sec)
        _ = try await writer.accept(Array(contSamples[24_000..<48_000]), channel: .remote, startUS: 1 * sec)
        _ = try await writer.close(endUS: 2 * sec)
        try await macA.store.appendRecording(contID, to: recA, at: 4 * sec)
        let secUS = sec
        let queue = ProcessingQueue(
            store: macA.store,
            transcribe: { track, _ in ([TimedWord(text: track.channel == .mic ? "Mic extra" : "Remote extra", span: Span(0, 2 * secUS)!)], 0) },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 2 * secUS)!)] },
            voiceNamingEnabled: false
        )
        try await queue.process(meeting: recA)
        _ = try await macA.db.markOwnSyncMeetingDirty(noteA)
        try macA.db.rename(noteB, to: "Meeting B Title v3")

        // While A's track 2 uploads (after B already uploaded Rev 3 in nested drain), Mac B receives Rev 3
        // and owner edits B again to v4. Outer performUploads must reload fresh B (Rev 3 -> Rev 4), never reuse Rev 3!
        let audioHookCount = LockedCounter()
        let secondEditApplied = LockedBox(false)
        await transportA.setSaveAudioHook { _ in
            audioHookCount.increment()
            if audioHookCount.value == 2, !secondEditApplied.value {
                secondEditApplied.mutate { $0 = true }
                await serviceB.syncNow()
                try macA.db.rename(noteB, to: "Meeting B Title v4")
            }
        }

        let savesBefore = await transportA.saveCalls.count
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        let bRevisions = await transportA.saveCalls.dropFirst(savesBefore)
            .filter { $0.metadata.noteID == noteB }
            .map(\.metadata.revision)
        XCTAssertEqual(bRevisions, [3, 4], "Outer performUploads must never re-upload B with stale revision 3")
        XCTAssertEqual(try macB.db.note(noteB)?.title, "Meeting B Title v4", "Receiver must accept B's v4 update")

        // Part 2: Quota error during interleaved text drain inside performAudioDownloads must preserve cooldown.
        await transportA.setSaveAudioHook(nil)
        let (_, peerNoteID) = try await recordAndProcessTone(
            in: macB, title: "Peer Audio Download", startedAt: start.addingTimeInterval(300), syncEligible: true, durationSeconds: 2
        )
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        XCTAssertEqual(try macB.db.syncMeeting(peerNoteID)?.stage, .synced)

        let (_, quotaNoteID) = try await recordAndProcessTone(
            in: macA, title: "Quota During Download", startedAt: start.addingTimeInterval(360), syncEligible: false, durationSeconds: 2
        )
        let injectedOnDownload = LockedBox(false)
        await transportA.setFetchAudioHook { _ in
            if !injectedOnDownload.value {
                injectedOnDownload.mutate { $0 = true }
                try await macA.db.saveSyncMeeting(SyncMeetingRecord(
                    noteID: quotaNoteID,
                    accountHash: FakeCloudTransport.defaultAccountHash,
                    origin: .own,
                    revision: 0,
                    writer: "",
                    baseRevision: nil,
                    baseWriter: nil,
                    contentSHA256: "",
                    format: 1,
                    minReader: 1,
                    stage: .pending,
                    deletedAt: nil,
                    lastAccepted: nil,
                    sortTime: AppDatabase.timestamp(start.addingTimeInterval(360)),
                    updatedAt: AppDatabase.timestamp(start),
                    audioRefs: []
                ))
            }
        }
        await transportA.setSaveMeetingHook { outgoing in
            if outgoing.metadata.noteID == quotaNoteID {
                throw CloudSyncTransportError(domain: "ck", code: CKError.quotaExceeded.rawValue, category: .quotaExceeded)
            }
        }

        await serviceA.syncNow(trigger: .poll)
        await serviceA.waitForIdle()
        let statusAfterQuota = await serviceA.currentStatus()
        XCTAssertEqual(statusAfterQuota.waitReason, CloudSyncStatus.storageFullMessage,
                       "Quota error inside performAudioDownloads must preserve 1-hour storage-full cooldown")
        XCTAssertEqual(try macA.db.syncMeeting(quotaNoteID)?.stage, .quotaWait)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }
}

// MARK: - Test Doubles

@MainActor private final class FakeCloudLoginController: LoginItemController {
    var status: LoginItemStatus = .disabled
    func setEnabled(_ enabled: Bool) async throws { status = enabled ? .enabled : .disabled }
}

private final class StubFeedPreferences: FeedPreferences {
    var firstLaunch = Date(timeIntervalSince1970: 1_798_500_000)
    var lastSync: Date?
    var lastFullScan: Date?
    var automaticSync = false
    var hasConnected = false
    var plaudEnabled: Bool? = false
    var unreadableRecordings: [StoredUnreadableRecording] = []
}

private struct StubPlaudSource: PlaudSource {
    func authentication() async throws -> PlaudAuthentication { .notSignedIn }
    func signIn() async throws {}
    func recordings(_ request: PlaudListRequest) async throws -> PlaudRecordingsPage {
        PlaudRecordingsPage(data: [], page: request.page, pageSize: request.pageSize)
    }
    func transcript(recordingID: String, cursor: String?, limit: Int) async throws -> PlaudTranscriptPage {
        PlaudTranscriptPage(total: 0, offset: 0, limit: limit, nextCursor: nil, segments: [])
    }
}

private actor TestCapture: MeetingCapture {
    private let writer: MeetingRecorder
    init(writer: MeetingRecorder) { self.writer = writer }
    func meter() -> RecordingMeter { .init(elapsedUS: 1_000_000, paused: false, level: 0.2, warning: nil) }
    func pause() {}
    func resume() {}
    func stop() async throws -> StoredRecording { try await writer.close(endUS: 1_000_000) }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
    func mutateDecrement() { lock.withLock { count -= 1 } }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ initial: T) { storage = initial }
    var value: T { lock.withLock { storage } }
    func mutate(_ block: (inout T) -> Void) { lock.withLock { block(&storage) } }
}

/// Shared in-memory server simulating a private CloudKit database with monotonic change tokens
/// plus direct `CKDatabase` storage for the `audio` zone (excluded from `fetchChanges`, U2).
actor FakeCloudServer {
    private struct Entry {
        let changeNumber: Int
        let record: CloudSyncIncomingRecord
    }

    struct StoredAudio: Equatable, Sendable {
        let recordName: String
        let metadata: CloudSyncAudioMetadata
        let data: Data
    }

    private var nextChange = 1
    private var entriesByKey: [String: Entry] = [:]
    private var audioByRecordName: [String: StoredAudio] = [:]

    func put(_ record: CloudSyncIncomingRecord) {
        let key = "\(record.zoneName):\(record.recordType):\(record.recordName)"
        entriesByKey[key] = Entry(changeNumber: nextChange, record: record)
        nextChange += 1
    }

    func clear() {
        entriesByKey.removeAll()
        nextChange += 1
    }

    func fetch(since cursor: Int) -> (records: [CloudSyncIncomingRecord], nextCursor: Int) {
        let changed = entriesByKey.values
            .filter { $0.changeNumber > cursor }
            .sorted { $0.changeNumber < $1.changeNumber }
            .map(\.record)
        return (changed, nextChange - 1)
    }

    func latestCursor() -> Int {
        nextChange - 1
    }

    func recordCount() -> Int {
        entriesByKey.count
    }

    func recordNames() -> Set<String> {
        Set(entriesByKey.values.map(\.record.recordName))
    }

    func itemRecords() -> [CloudSyncIncomingRecord] {
        entriesByKey.values
            .filter { $0.record.recordType == CloudSyncSchema.itemRecordType }
            .sorted { $0.changeNumber < $1.changeNumber }
            .map(\.record)
    }

    func itemRecord(named recordName: String) -> CloudSyncIncomingRecord? {
        entriesByKey["\(CloudSyncZones.contentZoneName):\(CloudSyncSchema.itemRecordType):\(recordName)"]?.record
    }

    enum PutItemOutcome: Sendable {
        case saved(Data)
        case conflict(CloudSyncIncomingRecord)
        case unknownItem
    }

    /// CloudKit-accurate optimistic concurrency save for `Item` records (U1, U3):
    /// rejects inserts or stale change-tags with `.conflict(current)`, rejects missing records
    /// when a cached `serverRecordArchive` is supplied with `.unknownItem`, and enforces the 200 KB inline/asset split.
    func conditionalPutItem(
        _ outgoing: CloudSyncOutgoingItem,
        omitAssetOnConflict: Bool = false
    ) -> PutItemOutcome {
        let key = "\(CloudSyncZones.contentZoneName):\(CloudSyncSchema.itemRecordType):\(outgoing.metadata.recordName)"
        if let existing = entriesByKey[key]?.record {
            guard let supplied = outgoing.serverRecordArchive,
                  supplied == existing.serverRecordArchive else {
                if omitAssetOnConflict, let existingItem = existing.item, existingItem.hasContentAsset {
                    let stripped = CloudSyncIncomingRecord(
                        recordName: existing.recordName,
                        recordType: existing.recordType,
                        zoneName: existing.zoneName,
                        item: CloudSyncIncomingItem(
                            metadata: existingItem.metadata,
                            inlinePayload: nil,
                            assetPayload: nil,
                            hasContentAsset: true
                        ),
                        serverRecordArchive: existing.serverRecordArchive
                    )
                    return .conflict(stripped)
                }
                return .conflict(existing)
            }
        } else if outgoing.serverRecordArchive != nil {
            return .unknownItem
        }

        let newArchive = Data("item-etag:\(outgoing.metadata.recordName):\(nextChange)".utf8)
        let isInline = outgoing.payloadData.count <= CloudSyncSchema.itemInlinePayloadLimit
        let storedMeta = SyncItemMetadata(
            recordName: outgoing.metadata.recordName,
            format: outgoing.metadata.format,
            minReader: outgoing.metadata.minReader,
            revision: outgoing.metadata.revision,
            writer: outgoing.metadata.writer,
            baseRevision: outgoing.metadata.baseRevision,
            baseWriter: outgoing.metadata.baseWriter,
            deletedAt: outgoing.metadata.deletedAt,
            kind: outgoing.metadata.kind,
            contentSHA256: isInline ? nil : CloudSyncSchema.sha256Hex(outgoing.payloadData)
        )
        let incomingItem = CloudSyncIncomingItem(
            metadata: storedMeta,
            inlinePayload: isInline ? outgoing.payloadData : nil,
            assetPayload: isInline ? nil : outgoing.payloadData,
            hasContentAsset: !isInline
        )
        let incoming = CloudSyncIncomingRecord(
            recordName: outgoing.metadata.recordName,
            recordType: CloudSyncSchema.itemRecordType,
            zoneName: CloudSyncZones.contentZoneName,
            item: incomingItem,
            serverRecordArchive: newArchive
        )
        entriesByKey[key] = Entry(changeNumber: nextChange, record: incoming)
        nextChange += 1
        return .saved(newArchive)
    }

    func corruptItemAssetBytes(recordName: String, transform: @Sendable (Data) -> Data) {
        let key = "\(CloudSyncZones.contentZoneName):\(CloudSyncSchema.itemRecordType):\(recordName)"
        guard let existing = entriesByKey[key],
              let item = existing.record.item,
              let asset = item.assetPayload else { return }
        let corrupted = CloudSyncIncomingRecord(
            recordName: existing.record.recordName,
            recordType: existing.record.recordType,
            zoneName: existing.record.zoneName,
            item: CloudSyncIncomingItem(
                metadata: item.metadata,
                inlinePayload: nil,
                assetPayload: transform(asset),
                hasContentAsset: true
            ),
            serverRecordArchive: existing.record.serverRecordArchive
        )
        entriesByKey[key] = Entry(changeNumber: existing.changeNumber, record: corrupted)
    }

    func putAudio(recordName: String, metadata: CloudSyncAudioMetadata, data: Data) {
        audioByRecordName[recordName] = StoredAudio(recordName: recordName, metadata: metadata, data: data)
    }

    func getAudio(recordName: String) -> StoredAudio? {
        audioByRecordName[recordName]
    }

    func deleteAudio(recordName: String) -> Bool {
        audioByRecordName.removeValue(forKey: recordName) != nil
    }

    func audioRecordNames() -> Set<String> {
        Set(audioByRecordName.keys)
    }

    func audioCount() -> Int {
        audioByRecordName.count
    }

    func clearAllAudio() {
        audioByRecordName.removeAll()
    }

    func corruptAudioBytes(recordName: String, transform: @Sendable (Data) -> Data) {
        guard let existing = audioByRecordName[recordName] else { return }
        audioByRecordName[recordName] = StoredAudio(
            recordName: existing.recordName,
            metadata: existing.metadata,
            data: transform(existing.data)
        )
    }
}

actor FakeCloudTransport: CloudSyncTransport {
    static let defaultAccountHash = CloudSyncAccountIdentity.hash(recordName: "_default-test-account")

    private var server: FakeCloudServer
    nonisolated let initialServer: FakeCloudServer
    private let clientID: String
    private var accountState: CloudSyncAccountState
    private var accountEventHandler: (@Sendable (CloudSyncAccountEvent) -> Void)?
    private var committedCursor = 0
    /// Mirrors `CKSyncEngine`'s in-memory change token, which advances during `fetchChanges`
    /// and only resets to `committedCursor` on `rollbackFetchState()` or when an uncommitted fetch is detected.
    private var engineCursor = 0
    private var hasUncommittedFetch = false
    private var rollbackDelay: Duration?
    private var queuedAccountErrors: [CloudSyncTransportError] = []
    private var queuedFetchErrors: [CloudSyncTransportError] = []
    private var queuedSaveErrors: [CloudSyncTransportError] = []
    private var queuedEnsureZoneErrors: [CloudSyncTransportError] = []
    private var queuedConflict: CloudSyncIncomingRecord?
    private var fetchHook: (@Sendable () async throws -> Void)?
    private var currentAccountHook: (@Sendable () async throws -> Void)?
    private var ensureZonesHook: (@Sendable () async throws -> Void)?
    private var queuedSaveAudioErrors: [CloudSyncTransportError] = []
    private var queuedFetchAudioErrors: [CloudSyncTransportError] = []
    private var queuedDeleteAudioErrors: [CloudSyncTransportError] = []
    private var corruptNextAudioFetch: (@Sendable (Data) -> Data)?
    private var corruptAllAudioFetches: (@Sendable (Data) -> Data)?
    private var saveMeetingHook: (@Sendable (CloudSyncOutgoingMeeting) async throws -> Void)?
    private var saveItemHook: (@Sendable (CloudSyncOutgoingItem) async throws -> Void)?
    private var fetchItemHook: (@Sendable (String) async throws -> Void)?
    private var queuedSaveItemErrors: [CloudSyncTransportError] = []
    private var loseNextItemSaveResponses = 0
    private var omitItemAssetOnConflict = false
    private var saveAudioHook: (@Sendable (String) async throws -> Void)?
    private var fetchAudioHook: (@Sendable (String) async throws -> Void)?

    private(set) var currentAccountCalls = 0
    private(set) var ensureZoneCalls = 0
    private(set) var fetchCalls: [Bool] = []
    private(set) var saveCalls: [CloudSyncOutgoingMeeting] = []
    private(set) var saveItemCalls: [CloudSyncOutgoingItem] = []
    private(set) var fetchItemCalls: [String] = []
    private(set) var saveAudioCalls: [String] = []
    private(set) var fetchAudioCalls: [String] = []
    private(set) var deleteAudioCalls: [String] = []
    private(set) var commitCalls = 0
    private(set) var rollbackCalls = 0
    private(set) var resetCalls = 0

    init(
        server: FakeCloudServer,
        clientID: String,
        accountState: CloudSyncAccountState = .available(accountHash: FakeCloudTransport.defaultAccountHash)
    ) {
        self.server = server
        self.initialServer = server
        self.clientID = clientID
        self.accountState = accountState
    }

    func setAccountState(_ newState: CloudSyncAccountState, server newServer: FakeCloudServer? = nil) {
        accountState = newState
        if let newServer {
            server = newServer
        }
    }

    func emitAccountEvent(_ event: CloudSyncAccountEvent) {
        accountEventHandler?(event)
    }

    func setRollbackDelay(_ delay: Duration?) {
        rollbackDelay = delay
    }

    func setFetchHook(_ hook: (@Sendable () async throws -> Void)?) {
        fetchHook = hook
    }

    func setCurrentAccountHook(_ hook: (@Sendable () async throws -> Void)?) {
        currentAccountHook = hook
    }

    func setEnsureZonesHook(_ hook: (@Sendable () async throws -> Void)?) {
        ensureZonesHook = hook
    }

    func queueAccountErrors(_ errors: [CloudSyncTransportError]) {
        queuedAccountErrors.append(contentsOf: errors)
    }

    func queueFetchErrors(_ errors: [CloudSyncTransportError]) {
        queuedFetchErrors.append(contentsOf: errors)
    }

    func queueSaveErrors(_ errors: [CloudSyncTransportError]) {
        queuedSaveErrors.append(contentsOf: errors)
    }

    func queueEnsureZoneErrors(_ errors: [CloudSyncTransportError]) {
        queuedEnsureZoneErrors.append(contentsOf: errors)
    }

    func queueSaveConflict(_ record: CloudSyncIncomingRecord) {
        queuedConflict = record
    }

    func queueSaveAudioErrors(_ errors: [CloudSyncTransportError]) {
        queuedSaveAudioErrors.append(contentsOf: errors)
    }

    func queueFetchAudioErrors(_ errors: [CloudSyncTransportError]) {
        queuedFetchAudioErrors.append(contentsOf: errors)
    }

    func queueDeleteAudioErrors(_ errors: [CloudSyncTransportError]) {
        queuedDeleteAudioErrors.append(contentsOf: errors)
    }

    func setCorruptNextAudioFetch(_ transform: (@Sendable (Data) -> Data)?) {
        corruptNextAudioFetch = transform
    }

    func setCorruptAllAudioFetches(_ transform: (@Sendable (Data) -> Data)?) {
        corruptAllAudioFetches = transform
    }

    func setSaveMeetingHook(_ hook: (@Sendable (CloudSyncOutgoingMeeting) async throws -> Void)?) {
        saveMeetingHook = hook
    }

    func setSaveItemHook(_ hook: (@Sendable (CloudSyncOutgoingItem) async throws -> Void)?) {
        saveItemHook = hook
    }

    func setFetchItemHook(_ hook: (@Sendable (String) async throws -> Void)?) {
        fetchItemHook = hook
    }

    func queueSaveItemErrors(_ errors: [CloudSyncTransportError]) {
        queuedSaveItemErrors.append(contentsOf: errors)
    }

    func loseNextItemSaveResponse(count: Int = 1) {
        loseNextItemSaveResponses += count
    }

    func setOmitItemAssetOnConflict(_ omit: Bool) {
        omitItemAssetOnConflict = omit
    }

    func setSaveAudioHook(_ hook: (@Sendable (String) async throws -> Void)?) {
        saveAudioHook = hook
    }

    func setFetchAudioHook(_ hook: (@Sendable (String) async throws -> Void)?) {
        fetchAudioHook = hook
    }

    func seedCursorToLatest() async {
        let latest = await server.latestCursor()
        committedCursor = latest
        engineCursor = latest
    }

    func currentAccount() async throws -> CloudSyncAccountState {
        try Task.checkCancellation()
        currentAccountCalls += 1
        if let hook = currentAccountHook {
            try await hook()
        }
        try Task.checkCancellation()
        if !queuedAccountErrors.isEmpty {
            throw queuedAccountErrors.removeFirst()
        }
        return accountState
    }

    func setAccountEventHandler(_ handler: (@Sendable (CloudSyncAccountEvent) -> Void)?) async {
        accountEventHandler = handler
    }

    func ensureZones() async throws {
        try Task.checkCancellation()
        ensureZoneCalls += 1
        if let hook = ensureZonesHook {
            try await hook()
        }
        try Task.checkCancellation()
        if !queuedEnsureZoneErrors.isEmpty {
            throw queuedEnsureZoneErrors.removeFirst()
        }
    }

    func fetchChanges(resetState: Bool) async throws -> CloudSyncFetchBatch {
        try Task.checkCancellation()
        if hasUncommittedFetch {
            await rollbackFetchState()
        }
        fetchCalls.append(resetState)
        if let hook = fetchHook {
            fetchHook = nil
            try await hook()
        }
        if !queuedFetchErrors.isEmpty {
            throw queuedFetchErrors.removeFirst()
        }
        if resetState {
            engineCursor = 0
        }
        let result = await server.fetch(since: engineCursor)
        engineCursor = result.nextCursor
        hasUncommittedFetch = true
        let token = Data("cursor:\(clientID):\(engineCursor)".utf8)
        return CloudSyncFetchBatch(records: result.records, stateSerialization: token)
    }

    func commitFetchState(_ stateSerialization: Data?) async {
        commitCalls += 1
        hasUncommittedFetch = false
        committedCursor = engineCursor
    }

    func rollbackFetchState() async {
        if let rollbackDelay {
            try? await Task.sleep(for: rollbackDelay)
        }
        rollbackCalls += 1
        hasUncommittedFetch = false
        engineCursor = committedCursor
    }

    func saveMeeting(_ outgoing: CloudSyncOutgoingMeeting) async throws -> CloudSyncSaveResult {
        try Task.checkCancellation()
        let targetServer = server
        saveCalls.append(outgoing)
        if let hook = saveMeetingHook {
            try await hook(outgoing)
        }
        if !queuedSaveErrors.isEmpty {
            throw queuedSaveErrors.removeFirst()
        }
        if let conflict = queuedConflict {
            queuedConflict = nil
            return .conflict(serverRecord: conflict, stateSerialization: Data("cursor:\(clientID):\(committedCursor)".utf8))
        }
        let incoming = CloudSyncIncomingRecord(
            recordName: outgoing.metadata.noteID.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName,
            metadata: outgoing.metadata,
            compressedContent: outgoing.compressedContent,
            serverRecordArchive: outgoing.serverRecordArchive
        )
        await targetServer.put(incoming)
        return .saved(serverRecordArchive: outgoing.serverRecordArchive, stateSerialization: Data("cursor:\(clientID):\(committedCursor)".utf8))
    }

    func saveItem(_ outgoing: CloudSyncOutgoingItem) async throws -> CloudSyncSaveResult {
        try Task.checkCancellation()
        let targetServer = server
        saveItemCalls.append(outgoing)
        if let hook = saveItemHook {
            try await hook(outgoing)
        }
        if !queuedSaveItemErrors.isEmpty {
            throw queuedSaveItemErrors.removeFirst()
        }
        let outcome = await targetServer.conditionalPutItem(outgoing, omitAssetOnConflict: omitItemAssetOnConflict)
        let savedArchive: Data
        switch outcome {
        case .conflict(let conflict):
            return .conflict(
                serverRecord: conflict,
                stateSerialization: Data("cursor:\(clientID):\(committedCursor)".utf8)
            )
        case .unknownItem:
            throw CloudSyncTransportError(
                domain: "ck",
                code: CKError.unknownItem.rawValue,
                category: .unknownItem
            )
        case .saved(let archive):
            savedArchive = archive
        }
        if loseNextItemSaveResponses > 0 {
            loseNextItemSaveResponses -= 1
            throw CloudSyncTransportError(
                domain: "ck",
                code: CKError.serverResponseLost.rawValue,
                category: .networkTransient,
                retryAfterSeconds: 0.05
            )
        }
        return .saved(
            serverRecordArchive: savedArchive,
            stateSerialization: Data("cursor:\(clientID):\(committedCursor)".utf8)
        )
    }

    func fetchItem(recordName: String) async throws -> CloudSyncIncomingRecord? {
        try Task.checkCancellation()
        fetchItemCalls.append(recordName)
        if let hook = fetchItemHook {
            try await hook(recordName)
        }
        return await server.itemRecord(named: recordName)
    }

    func saveAudio(recordName: String, metadata: CloudSyncAudioMetadata, fileURL: URL) async throws {
        try Task.checkCancellation()
        saveAudioCalls.append(recordName)
        if let hook = saveAudioHook {
            try await hook(recordName)
        }
        if !queuedSaveAudioErrors.isEmpty {
            throw queuedSaveAudioErrors.removeFirst()
        }
        let data = try Data(contentsOf: fileURL)
        await server.putAudio(recordName: recordName, metadata: metadata, data: data)
    }

    func fetchAudio(recordName: String) async throws -> CloudSyncDownloadedAudio {
        try Task.checkCancellation()
        fetchAudioCalls.append(recordName)
        if let hook = fetchAudioHook {
            try await hook(recordName)
        }
        if !queuedFetchAudioErrors.isEmpty {
            throw queuedFetchAudioErrors.removeFirst()
        }
        guard let stored = await server.getAudio(recordName: recordName) else {
            throw CloudSyncTransportError(domain: "ck", code: CKError.unknownItem.rawValue, category: .unknownItem)
        }
        var payload = stored.data
        if let transform = corruptNextAudioFetch {
            corruptNextAudioFetch = nil
            payload = transform(payload)
        } else if let transform = corruptAllAudioFetches {
            payload = transform(payload)
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appending(path: ".fake-cloud-audio-\(UUID().uuidString).tmp.m4a")
        try payload.write(to: tempURL, options: .atomic)
        return CloudSyncDownloadedAudio(metadata: stored.metadata, fileURL: tempURL)
    }

    func deleteAudio(recordName: String) async throws {
        try Task.checkCancellation()
        deleteAudioCalls.append(recordName)
        if !queuedDeleteAudioErrors.isEmpty {
            throw queuedDeleteAudioErrors.removeFirst()
        }
        _ = await server.deleteAudio(recordName: recordName)
    }

    func resetState() async {
        resetCalls += 1
        hasUncommittedFetch = false
        committedCursor = 0
        engineCursor = 0
    }
}
