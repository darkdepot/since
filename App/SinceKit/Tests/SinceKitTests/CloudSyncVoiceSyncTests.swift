import CryptoKit
import Foundation
import GRDB
import XCTest
import SinceCore
@testable import SinceAnalysis
@testable import SinceMeetings
@testable import SinceKit

@MainActor final class CloudSyncVoiceSyncTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: "cloud-voice-sync-\(UUID().uuidString)")
    private nonisolated static let secValue: Int64 = 1_000_000
    private nonisolated static let loudnessLevelValues: [Int16] = [2_000, 6_000, 10_000, 14_000]
    private let sec: Int64 = 1_000_000
    private let loudnessLevels: [Int16] = [2_000, 6_000, 10_000, 14_000]

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private struct MacRig: Sendable {
        let dir: URL
        let db: AppDatabase
        let store: MeetingStore

        func close() async throws {
            try await store.close()
        }
    }

    private func makeMac(_ name: String) async throws -> MacRig {
        let dir = root.appending(path: name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase(url: dir.appending(path: "since.sqlite"))
        let store = try await MeetingStore.open(in: EngineDirectory(root: dir.appending(path: "Recordings")))
        return MacRig(dir: dir, db: db, store: store)
    }

    private func makeEmbedder() -> @Sendable ([Int16]) throws -> [Float]? {
        let levels = loudnessLevels
        return { samples in
            guard !samples.isEmpty else { return nil }
            let mean = samples.reduce(0) { $0 + abs(Int($1)) } / samples.count
            let index = levels.indices.min { abs(Int(levels[$0]) - mean) < abs(Int(levels[$1]) - mean) }!
            var vector = [Float](repeating: 0, count: levels.count)
            vector[index] = 1
            return VoiceMatching.normalized(vector)
        }
    }

    private struct VoiceLine {
        let voice: Int?
        let startSec: Int64
        let endSec: Int64
        let text: String
        let levelIndex: Int

        init(voice: Int?, startSec: Int64, endSec: Int64, text: String, levelIndex: Int = 0) {
            self.voice = voice
            self.startSec = startSec
            self.endSec = endSec
            self.text = text
            self.levelIndex = levelIndex
        }
    }

    private nonisolated func recordAndProcess(
        in rig: MacRig,
        recordingID: UUID = UUID(),
        startedAt: Date = Date(timeIntervalSince1970: 1_798_538_400),
        syncEligible: Bool = true,
        embed: (@Sendable ([Int16]) throws -> [Float]?)? = nil,
        voiceNamingEnabled: Bool = false,
        lines: [VoiceLine]
    ) async throws -> (recordingID: UUID, noteID: UUID, key: ReviewKey) {
        let sec = Self.secValue
        let loudnessLevels = Self.loudnessLevelValues
        let durationSec = (lines.map(\.endSec).max() ?? 16) + 2
        let durationUS = durationSec * sec
        let totalFrames = Int(durationUS * 3 / 125)
        var remote = [Int16](repeating: 0, count: totalFrames)
        for line in lines where line.voice != nil {
            let level = loudnessLevels[line.levelIndex]
            let lo = Int((line.startSec * sec) * 3 / 125)
            let hi = min(totalFrames, Int((line.endSec * sec) * 3 / 125))
            for frame in lo..<hi {
                remote[frame] = frame.isMultiple(of: 2) ? level : -level
            }
        }
        let mic = [Int16](repeating: 50, count: totalFrames)
        let writer = try await rig.store.createRecording(id: recordingID)
        var frame = 0
        while frame < totalFrames {
            let count = min(24_000, totalFrames - frame)
            let startUS = Int64(frame) * 125 / 3
            _ = try await writer.accept(Array(mic[frame..<frame + count]), channel: .mic, startUS: startUS)
            _ = try await writer.accept(Array(remote[frame..<frame + count]), channel: .remote, startUS: startUS)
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
            embedVoice: embed,
            voiceNamingEnabled: voiceNamingEnabled
        )
        try await queue.process(meeting: recordingID)
        let run = try await rig.store.analysisRun(for: recordingID)

        try await rig.db.beginRecording(
            recordingID,
            for: nil,
            at: startedAt,
            callApp: "Zoom",
            syncEligible: syncEligible,
            syncAccountHash: syncEligible ? FakeCloudTransport.defaultAccountHash : nil
        )
        try await rig.db.attachRecording(recordingID)
        try await refreshTranscript(in: rig, recordingID: recordingID)
        return (recordingID, RecordingNote.id(recordingID), run.key)
    }

    private nonisolated func refreshTranscript(in rig: MacRig, recordingID: UUID) async throws {
        let run = try await rig.store.analysisRun(for: recordingID)
        let review = try await rig.store.review(run.key)
        let people = try await rig.db.writer.read { try AppDatabase.recordingPeople($0) }
        let transcript = try await RecordingTranscript(review: review, names: people.names, showVoiceNames: true).text()
        let seconds = Int((review.meeting.turns.map(\.span.endUS).max() ?? 0) / Self.secValue)
        try await rig.db.updateRecording(recordingID, status: .ready, seconds: max(1, seconds), text: transcript)
    }

    // MARK: - AC1 + AC3 + AC4 + U9 (minReader): Two-Mac CloudSync with fingerprints & received edits

    func testTwoMacCloudSyncTransfersFingerprintsRaisesMinReaderOnReceivedEditAndRecognizesWithoutAudio() async throws {
        let macA = try await makeMac("two-mac-a")
        let macB = try await makeMac("two-mac-b")
        let macK1 = try await makeMac("two-mac-k1")
        defer {
            Task {
                try? await macA.close()
                try? await macB.close()
                try? await macK1.close()
            }
        }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let transportK1 = FakeCloudTransport(server: server, clientID: "mac-k1")
        let embed = makeEmbedder()

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            // Force 0 available disk bytes so Mac B never downloads audio for received meeting.
            availableDiskBytes: { _ in 0 }
        )

        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            embed: embed,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Начали"),
                .init(voice: 1, startSec: 3, endSec: 20, text: "Реплика Аглаи", levelIndex: 0),
                .init(voice: 2, startSec: 22, endSec: 38, text: "Реплика Бориса", levelIndex: 1),
            ]
        )
        let aglaya = try macA.db.createSpeaker(named: "Аглая Тест")
        try await macA.store.assign(.new(aglaya.displayName), to: .group(1), in: key,
                                    externalID: aglaya.id.uuidString, editedAt: 100, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)
        let queueA = ProcessingQueue(store: macA.store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
        try await queueA.syncVoiceFingerprints()

        // Mac A uploads origin meeting: minReader must stay 1 (legacy K1 readers can still read it).
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        let aSaves = await transportA.saveCalls
        let originSave = try XCTUnwrap(aSaves.last)
        XCTAssertEqual(originSave.metadata.format, SyncMeetingFormat.current)
        XCTAssertEqual(originSave.metadata.minReader, SyncMeetingFormat.legacy)

        // Mac B fetches the meeting with ZERO audio files downloaded.
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        XCTAssertNotNil(try macB.db.note(noteID))
        let memA = try await macA.store.voiceMemory()
        let memB = try await macB.store.voiceMemory()
        XCTAssertEqual(memB[aglaya.id.uuidString], memA[aglaya.id.uuidString])

        // AC1: Mac B automatically recognizes Aglaya in a brand-new recording without re-labeling!
        let (_, _, newKeyB) = try await recordAndProcess(
            in: macB,
            startedAt: Date(timeIntervalSince1970: 1_798_542_000),
            syncEligible: false,
            embed: embed,
            voiceNamingEnabled: true,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Новый звонок"),
                .init(voice: 1, startSec: 3, endSec: 20, text: "Снова Аглая", levelIndex: 0),
            ]
        )
        let newReviewB = try await macB.store.review(newKeyB)
        XCTAssertEqual(newReviewB.voiceNames[1], aglaya.id.uuidString)

        // Mac B (non-origin) edits Voice 2 -> Boris and syncs back.
        let boris = try macB.db.createSpeaker(named: "Борис Тест")
        try await macB.store.assign(.new(boris.displayName), to: .group(2), in: key,
                                    externalID: boris.id.uuidString, editedAt: 200, writer: "mac-b")
        try await refreshTranscript(in: macB, recordingID: recID)
        try await macB.db.markSyncMeetingDirty(noteID, includeReceived: true)
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        // U9: Non-origin edit MUST raise minReader to 2, preserve origin audio refs, and never upload audio.
        let bSaves = await transportB.saveCalls
        let receivedSave = try XCTUnwrap(bSaves.last)
        XCTAssertEqual(receivedSave.metadata.minReader, SyncMeetingFormat.receivedEditMinReader)
        XCTAssertEqual(receivedSave.metadata.audio, originSave.metadata.audio)
        let bAudioUploads = await transportB.saveAudioCalls.count
        XCTAssertEqual(bAudioUploads, 0)

        // K1 reader (supportedFormat: 1) MUST refuse minReader == 2 with "Update Since".
        let serviceK1 = CloudSyncService(
            database: macK1.db,
            recordingStore: { macK1.store },
            transportFactory: { transportK1 },
            pollInterval: .seconds(3600),
            supportedFormat: 1
        )
        await serviceK1.setEnabled(true)
        await serviceK1.waitForIdle()
        XCTAssertNil(try macK1.db.note(noteID))
        let k1WaitReason = await serviceK1.currentStatus().waitReason
        XCTAssertEqual(k1WaitReason, CloudSyncStatus.updateRequiredMessage)
        await serviceK1.setEnabled(false)

        // Mac A fetches Mac B's edit -> BOTH voices present on Mac A, AND Voice 1's fingerprint intact!
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        let reviewA = try await macA.store.review(key)
        XCTAssertEqual(reviewA.groupNames[1]?.externalID, aglaya.id.uuidString)
        XCTAssertEqual(reviewA.groupNames[2]?.externalID, boris.id.uuidString)
        let memAAfter = try await macA.store.voiceMemory()
        XCTAssertEqual(memAAfter[aglaya.id.uuidString], memA[aglaya.id.uuidString])

        // Steady state: extra syncNow() passes perform zero new uploads on both Macs.
        let savesABefore = await transportA.saveCalls.count
        let savesBBefore = await transportB.saveCalls.count
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        let savesAAfter = await transportA.saveCalls.count
        let savesBAfter = await transportB.saveCalls.count
        XCTAssertEqual(savesAAfter, savesABefore)
        XCTAssertEqual(savesBAfter, savesBBefore)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - Simultaneous edit conflict merges server record before rebasing

    func testSimultaneousTwoMacConflictMergesBothVoicesAndResolvesSameVoiceLWW() async throws {
        let macA = try await makeMac("conflict-a")
        let macB = try await makeMac("conflict-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            retryBaseSeconds: 0.02,
            retryMaxSeconds: 0.05,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Старт"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Первый голос", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "Второй голос", levelIndex: 1),
                .init(voice: 3, startSec: 13, endSec: 16, text: "Третий голос", levelIndex: 2),
            ]
        )

        // Initial sync A -> B.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Concurrent edits on both Macs before syncing:
        let aglaya = try macA.db.createSpeaker(named: "Аглая")
        let oldVera = try macA.db.createSpeaker(named: "Вера Старая")
        try await macA.store.assign(.new(aglaya.displayName), to: .group(1), in: key,
                                    externalID: aglaya.id.uuidString, editedAt: 200, writer: "mac-a")
        try await macA.store.assign(.new(oldVera.displayName), to: .group(3), in: key,
                                    externalID: oldVera.id.uuidString, editedAt: 300, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)
        try await macA.db.markSyncMeetingDirty(noteID, includeReceived: true)

        let boris = try macB.db.createSpeaker(named: "Борис")
        let newVera = try macB.db.createSpeaker(named: "Вера Новая")
        try await macB.store.assign(.new(boris.displayName), to: .group(2), in: key,
                                    externalID: boris.id.uuidString, editedAt: 205, writer: "mac-b")
        try await macB.store.assign(.new(newVera.displayName), to: .group(3), in: key,
                                    externalID: newVera.id.uuidString, editedAt: 500, writer: "mac-b")
        try await refreshTranscript(in: macB, recordingID: recID)
        try await macB.db.markSyncMeetingDirty(noteID, includeReceived: true)

        // Mac A pushes first.
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Queue Mac A's server record as a CloudKit `serverRecordChanged` conflict when Mac B saves!
        let serverRecords = await server.fetch(since: 0).records
        let latestOnServer = try XCTUnwrap(serverRecords.last(where: { $0.recordName == noteID.uuidString }))
        await transportB.queueSaveConflict(latestOnServer)

        // Trigger upload-only pass on Mac B (`recordingBecameReady` skips fetch) so Mac B hits `.conflict` directly.
        await serviceB.recordingBecameReady(noteID: noteID)
        await serviceB.waitForIdle()

        // Mac A fetches Mac B's merged revision.
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        for rig in [macA, macB] {
            let rev = try await rig.store.review(key)
            XCTAssertEqual(rev.groupNames[1]?.externalID, aglaya.id.uuidString)
            XCTAssertEqual(rev.groupNames[2]?.externalID, boris.id.uuidString)
            XCTAssertEqual(rev.groupNames[3]?.externalID, newVera.id.uuidString)
            let note = try XCTUnwrap(try rig.db.note(noteID))
            XCTAssertTrue(note.transcript.contains("Аглая"))
            XCTAssertTrue(note.transcript.contains("Борис"))
            XCTAssertTrue(note.transcript.contains("Вера Новая"))
            XCTAssertFalse(note.transcript.contains("Вера Старая"))
        }

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - U15: Kill switch disabled hides received-meeting uploads

    func testKillSwitchDisabledNeverUploadsReceivedEditsAndKeepsLegacyMinReader() async throws {
        XCTAssertFalse(ItemSync.enabled, "ItemSync.enabled must remain false until T11")

        let macA = try await makeMac("u15-a")
        let macB = try await makeMac("u15-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        // Default initializers (receivedMeetingEditsEnabled == ItemSync.enabled == false).
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            availableDiskBytes: { _ in 0 }
        )

        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Привет"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Ответ", levelIndex: 0),
            ]
        )

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Edit received meeting on Mac B while ItemSync.enabled == false.
        let boris = try macB.db.createSpeaker(named: "Борис Локальный")
        try await macB.store.assign(.new(boris.displayName), to: .group(1), in: key, externalID: boris.id.uuidString)
        try await refreshTranscript(in: macB, recordingID: recID)
        try await macB.db.markSyncMeetingDirty(noteID)
        await serviceB.recordingBecameReady(noteID: noteID)
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        let bSaves = await transportB.saveCalls.count
        XCTAssertEqual(bSaves, 0, "Received meeting edits must never upload while ItemSync.enabled is false")
        let serverRecords = await server.fetch(since: 0).records
        let serverLatest = try XCTUnwrap(serverRecords.last(where: { $0.recordName == noteID.uuidString }))
        XCTAssertEqual(serverLatest.metadata?.minReader, SyncMeetingFormat.legacy)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - ProcessingScheduler.onVoiceFingerprintsSaved marks meeting dirty and uploads fingerprint

    func testVoiceFingerprintSavedCallbackTriggersUploadAndDeliversFingerprintToPeer() async throws {
        let macA = try await makeMac("fp-cb-a")
        let macB = try await makeMac("fp-cb-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let embed = makeEmbedder()

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            retryBaseSeconds: 0.02,
            retryMaxSeconds: 0.05,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Привет"),
                .init(voice: 1, startSec: 3, endSec: 20, text: "Длинная реплика Аглаи", levelIndex: 0),
            ]
        )
        let aglaya = try macA.db.createSpeaker(named: "Аглая Колбэк")
        try await macA.store.assign(.new(aglaya.displayName), to: .group(1), in: key,
                                    externalID: aglaya.id.uuidString, editedAt: 100, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)

        // Sync BEFORE fingerprints exist -> Mac B gets the name, but zero voice memory yet.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        let initialMemB = try await macB.store.voiceMemory()
        XCTAssertTrue(initialMemB.isEmpty)

        // Run background fingerprint computation via ProcessingScheduler with onVoiceFingerprintsSaved wired
        // the exact same way MeetingRecording does.
        let scheduler = ProcessingScheduler(
            queue: ProcessingQueue(store: macA.store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed),
            voiceMemoryEnabled: true
        )
        var savedIDs: Set<UUID> = []
        scheduler.onVoiceFingerprintsSaved = { ids in
            savedIDs.formUnion(ids)
            for id in ids {
                let targetNote = RecordingNote.id(id)
                Task {
                    try? await macA.db.markSyncMeetingDirty(targetNote, includeReceived: true)
                }
            }
        }
        let runTask = Task { try? await scheduler.run() }
        let deadline = ContinuousClock.now + .seconds(5)
        while savedIDs.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        runTask.cancel()
        await runTask.value
        // Allow the inner Task from callback to complete.
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(savedIDs, [recID])
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .pending)

        // Sync A -> B: Mac B now receives the computed fingerprint without audio!
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        let memA = try await macA.store.voiceMemory()
        let memB = try await macB.store.voiceMemory()
        XCTAssertFalse(memA.isEmpty)
        XCTAssertEqual(memB[aglaya.id.uuidString], memA[aglaya.id.uuidString])

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - Review Round 1 Regressions (Findings 1, 4, 5, 6, 7)

    func testConflictWithoutServerContentAndFetchFailureNeverOverwritesPeerSignature() async throws {
        let macA = try await makeMac("conflict-nocontent-a")
        let macB = try await makeMac("conflict-nocontent-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            retryBaseSeconds: 0.02,
            retryMaxSeconds: 0.05,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Старт"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Голос 1", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "Голос 2", levelIndex: 1),
            ]
        )

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Mac A signs Voice 1 and uploads rev 2.
        let aglaya = try macA.db.createSpeaker(named: "Аглая")
        try await macA.store.assign(.new(aglaya.displayName), to: .group(1), in: key,
                                    externalID: aglaya.id.uuidString, editedAt: 200, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)
        try await macA.db.markSyncMeetingDirty(noteID, includeReceived: true)
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Mac B signs Voice 2 offline.
        let boris = try macB.db.createSpeaker(named: "Борис")
        try await macB.store.assign(.new(boris.displayName), to: .group(2), in: key,
                                    externalID: boris.id.uuidString, editedAt: 210, writer: "mac-b")
        try await refreshTranscript(in: macB, recordingID: recID)
        try await macB.db.markSyncMeetingDirty(noteID, includeReceived: true)

        // Queue a conflict with metadata-only (compressedContent == nil) AND a transient fetch failure!
        let fetchedBeforeConflict = await server.fetch(since: 0).records
        let latestServer = try XCTUnwrap(fetchedBeforeConflict.last(where: { $0.recordName == noteID.uuidString }))
        let metaOnlyConflict = CloudSyncIncomingRecord(
            recordName: latestServer.recordName,
            recordType: latestServer.recordType,
            metadata: latestServer.metadata,
            compressedContent: nil,
            serverRecordArchive: Data("fake-newer-tag".utf8)
        )
        await transportB.queueSaveConflict(metaOnlyConflict)
        await transportB.queueFetchErrors([CloudSyncTransportError(domain: "net", code: 1, category: .networkTransient, retryAfterSeconds: 0.03)])

        // Upload attempt hits metadata-only conflict + failed fetch -> MUST NOT overwrite server rev 2!
        await serviceB.recordingBecameReady(noteID: noteID)
        await serviceB.waitForIdle()

        let fetchedAfterFailure = await server.fetch(since: 0).records
        let serverAfterFailure = try XCTUnwrap(fetchedAfterFailure.last(where: { $0.recordName == noteID.uuidString }))
        XCTAssertEqual(serverAfterFailure.metadata?.revision, latestServer.metadata?.revision,
                       "Must never overwrite unmerged server revision when fetch fails")
        XCTAssertEqual(try macB.db.syncMeeting(noteID)?.stage, .pending)

        // Once retry cooldown clears and network returns, syncNow fetches rev 2, merges both voices, and publishes rev 3!
        try await Task.sleep(for: .milliseconds(50))
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        for rig in [macA, macB] {
            let rev = try await rig.store.review(key)
            XCTAssertEqual(rev.groupNames[1]?.externalID, aglaya.id.uuidString)
            XCTAssertEqual(rev.groupNames[2]?.externalID, boris.id.uuidString)
        }

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testExportPackageAfterDeletingWAVWithoutPackedAudioTransfersFingerprint() async throws {
        let macA = try await makeMac("del-wav-a")
        let macB = try await makeMac("del-wav-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let embed = makeEmbedder()
        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            embed: embed,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Начали"),
                .init(voice: 1, startSec: 3, endSec: 20, text: "Реплика Аглаи", levelIndex: 0),
            ]
        )
        let aglaya = try macA.db.createSpeaker(named: "Аглая БезWAV")
        try await macA.store.assign(.new(aglaya.displayName), to: .group(1), in: key,
                                    externalID: aglaya.id.uuidString, editedAt: 100, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)
        let queueA = ProcessingQueue(store: macA.store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
        try await queueA.syncVoiceFingerprints()
        let memA = try await macA.store.voiceMemory()
        XCTAssertNotNil(memA[aglaya.id.uuidString])

        // Delete original WAVs with NO packedAudio row.
        let rec = try await macA.store.recording(recID)
        for track in rec.tracks {
            for part in track.parts { try FileManager.default.removeItem(at: part.file) }
        }

        let transferA = SyncMeetingTransfer(database: macA.db, store: macA.store, receivedMeetingEditsEnabled: true)
        let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: true)
        let pkg = try await transferA.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        _ = try await transferB.importPackage(pkg, localWriter: "mac-b")

        let memB = try await macB.store.voiceMemory()
        XCTAssertEqual(memB[aglaya.id.uuidString], memA[aglaya.id.uuidString])
    }

    func testConcurrentPersonRenameOnReceiverSurvivesFetchAndUploadsToOrigin() async throws {
        let macA = try await makeMac("rename-a")
        let macB = try await makeMac("rename-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            retryBaseSeconds: 0.02,
            retryMaxSeconds: 0.05,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let (recID, _, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Старт"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Первый", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "Второй", levelIndex: 1),
            ]
        )
        let p1 = try macA.db.createSpeaker(named: "Аглая Старая")
        let p2 = try macA.db.createSpeaker(named: "Борис Старый")
        try await macA.store.assign(.new(p1.displayName), to: .group(1), in: key, externalID: p1.id.uuidString, editedAt: 100, writer: "mac-a")
        try await macA.store.assign(.new(p2.displayName), to: .group(2), in: key, externalID: p2.id.uuidString, editedAt: 101, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)

        // Initial sync A -> B.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Mac B renames Person 1 locally; Mac A independently renames Person 2 and pushes first.
        _ = try macB.db.updatePerson(p1.id, PersonChanges(name: "Аглая Новая"))
        _ = try macA.db.updatePerson(p2.id, PersonChanges(name: "Борис Новый"))
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Mac B runs syncNow() (fetches Mac A's rev 2 first, then MUST still upload its preserved rename of Person 1!).
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let aP1 = try XCTUnwrap(try macA.db.person(p1.id))
        let aP2 = try XCTUnwrap(try macA.db.person(p2.id))
        let bP1 = try XCTUnwrap(try macB.db.person(p1.id))
        let bP2 = try XCTUnwrap(try macB.db.person(p2.id))
        XCTAssertEqual(aP1.name, "Аглая Новая")
        XCTAssertEqual(aP2.name, "Борис Новый")
        XCTAssertEqual(bP1.name, "Аглая Новая")
        XCTAssertEqual(bP2.name, "Борис Новый")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testArchiveMeetingRemainsEditableByOriginAfterPeerEdit() async throws {
        let macA = try await makeMac("archive-edit-a")
        let macB = try await makeMac("archive-edit-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            retryBaseSeconds: 0.02,
            retryMaxSeconds: 0.05,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        // Pre-toggle meeting -> migrates as archive=true from Mac A.
        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            syncEligible: false,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Архив"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Голос 1", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "Голос 2", levelIndex: 1),
            ]
        )

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.archive, true)

        // Mac B receives it, signs Voice 1, and uploads rev 2.
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        let aglaya = try macB.db.createSpeaker(named: "Аглая")
        try await macB.store.assign(.new(aglaya.displayName), to: .group(1), in: key,
                                    externalID: aglaya.id.uuidString, editedAt: 200, writer: "mac-b")
        try await refreshTranscript(in: macB, recordingID: recID)
        try await macB.db.markSyncMeetingDirty(noteID, includeReceived: true)
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        // Mac A fetches rev 2 -> must NOT get locked out; Mac A then signs Voice 2 and uploads rev 3!
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.archive, false)

        let boris = try macA.db.createSpeaker(named: "Борис")
        try await macA.store.assign(.new(boris.displayName), to: .group(2), in: key,
                                    externalID: boris.id.uuidString, editedAt: 300, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)
        let marked = try await macA.db.markSyncMeetingDirty(noteID, includeReceived: true)
        XCTAssertTrue(marked)
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        await serviceB.syncNow()
        await serviceB.waitForIdle()
        for rig in [macA, macB] {
            let rev = try await rig.store.review(key)
            XCTAssertEqual(rev.groupNames[1]?.externalID, aglaya.id.uuidString)
            XCTAssertEqual(rev.groupNames[2]?.externalID, boris.id.uuidString)
        }

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testUneditedReceivedMeetingLaunchReconcileNeverUploadsOrRaisesMinReader() async throws {
        let macA = try await makeMac("reconcile-a")
        let macB = try await makeMac("reconcile-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            retryBaseSeconds: 0.02,
            retryMaxSeconds: 0.05,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let (_, noteID, _) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Без правок"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Реплика", levelIndex: 0),
            ]
        )

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Simulate upgrade/relaunch from a format-1 received meeting without cached `recording_digest`
        // (and with an already-signed voice on the origin Mac) and reconcile on unedited received meeting.
        let macB2 = try await makeMac("reconcile-f1-b")
        defer { Task { try? await macB2.close() } }
        let serverF1 = FakeCloudServer()
        let transportF1B = FakeCloudTransport(server: serverF1, clientID: "mac-b2")
        let transferA = SyncMeetingTransfer(database: macA.db, store: macA.store, receivedMeetingEditsEnabled: false)
        let pkgF1 = try await transferA.exportPackage(
            noteID: noteID,
            writer: "mac-a",
            revision: 1,
            format: SyncMeetingFormat.legacy,
            minReader: SyncMeetingFormat.legacy
        )
        await serverF1.put(CloudSyncIncomingRecord(
            recordName: noteID.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            metadata: pkgF1.metadata,
            compressedContent: pkgF1.compressedContent
        ))
        let serviceF1B = CloudSyncService(
            database: macB2.db,
            recordingStore: { macB2.store },
            transportFactory: { transportF1B },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )
        await serviceF1B.setEnabled(true)
        await serviceF1B.waitForIdle()
        XCTAssertEqual(try macB2.db.syncMeeting(noteID)?.format, SyncMeetingFormat.legacy)

        // Delete the REAL `recording_digest:<noteID>` key on both format-2 (macB) and format-1 (macB2).
        try macB.db.setSyncStateValue(nil, forKey: "recording_digest:\(noteID.uuidString)")
        await serviceB.recordingBecameReady(noteID: noteID)
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        try macB2.db.setSyncStateValue(nil, forKey: "recording_digest:\(noteID.uuidString)")
        await serviceF1B.recordingBecameReady(noteID: noteID)
        await serviceF1B.syncNow()
        await serviceF1B.waitForIdle()

        let bSaves = await transportB.saveCalls.count
        let f1BSaves = await transportF1B.saveCalls.count
        XCTAssertEqual(bSaves, 0, "Unedited format-2 received meeting must never upload or raise minReader")
        XCTAssertEqual(f1BSaves, 0, "Unedited format-1 received meeting must never upload or raise minReader")
        let serverRecordsFinal = await server.fetch(since: 0).records
        let serverLatest = try XCTUnwrap(serverRecordsFinal.last(where: { $0.recordName == noteID.uuidString }))
        XCTAssertEqual(serverLatest.metadata?.minReader, SyncMeetingFormat.legacy)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
        await serviceF1B.setEnabled(false)
    }

    // MARK: - Review Round 2 Regressions (Findings 1 & 4)

    func testOriginWithReceivedEditsDisabledStillMergesMinReader2ConflictWithoutCKAsset() async throws {
        let macA = try await makeMac("disabled-origin-a")
        let macB = try await makeMac("disabled-origin-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        // Mac A has receivedMeetingEditsEnabled=false (e.g. default build), Mac B has it enabled.
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            retryBaseSeconds: 0.02,
            retryMaxSeconds: 0.05,
            receivedMeetingEditsEnabled: false
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Старт"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Голос 1", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "Голос 2", levelIndex: 1),
            ]
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Mac B signs Voice 1 and pushes rev with minReader=2.
        let aglaya = try macB.db.createSpeaker(named: "Аглая")
        try await macB.store.assign(.new(aglaya.displayName), to: .group(1), in: key,
                                    externalID: aglaya.id.uuidString, editedAt: 200, writer: "mac-b")
        try await refreshTranscript(in: macB, recordingID: recID)
        try await macB.db.markSyncMeetingDirty(noteID, includeReceived: true)
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        // Mac A independently signs Voice 2 and hits metadata-only conflict (compressedContent==nil, minReader==2) + fetch failure.
        let boris = try macA.db.createSpeaker(named: "Борис")
        try await macA.store.assign(.new(boris.displayName), to: .group(2), in: key,
                                    externalID: boris.id.uuidString, editedAt: 210, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)
        try await macA.db.markSyncMeetingDirty(noteID)

        let serverBefore = await server.fetch(since: 0).records
        let latestB = try XCTUnwrap(serverBefore.last(where: { $0.recordName == noteID.uuidString }))
        XCTAssertEqual(latestB.metadata?.minReader, SyncMeetingFormat.receivedEditMinReader)
        await transportA.queueSaveConflict(CloudSyncIncomingRecord(
            recordName: latestB.recordName,
            recordType: latestB.recordType,
            metadata: latestB.metadata,
            compressedContent: nil,
            serverRecordArchive: Data("tag-b".utf8)
        ))
        await transportA.queueFetchErrors([CloudSyncTransportError(domain: "net", code: 1, category: .networkTransient, retryAfterSeconds: 0.03)])

        // Mac A MUST NOT overwrite Mac B's minReader=2 signature!
        await serviceA.recordingBecameReady(noteID: noteID)
        await serviceA.waitForIdle()
        let serverAfterFail = await server.fetch(since: 0).records
        let stillB = try XCTUnwrap(serverAfterFail.last(where: { $0.recordName == noteID.uuidString }))
        XCTAssertEqual(stillB.metadata?.revision, latestB.metadata?.revision)

        // Once network returns, Mac A fetches Mac B's rev, merges both voices, and publishes the merged version.
        try await Task.sleep(for: .milliseconds(50))
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        for rig in [macA, macB] {
            let rev = try await rig.store.review(key)
            XCTAssertEqual(rev.groupNames[1]?.externalID, aglaya.id.uuidString)
            XCTAssertEqual(rev.groupNames[2]?.externalID, boris.id.uuidString)
        }

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testFirstImportWithOlderLocalCalendarPersonNameNeverUploadsBackToOverwriteOrigin() async throws {
        let macA = try await makeMac("first-import-name-a")
        let macB = try await makeMac("first-import-name-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        // Seed the same email person on Mac B with an older calendar name, and on Mac A with the owner's updated name.
        let email = "aglaya.team@example.test"
        let sharedID = AppDatabase.personID(for: email)
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Аглая Календарная', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                """, arguments: [sharedID.uuidString, email])
        }
        try await macA.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Аглая Новая', '2026-12-01T00:00:00.000Z', '2026-12-20T00:00:00.000Z')
                """, arguments: [sharedID.uuidString, email])
        }

        let (recID, _, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Старт"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Голос", levelIndex: 0),
            ]
        )
        try await macA.store.assign(.new("Аглая Новая"), to: .group(1), in: key,
                                    externalID: sharedID.uuidString, editedAt: 100, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)

        // Mac A publishes rev 1; Mac B receives it for the FIRST time without editing anything.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Mac B MUST NOT upload its stale calendar name back to overwrite Mac A's renamed person!
        let bSaves = await transportB.saveCalls.count
        XCTAssertEqual(bSaves, 0, "First import with pre-existing calendar person name must not trigger reverse upload")
        XCTAssertEqual(try macA.db.person(sharedID)?.name, "Аглая Новая")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testTwoRevisionsWithPreExistingLocalCalendarNameNeverUploadBackAndKeepCorrectedName() async throws {
        let macA = try await makeMac("two-revs-name-a")
        let macB = try await makeMac("two-revs-name-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        // Mac B already holds an older calendar name for Claire; Mac A holds the corrected name.
        // David starts on Mac A only and is renamed by Mac A before revision 2.
        let claireEmail = "claire.chen@example.com"
        let claireID = AppDatabase.personID(for: claireEmail)
        let davidEmail = "david.park@example.com"
        let davidID = AppDatabase.personID(for: davidEmail)
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Claire Calendar', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                """, arguments: [claireID.uuidString, claireEmail])
        }
        try await macA.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Claire Chen', '2026-12-01T00:00:00.000Z', '2026-12-20T00:00:00.000Z'),
                       (?, ?, 'David Initial', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                """, arguments: [claireID.uuidString, claireEmail, davidID.uuidString, davidEmail])
        }

        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "David line", levelIndex: 1),
            ]
        )
        try await macA.store.assign(.new("Claire Chen"), to: .group(1), in: key,
                                    externalID: claireID.uuidString, editedAt: 100, writer: "mac-a")
        try await macA.store.assign(.new("David Initial"), to: .group(2), in: key,
                                    externalID: davidID.uuidString, editedAt: 101, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)

        // Revision 1: Mac A publishes, Mac B receives.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        let bSavesAfterRev1 = await transportB.saveCalls.count
        XCTAssertEqual(bSavesAfterRev1, 0)
        XCTAssertEqual(try macA.db.person(claireID)?.name, "Claire Chen")

        // Revision 2: Mac A edits the title and corrects David's name, then publishes.
        try macA.db.rename(noteID, to: "Weekly Sync Revision 2")
        _ = try macA.db.updatePerson(davidID, PersonChanges(name: "David Park"))
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Mac B receives revision 2 and runs another sync pass; Mac A syncs afterwards.
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Mac B must never upload its pre-existing old calendar name back to the server.
        let bSavesAfterRev2 = await transportB.saveCalls.count
        XCTAssertEqual(bSavesAfterRev2, 0, "Second revision must not treat pre-existing calendar name as a local edit")
        XCTAssertEqual(try macB.db.syncMeeting(noteID)?.stage, .synced)
        XCTAssertEqual(try macB.db.syncMeeting(noteID)?.minReader, SyncMeetingFormat.legacy)
        XCTAssertEqual(try macA.db.person(claireID)?.name, "Claire Chen")
        let reviewB = try await macB.store.review(key)
        XCTAssertEqual(reviewB.groupNames[1]?.name, "Claire Chen")
        XCTAssertEqual(try macA.db.person(davidID)?.name, "David Park")
        XCTAssertEqual(try macB.db.person(davidID)?.name, "David Park")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testUpgradedLegacyV24SignedReceivedMeetingNeverUploadsOrRaisesMinReader() async throws {
        let macA = try await makeMac("legacy-v24-a")
        let macK1 = try await makeMac("legacy-v24-k1")
        defer {
            Task {
                try? await macA.close()
                try? await macK1.close()
            }
        }

        // Origin Mac A records a meeting with a signed voice and a voice rejection.
        let nora = try macA.db.savePerson(email: "nora.lin@example.com", PersonChanges(name: "Nora Lin")).person
        let omar = try macA.db.savePerson(email: "omar.patel@example.com", PersonChanges(name: "Omar Patel")).person
        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Opening"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Nora line", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "Other line", levelIndex: 1),
            ]
        )
        try await macA.store.assign(.new(nora.displayName), to: .group(1), in: key, externalID: nora.id.uuidString)
        try await macA.store.disk.db.write { db in
            try db.execute(
                sql: "INSERT INTO voiceNames(run, voice, externalID) VALUES (?, 2, ?)",
                arguments: [key.runID.uuidString, omar.id.uuidString]
            )
        }
        try await macA.store.rejectVoiceName(omar.id.uuidString, for: 2, in: key)
        try await refreshTranscript(in: macA, recordingID: recID)

        // Build an authentic format-1 (minReader=1) package without v25/v26 columns or tables.
        let transferA = SyncMeetingTransfer(database: macA.db, store: macA.store, receivedMeetingEditsEnabled: false)
        let rawPkg = try await transferA.exportPackage(
            noteID: noteID,
            writer: "mac-a",
            revision: 1,
            format: SyncMeetingFormat.legacy,
            minReader: SyncMeetingFormat.legacy
        )
        var f1Content = try SyncMeetingContent.decompress(try XCTUnwrap(rawPkg.compressedContent), expectedSHA256: rawPkg.metadata.contentSHA256)
        if var recTables = f1Content.recording {
            recTables.removeValue(forKey: "meetingTimeline")
            recTables.removeValue(forKey: "voiceFingerprints")
            for table in ["assignments", "voiceRejections"] {
                recTables[table] = (recTables[table] ?? []).map { row in
                    var stripped = row
                    stripped.removeValue(forKey: "editedAt")
                    stripped.removeValue(forKey: "writer")
                    return stripped
                }
            }
            f1Content.recording = recTables
        }
        let (f1Compressed, f1SHA) = try f1Content.compressed()
        let f1Meta = SyncMeetingMetadata(
            noteID: noteID,
            format: SyncMeetingFormat.legacy,
            minReader: SyncMeetingFormat.legacy,
            revision: 1,
            writer: "mac-a",
            contentSHA256: f1SHA,
            audio: rawPkg.metadata.audio
        )
        let f1Package = SyncMeetingPackage(metadata: f1Meta, compressedContent: f1Compressed)

        let server = FakeCloudServer()
        await server.put(CloudSyncIncomingRecord(
            recordName: noteID.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            metadata: f1Meta,
            compressedContent: f1Compressed
        ))

        // Create Mac B's recordings.sqlite on the real old v24 schema (no editedAt/writer columns,
        // no meetingTimeline/cut_packedAudio tables) and populate it from the format-1 package.
        let dirB = root.appending(path: "legacy-v24-b")
        let recordingsDirB = dirB.appending(path: "Recordings")
        try FileManager.default.createDirectory(at: recordingsDirB, withIntermediateDirectories: true)
        let dbB = try AppDatabase(url: dirB.appending(path: "since.sqlite"))

        let v24RecordingTables = try XCTUnwrap(f1Content.recording)
        let v24DBPath = recordingsDirB.appending(path: "recordings.sqlite").path
        let v24AssignmentsSHA: String
        do {
            let v24DB = try DatabaseQueue(path: v24DBPath)
            v24AssignmentsSHA = try await v24DB.write { db in
                try Self.createRealV24RecordingSchema(in: db)
                try Self.insertSnapshotRowsIntoRealV24Database(v24RecordingTables, in: db)
                // Verify the database is genuinely schema v24 before computing its assignments hash.
                XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA user_version"), 24)
                let assignCols = Set(try db.columns(in: "assignments").map(\.name))
                XCTAssertFalse(assignCols.contains("editedAt"))
                XCTAssertFalse(assignCols.contains("writer"))
                let rejectCols = Set(try db.columns(in: "voiceRejections").map(\.name))
                XCTAssertFalse(rejectCols.contains("editedAt"))
                XCTAssertFalse(rejectCols.contains("writer"))
                XCTAssertFalse(try db.tableExists("meetingTimeline"))
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assignments"), 1)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM voiceRejections"), 1)

                return try Self.computeRealV24AssignmentsSHA256(in: db)
            }
            try v24DB.close()
        }

        // Seed Mac B's since.sqlite with the received format-1 meeting and its real v24 assignments hash,
        // without `recording_digest` (matching a pre-upgrade K1 database).
        let seedStore = try await MeetingStore.open(in: EngineDirectory(root: root.appending(path: "legacy-v24-seed")))
        defer { Task { try? await seedStore.close() } }
        let seedTransfer = SyncMeetingTransfer(database: dbB, store: seedStore, receivedMeetingEditsEnabled: false)
        _ = try await seedTransfer.importPackage(f1Package, accountHash: FakeCloudTransport.defaultAccountHash)
        var syncRowB = try XCTUnwrap(try dbB.syncMeeting(noteID))
        var acceptedB = try XCTUnwrap(syncRowB.lastAccepted)
        acceptedB.recordingAssignmentsSHA256 = v24AssignmentsSHA
        syncRowB = SyncMeetingRecord(
            noteID: syncRowB.noteID,
            accountHash: FakeCloudTransport.defaultAccountHash,
            origin: .received,
            revision: 1,
            writer: "mac-a",
            baseRevision: nil,
            baseWriter: nil,
            contentSHA256: f1SHA,
            format: SyncMeetingFormat.legacy,
            minReader: SyncMeetingFormat.legacy,
            stage: .synced,
            deletedAt: nil,
            lastAccepted: acceptedB,
            sortTime: syncRowB.sortTime,
            updatedAt: syncRowB.updatedAt,
            audioRefs: syncRowB.audioRefs
        )
        try await dbB.saveSyncMeeting(syncRowB)
        try dbB.setSyncStateValue(nil, forKey: "recording_digest:\(noteID.uuidString)")

        // Upgrade Mac B by opening MeetingStore on the real v24 database (runs migrations 24 -> 25 -> 26).
        let upgradedStoreB = try await MeetingStore.open(in: EngineDirectory(root: recordingsDirB))
        defer { Task { try? await upgradedStoreB.close() } }
        try await upgradedStoreB.disk.db.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA user_version"), 26)
            let assignCols = Set(try db.columns(in: "assignments").map(\.name))
            XCTAssertTrue(assignCols.contains("editedAt"))
            XCTAssertTrue(assignCols.contains("writer"))
        }

        // Run CloudSyncService on upgraded Mac B with received edits enabled.
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceB = CloudSyncService(
            database: dbB,
            recordingStore: { upgradedStoreB },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        // Simulate first launch reconciliation before `recording_digest` exists for this pre-upgrade v24 meeting.
        try dbB.setSyncStateValue(nil, forKey: "recording_digest:\(noteID.uuidString)")
        XCTAssertNil(try dbB.syncStateValue(forKey: "recording_digest:\(noteID.uuidString)"))
        await serviceB.recordingBecameReady(noteID: noteID)
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        // Unedited upgraded v24 signed meeting must NOT upload and minReader must remain 1.
        let bSaves = await transportB.saveCalls.count
        XCTAssertEqual(bSaves, 0, "Upgraded v24 signed received meeting must not upload without local edits")
        XCTAssertEqual(try dbB.syncMeeting(noteID)?.stage, .synced)
        XCTAssertEqual(try dbB.syncMeeting(noteID)?.minReader, SyncMeetingFormat.legacy)
        let serverRecords = await server.fetch(since: 0).records
        let latest = try XCTUnwrap(serverRecords.last(where: { $0.recordName == noteID.uuidString }))
        XCTAssertEqual(latest.metadata?.minReader, SyncMeetingFormat.legacy)
        XCTAssertEqual(latest.metadata?.revision, 1)

        // An older Mac (supportedFormat: 1) can still read the meeting cleanly.
        let transportK1 = FakeCloudTransport(server: server, clientID: "mac-k1")
        let serviceK1 = CloudSyncService(
            database: macK1.db,
            recordingStore: { macK1.store },
            transportFactory: { transportK1 },
            pollInterval: .seconds(3600),
            supportedFormat: SyncMeetingFormat.legacy
        )
        await serviceK1.setEnabled(true)
        await serviceK1.waitForIdle()
        XCTAssertNotNil(try macK1.db.note(noteID))
        let k1WaitReason = await serviceK1.currentStatus().waitReason
        XCTAssertNil(k1WaitReason)

        await serviceK1.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testGenuinePersonNameAndSignatureEditsOnSecondMacStillUpload() async throws {
        let macA = try await makeMac("ac3-edits-a")
        defer { Task { try? await macA.close() } }

        // Mac A records a meeting with Voice 1 signed to Nora, Voice 2 unsigned, and David as participant.
        let nora = try macA.db.savePerson(email: "nora.ac3@example.com", PersonChanges(name: "Nora Lin")).person
        let david = try macA.db.savePerson(email: "david.ac3@example.com", PersonChanges(name: "David Old")).person
        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Nora line", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "Second speaker line", levelIndex: 1),
            ]
        )
        try await macA.store.assign(.new(nora.displayName), to: .group(1), in: key, externalID: nora.id.uuidString)
        try await macA.store.disk.db.write { db in
            try db.execute(
                sql: "INSERT INTO voiceNames(run, voice, externalID) VALUES (?, 2, ?)",
                arguments: [key.runID.uuidString, david.id.uuidString]
            )
        }
        try await refreshTranscript(in: macA, recordingID: recID)

        // Export a format-1 package so Mac B can start from an authentic upgraded v24 database.
        let transferA = SyncMeetingTransfer(database: macA.db, store: macA.store, receivedMeetingEditsEnabled: false)
        let rawPkg = try await transferA.exportPackage(
            noteID: noteID,
            writer: "mac-a",
            revision: 1,
            format: SyncMeetingFormat.legacy,
            minReader: SyncMeetingFormat.legacy
        )
        var f1Content = try SyncMeetingContent.decompress(try XCTUnwrap(rawPkg.compressedContent), expectedSHA256: rawPkg.metadata.contentSHA256)
        if var recTables = f1Content.recording {
            recTables.removeValue(forKey: "meetingTimeline")
            recTables.removeValue(forKey: "voiceFingerprints")
            for table in ["assignments", "voiceRejections"] {
                recTables[table] = (recTables[table] ?? []).map { row in
                    var stripped = row
                    stripped.removeValue(forKey: "editedAt")
                    stripped.removeValue(forKey: "writer")
                    return stripped
                }
            }
            f1Content.recording = recTables
        }
        let (f1Compressed, f1SHA) = try f1Content.compressed()
        let f1Meta = SyncMeetingMetadata(
            noteID: noteID,
            format: SyncMeetingFormat.legacy,
            minReader: SyncMeetingFormat.legacy,
            revision: 1,
            writer: "mac-a",
            contentSHA256: f1SHA,
            audio: rawPkg.metadata.audio
        )
        let f1Package = SyncMeetingPackage(metadata: f1Meta, compressedContent: f1Compressed)

        let server = FakeCloudServer()
        await server.put(CloudSyncIncomingRecord(
            recordName: noteID.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            metadata: f1Meta,
            compressedContent: f1Compressed
        ))

        // Build Mac B on real v24 schema, compute real v24 assignments SHA-256, and upgrade to v26.
        let dirB = root.appending(path: "ac3-edits-b")
        let recordingsDirB = dirB.appending(path: "Recordings")
        try FileManager.default.createDirectory(at: recordingsDirB, withIntermediateDirectories: true)
        let dbB = try AppDatabase(url: dirB.appending(path: "since.sqlite"))

        let v24Tables = try XCTUnwrap(f1Content.recording)
        let v24AssignmentsSHA: String
        do {
            let v24DB = try DatabaseQueue(path: recordingsDirB.appending(path: "recordings.sqlite").path)
            v24AssignmentsSHA = try await v24DB.write { db in
                try Self.createRealV24RecordingSchema(in: db)
                try Self.insertSnapshotRowsIntoRealV24Database(v24Tables, in: db)
                return try Self.computeRealV24AssignmentsSHA256(in: db)
            }
            try v24DB.close()
        }

        let seedStore = try await MeetingStore.open(in: EngineDirectory(root: root.appending(path: "ac3-edits-seed")))
        defer { Task { try? await seedStore.close() } }
        let seedTransfer = SyncMeetingTransfer(database: dbB, store: seedStore, receivedMeetingEditsEnabled: false)
        _ = try await seedTransfer.importPackage(f1Package, accountHash: FakeCloudTransport.defaultAccountHash)
        var syncRowB = try XCTUnwrap(try dbB.syncMeeting(noteID))
        var acceptedB = try XCTUnwrap(syncRowB.lastAccepted)
        acceptedB.recordingAssignmentsSHA256 = v24AssignmentsSHA
        syncRowB = SyncMeetingRecord(
            noteID: syncRowB.noteID,
            accountHash: FakeCloudTransport.defaultAccountHash,
            origin: .received,
            revision: 1,
            writer: "mac-a",
            baseRevision: nil,
            baseWriter: nil,
            contentSHA256: f1SHA,
            format: SyncMeetingFormat.legacy,
            minReader: SyncMeetingFormat.legacy,
            stage: .synced,
            deletedAt: nil,
            lastAccepted: acceptedB,
            sortTime: syncRowB.sortTime,
            updatedAt: syncRowB.updatedAt,
            audioRefs: syncRowB.audioRefs
        )
        try await dbB.saveSyncMeeting(syncRowB)

        // Upgrade Mac B to v26 and start both services with received edits enabled.
        let upgradedStoreB = try await MeetingStore.open(in: EngineDirectory(root: recordingsDirB))
        defer { Task { try? await upgradedStoreB.close() } }

        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: dbB,
            recordingStore: { upgradedStoreB },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        // Seed Mac A's sync row to match revision 1 on the server.
        let acceptedA = try await transferA.lastAccepted(for: f1Package)
        try await macA.db.saveSyncMeeting(SyncMeetingRecord(
            noteID: noteID,
            accountHash: FakeCloudTransport.defaultAccountHash,
            origin: .own,
            revision: 1,
            writer: "mac-a",
            baseRevision: nil,
            baseWriter: nil,
            contentSHA256: f1SHA,
            format: SyncMeetingFormat.legacy,
            minReader: SyncMeetingFormat.legacy,
            stage: .synced,
            deletedAt: nil,
            lastAccepted: acceptedA,
            sortTime: syncRowB.sortTime,
            updatedAt: syncRowB.updatedAt,
            audioRefs: rawPkg.metadata.audio
        ))

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Part 1 (AC3 - real signature edit on upgraded v24 meeting, detected via recordingBecameReady without cached digest):
        let elena = try dbB.savePerson(email: "elena.ac3@example.com", PersonChanges(name: "Elena Reed")).person
        try await upgradedStoreB.assign(.new(elena.displayName), to: .group(2), in: key,
                                        externalID: elena.id.uuidString, editedAt: 300, writer: "mac-b")
        try dbB.setSyncStateValue(nil, forKey: "recording_digest:\(noteID.uuidString)")
        await serviceB.recordingBecameReady(noteID: noteID)
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        let bSavesAfterSign = await transportB.saveCalls
        XCTAssertEqual(bSavesAfterSign.count, 1, "Genuine signature edit on upgraded v24 meeting must upload")
        XCTAssertEqual(bSavesAfterSign.last?.metadata.minReader, SyncMeetingFormat.receivedEditMinReader)

        await serviceA.syncNow()
        await serviceA.waitForIdle()
        let reviewA = try await macA.store.review(key)
        XCTAssertEqual(reviewA.groupNames[2]?.externalID, elena.id.uuidString)

        // Part 2 (AC3 - real person name edit on Mac B still uploads and reaches Mac A):
        _ = try dbB.updatePerson(nora.id, PersonChanges(name: "Nora Lin-Chen"))
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        let bSavesAfterRename = await transportB.saveCalls.count
        XCTAssertEqual(bSavesAfterRename, 2, "Genuine person name edit on second Mac must upload")

        await serviceA.syncNow()
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.person(nora.id)?.name, "Nora Lin-Chen")
        XCTAssertEqual(try dbB.person(nora.id)?.name, "Nora Lin-Chen")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testCompetingRevisionPreservesLocalRenameAndClearOfPreExistingCalendarPerson() async throws {
        let macA = try await makeMac("compete-cal-a")
        let macB = try await makeMac("compete-cal-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let claireEmail = "claire.compete@example.com"
        let claireID = AppDatabase.personID(for: claireEmail)
        let frankEmail = "frank.compete@example.com"
        let frankID = AppDatabase.personID(for: frankEmail)
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Claire Calendar', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z'),
                       (?, ?, 'Frank Calendar', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                """, arguments: [claireID.uuidString, claireEmail, frankID.uuidString, frankEmail])
        }
        try await macA.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Claire Origin', '2026-12-01T00:00:00.000Z', '2026-12-20T00:00:00.000Z'),
                       (?, ?, 'Frank Origin', '2026-12-01T00:00:00.000Z', '2026-12-20T00:00:00.000Z')
                """, arguments: [claireID.uuidString, claireEmail, frankID.uuidString, frankEmail])
        }

        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "Frank line", levelIndex: 1),
            ]
        )
        try await macA.store.assign(.new("Claire Origin"), to: .group(1), in: key,
                                    externalID: claireID.uuidString, editedAt: 100, writer: "mac-a")
        try await macA.store.assign(.new("Frank Origin"), to: .group(2), in: key,
                                    externalID: frankID.uuidString, editedAt: 101, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)

        // Rev 1: A publishes, B receives without uploading.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        let bSavesRev1 = await transportB.saveCalls.count
        XCTAssertEqual(bSavesRev1, 0)

        // User on B renames Claire and clears Frank while A publishes competing Rev 2.
        _ = try macB.db.updatePerson(claireID, PersonChanges(name: "Claire Renamed On B"))
        _ = try macB.db.updatePerson(frankID, PersonChanges(name: ""))

        try macA.db.rename(noteID, to: "Competing Revision 2")
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // B drains syncDirtyPeople, fetches Rev 2, and must preserve and upload both local edits.
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let bSavesAfterCompete = await transportB.saveCalls.count
        XCTAssertEqual(bSavesAfterCompete, 1, "Local rename and clear must upload even when a competing revision arrives")
        XCTAssertEqual(try macB.db.person(claireID)?.name, "Claire Renamed On B")
        XCTAssertEqual(try macA.db.person(claireID)?.name, "Claire Renamed On B")
        XCTAssertEqual(try macB.db.person(frankID)?.name, "", "Cleared name on B must not be refilled by competing revision")
        XCTAssertEqual(try macA.db.person(frankID)?.name, "")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testEditingAnotherParticipantOnSecondMacExportsServerNameForUntouchedPreExistingPerson() async throws {
        let macA = try await makeMac("other-edit-a")
        let macB = try await makeMac("other-edit-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let claireEmail = "claire.other@example.com"
        let claireID = AppDatabase.personID(for: claireEmail)
        let davidEmail = "david.other@example.com"
        let davidID = AppDatabase.personID(for: davidEmail)
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Claire Calendar', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                """, arguments: [claireID.uuidString, claireEmail])
        }
        try await macA.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Claire Chen', '2026-12-01T00:00:00.000Z', '2026-12-20T00:00:00.000Z'),
                       (?, ?, 'David Initial', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                """, arguments: [claireID.uuidString, claireEmail, davidID.uuidString, davidEmail])
        }

        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "David line", levelIndex: 1),
            ]
        )
        try await macA.store.assign(.new("Claire Chen"), to: .group(1), in: key,
                                    externalID: claireID.uuidString, editedAt: 100, writer: "mac-a")
        try await macA.store.assign(.new("David Initial"), to: .group(2), in: key,
                                    externalID: davidID.uuidString, editedAt: 101, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)

        // Rev 1: A publishes, B receives.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // User on B edits ONLY David, leaving pre-existing Claire untouched.
        _ = try macB.db.updatePerson(davidID, PersonChanges(name: "David Edited On B"))
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Legitimate upload for David must NOT overwrite Claire's corrected name or transcript on A.
        let bSavesAfterDavid = await transportB.saveCalls.count
        XCTAssertEqual(bSavesAfterDavid, 1)
        XCTAssertEqual(try macA.db.person(davidID)?.name, "David Edited On B")
        XCTAssertEqual(try macB.db.person(davidID)?.name, "David Edited On B")
        XCTAssertEqual(try macA.db.person(claireID)?.name, "Claire Chen", "Untouched pre-existing local name on B must not overwrite A")
        XCTAssertEqual(try macB.db.person(claireID)?.name, "Claire Calendar")
        let transcriptA = try XCTUnwrap(try macA.db.note(noteID)?.transcript)
        XCTAssertTrue(transcriptA.contains("**Claire Chen**"), transcriptA)
        XCTAssertFalse(transcriptA.contains("**Claire Calendar**"), transcriptA)
        XCTAssertTrue(transcriptA.contains("**David Edited On B**"), transcriptA)

        // A later revision from A still triggers zero spurious uploads on B.
        try macA.db.rename(noteID, to: "Follow-up Revision 3")
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        let bSavesAfterRev3 = await transportB.saveCalls.count
        XCTAssertEqual(bSavesAfterRev3, 1)
        XCTAssertEqual(try macA.db.person(claireID)?.name, "Claire Chen")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testAC1PeopleItemSyncAndTwoMeetingRevisionsKeepCorrectedNameInCardsAndTranscriptWithoutExtraUploads() async throws {
        let t0 = Date(timeIntervalSince1970: 1_796_083_200) // 2026-12-01T00:00:00Z
        let t1 = Date(timeIntervalSince1970: 1_797_724_800) // 2026-12-20T00:00:00Z

        let dirA = root.appending(path: "ac1-itemsync-a")
        let dirB = root.appending(path: "ac1-itemsync-b")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let dbA = try AppDatabase(url: dirA.appending(path: "since.sqlite"), itemSyncEnabled: true)
        let dbB = try AppDatabase(url: dirB.appending(path: "since.sqlite"), itemSyncEnabled: true)
        let storeA = try await MeetingStore.open(in: EngineDirectory(root: dirA.appending(path: "Recordings")))
        let storeB = try await MeetingStore.open(in: EngineDirectory(root: dirB.appending(path: "Recordings")))
        let macA = MacRig(dir: dirA, db: dbA, store: storeA)
        let macB = MacRig(dir: dirB, db: dbB, store: storeB)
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let itemStoreA = ItemSyncStore(database: macA.db, writer: "mac-a", accountHash: FakeCloudTransport.defaultAccountHash, enabled: true)
        let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: FakeCloudTransport.defaultAccountHash, enabled: true)

        // Mac B has an untouched calendar person row (createdAt == updatedAt); Mac A corrected it later.
        let claireEmail = "claire.itemsync@example.com"
        let claireID = AppDatabase.personID(for: claireEmail)
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Claire Calendar', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                """, arguments: [claireID.uuidString, claireEmail])
        }
        try await macA.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Claire Calendar', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                """, arguments: [claireID.uuidString, claireEmail])
        }
        _ = try macA.db.updatePerson(claireID, PersonChanges(name: "Claire Chen"), at: t1)
        XCTAssertNotEqual(t0, t1)

        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
            ]
        )
        try await macA.store.assign(.new("Claire Chen"), to: .group(1), in: key,
                                    externalID: claireID.uuidString, editedAt: 100, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)

        // Rev 1: A publishes meeting, B receives it before people sync runs.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        let bSavesAfterRev1 = await transportB.saveCalls.count
        XCTAssertEqual(bSavesAfterRev1, 0)

        // People sync (ItemSync) converges Mac A and Mac B: Mac B's calendar card is updated to "Claire Chen".
        var itemServer: [ItemSyncKey: ItemRecord] = [:]
        for _ in 0..<6 {
            var pushed = 0
            for store in [itemStoreA, itemStoreB] {
                for outgoing in try store.preparePendingUploads() {
                    let itemKey = ItemSyncKey(kind: outgoing.kind, id: outgoing.id)
                    let currentRev = itemServer[itemKey]?.version?.revision ?? 0
                    if (outgoing.version?.revision ?? 0) > currentRev {
                        itemServer[itemKey] = outgoing
                        try store.confirmUpload(outgoing)
                        pushed += 1
                    }
                }
            }
            for store in [itemStoreA, itemStoreB] {
                for itemKey in itemServer.keys.sorted() {
                    if let record = itemServer[itemKey] {
                        _ = try store.applyRemote(record)
                    }
                }
            }
            let dirtyA = try itemStoreA.dirtyItemKeys()
            let dirtyB = try itemStoreB.dirtyItemKeys()
            if pushed == 0 && dirtyA.isEmpty && dirtyB.isEmpty {
                break
            }
        }
        XCTAssertEqual(try macA.db.person(claireID)?.name, "Claire Chen")
        XCTAssertEqual(try macB.db.person(claireID)?.name, "Claire Chen")

        // Rev 2: A edits title and publishes; B receives Rev 2 and runs another pass.
        try macA.db.rename(noteID, to: "Weekly Sync Revision 2")
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Zero extra meeting uploads from B; corrected name is in both person cards AND in B's transcript.
        let bSavesFinal = await transportB.saveCalls.count
        XCTAssertEqual(bSavesFinal, 0, "Mac B must not upload the unedited received meeting")
        XCTAssertEqual(try macB.db.syncMeeting(noteID)?.stage, .synced)
        XCTAssertEqual(try macB.db.syncMeeting(noteID)?.minReader, SyncMeetingFormat.legacy)
        XCTAssertEqual(try macA.db.person(claireID)?.name, "Claire Chen")
        XCTAssertEqual(try macB.db.person(claireID)?.name, "Claire Chen")
        let transcriptB = try XCTUnwrap(try macB.db.note(noteID)?.transcript)
        XCTAssertTrue(transcriptB.contains("**Claire Chen**"), transcriptB)
        XCTAssertFalse(transcriptB.contains("**Claire Calendar**"), transcriptB)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testBusyWriteQueueRenameWithDefaultTimestampUploadsForAcceptedAndPreservedPeople() async throws {
        let macA = try await makeMac("busy-queue-a")
        let macB = try await makeMac("busy-queue-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let claireEmail = "claire.busy@example.com"
        let claireID = AppDatabase.personID(for: claireEmail)
        let davidEmail = "david.busy@example.com"
        let davidID = AppDatabase.personID(for: davidEmail)
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Claire Calendar', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                """, arguments: [claireID.uuidString, claireEmail])
        }
        try await macA.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Claire Origin', '2026-12-01T00:00:00.000Z', '2026-12-20T00:00:00.000Z'),
                       (?, ?, 'David Initial', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                """, arguments: [claireID.uuidString, claireEmail, davidID.uuidString, davidEmail])
        }

        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "David line", levelIndex: 1),
            ]
        )
        try await macA.store.assign(.new("Claire Origin"), to: .group(1), in: key,
                                    externalID: claireID.uuidString, editedAt: 100, writer: "mac-a")
        try await macA.store.assign(.new("David Initial"), to: .group(2), in: key,
                                    externalID: davidID.uuidString, editedAt: 101, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)

        // Rev 1: A publishes, B receives (David in `peopleNames`, Claire in `preservedPeopleNames`).
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        XCTAssertEqual(try macB.db.syncMeeting(noteID)?.lastAccepted?.peopleNames?[davidID.uuidString], "David Initial")
        XCTAssertEqual(
            try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames?[claireID.uuidString],
            SyncLastAccepted.PreservedPersonName(local: "Claire Calendar", incoming: "Claire Origin")
        )

        // Hold B's write queue for 60ms while calling `updatePerson` with default arguments so
        // `people.updatedAt` (captured before acquiring the write lock) is earlier than `dirtyAt`
        // (captured inside the write transaction).
        func renameWhileWriteQueueBusy(_ personID: UUID, to newName: String) throws {
            let lockEntered = DispatchSemaphore(value: 0)
            let writer = macB.db.writer
            DispatchQueue.global(qos: .userInitiated).async {
                try? writer.write { _ in
                    lockEntered.signal()
                    Thread.sleep(forTimeInterval: 0.06)
                }
            }
            XCTAssertEqual(lockEntered.wait(timeout: .now() + 5), .success)
            _ = try macB.db.updatePerson(personID, PersonChanges(name: newName))
        }

        // Round 1: previously accepted person (David) renamed while write queue is busy + competing Rev 2.
        try renameWhileWriteQueueBusy(davidID, to: "David Busy Renamed")
        try macA.db.rename(noteID, to: "Busy Queue Competing Rev 2")
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        XCTAssertEqual(try macB.db.person(davidID)?.name, "David Busy Renamed")
        XCTAssertEqual(try macA.db.person(davidID)?.name, "David Busy Renamed",
                       "Accepted person renamed while write queue was busy must still reach A")

        // Round 2: person with preserved pair (Claire) renamed while write queue is busy + competing Rev 3.
        try renameWhileWriteQueueBusy(claireID, to: "Claire Busy Renamed")
        try macA.db.rename(noteID, to: "Busy Queue Competing Rev 3")
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        XCTAssertEqual(try macB.db.person(claireID)?.name, "Claire Busy Renamed")
        XCTAssertEqual(try macA.db.person(claireID)?.name, "Claire Busy Renamed",
                       "Preserved person renamed while write queue was busy must still reach A")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testOwnMeetingExportsLocalPersonNameAfterPeerIntroducesDifferentName() async throws {
        let macA = try await makeMac("own-jules-a")
        let macB = try await makeMac("own-jules-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let julesEmail = "jules.own@example.com"
        let julesID = AppDatabase.personID(for: julesEmail)
        _ = try macA.db.savePerson(email: julesEmail, PersonChanges(name: "Jules On A"))
        _ = try macB.db.savePerson(email: julesEmail, PersonChanges(name: "Jules On B"))

        // Mac A records an OWN meeting with Voice 1 unsigned, publishes Rev 1 -> B receives.
        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Jules line", levelIndex: 0),
            ]
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Mac B assigns Voice 1 to Jules ("Jules On B") and uploads Rev 2.
        try await macB.store.assign(.new("Jules On B"), to: .group(1), in: key,
                                    externalID: julesID.uuidString, editedAt: 200, writer: "mac-b")
        try await refreshTranscript(in: macB, recordingID: recID)
        try await macB.db.markSyncMeetingDirty(noteID, includeReceived: true)
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        // Mac A (origin == .own) imports Rev 2: must NOT create a preserved pair for own meetings,
        // and exporting from Mac A must export Mac A's own local name "Jules On A" (never "Jules On B").
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let syncA = try XCTUnwrap(try macA.db.syncMeeting(noteID))
        XCTAssertEqual(syncA.origin, .own)
        XCTAssertNil(syncA.lastAccepted?.preservedPeopleNames)
        XCTAssertEqual(syncA.lastAccepted?.peopleNames?[julesID.uuidString], "Jules On B")
        XCTAssertEqual(try macA.db.person(julesID)?.name, "Jules On A")

        let transferA = SyncMeetingTransfer(database: macA.db, store: macA.store, receivedMeetingEditsEnabled: true)
        let exported = try await transferA.exportPackage(noteID: noteID, writer: "mac-a", revision: syncA.revision + 1)
        let content = try SyncMeetingContent.decompress(try XCTUnwrap(exported.compressedContent), expectedSHA256: exported.metadata.contentSHA256)
        let exportedJules = (content.app["people"] ?? []).first { $0["id"]?.stringValue == julesID.uuidString }
        XCTAssertEqual(exportedJules?["name"]?.stringValue, "Jules On A",
                       "Own meeting export must keep local person name, not substitute incoming peer name")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    private func makeItemSyncMac(_ name: String) async throws -> MacRig {
        let dir = root.appending(path: name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase(url: dir.appending(path: "since.sqlite"), itemSyncEnabled: true)
        let store = try await MeetingStore.open(in: EngineDirectory(root: dir.appending(path: "Recordings")))
        return MacRig(dir: dir, db: db, store: store)
    }

    private nonisolated func syncItemStores(
        _ storeA: ItemSyncStore,
        _ storeB: ItemSyncStore,
        server: inout [ItemSyncKey: ItemRecord],
        pushA: Bool = true,
        pushB: Bool = true,
        deliverA: Bool = true,
        deliverB: Bool = true
    ) throws {
        let pushers: [ItemSyncStore] = (pushA ? [storeA] : []) + (pushB ? [storeB] : [])
        let targets: [ItemSyncStore] = (deliverA ? [storeA] : []) + (deliverB ? [storeB] : [])
        for _ in 0..<6 {
            var pushed = 0
            for store in pushers {
                for outgoing in try store.preparePendingUploads() {
                    let itemKey = ItemSyncKey(kind: outgoing.kind, id: outgoing.id)
                    let currentRev = server[itemKey]?.version?.revision ?? 0
                    if (outgoing.version?.revision ?? 0) > currentRev {
                        server[itemKey] = outgoing
                        try store.confirmUpload(outgoing)
                        pushed += 1
                    }
                }
            }
            for store in targets {
                let batch = server.keys.sorted().compactMap { server[$0] }
                if !batch.isEmpty {
                    _ = try store.applyRemoteBatch(batch)
                }
            }
            if pushed == 0 {
                break
            }
        }
    }

    func testConvergedPreservedPersonAcceptsNewerIncomingRenameWithAndWithoutRestart() async throws {
        for restartB in [false, true] {
            let suffix = restartB ? "restart" : "norestart"
            let macA = try await makeItemSyncMac("conv-a-\(suffix)")
            let macB = try await makeItemSyncMac("conv-b-\(suffix)")
            defer { Task { try? await macA.close(); try? await macB.close() } }

            let accountHash = FakeCloudTransport.defaultAccountHash
            let itemStoreA = ItemSyncStore(database: macA.db, writer: "mac-a", accountHash: accountHash, enabled: true)
            let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            var transportB = FakeCloudTransport(server: server, clientID: "mac-b")

            let serviceA = CloudSyncService(
                database: macA.db,
                recordingStore: { macA.store },
                transportFactory: { transportA },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true
            )
            let initialTransportB = transportB
            var serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { initialTransportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let claireEmail = "claire.conv.\(suffix)@example.com"
            let claireID = AppDatabase.personID(for: claireEmail)
            let t1 = Date(timeIntervalSince1970: 1_797_724_800)
            let t2 = t1.addingTimeInterval(60)
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, 'Old', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                    """, arguments: [claireID.uuidString, claireEmail])
            }
            try await macA.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, 'Old', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                    """, arguments: [claireID.uuidString, claireEmail])
            }
            _ = try macA.db.updatePerson(claireID, PersonChanges(name: "New"), at: t1)

            let (recID, noteID, key) = try await recordAndProcess(
                in: macA,
                lines: [
                    .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                    .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
                ]
            )
            try await macA.store.assign(.new("New"), to: .group(1), in: key,
                                        externalID: claireID.uuidString, editedAt: 100, writer: "mac-a")
            try await refreshTranscript(in: macA, recordingID: recID)

            // 1. B receives Rev 1: preserved pair {local: Old, incoming: New}, 0 uploads.
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()
            XCTAssertEqual(
                try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames?[claireID.uuidString],
                SyncLastAccepted.PreservedPersonName(local: "Old", incoming: "New")
            )
            let bSavesAfterRev1 = await transportB.saveCalls.count
            XCTAssertEqual(bSavesAfterRev1, 0)

            // 2. ItemSyncStore converges B's card to "New".
            var itemServer: [ItemSyncKey: ItemRecord] = [:]
            try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
            XCTAssertEqual(try macB.db.person(claireID)?.name, "New")

            if restartB {
                await serviceB.setEnabled(false)
                let restartedTransportB = FakeCloudTransport(server: server, clientID: "mac-b")
                transportB = restartedTransportB
                serviceB = CloudSyncService(
                    database: macB.db,
                    recordingStore: { macB.store },
                    transportFactory: { restartedTransportB },
                    pollInterval: .seconds(3600),
                    editCoalesceSeconds: 0,
                    receivedMeetingEditsEnabled: true,
                    availableDiskBytes: { _ in 0 }
                )
                await serviceB.setEnabled(true)
                await serviceB.waitForIdle()
            }

            // 3. A renames person to "Newest" and publishes meeting Rev 2 (people NOT synced yet).
            _ = try macA.db.updatePerson(claireID, PersonChanges(name: "Newest"), at: t2)
            try await refreshTranscript(in: macA, recordingID: recID)
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            // 4. B fetches meeting Rev 2 BEFORE people sync.
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            let bSavesAfterRev2 = await transportB.saveCalls.count
            XCTAssertEqual(bSavesAfterRev2, 0, "restartB=\(restartB): B had no local edit and must not upload back")
            XCTAssertEqual(try macB.db.person(claireID)?.name, "Newest", "restartB=\(restartB): B card must accept Newest")
            XCTAssertEqual(try macA.db.person(claireID)?.name, "Newest", "restartB=\(restartB): A card must stay Newest")
            XCTAssertNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames,
                         "restartB=\(restartB): preserved pair must be forgotten after convergence")
            XCTAssertEqual(try macB.db.syncMeeting(noteID)?.lastAccepted?.peopleNames?[claireID.uuidString], "Newest")
            let transcriptB = try XCTUnwrap(try macB.db.note(noteID)?.transcript)
            XCTAssertTrue(transcriptB.contains("**Newest**"), "restartB=\(restartB): \(transcriptB)")

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }
    }

    func testManualMatchingIncomingNameWithEditsDisabledStillAcceptsNextRenameFromOrigin() async throws {
        // Mirrors seeds 3018 and 3021: with received-meeting edits disabled, manually setting the
        // local card to the exact incoming name ends divergence so subsequent renames (v4 -> v6,
        // with or without restart) propagate to the local card just like on base.
        for restartB in [false, true] {
            let suffix = restartB ? "restart" : "norestart"
            let macA = try await makeMac("disabled-conv-a-\(suffix)")
            let macB = try await makeMac("disabled-conv-b-\(suffix)")
            defer { Task { try? await macA.close(); try? await macB.close() } }

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            var transportB = FakeCloudTransport(server: server, clientID: "mac-b")

            let serviceA = CloudSyncService(
                database: macA.db,
                recordingStore: { macA.store },
                transportFactory: { transportA },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: false
            )
            let initialTransportB = transportB
            var serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { initialTransportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: false,
                availableDiskBytes: { _ in 0 }
            )

            let claireEmail = "claire.disabled.\(suffix)@example.com"
            let claireID = AppDatabase.personID(for: claireEmail)
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, 'Old', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                    """, arguments: [claireID.uuidString, claireEmail])
            }
            try await macA.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, 'New', '2026-12-01T00:00:00.000Z', '2026-12-20T00:00:00.000Z')
                    """, arguments: [claireID.uuidString, claireEmail])
            }

            let (recID, noteID, key) = try await recordAndProcess(
                in: macA,
                lines: [
                    .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                    .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
                ]
            )
            try await macA.store.assign(.new("New"), to: .group(1), in: key,
                                        externalID: claireID.uuidString, editedAt: 100, writer: "mac-a")
            try await refreshTranscript(in: macA, recordingID: recID)

            // Rev 1: A publishes, B receives (edits disabled).
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()
            XCTAssertEqual(try macB.db.person(claireID)?.name, "Old")
            XCTAssertEqual(
                try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames?[claireID.uuidString],
                SyncLastAccepted.PreservedPersonName(local: "Old", incoming: "New")
            )

            // User on B manually types the exact incoming name "New".
            _ = try macB.db.updatePerson(claireID, PersonChanges(name: "New"))
            XCTAssertEqual(try macB.db.person(claireID)?.name, "New")

            if restartB {
                await serviceB.setEnabled(false)
                let restartedTransportB = FakeCloudTransport(server: server, clientID: "mac-b")
                transportB = restartedTransportB
                serviceB = CloudSyncService(
                    database: macB.db,
                    recordingStore: { macB.store },
                    transportFactory: { restartedTransportB },
                    pollInterval: .seconds(3600),
                    editCoalesceSeconds: 0,
                    receivedMeetingEditsEnabled: false,
                    availableDiskBytes: { _ in 0 }
                )
                await serviceB.setEnabled(true)
                await serviceB.waitForIdle()
            }

            // A renames to "Renamed v4" and publishes Rev 2 -> B must accept "Renamed v4" and forget the pair.
            _ = try macA.db.updatePerson(claireID, PersonChanges(name: "Renamed v4"))
            try await refreshTranscript(in: macA, recordingID: recID)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            await serviceB.syncNow()
            await serviceB.waitForIdle()

            XCTAssertEqual(try macB.db.person(claireID)?.name, "Renamed v4",
                           "restartB=\(restartB): After manually matching incoming name with edits disabled, next rename from A must apply on B")
            XCTAssertNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames)
            XCTAssertEqual(try macB.db.syncMeeting(noteID)?.lastAccepted?.peopleNames?[claireID.uuidString], "Renamed v4")

            // A renames again to "Renamed v6" and publishes Rev 3 -> B must continue following A.
            _ = try macA.db.updatePerson(claireID, PersonChanges(name: "Renamed v6"))
            try await refreshTranscript(in: macA, recordingID: recID)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            await serviceB.syncNow()
            await serviceB.waitForIdle()

            XCTAssertEqual(try macB.db.person(claireID)?.name, "Renamed v6")
            XCTAssertEqual(try macB.db.syncMeeting(noteID)?.lastAccepted?.peopleNames?[claireID.uuidString], "Renamed v6")
            let transcriptB = try XCTUnwrap(try macB.db.note(noteID)?.transcript)
            XCTAssertTrue(transcriptB.contains("**Renamed v6**"), transcriptB)
            let bSaves = await transportB.saveCalls.count
            XCTAssertEqual(bSaves, 0)

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }
    }

    func testAfterConvergenceOnNewRenamingToOldOrThirdNameOnSecondMacUploadsWithoutLoss() async throws {
        // Test both: (a) renaming back to "Old" immediately after ItemSync convergence (no Rev 2 in between),
        // and (b) renaming to "Old" / "Third" after a meeting Rev 2 converged and forgot the pair.
        for withIntermediateMeetingRev in [false, true] {
            let suffix = withIntermediateMeetingRev ? "afterrev2" : "direct"
            let macA = try await makeItemSyncMac("conv-edit-a-\(suffix)")
            let macB = try await makeItemSyncMac("conv-edit-b-\(suffix)")
            defer { Task { try? await macA.close(); try? await macB.close() } }

            let accountHash = FakeCloudTransport.defaultAccountHash
            let itemStoreA = ItemSyncStore(database: macA.db, writer: "mac-a", accountHash: accountHash, enabled: true)
            let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

            let serviceA = CloudSyncService(
                database: macA.db,
                recordingStore: { macA.store },
                transportFactory: { transportA },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let claireEmail = "claire.reedit.\(suffix)@example.com"
            let claireID = AppDatabase.personID(for: claireEmail)
            let davidEmail = "david.reedit.\(suffix)@example.com"
            let davidID = AppDatabase.personID(for: davidEmail)
            let t1 = Date(timeIntervalSince1970: 1_797_724_800)
            let t2 = t1.addingTimeInterval(60)
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, 'Old Claire', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z'),
                           (?, ?, 'Old David', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                    """, arguments: [claireID.uuidString, claireEmail, davidID.uuidString, davidEmail])
            }
            try await macA.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, 'Old Claire', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z'),
                           (?, ?, 'Old David', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                    """, arguments: [claireID.uuidString, claireEmail, davidID.uuidString, davidEmail])
            }
            _ = try macA.db.updatePerson(claireID, PersonChanges(name: "New Claire"), at: t1)
            _ = try macA.db.updatePerson(davidID, PersonChanges(name: "New David"), at: t1)

            let (recID, noteID, key) = try await recordAndProcess(
                in: macA,
                lines: [
                    .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                    .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
                    .init(voice: 2, startSec: 8, endSec: 11, text: "David line", levelIndex: 1),
                ]
            )
            try await macA.store.assign(.new("New Claire"), to: .group(1), in: key,
                                        externalID: claireID.uuidString, editedAt: 100, writer: "mac-a")
            try await macA.store.assign(.new("New David"), to: .group(2), in: key,
                                        externalID: davidID.uuidString, editedAt: 101, writer: "mac-a")
            try await refreshTranscript(in: macA, recordingID: recID)

            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            // Converge both cards on B to "New Claire" and "New David" via ItemSyncStore.
            var itemServer: [ItemSyncKey: ItemRecord] = [:]
            try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
            XCTAssertEqual(try macB.db.person(claireID)?.name, "New Claire")
            XCTAssertEqual(try macB.db.person(davidID)?.name, "New David")

            if withIntermediateMeetingRev {
                try macA.db.rename(noteID, to: "Intermediate Rev 2")
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                XCTAssertNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames)
            }

            // On B, rename Claire back to "Old Claire" and David to a third name "Third David".
            _ = try macB.db.updatePerson(claireID, PersonChanges(name: "Old Claire"), at: t2)
            _ = try macB.db.updatePerson(davidID, PersonChanges(name: "Third David"), at: t2)
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            XCTAssertEqual(try macB.db.person(claireID)?.name, "Old Claire", "mode=\(suffix)")
            XCTAssertEqual(try macA.db.person(claireID)?.name, "Old Claire", "mode=\(suffix): renaming back to Old after convergence must reach A")
            XCTAssertEqual(try macB.db.person(davidID)?.name, "Third David", "mode=\(suffix)")
            XCTAssertEqual(try macA.db.person(davidID)?.name, "Third David", "mode=\(suffix): renaming to Third after convergence must reach A")

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }
    }

    func testPeopleBeforeMeetingAndMeetingBeforePeopleDeliveryOrdersProduceIdenticalResult() async throws {
        struct Outcome: Equatable {
            let cardA: String
            let cardB: String
            let transcriptBHasNewest: Bool
            let transcriptBHasOld: Bool
            let bMeetingSaves: Int
            let preservedEmpty: Bool
            let acceptedNameB: String?
        }

        func runOrder(peopleFirst: Bool) async throws -> Outcome {
            let tag = peopleFirst ? "people-first" : "meeting-first"
            let macA = try await makeItemSyncMac("order-a-\(tag)")
            let macB = try await makeItemSyncMac("order-b-\(tag)")
            defer { Task { try? await macA.close(); try? await macB.close() } }

            let accountHash = FakeCloudTransport.defaultAccountHash
            let itemStoreA = ItemSyncStore(database: macA.db, writer: "mac-a", accountHash: accountHash, enabled: true)
            let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

            let serviceA = CloudSyncService(
                database: macA.db,
                recordingStore: { macA.store },
                transportFactory: { transportA },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let claireEmail = "claire.order.\(tag)@example.com"
            let claireID = AppDatabase.personID(for: claireEmail)
            let t1 = Date(timeIntervalSince1970: 1_797_724_800)
            let t2 = t1.addingTimeInterval(60)
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, 'Old', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                    """, arguments: [claireID.uuidString, claireEmail])
            }
            try await macA.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, 'Old', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                    """, arguments: [claireID.uuidString, claireEmail])
            }
            _ = try macA.db.updatePerson(claireID, PersonChanges(name: "New"), at: t1)

            let (recID, noteID, key) = try await recordAndProcess(
                in: macA,
                lines: [
                    .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                    .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
                ]
            )
            try await macA.store.assign(.new("New"), to: .group(1), in: key,
                                        externalID: claireID.uuidString, editedAt: 100, writer: "mac-a")
            try await refreshTranscript(in: macA, recordingID: recID)

            // Rev 1 + ItemSync convergence to "New".
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()
            var itemServer: [ItemSyncKey: ItemRecord] = [:]
            try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
            XCTAssertEqual(try macB.db.person(claireID)?.name, "New")

            // A renames to "Newest" and publishes both meeting Rev 2 and person item.
            _ = try macA.db.updatePerson(claireID, PersonChanges(name: "Newest"), at: t2)
            try await refreshTranscript(in: macA, recordingID: recID)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            try syncItemStores(itemStoreA, itemStoreB, server: &itemServer, pushA: true, pushB: false, deliverA: true, deliverB: false)

            if peopleFirst {
                // Deliver people first, then meeting.
                try syncItemStores(itemStoreA, itemStoreB, server: &itemServer, pushA: false, pushB: false, deliverA: false, deliverB: true)
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                await serviceA.syncNow()
                await serviceA.waitForIdle()
            } else {
                // Deliver meeting first, then people.
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                try syncItemStores(itemStoreA, itemStoreB, server: &itemServer, pushA: false, pushB: false, deliverA: true, deliverB: true)
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                await serviceA.syncNow()
                await serviceA.waitForIdle()
            }

            let transcriptB = try XCTUnwrap(try macB.db.note(noteID)?.transcript)
            let bSaves = await transportB.saveCalls.count
            let syncB = try macB.db.syncMeeting(noteID)
            let result = Outcome(
                cardA: try macA.db.person(claireID)?.name ?? "",
                cardB: try macB.db.person(claireID)?.name ?? "",
                transcriptBHasNewest: transcriptB.contains("**Newest**"),
                transcriptBHasOld: transcriptB.contains("**Old**"),
                bMeetingSaves: bSaves,
                preservedEmpty: syncB?.lastAccepted?.preservedPeopleNames == nil,
                acceptedNameB: syncB?.lastAccepted?.peopleNames?[claireID.uuidString]
            )
            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
            return result
        }

        let peopleFirst = try await runOrder(peopleFirst: true)
        let meetingFirst = try await runOrder(peopleFirst: false)
        XCTAssertEqual(peopleFirst, meetingFirst, "Both delivery orders must converge to the exact same state")
        XCTAssertEqual(peopleFirst.cardA, "Newest")
        XCTAssertEqual(peopleFirst.cardB, "Newest")
        XCTAssertTrue(peopleFirst.transcriptBHasNewest)
        XCTAssertFalse(peopleFirst.transcriptBHasOld)
        XCTAssertEqual(peopleFirst.bMeetingSaves, 0)
        XCTAssertTrue(peopleFirst.preservedEmpty)
        XCTAssertEqual(peopleFirst.acceptedNameB, "Newest")
    }

    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func int(in range: Range<Int>) -> Int {
            range.lowerBound + Int(next() % UInt64(range.count))
        }
        mutating func bool() -> Bool { (next() >> 63) == 1 }
    }

    private struct RandomizedActionCounters: Sendable {
        var editsOnA = 0
        var editsOnB = 0
        var peopleBeforeMeeting = 0
        var meetingBeforePeople = 0
        var lostResponsesOnB = 0
        var restartsB = 0
        var clears = 0
        var revertsToOld = 0
        var midImportEditsOnB = 0
        var automaticMidImportOnB = 0
        var abortedImportsOnB = 0
        var abortedWithNewerRevisionOnB = 0
        var abortedSamePkgWithStaleMarkOnB = 0
        var calendarBetweenImportAndDrainOnB = 0
        var drainDBErrorsOnB = 0
        var meetingDeletionsOnB = 0
        var otherParticipantWithExternalOnB = 0
        var drainQueueEditsOnB = 0
        var editsMatchingConcurrentExternalOnB = 0
        var partialUploadsOnB = 0
        var distinctPersonEdits = 0
        var editsEnabledRuns = 0
        var editsDisabledRuns = 0

        mutating func add(_ other: RandomizedActionCounters) {
            editsOnA += other.editsOnA
            editsOnB += other.editsOnB
            peopleBeforeMeeting += other.peopleBeforeMeeting
            meetingBeforePeople += other.meetingBeforePeople
            lostResponsesOnB += other.lostResponsesOnB
            restartsB += other.restartsB
            clears += other.clears
            revertsToOld += other.revertsToOld
            midImportEditsOnB += other.midImportEditsOnB
            automaticMidImportOnB += other.automaticMidImportOnB
            abortedImportsOnB += other.abortedImportsOnB
            abortedWithNewerRevisionOnB += other.abortedWithNewerRevisionOnB
            abortedSamePkgWithStaleMarkOnB += other.abortedSamePkgWithStaleMarkOnB
            calendarBetweenImportAndDrainOnB += other.calendarBetweenImportAndDrainOnB
            drainDBErrorsOnB += other.drainDBErrorsOnB
            meetingDeletionsOnB += other.meetingDeletionsOnB
            otherParticipantWithExternalOnB += other.otherParticipantWithExternalOnB
            drainQueueEditsOnB += other.drainQueueEditsOnB
            editsMatchingConcurrentExternalOnB += other.editsMatchingConcurrentExternalOnB
            partialUploadsOnB += other.partialUploadsOnB
            distinctPersonEdits += other.distinctPersonEdits
            editsEnabledRuns += other.editsEnabledRuns
            editsDisabledRuns += other.editsDisabledRuns
        }
    }

    private struct SimulatedImportAbortError: Error {}

    private actor OneShotLostResponse {
        private var fired = false
        func take() -> Bool {
            if fired { return false }
            fired = true
            return true
        }
        func didFire() -> Bool { fired }
    }

    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        init(_ initial: Date) { self.current = initial }
        func now() -> Date { lock.withLock { current } }
        func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    }

    private nonisolated func runRandomizedTwoMacScenario(
        seed: UInt64,
        editsEnabled: Bool,
        tag: String,
        steps: Int,
        pooledStores: (dirA: URL, storeA: MeetingStore, dirB: URL, storeB: MeetingStore)? = nil,
        counters: inout RandomizedActionCounters
    ) async throws {
        if editsEnabled { counters.editsEnabledRuns += 1 } else { counters.editsDisabledRuns += 1 }
        let macA: MacRig
        let macB: MacRig
        let closeStores: Bool
        if let pooledStores {
            macA = MacRig(dir: pooledStores.dirA, db: try AppDatabase(url: nil, itemSyncEnabled: true), store: pooledStores.storeA)
            macB = MacRig(dir: pooledStores.dirB, db: try AppDatabase(url: nil, itemSyncEnabled: true), store: pooledStores.storeB)
            closeStores = false
        } else {
            macA = try await makeItemSyncMac("rand-a-\(tag)")
            macB = try await makeItemSyncMac("rand-b-\(tag)")
            closeStores = true
        }
        defer {
            if closeStores {
                Task { try? await macA.close(); try? await macB.close() }
            }
        }

        let accountHash = FakeCloudTransport.defaultAccountHash
        let itemStoreA = ItemSyncStore(database: macA.db, writer: "mac-a", accountHash: accountHash, enabled: true)
        let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        var transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let clockB = MutableClock(Date())

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: editsEnabled
        )
        let initialTransportB = transportB
        var serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { initialTransportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: editsEnabled,
            availableDiskBytes: { _ in 0 },
            now: { clockB.now() }
        )

        let claireEmail = "claire.rand.\(tag)@example.com"
        let claireID = AppDatabase.personID(for: claireEmail)
        let evanEmail = "evan.rand.\(tag)@example.com"
        let evanID = AppDatabase.personID(for: evanEmail)
        let noraEmail = "nora.rand.\(tag)@example.com"
        let noraID = AppDatabase.personID(for: noraEmail)
        let t1 = Date(timeIntervalSince1970: 1_797_724_800)

        for mac in [macA, macB] {
            try await mac.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, 'Claire Old', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z'),
                           (?, ?, 'Evan Old', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z'),
                           (?, ?, 'Nora Old', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                    """, arguments: [claireID.uuidString, claireEmail, evanID.uuidString, evanEmail, noraID.uuidString, noraEmail])
            }
        }
        _ = try macA.db.updatePerson(claireID, PersonChanges(name: "Claire New"), at: t1)
        _ = try macA.db.updatePerson(evanID, PersonChanges(name: "Evan New"), at: t1)
        _ = try macA.db.updatePerson(noraID, PersonChanges(name: "Nora New"), at: t1)

        let (rec1, note1, key1) = try await recordAndProcess(
            in: macA,
            startedAt: t1.addingTimeInterval(200),
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start M1"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Claire M1", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "Evan M1", levelIndex: 1),
            ]
        )
        try await macA.store.assign(.new("Claire New"), to: .group(1), in: key1,
                                    externalID: claireID.uuidString, editedAt: 100, writer: "mac-a")
        try await macA.store.assign(.new("Evan New"), to: .group(2), in: key1,
                                    externalID: evanID.uuidString, editedAt: 101, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: rec1)

        let (rec2, note2, key2) = try await recordAndProcess(
            in: macA,
            startedAt: t1.addingTimeInterval(100),
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start M2"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Claire M2", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "Evan M2", levelIndex: 1),
            ]
        )
        try await macA.store.assign(.new("Claire New"), to: .group(1), in: key2,
                                    externalID: claireID.uuidString, editedAt: 102, writer: "mac-a")
        try await macA.store.assign(.new("Evan New"), to: .group(2), in: key2,
                                    externalID: evanID.uuidString, editedAt: 103, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: rec2)

        let (rec3, note3, key3) = try await recordAndProcess(
            in: macA,
            startedAt: t1,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start M3"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Nora M3", levelIndex: 0),
            ]
        )
        try await macA.store.assign(.new("Nora New"), to: .group(1), in: key3,
                                    externalID: noraID.uuidString, editedAt: 104, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: rec3)

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        let initialBSaves = await transportB.saveCalls.count
        XCTAssertEqual(initialBSaves, 0, "\(tag): B must not upload on initial import of M1, M2, and M3")

        // Seed one small own synced recording and a calendar meeting on B so calendar backfill
        // exercises the `ownOnly = true` path in `syncDirtyPeople`.
        let calBackfillID = UUID()
        let calBackfillStamp = AppDatabase.timestamp(t1)
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                VALUES (?, ?, ?, 'cal', 'Work', 'Rand Cal Backfill', ?, ?, '')
                """, arguments: [calBackfillID.uuidString, calBackfillID.uuidString, calBackfillStamp, calBackfillStamp, calBackfillStamp])
        }
        _ = try await recordAndProcess(
            in: macB,
            lines: [.init(voice: nil, startSec: 0, endSec: 2, text: "B Own Meeting")]
        )
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        var itemServer: [ItemSyncKey: ItemRecord] = [:]
        var rng = SplitMix64(state: seed)
        let sharedPeople: [(id: UUID, email: String, old: String, prefix: String)] = [
            (id: claireID, email: claireEmail, old: "Claire Old", prefix: "Claire"),
            (id: evanID, email: evanEmail, old: "Evan Old", prefix: "Evan"),
        ]
        let allPeople: [(id: UUID, email: String, old: String, prefix: String)] = [
            sharedPeople[0],
            sharedPeople[1],
            (id: noraID, email: noraEmail, old: "Nora Old", prefix: "Nora"),
        ]
        var stepTime = Date(timeIntervalSince1970: 1_800_000_000)
        var m2AliveOnB = true

        for step in 1...steps {
            stepTime.addTimeInterval(10)
            if m2AliveOnB && step == max(2, steps / 2) {
                if let note2Row = try macB.db.note(note2) {
                    try await macB.db.commitNoteDeletion(note2Row, at: stepTime)
                    m2AliveOnB = false
                    counters.meetingDeletionsOnB += 1
                    let idxData = try macB.db.syncStateValue(forKey: AppDatabase.preservedPeopleNotesIndexKey)
                    let idxMap: [String: [String]]
                    if let idxData {
                        idxMap = try JSONDecoder().decode([String: [String]].self, from: idxData)
                    } else {
                        idxMap = [:]
                    }
                    XCTAssertNil(idxMap[note2.uuidString], "\(tag) step \(step): deleting M2 must clear preserved index entry")
                }
            }
            let personIndex = rng.int(in: 0..<allPeople.count)
            let person = allPeople[personIndex]
            let isDistinctPerson = (person.id == noraID)
            let other = isDistinctPerson ? sharedPeople[0] : sharedPeople[1 - personIndex]
            let targetNoteForSingleImport = isDistinctPerson ? note3 : note1
            if isDistinctPerson { counters.distinctPersonEdits += 1 }
            let editorIsA = rng.bool()
            let deliverPeopleFirst = rng.bool()
            let doRestartB = (rng.int(in: 0..<4) == 0)
            let aMode = (editsEnabled && editorIsA) ? rng.int(in: 0..<4) : 0
            let bMode = (editsEnabled && !editorIsA) ? rng.int(in: 0..<8) : 0
            let injectMidImportOnB = (aMode == 1)
            let injectAutoMidImportOnB = (aMode == 2)
            let injectAbortBetweenStepsOnB = (aMode == 3)
            let injectOtherWithExternalOnB = (bMode == 1 && !isDistinctPerson)
            let injectDrainQueueEditOnB = (bMode == 2)
            let injectLostResponseOnB = (bMode == 3)
            let injectMatchingExternalSaveOnB = (bMode == 4)
            let injectPartialUploadOnB = (bMode == 5)
            let injectCalBetweenImportAndDrainOnB = (bMode == 6)
            let injectOneShotDrainDBErrorOnB = (bMode == 7)

            if editorIsA { counters.editsOnA += 1 } else { counters.editsOnB += 1 }
            if deliverPeopleFirst { counters.peopleBeforeMeeting += 1 } else { counters.meetingBeforePeople += 1 }
            if doRestartB { counters.restartsB += 1 }

            let targetName: String
            switch rng.int(in: 0..<4) {
            case 0: targetName = person.old
            case 1: targetName = "\(person.prefix) New"
            case 2: targetName = ""
            default: targetName = "\(person.prefix) S\(step)"
            }

            let bSavesBefore = await transportB.saveCalls.count
            let editorDB: AppDatabase = editorIsA ? macA.db : macB.db
            let currentNameOnEditor = try editorDB.person(person.id)?.name ?? ""
            let desiredName = currentNameOnEditor == targetName ? "\(person.prefix) Alt \(step)" : targetName
            if desiredName.isEmpty { counters.clears += 1 }
            if desiredName == person.old { counters.revertsToOld += 1 }

            var expectedName = desiredName
            if editorIsA {
                _ = try macA.db.updatePerson(person.id, PersonChanges(name: desiredName), at: stepTime)
                if isDistinctPerson {
                    try await refreshTranscript(in: macA, recordingID: rec3)
                } else {
                    try await refreshTranscript(in: macA, recordingID: rec1)
                    try await refreshTranscript(in: macA, recordingID: rec2)
                }
                expectedName = try macA.db.person(person.id)?.name ?? ""
            } else if !injectDrainQueueEditOnB && !injectMatchingExternalSaveOnB && !injectPartialUploadOnB && !injectCalBetweenImportAndDrainOnB && !injectOneShotDrainDBErrorOnB {
                _ = try macB.db.updatePerson(person.id, PersonChanges(name: desiredName), at: stepTime)
                expectedName = try macB.db.person(person.id)?.name ?? ""
            }

            if doRestartB {
                await serviceB.setEnabled(false)
                let restartedTransportB = FakeCloudTransport(server: server, clientID: "mac-b")
                transportB = restartedTransportB
                serviceB = CloudSyncService(
                    database: macB.db,
                    recordingStore: { macB.store },
                    transportFactory: { restartedTransportB },
                    pollInterval: .seconds(3600),
                    editCoalesceSeconds: 0,
                    receivedMeetingEditsEnabled: editsEnabled,
                    availableDiskBytes: { _ in 0 },
                    now: { clockB.now() }
                )
            }

            if injectMidImportOnB {
                if doRestartB {
                    await serviceB.setEnabled(true)
                    await serviceB.waitForIdle()
                }
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                try syncItemStores(itemStoreA, itemStoreB, server: &itemServer, pushA: true, pushB: false, deliverA: true, deliverB: false)

                let allServerRecords = await server.fetch(since: 0).records
                if let recM1 = allServerRecords.last(where: { $0.recordName == targetNoteForSingleImport.uuidString }),
                   let metaM1 = recM1.metadata {
                    let pkgM1 = SyncMeetingPackage(metadata: metaM1, compressedContent: recM1.compressedContent)
                    let midHook: SyncImportStep = rng.bool() ? .afterRecordingDB : .afterAppDB
                    let currentBName = try macB.db.person(person.id)?.name ?? ""
                    let midCandidate: String = rng.bool() ? "\(person.prefix) Mid\(step)" : ""
                    let midName: String = (midCandidate == desiredName || midCandidate == currentBName)
                        ? "\(person.prefix) MidAlt\(step)"
                        : midCandidate
                    let midTime = stepTime.addingTimeInterval(2)
                    let dbB = macB.db
                    let pid = person.id
                    let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: editsEnabled)
                    _ = try await transferB.importPackage(
                        pkgM1,
                        accountHash: accountHash,
                        localWriter: "mac-b",
                        now: midTime,
                        beforeStep: { hook in
                            if hook == midHook {
                                _ = try dbB.updatePerson(pid, PersonChanges(name: midName), at: midTime)
                            }
                        }
                    )
                    counters.midImportEditsOnB += 1
                    if midName.isEmpty { counters.clears += 1 }
                    expectedName = midName
                    XCTAssertNil(
                        try macB.db.syncMeeting(targetNoteForSingleImport)?.lastAccepted?.preservedPeopleNames?[person.id.uuidString],
                        "\(tag) step \(step): mid-import manual edit must not restore preserved pair"
                    )
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                    await serviceA.syncNow()
                    await serviceA.waitForIdle()
                    try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                    await serviceA.syncNow()
                    await serviceA.waitForIdle()
                }
            } else if injectAutoMidImportOnB {
                if doRestartB {
                    await serviceB.setEnabled(true)
                    await serviceB.waitForIdle()
                }
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                try syncItemStores(itemStoreA, itemStoreB, server: &itemServer, pushA: true, pushB: false, deliverA: true, deliverB: false)

                let allServerRecords = await server.fetch(since: 0).records
                if let recM1 = allServerRecords.last(where: { $0.recordName == targetNoteForSingleImport.uuidString }),
                   let metaM1 = recM1.metadata {
                    let pkgM1 = SyncMeetingPackage(metadata: metaM1, compressedContent: recM1.compressedContent)
                    let midHook: SyncImportStep = rng.bool() ? .afterRecordingDB : .afterAppDB
                    let extName = "\(person.prefix) AutoExt\(step)"
                    let extMicros = Int64(stepTime.timeIntervalSince1970 * 1_000_000) + 500
                    let personEmail = person.email
                    let itemKey = ItemSyncKey(kind: ItemSyncKind.person, id: person.id.uuidString)
                    let nextItemRev = (itemServer[itemKey]?.version?.revision ?? 0) + 1
                    let extRecord = makeSingleRemotePersonRecord(
                        id: person.id,
                        email: personEmail,
                        name: extName,
                        revision: nextItemRev,
                        micros: extMicros,
                        updatedAt: AppDatabase.timestamp(stepTime.addingTimeInterval(1))
                    )
                    let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: editsEnabled)
                    let bSavesBeforeAuto = await transportB.saveCalls.count
                    _ = try await transferB.importPackage(
                        pkgM1,
                        accountHash: accountHash,
                        localWriter: "mac-b",
                        now: stepTime.addingTimeInterval(1),
                        beforeStep: { hook in
                            if hook == midHook {
                                _ = try itemStoreB.applyRemoteBatch([extRecord])
                            }
                        }
                    )
                    counters.automaticMidImportOnB += 1
                    XCTAssertEqual(try macB.db.syncMeeting(targetNoteForSingleImport)?.stage, .synced,
                                   "\(tag) step \(step): automatic mid-import change must not mark meeting pending")
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                    let bSavesAfterAuto = await transportB.saveCalls.count
                    XCTAssertEqual(bSavesAfterAuto, bSavesBeforeAuto,
                                   "\(tag) step \(step): automatic mid-import change must produce 0 uploads from B")
                    // Converge B's card to A's authoritative edit via ItemSync at a newer revision.
                    let convergedRecord = makeSingleRemotePersonRecord(
                        id: person.id,
                        email: personEmail,
                        name: desiredName,
                        revision: nextItemRev + 1,
                        micros: extMicros + 5_000_000,
                        updatedAt: AppDatabase.timestamp(stepTime.addingTimeInterval(3))
                    )
                    itemServer[itemKey] = convergedRecord
                    _ = try itemStoreA.applyRemoteBatch([convergedRecord])
                    _ = try itemStoreB.applyRemoteBatch([convergedRecord])
                    await serviceA.syncNow()
                    await serviceA.waitForIdle()
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                }
            } else if injectAbortBetweenStepsOnB {
                if doRestartB {
                    await serviceB.setEnabled(true)
                    await serviceB.waitForIdle()
                }
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                try syncItemStores(itemStoreA, itemStoreB, server: &itemServer, pushA: true, pushB: false, deliverA: true, deliverB: false)

                let allServerRecords = await server.fetch(since: 0).records
                if let recM1 = allServerRecords.last(where: { $0.recordName == targetNoteForSingleImport.uuidString }),
                   let metaM1 = recM1.metadata {
                    let pkgM1 = SyncMeetingPackage(metadata: metaM1, compressedContent: recM1.compressedContent)
                    let abortPoint: SyncImportStep = rng.bool() ? .afterAppDB : .afterRecordingDB
                    let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: editsEnabled)
                    do {
                        _ = try await transferB.importPackage(
                            pkgM1,
                            accountHash: accountHash,
                            localWriter: "mac-b",
                            now: stepTime.addingTimeInterval(1),
                            beforeStep: { hook in
                                if hook == abortPoint {
                                    throw SimulatedImportAbortError()
                                }
                            }
                        )
                    } catch is SimulatedImportAbortError {
                        // Simulated crash at `.afterRecordingDB` or `.afterAppDB`.
                    }
                    counters.abortedImportsOnB += 1

                    let abortMode = rng.int(in: 0..<4)
                    if abortMode == 0 {
                        let currentBName = try macB.db.person(person.id)?.name ?? ""
                        let postAbortCand = "\(person.prefix) AbortMan\(step)"
                        let postAbortName = (postAbortCand == desiredName || postAbortCand == currentBName)
                            ? "\(person.prefix) AbortManAlt\(step)"
                            : postAbortCand
                        _ = try macB.db.updatePerson(person.id, PersonChanges(name: postAbortName), at: stepTime.addingTimeInterval(2))
                        _ = try await transferB.importPackage(
                            pkgM1,
                            accountHash: accountHash,
                            localWriter: "mac-b",
                            now: stepTime.addingTimeInterval(3)
                        )
                        expectedName = postAbortName
                        XCTAssertNil(try macB.db.syncStateValue(forKey: AppDatabase.pendingImportPeopleKey),
                                     "\(tag) step \(step): pending import state must be cleared after retry")
                        await serviceB.syncNow()
                        await serviceB.waitForIdle()
                        await serviceA.syncNow()
                        await serviceA.waitForIdle()
                        try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
                        await serviceB.syncNow()
                        await serviceB.waitForIdle()
                        await serviceA.syncNow()
                        await serviceA.waitForIdle()
                    } else if abortMode == 1 {
                        let bSavesBeforeRetry = await transportB.saveCalls.count
                        _ = try await transferB.importPackage(
                            pkgM1,
                            accountHash: accountHash,
                            localWriter: "mac-b",
                            now: stepTime.addingTimeInterval(2)
                        )
                        XCTAssertNil(try macB.db.syncStateValue(forKey: AppDatabase.pendingImportPeopleKey),
                                     "\(tag) step \(step): pending import state must be cleared after retry")
                        XCTAssertEqual(try macB.db.syncMeeting(targetNoteForSingleImport)?.stage, .synced,
                                       "\(tag) step \(step): abort+retry without manual edit must stay synced")
                        await serviceB.syncNow()
                        await serviceB.waitForIdle()
                        let bSavesAfterRetry = await transportB.saveCalls.count
                        XCTAssertEqual(bSavesAfterRetry, bSavesBeforeRetry,
                                       "\(tag) step \(step): abort+retry without manual edit must upload 0 times")
                        try syncItemStores(itemStoreA, itemStoreB, server: &itemServer, pushA: false, pushB: false, deliverA: true, deliverB: true)
                    } else if abortMode == 2 {
                        // Retry on a NEWER peer revision after manual clear + Calendar fill on B:
                        // A's newer revision must win with 0 uploads for `targetNoteForSingleImport` from B.
                        _ = try macB.db.updatePerson(person.id, PersonChanges(name: ""), at: stepTime.addingTimeInterval(2))
                        let calAbortTime = stepTime.addingTimeInterval(3)
                        let calAbortName = "CalAbort\(person.prefix)\(step)"
                        try await macB.db.writer.write { db in
                            _ = try AppDatabase.storeMeetingPeople(
                                calBackfillID,
                                [CalendarParticipant(email: person.email, name: calAbortName)],
                                at: calAbortTime,
                                in: db
                            )
                        }
                        let newerAName = "\(person.prefix) NewerA\(step)"
                        _ = try macA.db.updatePerson(person.id, PersonChanges(name: newerAName), at: stepTime.addingTimeInterval(4))
                        if isDistinctPerson {
                            try await refreshTranscript(in: macA, recordingID: rec3)
                        } else {
                            try await refreshTranscript(in: macA, recordingID: rec1)
                            try await refreshTranscript(in: macA, recordingID: rec2)
                        }
                        await serviceA.syncNow()
                        await serviceA.waitForIdle()

                        let newerRecords = await server.fetch(since: 0).records
                        if let recNewer = newerRecords.last(where: { $0.recordName == targetNoteForSingleImport.uuidString }),
                           let metaNewer = recNewer.metadata {
                            let pkgNewer = SyncMeetingPackage(metadata: metaNewer, compressedContent: recNewer.compressedContent)
                            let targetSavesBefore = await transportB.saveCalls.filter { $0.metadata.noteID == targetNoteForSingleImport }.count
                            _ = try await transferB.importPackage(
                                pkgNewer,
                                accountHash: accountHash,
                                localWriter: "mac-b",
                                now: stepTime.addingTimeInterval(5)
                            )
                            XCTAssertNil(try macB.db.syncStateValue(forKey: AppDatabase.pendingImportPeopleKey),
                                         "\(tag) step \(step): pending import state must be cleared after newer-rev retry")
                            XCTAssertEqual(try macB.db.syncMeeting(targetNoteForSingleImport)?.stage, .synced,
                                           "\(tag) step \(step): newer-rev retry after clear+calendar must stay synced")
                            XCTAssertNil(try macB.db.syncMeeting(targetNoteForSingleImport)?.lastAccepted?.pendingManualPeople?[person.id.uuidString],
                                         "\(tag) step \(step): newer-rev retry must drop person from pendingManualPeople")
                            // If M2 is alive on B and shares `person`, also import M2's newer revision before syncNow
                            // so `drainDirtyPeople` settles both shared meetings cleanly.
                            if !isDistinctPerson && m2AliveOnB,
                               let recM2Newer = newerRecords.last(where: { $0.recordName == note2.uuidString }),
                               let metaM2Newer = recM2Newer.metadata {
                                let pkgM2Newer = SyncMeetingPackage(metadata: metaM2Newer, compressedContent: recM2Newer.compressedContent)
                                _ = try await transferB.importPackage(
                                    pkgM2Newer,
                                    accountHash: accountHash,
                                    localWriter: "mac-b",
                                    now: stepTime.addingTimeInterval(5)
                                )
                            }
                            await serviceB.syncNow()
                            await serviceB.waitForIdle()
                            let targetSavesAfter = await transportB.saveCalls.filter { $0.metadata.noteID == targetNoteForSingleImport }.count
                            XCTAssertEqual(targetSavesAfter, targetSavesBefore,
                                           "\(tag) step \(step): newer-rev retry after clear+calendar must upload 0 times")
                            XCTAssertEqual(try macA.db.person(person.id)?.name, newerAName,
                                           "\(tag) step \(step): Mac A must keep newerAName")
                            let itemKey = ItemSyncKey(kind: ItemSyncKind.person, id: person.id.uuidString)
                            let nextItemRev = (itemServer[itemKey]?.version?.revision ?? 0) + 1
                            let convergeRec = makeSingleRemotePersonRecord(
                                id: person.id,
                                email: person.email,
                                name: newerAName,
                                revision: nextItemRev,
                                micros: Int64(stepTime.timeIntervalSince1970 * 1_000_000) + 6_000_000,
                                updatedAt: AppDatabase.timestamp(stepTime.addingTimeInterval(6))
                            )
                            itemServer[itemKey] = convergeRec
                            _ = try itemStoreA.applyRemoteBatch([convergeRec])
                            _ = try itemStoreB.applyRemoteBatch([convergeRec])
                            await serviceB.syncNow()
                            await serviceB.waitForIdle()
                            await serviceA.syncNow()
                            await serviceA.waitForIdle()
                            expectedName = newerAName
                            counters.abortedWithNewerRevisionOnB += 1
                        }
                    } else {
                        // Rule 2a: stale `pendingManualPeople` on `existingSync` + calendar fill + abort at `.afterAppDB`
                        // followed by retrying the EXACT SAME package must NOT reapply stale `pendingManualPeople`.
                        _ = try await transferB.importPackage(pkgM1, accountHash: accountHash, localWriter: "mac-b", now: stepTime.addingTimeInterval(2))
                        _ = try macB.db.updatePerson(person.id, PersonChanges(name: ""), at: stepTime.addingTimeInterval(3))
                        await transportB.setSaveMeetingHook { _ in
                            throw CloudSyncTransportError(domain: "ck", code: 3, category: .networkTransient)
                        }
                        await serviceB.syncNow()
                        await serviceB.waitForIdle()
                        await transportB.setSaveMeetingHook(nil)
                        let calSameTime = stepTime.addingTimeInterval(4)
                        let calSameName = "CalSame\(person.prefix)\(step)"
                        try await macB.db.writer.write { db in
                            _ = try AppDatabase.storeMeetingPeople(
                                calBackfillID,
                                [CalendarParticipant(email: person.email, name: calSameName)],
                                at: calSameTime,
                                in: db
                            )
                        }
                        let sameAName = "\(person.prefix) SameA\(step)"
                        _ = try macA.db.updatePerson(person.id, PersonChanges(name: sameAName), at: stepTime.addingTimeInterval(5))
                        if isDistinctPerson {
                            try await refreshTranscript(in: macA, recordingID: rec3)
                        } else {
                            try await refreshTranscript(in: macA, recordingID: rec1)
                            try await refreshTranscript(in: macA, recordingID: rec2)
                        }
                        await serviceA.syncNow()
                        await serviceA.waitForIdle()
                        let sameRecords = await server.fetch(since: 0).records
                        if let recSame = sameRecords.last(where: { $0.recordName == targetNoteForSingleImport.uuidString }),
                           let metaSame = recSame.metadata {
                            let pkgSame = SyncMeetingPackage(metadata: metaSame, compressedContent: recSame.compressedContent)
                            do {
                                _ = try await transferB.importPackage(
                                    pkgSame,
                                    accountHash: accountHash,
                                    localWriter: "mac-b",
                                    now: stepTime.addingTimeInterval(6),
                                    beforeStep: { hook in
                                        if hook == .afterAppDB { throw SimulatedImportAbortError() }
                                    }
                                )
                            } catch is SimulatedImportAbortError {}
                            let targetSavesBefore = await transportB.saveCalls.filter { $0.metadata.noteID == targetNoteForSingleImport }.count
                            _ = try await transferB.importPackage(pkgSame, accountHash: accountHash, localWriter: "mac-b", now: stepTime.addingTimeInterval(6))
                            XCTAssertEqual(try macB.db.syncMeeting(targetNoteForSingleImport)?.stage, .synced,
                                           "\(tag) step \(step): same-package abort retry must stay synced")
                            XCTAssertNil(try macB.db.syncMeeting(targetNoteForSingleImport)?.lastAccepted?.pendingManualPeople?[person.id.uuidString],
                                         "\(tag) step \(step): same-package abort retry must not reapply stale pendingManualPeople")
                            if !isDistinctPerson && m2AliveOnB,
                               let recM2Same = sameRecords.last(where: { $0.recordName == note2.uuidString }),
                               let metaM2Same = recM2Same.metadata {
                                let pkgM2Same = SyncMeetingPackage(metadata: metaM2Same, compressedContent: recM2Same.compressedContent)
                                _ = try await transferB.importPackage(pkgM2Same, accountHash: accountHash, localWriter: "mac-b", now: stepTime.addingTimeInterval(6))
                            }
                            clockB.advance(by: 60)
                            await serviceB.syncNow()
                            await serviceB.waitForIdle()
                            let targetSavesAfter = await transportB.saveCalls.filter { $0.metadata.noteID == targetNoteForSingleImport }.count
                            XCTAssertEqual(targetSavesAfter, targetSavesBefore,
                                           "\(tag) step \(step): same-package abort retry must upload 0 times")
                            XCTAssertEqual(try macA.db.person(person.id)?.name, sameAName)
                            let itemKey = ItemSyncKey(kind: ItemSyncKind.person, id: person.id.uuidString)
                            let nextItemRev = (itemServer[itemKey]?.version?.revision ?? 0) + 1
                            let convergeRec = makeSingleRemotePersonRecord(
                                id: person.id,
                                email: person.email,
                                name: sameAName,
                                revision: nextItemRev,
                                micros: Int64(stepTime.timeIntervalSince1970 * 1_000_000) + 7_000_000,
                                updatedAt: AppDatabase.timestamp(stepTime.addingTimeInterval(7))
                            )
                            itemServer[itemKey] = convergeRec
                            _ = try itemStoreA.applyRemoteBatch([convergeRec])
                            _ = try itemStoreB.applyRemoteBatch([convergeRec])
                            await serviceB.syncNow()
                            await serviceB.waitForIdle()
                            await serviceA.syncNow()
                            await serviceA.waitForIdle()
                            expectedName = sameAName
                            counters.abortedSamePkgWithStaleMarkOnB += 1
                        }
                    }
                }
            } else if injectOtherWithExternalOnB {
                // Before B uploads its manual edit to `person`, apply an external update (late ItemSync
                // or calendar backfill) to `other` on B. Perform two consecutive uploads of `person` and
                // assert `other`'s accepted name is never overwritten on A or in cloud packages.
                let otherExpected = try macA.db.person(other.id)?.name ?? ""
                let otherBName = try macB.db.person(other.id)?.name ?? ""
                let otherItemKey = ItemSyncKey(kind: ItemSyncKind.person, id: other.id.uuidString)
                let nextOtherRev = (itemServer[otherItemKey]?.version?.revision ?? 0) + 1
                let extMicros = Int64(stepTime.timeIntervalSince1970 * 1_000_000) + 500
                if otherBName.isEmpty {
                    let calName = "Cal \(other.prefix) \(step)"
                    let calTime = stepTime.addingTimeInterval(1)
                    try await macB.db.writer.write { db in
                        _ = try AppDatabase.storeMeetingPeople(
                            calBackfillID,
                            [CalendarParticipant(email: other.email, name: calName)],
                            at: calTime,
                            in: db
                        )
                    }
                } else {
                    let extName = "\(other.prefix) LateExt\(step)"
                    let extRec = makeSingleRemotePersonRecord(
                        id: other.id,
                        email: other.email,
                        name: extName,
                        revision: nextOtherRev,
                        micros: extMicros,
                        updatedAt: AppDatabase.timestamp(stepTime.addingTimeInterval(1))
                    )
                    _ = try itemStoreB.applyRemoteBatch([extRec])
                }

                if doRestartB {
                    await serviceB.setEnabled(true)
                    await serviceB.waitForIdle()
                } else {
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                }
                await serviceA.syncNow()
                await serviceA.waitForIdle()

                XCTAssertEqual(try macA.db.person(other.id)?.name, otherExpected,
                               "\(tag) step \(step): upload #1 of other participant leaked external name onto A")
                XCTAssertEqual(try macA.db.person(person.id)?.name, expectedName,
                               "\(tag) step \(step): upload #1 lost edited participant")

                // Second consecutive upload of `person` from B while `other` still holds its external card name.
                let followName = "\(person.prefix) Follow\(step)"
                _ = try macB.db.updatePerson(person.id, PersonChanges(name: followName), at: stepTime.addingTimeInterval(3))
                expectedName = followName
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                await serviceA.syncNow()
                await serviceA.waitForIdle()

                XCTAssertEqual(try macA.db.person(other.id)?.name, otherExpected,
                               "\(tag) step \(step): upload #2 of other participant leaked external name onto A")
                let checkRecords = await server.fetch(since: 0).records
                if let recM1 = checkRecords.last(where: { $0.recordName == note1.uuidString }),
                   let compressed = recM1.compressedContent,
                   let meta = recM1.metadata {
                    let content = try SyncMeetingContent.decompress(compressed, expectedSHA256: meta.contentSHA256)
                    let otherCloud = (content.app["people"] ?? []).first { $0["id"]?.stringValue == other.id.uuidString }
                    XCTAssertEqual(otherCloud?["name"]?.stringValue, otherExpected,
                                   "\(tag) step \(step): cloud M1 leaked external name for other participant")
                }

                // Converge `other` card on B back to `otherExpected` and sync `person` via ItemSync.
                let convergeOther = makeSingleRemotePersonRecord(
                    id: other.id,
                    email: other.email,
                    name: otherExpected,
                    revision: nextOtherRev + 1,
                    micros: extMicros + 5_000_000,
                    updatedAt: AppDatabase.timestamp(stepTime.addingTimeInterval(5))
                )
                itemServer[otherItemKey] = convergeOther
                _ = try itemStoreA.applyRemoteBatch([convergeOther])
                _ = try itemStoreB.applyRemoteBatch([convergeOther])
                try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                counters.otherParticipantWithExternalOnB += 1
            } else if injectDrainQueueEditOnB {
                // Exercise concurrent manual rename(s) arriving during `drainDirtyPeople` await:
                // either transitioning `ownOnly = true -> false` (after calendar backfill on empty card)
                // or a second manual rename while `ownOnly` is already `false`.
                let cardBefore = try macB.db.person(person.id)?.name ?? ""
                let secondDrainName = "\(person.prefix) Drain2_\(step)"
                let hookCalls = IntCounterBox()
                let dbB = macB.db
                let pid = person.id
                let tHook1 = stepTime.addingTimeInterval(2)
                let tHook2 = stepTime.addingTimeInterval(4)
                if cardBefore.isEmpty {
                    let calName = "Cal Drain \(step)"
                    let calTime = stepTime
                    try await macB.db.writer.write { db in
                        _ = try AppDatabase.storeMeetingPeople(
                            calBackfillID,
                            [CalendarParticipant(email: person.email, name: calName)],
                            at: calTime,
                            in: db
                        )
                    }
                    let renameTwice = rng.bool()
                    let firstName = desiredName.isEmpty ? "\(person.prefix) Drain1_\(step)" : desiredName
                    expectedName = renameTwice ? secondDrainName : firstName
                    await serviceB.setDrainDirtyPersonLookupHook { entryID in
                        guard entryID == pid else { return }
                        let n = await hookCalls.next()
                        if n == 1 {
                            _ = try? dbB.updatePerson(pid, PersonChanges(name: firstName), at: tHook1)
                        } else if renameTwice && n == 2 {
                            _ = try? dbB.updatePerson(pid, PersonChanges(name: secondDrainName), at: tHook2)
                        }
                    }
                } else {
                    _ = try macB.db.updatePerson(person.id, PersonChanges(name: desiredName), at: stepTime)
                    expectedName = secondDrainName
                    await serviceB.setDrainDirtyPersonLookupHook { entryID in
                        guard entryID == pid else { return }
                        let n = await hookCalls.next()
                        if n == 1 {
                            _ = try? dbB.updatePerson(pid, PersonChanges(name: secondDrainName), at: tHook1)
                        }
                    }
                }

                if doRestartB {
                    await serviceB.setEnabled(true)
                    await serviceB.waitForIdle()
                } else {
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                }
                await serviceB.setDrainDirtyPersonLookupHook(nil)
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                let expectedDisplay = expectedName.isEmpty ? person.email : expectedName
                XCTAssertTrue(
                    (try macA.db.note(targetNoteForSingleImport)?.transcript ?? "").contains("**\(expectedDisplay)**"),
                    "\(tag) step \(step): Mac A transcript missed concurrent drain rename \(expectedDisplay)"
                )
                counters.drainQueueEditsOnB += 1
            } else if injectMatchingExternalSaveOnB {
                // User opens editor on B with `openedName`, starts typing `typedName`, then BEFORE Save
                // an external write (ItemSync or calendar backfill when empty) writes the exact same `typedName`.
                // Saving with `originalName: openedName` must clear the external marker and upload `typedName`,
                // surviving a follow-up edit of `other`.
                let openedName = try macB.db.person(person.id)?.name ?? ""
                let typedName = desiredName.isEmpty ? "\(person.prefix) Match\(step)" : desiredName
                expectedName = typedName
                if openedName.isEmpty {
                    let calTime = stepTime
                    try await macB.db.writer.write { db in
                        _ = try AppDatabase.storeMeetingPeople(
                            calBackfillID,
                            [CalendarParticipant(email: person.email, name: typedName)],
                            at: calTime,
                            in: db
                        )
                    }
                } else {
                    let itemKey = ItemSyncKey(kind: ItemSyncKind.person, id: person.id.uuidString)
                    let nextRev = (itemServer[itemKey]?.version?.revision ?? 0) + 1
                    let extMicros = Int64(stepTime.timeIntervalSince1970 * 1_000_000) + 500
                    let extRec = makeSingleRemotePersonRecord(
                        id: person.id,
                        email: person.email,
                        name: typedName,
                        revision: nextRev,
                        micros: extMicros,
                        updatedAt: AppDatabase.timestamp(stepTime)
                    )
                    itemServer[itemKey] = extRec
                    _ = try itemStoreB.applyRemoteBatch([extRec])
                }
                _ = try macB.db.updatePerson(
                    person.id,
                    PersonChanges(name: typedName),
                    originalName: openedName,
                    at: stepTime.addingTimeInterval(2)
                )
                if doRestartB {
                    await serviceB.setEnabled(true)
                    await serviceB.waitForIdle()
                } else {
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                }
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                // Follow-up edit of `other` must keep `typedName` on both Macs.
                let otherFollow = "\(other.prefix) AfterMatch\(step)"
                _ = try macB.db.updatePerson(other.id, PersonChanges(name: otherFollow), at: stepTime.addingTimeInterval(4))
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                XCTAssertEqual(try macA.db.person(other.id)?.name, otherFollow,
                               "\(tag) step \(step): other participant follow-up failed")
                counters.editsMatchingConcurrentExternalOnB += 1
            } else if injectPartialUploadOnB {
                // Partial upload across multiple meetings (shared person in M1+M2 OR distinct people in M1+M3):
                // fail the older meeting once so the first meeting uploads while the second stays pending,
                // then inject an external write (ItemSync or calendar) before completing the second upload.
                if !isDistinctPerson && m2AliveOnB {
                    _ = try macB.db.updatePerson(person.id, PersonChanges(name: desiredName), at: stepTime)
                    await transportB.setSaveMeetingHook { outgoing in
                        if outgoing.metadata.noteID == note2 {
                            throw CloudSyncTransportError(domain: "ck", code: 3, category: .networkTransient)
                        }
                    }
                    if doRestartB {
                        await serviceB.setEnabled(true)
                        await serviceB.waitForIdle()
                    } else {
                        await serviceB.syncNow()
                        await serviceB.waitForIdle()
                    }
                    await transportB.setSaveMeetingHook(nil)

                    // External write between M1 upload and M2 upload:
                    // - When card is empty: push B's clear via ItemSync alongside M1, then Calendar backfills
                    //   `extName` on B before M2 uploads.
                    // - When card is non-empty: Mac A edits `person` to `extName` and ItemSync delivers it to B
                    //   before M2 uploads.
                    let cardMid = try macB.db.person(person.id)?.name ?? ""
                    let extName = "\(person.prefix) MidPart\(step)"
                    if cardMid.isEmpty {
                        try syncItemStores(itemStoreA, itemStoreB, server: &itemServer, pushA: false, pushB: true, deliverA: true, deliverB: false)
                        let calMidTime = stepTime.addingTimeInterval(2)
                        try await macB.db.writer.write { db in
                            _ = try AppDatabase.storeMeetingPeople(
                                calBackfillID,
                                [CalendarParticipant(email: person.email, name: extName)],
                                at: calMidTime,
                                in: db
                            )
                        }
                    } else {
                        _ = try macA.db.updatePerson(person.id, PersonChanges(name: extName), at: stepTime.addingTimeInterval(2))
                        try await refreshTranscript(in: macA, recordingID: rec1)
                        try await refreshTranscript(in: macA, recordingID: rec2)
                        try syncItemStores(itemStoreA, itemStoreB, server: &itemServer, pushA: true, pushB: false, deliverA: false, deliverB: true)
                    }

                    // Complete M2 upload and converge both Macs cleanly.
                    clockB.advance(by: 60)
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                    await serviceA.syncNow()
                    await serviceA.waitForIdle()
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                    await serviceA.syncNow()
                    await serviceA.waitForIdle()
                    try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
                    let convergedA = try macA.db.person(person.id)?.name ?? ""
                    let convergedB = try macB.db.person(person.id)?.name ?? ""
                    XCTAssertEqual(convergedA, convergedB, "\(tag) step \(step): shared partial upload diverged A vs B")
                    expectedName = convergedA

                    let savesAtConverge = await transportB.saveCalls.count
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                    let savesAfterSettle = await transportB.saveCalls.count
                    XCTAssertEqual(savesAfterSettle, savesAtConverge, "\(tag) step \(step): shared partial upload must not re-upload after convergence")
                } else {
                    // Distinct meetings M1 (Claire) and M3 (Nora): rename both, fail M3 once so M1 uploads
                    // first while M3 stays pending, then verify Claire's pending mark did NOT stick on B.
                    let claireEdit = "Claire Part\(step)"
                    let noraEdit = isDistinctPerson ? desiredName : "Nora Part\(step)"
                    _ = try macB.db.updatePerson(claireID, PersonChanges(name: claireEdit), at: stepTime)
                    _ = try macB.db.updatePerson(noraID, PersonChanges(name: noraEdit), at: stepTime)
                    await transportB.setSaveMeetingHook { outgoing in
                        if outgoing.metadata.noteID == note3 {
                            throw CloudSyncTransportError(domain: "ck", code: 3, category: .networkTransient)
                        }
                    }
                    if doRestartB {
                        await serviceB.setEnabled(true)
                        await serviceB.waitForIdle()
                    } else {
                        await serviceB.syncNow()
                        await serviceB.waitForIdle()
                    }
                    await transportB.setSaveMeetingHook(nil)
                    clockB.advance(by: 60)
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                    await serviceA.syncNow()
                    await serviceA.waitForIdle()
                    try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)

                    // External write on Claire on B while A corrects Claire; B must upload 0 times!
                    let bSavesBeforeCheck = await transportB.saveCalls.count
                    let claireItemKey = ItemSyncKey(kind: ItemSyncKind.person, id: claireID.uuidString)
                    let nextClaireRev = (itemServer[claireItemKey]?.version?.revision ?? 0) + 1
                    let claireExtRec = makeSingleRemotePersonRecord(
                        id: claireID,
                        email: claireEmail,
                        name: "Claire Interm\(step)",
                        revision: nextClaireRev,
                        micros: Int64(stepTime.timeIntervalSince1970 * 1_000_000) + 3_000_000,
                        updatedAt: AppDatabase.timestamp(stepTime.addingTimeInterval(3))
                    )
                    _ = try itemStoreB.applyRemoteBatch([claireExtRec])
                    let claireCorrected = "Claire Corr\(step)"
                    _ = try macA.db.updatePerson(claireID, PersonChanges(name: claireCorrected), at: stepTime.addingTimeInterval(4))
                    try await refreshTranscript(in: macA, recordingID: rec1)
                    try await refreshTranscript(in: macA, recordingID: rec2)
                    await serviceA.syncNow()
                    await serviceA.waitForIdle()
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                    let bSavesAfterCheck = await transportB.saveCalls.count
                    XCTAssertEqual(bSavesAfterCheck, bSavesBeforeCheck, "\(tag) step \(step): Claire mark stuck after distinct partial upload")
                    XCTAssertEqual(try macA.db.person(claireID)?.name, claireCorrected)
                    // Converge Claire via ItemSync.
                    let claireFinalRec = makeSingleRemotePersonRecord(
                        id: claireID,
                        email: claireEmail,
                        name: claireCorrected,
                        revision: nextClaireRev + 1,
                        micros: Int64(stepTime.timeIntervalSince1970 * 1_000_000) + 5_000_000,
                        updatedAt: AppDatabase.timestamp(stepTime.addingTimeInterval(5))
                    )
                    itemServer[claireItemKey] = claireFinalRec
                    _ = try itemStoreA.applyRemoteBatch([claireFinalRec])
                    _ = try itemStoreB.applyRemoteBatch([claireFinalRec])
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                    await serviceA.syncNow()
                    await serviceA.waitForIdle()
                    expectedName = isDistinctPerson ? noraEdit : (person.id == claireID ? claireCorrected : (try macA.db.person(person.id)?.name ?? ""))
                }
                counters.partialUploadsOnB += 1
            } else if injectCalBetweenImportAndDrainOnB {
                // Rule 1: Both Macs clear `person` from a non-empty name -> "", B imports matched ""
                // before `drainDirtyPeople`, then Calendar fills empty card (bumping general version on
                // B's queue entry while `manualVersion` stays settled). B must NOT upload received meetings.
                if doRestartB {
                    await serviceB.setEnabled(true)
                    await serviceB.waitForIdle()
                }
                let startNameA = try macA.db.person(person.id)?.name ?? ""
                if startNameA.isEmpty {
                    let seedNonEmpty = "\(person.prefix) PreCal\(step)"
                    _ = try macA.db.updatePerson(person.id, PersonChanges(name: seedNonEmpty), at: stepTime)
                    if isDistinctPerson {
                        try await refreshTranscript(in: macA, recordingID: rec3)
                    } else {
                        try await refreshTranscript(in: macA, recordingID: rec1)
                        try await refreshTranscript(in: macA, recordingID: rec2)
                    }
                    await serviceA.syncNow()
                    await serviceA.waitForIdle()
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                    try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
                    stepTime.addTimeInterval(1)
                }
                _ = try macA.db.updatePerson(person.id, PersonChanges(name: ""), at: stepTime)
                if isDistinctPerson {
                    try await refreshTranscript(in: macA, recordingID: rec3)
                } else {
                    try await refreshTranscript(in: macA, recordingID: rec1)
                    try await refreshTranscript(in: macA, recordingID: rec2)
                }
                await serviceA.syncNow()
                await serviceA.waitForIdle()

                _ = try macB.db.updatePerson(person.id, PersonChanges(name: ""), at: stepTime)
                let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: editsEnabled)
                let clearRecords = await server.fetch(since: 0).records
                let targetNotes: [UUID] = isDistinctPerson ? [note3] : (m2AliveOnB ? [note1, note2] : [note1])
                for tNote in targetNotes {
                    if let rec = clearRecords.last(where: { $0.recordName == tNote.uuidString }),
                       let meta = rec.metadata {
                        let pkg = SyncMeetingPackage(metadata: meta, compressedContent: rec.compressedContent)
                        _ = try await transferB.importPackage(pkg, accountHash: accountHash, localWriter: "mac-b", now: stepTime.addingTimeInterval(1))
                    }
                }
                let calMidTime = stepTime.addingTimeInterval(2)
                let calMidName = "CalBetween\(person.prefix)\(step)"
                try await macB.db.writer.write { db in
                    _ = try AppDatabase.storeMeetingPeople(
                        calBackfillID,
                        [CalendarParticipant(email: person.email, name: calMidName)],
                        at: calMidTime,
                        in: db
                    )
                }
                let targetSet = Set(targetNotes)
                let receivedSavesBefore = await transportB.saveCalls.filter { targetSet.contains($0.metadata.noteID) }.count
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                let receivedSavesAfter = await transportB.saveCalls.filter { targetSet.contains($0.metadata.noteID) }.count
                XCTAssertEqual(receivedSavesAfter, receivedSavesBefore,
                               "\(tag) step \(step): calendar fill between import and drain must upload 0 received meetings")
                XCTAssertEqual(try macA.db.person(person.id)?.name, "")
                // Converge B's card back to "" via ItemSync.
                let itemKey = ItemSyncKey(kind: ItemSyncKind.person, id: person.id.uuidString)
                let nextRev = (itemServer[itemKey]?.version?.revision ?? 0) + 1
                let clearItem = makeSingleRemotePersonRecord(
                    id: person.id,
                    email: person.email,
                    name: "",
                    revision: nextRev,
                    micros: Int64(stepTime.timeIntervalSince1970 * 1_000_000) + 4_000_000,
                    updatedAt: AppDatabase.timestamp(stepTime.addingTimeInterval(4))
                )
                itemServer[itemKey] = clearItem
                _ = try itemStoreA.applyRemoteBatch([clearItem])
                _ = try itemStoreB.applyRemoteBatch([clearItem])
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                expectedName = ""
                counters.clears += 1
                counters.calendarBetweenImportAndDrainOnB += 1
            } else if injectOneShotDrainDBErrorOnB {
                // Rule 2b: One-shot SQLite failure during `drainDirtyPeople` (either marking `syncMeetings`
                // dirty or deleting `syncDirtyPeople`) must preserve the queue row and recover on retry.
                _ = try macB.db.updatePerson(person.id, PersonChanges(name: desiredName), at: stepTime)
                expectedName = try macB.db.person(person.id)?.name ?? ""
                let failDelete = rng.bool()
                try await macB.db.writer.write { db in
                    if failDelete {
                        try db.execute(sql: """
                            CREATE TRIGGER rand_fail_drain
                            BEFORE DELETE ON syncDirtyPeople
                            BEGIN SELECT RAISE(ABORT, 'rand drain delete error'); END;
                            """)
                    } else {
                        try db.execute(sql: """
                            CREATE TRIGGER rand_fail_drain
                            BEFORE UPDATE ON syncMeetings
                            BEGIN SELECT RAISE(ABORT, 'rand drain update error'); END;
                            """)
                    }
                }
                if doRestartB {
                    await serviceB.setEnabled(true)
                    await serviceB.waitForIdle()
                } else {
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                }
                let queuedDuringError = try await macB.db.pendingDirtyPeople()
                XCTAssertTrue(queuedDuringError.contains { $0.personID == person.id },
                              "\(tag) step \(step): one-shot drain DB error must preserve queue entry")
                try await macB.db.writer.write { db in
                    try db.execute(sql: "DROP TRIGGER IF EXISTS rand_fail_drain")
                }
                clockB.advance(by: 60)
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                counters.drainDBErrorsOnB += 1
            } else if injectLostResponseOnB {
                let oneShot = OneShotLostResponse()
                let capturedServer = server
                await transportB.setSaveMeetingHook { outgoing in
                    if await oneShot.take() {
                        let stored = CloudSyncIncomingRecord(
                            recordName: outgoing.metadata.noteID.uuidString,
                            recordType: CloudSyncSchema.meetingRecordType,
                            zoneName: CloudSyncZones.contentZoneName,
                            metadata: outgoing.metadata,
                            compressedContent: outgoing.compressedContent,
                            serverRecordArchive: outgoing.serverRecordArchive
                        )
                        await capturedServer.put(stored)
                        throw CloudSyncTransportError(domain: "ck", code: 3, category: .networkTransient)
                    }
                }
                if deliverPeopleFirst {
                    try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
                }
                if doRestartB {
                    await serviceB.setEnabled(true)
                    await serviceB.waitForIdle()
                } else {
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                }
                if await oneShot.didFire() { counters.lostResponsesOnB += 1 }
                await transportB.setSaveMeetingHook(nil)
                clockB.advance(by: 60)
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                if !deliverPeopleFirst {
                    try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
                }
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                await serviceA.syncNow()
                await serviceA.waitForIdle()
            } else if editorIsA {
                if doRestartB {
                    await serviceB.setEnabled(true)
                    await serviceB.waitForIdle()
                }
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                try syncItemStores(itemStoreA, itemStoreB, server: &itemServer, pushA: true, pushB: false, deliverA: true, deliverB: false)

                if deliverPeopleFirst {
                    try syncItemStores(itemStoreA, itemStoreB, server: &itemServer, pushA: false, pushB: false, deliverA: false, deliverB: true)
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                } else {
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                    try syncItemStores(itemStoreA, itemStoreB, server: &itemServer, pushA: false, pushB: false, deliverA: true, deliverB: true)
                }
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                await serviceA.syncNow()
                await serviceA.waitForIdle()

                let bSavesAfter = await transportB.saveCalls.count
                XCTAssertEqual(
                    bSavesAfter,
                    doRestartB ? 0 : bSavesBefore,
                    "\(tag) step \(step): B had no manual edit and must not upload any meeting"
                )
            } else {
                if deliverPeopleFirst {
                    try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
                }
                if doRestartB {
                    await serviceB.setEnabled(true)
                    await serviceB.waitForIdle()
                } else {
                    await serviceB.syncNow()
                    await serviceB.waitForIdle()
                }
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                if !deliverPeopleFirst {
                    try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
                }
                await serviceB.syncNow()
                await serviceB.waitForIdle()
                await serviceA.syncNow()
                await serviceA.waitForIdle()
                if !editsEnabled {
                    let bSavesAfter = await transportB.saveCalls.count
                    XCTAssertEqual(bSavesAfter, doRestartB ? 0 : bSavesBefore,
                                   "\(tag) step \(step): B must never upload received meetings when edits are disabled")
                }
            }

            XCTAssertEqual(try macA.db.person(person.id)?.name, expectedName,
                           "\(tag) step \(step) (editorIsA=\(editorIsA), peopleFirst=\(deliverPeopleFirst), restartB=\(doRestartB)): A lost name")
            XCTAssertEqual(try macB.db.person(person.id)?.name, expectedName,
                           "\(tag) step \(step) (editorIsA=\(editorIsA), peopleFirst=\(deliverPeopleFirst), restartB=\(doRestartB)): B lost name")

            if editsEnabled || editorIsA {
                let allServerRecords = await server.fetch(since: 0).records
                var meetingPairs: [(String, UUID)]
                if isDistinctPerson {
                    meetingPairs = [("M3", note3)]
                } else {
                    meetingPairs = [("M1", note1)]
                    if m2AliveOnB || (editorIsA && !injectMidImportOnB && !injectAbortBetweenStepsOnB) {
                        meetingPairs.append(("M2", note2))
                    }
                }
                for (mLabel, mID) in meetingPairs {
                    if let rec = allServerRecords.last(where: { $0.recordName == mID.uuidString }),
                       let compressed = rec.compressedContent,
                       let meta = rec.metadata {
                        let content = try SyncMeetingContent.decompress(compressed, expectedSHA256: meta.contentSHA256)
                        let peopleRows = content.app["people"] ?? []
                        let cloudPerson = peopleRows.first { $0["id"]?.stringValue == person.id.uuidString }
                        XCTAssertEqual(
                            cloudPerson?["name"]?.stringValue,
                            expectedName,
                            "\(tag) step \(step) \(mLabel): cloud payload lost latest manual edit"
                        )
                    }
                }
            }
        }

        // End-of-seed clean-state invariant: with no pending uploads remaining, zero per-meeting
        // pending manual marks and zero dirty people may remain on either Mac.
        let pendingUploadsA = try await macA.db.pendingUploadSyncMeetings(accountHash: accountHash, includeReceived: editsEnabled)
        if pendingUploadsA.isEmpty {
            let leftoverA = try await macA.db.pendingManualPeopleByNote()
            XCTAssertTrue(leftoverA.isEmpty, "\(tag): leftover pendingManualPeople on A with no pending uploads: \(leftoverA)")
        }
        let pendingUploadsB = try await macB.db.pendingUploadSyncMeetings(accountHash: accountHash, includeReceived: editsEnabled)
        if pendingUploadsB.isEmpty {
            let leftoverB = try await macB.db.pendingManualPeopleByNote()
            XCTAssertTrue(leftoverB.isEmpty, "\(tag): leftover pendingManualPeople on B with no pending uploads: \(leftoverB)")
            let dirtyB = try await macB.db.pendingDirtyPeople()
            XCTAssertTrue(dirtyB.isEmpty, "\(tag): leftover syncDirtyPeople on B: \(dirtyB)")
            for nID in [note1, note2, note3] {
                XCTAssertNil(try macB.db.syncMeeting(nID)?.lastAccepted?.settledDirtyPeopleVersions,
                             "\(tag): leftover settledDirtyPeopleVersions on B for \(nID)")
            }
        }

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testRandomizedTwoMacPersonNameSyncNeverUploadsUneditedAndNeverLosesRealEdits() async throws {
        var counters = RandomizedActionCounters()
        let runs: [(seed: UInt64, editsEnabled: Bool)] = [
            (0x51C3_0001, true),
            (0x51C3_0002, true),
            (0x51C3_0003, true),
            (0x51C3_0006, true),
            (0x51C3_0004, false),
            (0x51C3_0005, false),
        ]
        for (idx, run) in runs.enumerated() {
            try await runRandomizedTwoMacScenario(
                seed: run.seed,
                editsEnabled: run.editsEnabled,
                tag: "r\(idx)-\(run.editsEnabled ? "on" : "off")",
                steps: 14,
                counters: &counters
            )
        }
        XCTAssertGreaterThan(counters.editsEnabledRuns, 0)
        XCTAssertGreaterThan(counters.editsDisabledRuns, 0)
        XCTAssertGreaterThan(counters.editsOnA, 0)
        XCTAssertGreaterThan(counters.editsOnB, 0)
        XCTAssertGreaterThan(counters.peopleBeforeMeeting, 0)
        XCTAssertGreaterThan(counters.meetingBeforePeople, 0)
        XCTAssertGreaterThan(counters.lostResponsesOnB, 0)
        XCTAssertGreaterThan(counters.restartsB, 0)
        XCTAssertGreaterThan(counters.clears, 0)
        XCTAssertGreaterThan(counters.revertsToOld, 0)
        XCTAssertGreaterThan(counters.midImportEditsOnB, 0)
        XCTAssertGreaterThan(counters.automaticMidImportOnB, 0)
        XCTAssertGreaterThan(counters.abortedImportsOnB, 0)
        XCTAssertGreaterThan(counters.abortedWithNewerRevisionOnB, 0)
        XCTAssertGreaterThan(counters.abortedSamePkgWithStaleMarkOnB, 0)
        XCTAssertGreaterThan(counters.calendarBetweenImportAndDrainOnB, 0)
        XCTAssertGreaterThan(counters.drainDBErrorsOnB, 0)
        XCTAssertGreaterThan(counters.meetingDeletionsOnB, 0)
        XCTAssertGreaterThan(counters.otherParticipantWithExternalOnB, 0)
        XCTAssertGreaterThan(counters.drainQueueEditsOnB, 0)
        XCTAssertGreaterThan(counters.editsMatchingConcurrentExternalOnB, 0)
        XCTAssertGreaterThan(counters.partialUploadsOnB, 0)
        XCTAssertGreaterThan(counters.distinctPersonEdits, 0)
    }

    func testCardUpdatedByAnotherMeetingConvergesPreservedPairWithoutExtraUpload() async throws {
        // Mirrors seed 4300 (no ItemSyncStore involved):
        // Mac 0 owns m1 (mentions P1="P1 mac-0"), Mac 1 owns m2 (mentions P1="P1 mac-1"), Mac 2 has P1="P1 mac-2".
        // On Mac 0, m2 starts with preserved pair {local: "P1 mac-0", incoming: "P1 mac-1"}.
        // Mac 2 renames P1 -> "P1 v1" and uploads m2 then m1:
        //   - Mac 0 receives m2 first (refreshes preserved.incoming to "P1 v1"),
        //   - then Mac 0 receives m1, which updates Mac 0's card to "P1 v1" (equal to m2's preserved.incoming!).
        // Next, Mac 2 clears P1 -> "" and uploads m2 then m1.
        // Mac 0 must accept "" on m2, forget m2's preserved pair, and upload m2 ZERO times.
        let mac0 = try await makeMac("other-mtg-0")
        let mac1 = try await makeMac("other-mtg-1")
        let mac2 = try await makeMac("other-mtg-2")
        defer { Task { try? await mac0.close(); try? await mac1.close(); try? await mac2.close() } }

        let server = FakeCloudServer()
        let transport0 = FakeCloudTransport(server: server, clientID: "mac-0")
        let transport1 = FakeCloudTransport(server: server, clientID: "mac-1")
        let transport2 = FakeCloudTransport(server: server, clientID: "mac-2")

        let service0 = CloudSyncService(
            database: mac0.db,
            recordingStore: { mac0.store },
            transportFactory: { transport0 },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true
        )
        let service1 = CloudSyncService(
            database: mac1.db,
            recordingStore: { mac1.store },
            transportFactory: { transport1 },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true
        )
        let service2 = CloudSyncService(
            database: mac2.db,
            recordingStore: { mac2.store },
            transportFactory: { transport2 },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let p1Email = "p1.othermtg@example.com"
        let p1ID = AppDatabase.personID(for: p1Email)
        for (mac, name) in [(mac0, "P1 mac-0"), (mac1, "P1 mac-1"), (mac2, "P1 mac-2")] {
            try await mac.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, ?, '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                    """, arguments: [p1ID.uuidString, p1Email, name])
            }
        }

        // m1 owned by mac0; m2 owned by mac1. Both mention P1.
        let (rec1, _, key1) = try await recordAndProcess(
            in: mac0,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start m1"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "P1 in m1", levelIndex: 0),
            ]
        )
        try await mac0.store.assign(.new("P1 mac-0"), to: .group(1), in: key1,
                                    externalID: p1ID.uuidString, editedAt: 100, writer: "mac-0")
        try await refreshTranscript(in: mac0, recordingID: rec1)

        let (rec2, m2ID, key2) = try await recordAndProcess(
            in: mac1,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start m2"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "P1 in m2", levelIndex: 0),
            ]
        )
        try await mac1.store.assign(.new("P1 mac-1"), to: .group(1), in: key2,
                                    externalID: p1ID.uuidString, editedAt: 101, writer: "mac-1")
        try await refreshTranscript(in: mac1, recordingID: rec2)

        await service0.setEnabled(true)
        await service0.waitForIdle()
        await service1.setEnabled(true)
        await service1.waitForIdle()
        await service2.setEnabled(true)
        await service2.waitForIdle()
        await service0.syncNow()
        await service0.waitForIdle()
        await service1.syncNow()
        await service1.waitForIdle()

        XCTAssertEqual(try mac0.db.person(p1ID)?.name, "P1 mac-0")
        XCTAssertEqual(
            try mac0.db.syncMeeting(m2ID)?.lastAccepted?.preservedPeopleNames?[p1ID.uuidString],
            SyncLastAccepted.PreservedPersonName(local: "P1 mac-0", incoming: "P1 mac-1")
        )
        let mac0SavesBaseline = await transport0.saveCalls.count

        // Step 1: Mac 2 renames P1 -> "P1 v1" and uploads m2 and m1.
        _ = try mac2.db.updatePerson(p1ID, PersonChanges(name: "P1 v1"))
        await service2.syncNow()
        await service2.waitForIdle()

        // Mac 0 receives m2 and m1: m1 updates Mac 0's card to "P1 v1" and immediately forgets m2's pair.
        await service0.syncNow()
        await service0.waitForIdle()
        XCTAssertEqual(try mac0.db.person(p1ID)?.name, "P1 v1")
        XCTAssertNil(try mac0.db.syncMeeting(m2ID)?.lastAccepted?.preservedPeopleNames,
                     "Updating P1's card to match m2's incoming name via m1 must forget m2's preserved pair immediately")
        XCTAssertEqual(try mac0.db.syncMeeting(m2ID)?.lastAccepted?.peopleNames?[p1ID.uuidString], "P1 v1")
        let mac0SavesAfterStep1 = await transport0.saveCalls.count
        XCTAssertEqual(mac0SavesAfterStep1, mac0SavesBaseline, "Mac 0 had no local edit at step 1")

        // Step 2: Mac 2 clears P1 -> "" and uploads m2 and m1.
        _ = try mac2.db.updatePerson(p1ID, PersonChanges(name: ""))
        await service2.syncNow()
        await service2.waitForIdle()

        // Mac 0 syncs with NO local edits: must accept "" on m2, forget preserved pair, and NOT upload m2!
        await service0.syncNow()
        await service0.waitForIdle()
        await service0.syncNow()
        await service0.waitForIdle()

        let mac0SavesAfterClear = await transport0.saveCalls.count
        XCTAssertEqual(mac0SavesAfterClear, mac0SavesBaseline,
                       "Mac 0 must not upload m2 without local edits after another meeting updated P1's card")
        XCTAssertEqual(try mac0.db.person(p1ID)?.name, "")
        XCTAssertNil(try mac0.db.syncMeeting(m2ID)?.lastAccepted?.preservedPeopleNames)
        XCTAssertEqual(try mac0.db.syncMeeting(m2ID)?.lastAccepted?.peopleNames?[p1ID.uuidString], "")
        XCTAssertEqual(try mac0.db.syncMeeting(m2ID)?.stage, .synced)

        await service0.setEnabled(false)
        await service1.setEnabled(false)
        await service2.setEnabled(false)
    }

    func testPlainLocalRenameAndClearOfPreservedPersonUploadEditedNameInCloudPackage() async throws {
        // Plain rename & clear on Mac B WITHOUT any competing incoming revision from Mac A:
        // verifies that `exportedPersonName` actually exports the user's edited name (and empty string)
        // in the uploaded cloud package rather than hiding it behind `preserved.incoming`.
        let macA = try await makeMac("plain-edit-a")
        let macB = try await makeMac("plain-edit-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let claireEmail = "claire.plain@example.com"
        let claireID = AppDatabase.personID(for: claireEmail)
        let frankEmail = "frank.plain@example.com"
        let frankID = AppDatabase.personID(for: frankEmail)

        try await macB.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Calendar Claire', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z'),
                       (?, ?, 'Calendar Frank', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                """, arguments: [claireID.uuidString, claireEmail, frankID.uuidString, frankEmail])
        }
        try await macA.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Claire Origin', '2026-12-01T00:00:00.000Z', '2026-12-20T00:00:00.000Z'),
                       (?, ?, 'Frank Origin', '2026-12-01T00:00:00.000Z', '2026-12-20T00:00:00.000Z')
                """, arguments: [claireID.uuidString, claireEmail, frankID.uuidString, frankEmail])
        }

        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "Frank line", levelIndex: 1),
            ]
        )
        try await macA.store.assign(.new("Claire Origin"), to: .group(1), in: key,
                                    externalID: claireID.uuidString, editedAt: 100, writer: "mac-a")
        try await macA.store.assign(.new("Frank Origin"), to: .group(2), in: key,
                                    externalID: frankID.uuidString, editedAt: 101, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)

        // Rev 1: A publishes, B receives -> both Claire and Frank are in preservedPeopleNames.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        XCTAssertEqual(
            try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames?[claireID.uuidString],
            SyncLastAccepted.PreservedPersonName(local: "Calendar Claire", incoming: "Claire Origin")
        )
        XCTAssertEqual(
            try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames?[frankID.uuidString],
            SyncLastAccepted.PreservedPersonName(local: "Calendar Frank", incoming: "Frank Origin")
        )

        // User on B renames Claire and clears Frank WITHOUT any competing revision from A.
        _ = try macB.db.updatePerson(claireID, PersonChanges(name: "Claire Edited On B"))
        _ = try macB.db.updatePerson(frankID, PersonChanges(name: ""))
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        // Inspect the actual package uploaded by B: must carry B's edited names, never `preserved.incoming`.
        let bSaves = await transportB.saveCalls
        XCTAssertEqual(bSaves.count, 1)
        let uploaded = try XCTUnwrap(bSaves.last)
        let content = try SyncMeetingContent.decompress(
            try XCTUnwrap(uploaded.compressedContent),
            expectedSHA256: uploaded.metadata.contentSHA256
        )
        let uploadedPeople = Dictionary(
            uniqueKeysWithValues: (content.app["people"] ?? []).compactMap { row -> (String, String)? in
                guard let id = row["id"]?.stringValue, let name = row["name"]?.stringValue else { return nil }
                return (id, name)
            }
        )
        XCTAssertEqual(uploadedPeople[claireID.uuidString], "Claire Edited On B",
                       "Uploaded meeting must contain B's manually edited name, not preserved.incoming")
        XCTAssertEqual(uploadedPeople[frankID.uuidString], "",
                       "Uploaded meeting must contain B's cleared empty name, not preserved.incoming")

        // A fetches and receives both B's rename and B's clear.
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.person(claireID)?.name, "Claire Edited On B")
        XCTAssertEqual(try macA.db.person(frankID)?.name, "")
        XCTAssertEqual(try macB.db.person(claireID)?.name, "Claire Edited On B")
        XCTAssertEqual(try macB.db.person(frankID)?.name, "")
        XCTAssertNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames)

        // Another quiet pass on B must not upload again.
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        let bSavesFinal = await transportB.saveCalls.count
        XCTAssertEqual(bSavesFinal, 1)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testLoss1ExternalUpdatesThenManualRevertToOldUploadsForBothTwoStepAndDirect() async throws {
        // Loss #1:
        // (a) Two-step: pair {Old, New}, ItemSync sets New -> Newest, user on B manually reverts to Old.
        // (b) Direct:   pair {Old, New}, ItemSync directly sets Newest, user on B manually reverts to Old.
        // In both cases, B's manual revert to "Old" must upload in the cloud package and reach A.
        for directJump in [false, true] {
            let suffix = directJump ? "direct" : "twostep"
            let macA = try await makeItemSyncMac("loss1-a-\(suffix)")
            let macB = try await makeItemSyncMac("loss1-b-\(suffix)")
            defer { Task { try? await macA.close(); try? await macB.close() } }

            let accountHash = FakeCloudTransport.defaultAccountHash
            let itemStoreA = ItemSyncStore(database: macA.db, writer: "mac-a", accountHash: accountHash, enabled: true)
            let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

            let serviceA = CloudSyncService(
                database: macA.db,
                recordingStore: { macA.store },
                transportFactory: { transportA },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let claireEmail = "claire.loss1.\(suffix)@example.com"
            let claireID = AppDatabase.personID(for: claireEmail)
            let t1 = Date(timeIntervalSince1970: 1_797_724_800)
            let t2 = t1.addingTimeInterval(60)
            let t3 = t2.addingTimeInterval(60)

            for mac in [macA, macB] {
                try await mac.db.writer.write { db in
                    try db.execute(sql: """
                        INSERT INTO people(id, email, name, createdAt, updatedAt)
                        VALUES (?, ?, 'Old', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                        """, arguments: [claireID.uuidString, claireEmail])
                }
            }
            _ = try macA.db.updatePerson(claireID, PersonChanges(name: "New"), at: t1)

            let (recID, noteID, key) = try await recordAndProcess(
                in: macA,
                lines: [
                    .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                    .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
                ]
            )
            try await macA.store.assign(.new("New"), to: .group(1), in: key,
                                        externalID: claireID.uuidString, editedAt: 100, writer: "mac-a")
            try await refreshTranscript(in: macA, recordingID: recID)

            // Rev 1: A publishes, B receives -> pair {Old, New}.
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()
            XCTAssertEqual(
                try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames?[claireID.uuidString],
                SyncLastAccepted.PreservedPersonName(local: "Old", incoming: "New")
            )

            var itemServer: [ItemSyncKey: ItemRecord] = [:]
            if !directJump {
                // Step 1a: ItemSync delivers "New" first.
                try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
                XCTAssertEqual(try macB.db.person(claireID)?.name, "New")
            }
            // Step 1b: A renames to "Newest" and ItemSync delivers "Newest" to B (no meeting rev yet).
            _ = try macA.db.updatePerson(claireID, PersonChanges(name: "Newest"), at: t2)
            try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
            XCTAssertEqual(try macB.db.person(claireID)?.name, "Newest")

            // Step 2: User on B manually reverts Claire's card back to "Old".
            _ = try macB.db.updatePerson(claireID, PersonChanges(name: "Old"), at: t3)
            XCTAssertEqual(try macB.db.person(claireID)?.name, "Old")

            // Step 3: A publishes meeting Rev 2 (title edit, Claire still "Newest"); B syncs, then A syncs.
            try macA.db.rename(noteID, to: "Competing Rev 2 \(suffix)")
            try await refreshTranscript(in: macA, recordingID: recID)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            let bSaves = await transportB.saveCalls
            XCTAssertEqual(bSaves.count, 1, "mode=\(suffix): manual revert to Old must upload from B")
            if let uploaded = bSaves.last, let compressed = uploaded.compressedContent {
                let content = try SyncMeetingContent.decompress(compressed, expectedSHA256: uploaded.metadata.contentSHA256)
                let uploadedClaire = (content.app["people"] ?? []).first { $0["id"]?.stringValue == claireID.uuidString }
                XCTAssertEqual(uploadedClaire?["name"]?.stringValue, "Old", "mode=\(suffix): uploaded package must carry Old")
                let uploadedTranscript = content.app["notes"]?.first?["transcript"]?.stringValue ?? ""
                XCTAssertTrue(uploadedTranscript.contains("**Old**"), "mode=\(suffix): uploaded transcript must show Old: \(uploadedTranscript)")
            }
            XCTAssertEqual(try macA.db.person(claireID)?.name, "Old", "mode=\(suffix): A must receive manual revert to Old")
            XCTAssertEqual(try macB.db.person(claireID)?.name, "Old", "mode=\(suffix): B must keep Old")
            XCTAssertNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames, "mode=\(suffix)")

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }
    }

    func testLoss2TwoReceivedMeetingsWithDifferentPairsBothUploadManualRevertToOld() async throws {
        // Loss #2:
        // B has "Old". Meeting M1 from A gives {Old, New}; Meeting M2 from C gives {Old, Claire Third}.
        // ItemSync sets "New" on B, then user on B manually reverts to "Old".
        // Both M1 and M2 must upload "Old" (M2 must NOT leak "Claire Third").
        let macA = try await makeItemSyncMac("loss2-a")
        let macB = try await makeItemSyncMac("loss2-b")
        let macC = try await makeItemSyncMac("loss2-c")
        defer { Task { try? await macA.close(); try? await macB.close(); try? await macC.close() } }

        let accountHash = FakeCloudTransport.defaultAccountHash
        let itemStoreA = ItemSyncStore(database: macA.db, writer: "mac-a", accountHash: accountHash, enabled: true)
        let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let transportC = FakeCloudTransport(server: server, clientID: "mac-c")

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )
        let serviceC = CloudSyncService(
            database: macC.db,
            recordingStore: { macC.store },
            transportFactory: { transportC },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true
        )

        let claireEmail = "claire.loss2@example.com"
        let claireID = AppDatabase.personID(for: claireEmail)
        let t1 = Date(timeIntervalSince1970: 1_797_724_800)
        let t2 = t1.addingTimeInterval(60)
        for mac in [macA, macB, macC] {
            try await mac.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, 'Old', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                    """, arguments: [claireID.uuidString, claireEmail])
            }
        }
        _ = try macA.db.updatePerson(claireID, PersonChanges(name: "New"), at: t1)
        _ = try macC.db.updatePerson(claireID, PersonChanges(name: "Claire Third"), at: t1)

        let (rec1, m1ID, key1) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start M1"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Claire in M1", levelIndex: 0),
            ]
        )
        try await macA.store.assign(.new("New"), to: .group(1), in: key1,
                                    externalID: claireID.uuidString, editedAt: 100, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: rec1)

        let (rec2, m2ID, key2) = try await recordAndProcess(
            in: macC,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start M2"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Claire in M2", levelIndex: 0),
            ]
        )
        try await macC.store.assign(.new("Claire Third"), to: .group(1), in: key2,
                                    externalID: claireID.uuidString, editedAt: 101, writer: "mac-c")
        try await refreshTranscript(in: macC, recordingID: rec2)

        // A publishes M1, C publishes M2; B receives both.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceC.setEnabled(true)
        await serviceC.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        XCTAssertEqual(
            try macB.db.syncMeeting(m1ID)?.lastAccepted?.preservedPeopleNames?[claireID.uuidString],
            SyncLastAccepted.PreservedPersonName(local: "Old", incoming: "New")
        )
        XCTAssertEqual(
            try macB.db.syncMeeting(m2ID)?.lastAccepted?.preservedPeopleNames?[claireID.uuidString],
            SyncLastAccepted.PreservedPersonName(local: "Old", incoming: "Claire Third")
        )

        // ItemSync delivers "New" to B.
        var itemServer: [ItemSyncKey: ItemRecord] = [:]
        try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
        XCTAssertEqual(try macB.db.person(claireID)?.name, "New")

        // User on B manually reverts Claire back to "Old".
        _ = try macB.db.updatePerson(claireID, PersonChanges(name: "Old"), at: t2)
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        let bSaves = await transportB.saveCalls
        let uploadedM1 = try XCTUnwrap(bSaves.last { $0.metadata.noteID == m1ID })
        let uploadedM2 = try XCTUnwrap(bSaves.last { $0.metadata.noteID == m2ID })

        for (label, pkg) in [("M1", uploadedM1), ("M2", uploadedM2)] {
            let content = try SyncMeetingContent.decompress(
                try XCTUnwrap(pkg.compressedContent),
                expectedSHA256: pkg.metadata.contentSHA256
            )
            let personRow = (content.app["people"] ?? []).first { $0["id"]?.stringValue == claireID.uuidString }
            XCTAssertEqual(personRow?["name"]?.stringValue, "Old",
                           "\(label) must upload manual revert Old, never stale incoming name")
            let transcript = content.app["notes"]?.first?["transcript"]?.stringValue ?? ""
            XCTAssertTrue(transcript.contains("**Old**"), "\(label) uploaded transcript must show Old: \(transcript)")
        }

        await serviceA.syncNow()
        await serviceA.waitForIdle()
        await serviceC.syncNow()
        await serviceC.waitForIdle()

        XCTAssertEqual(try macA.db.person(claireID)?.name, "Old")
        XCTAssertEqual(try macC.db.person(claireID)?.name, "Old")
        XCTAssertNil(try macB.db.syncMeeting(m1ID)?.lastAccepted?.preservedPeopleNames)
        XCTAssertNil(try macB.db.syncMeeting(m2ID)?.lastAccepted?.preservedPeopleNames)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
        await serviceC.setEnabled(false)
    }

    func testExternalJumpOldToNewestThenIncomingFinalNeverUploadsAndKeepsFinal() async throws {
        // Third case:
        // Pair {Old, New} on B. ItemSync jumps directly Old -> Newest (not equal to New).
        // Then meeting Rev 2 arrives from A with "Final".
        // B must NOT upload anything back, "Final" must not be lost, and once ItemSync delivers "Final",
        // both cards and B's transcript converge to "Final" with the pair forgotten.
        let macA = try await makeItemSyncMac("jump-final-a")
        let macB = try await makeItemSyncMac("jump-final-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let accountHash = FakeCloudTransport.defaultAccountHash
        let itemStoreA = ItemSyncStore(database: macA.db, writer: "mac-a", accountHash: accountHash, enabled: true)
        let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let claireEmail = "claire.jump@example.com"
        let claireID = AppDatabase.personID(for: claireEmail)
        let t1 = Date(timeIntervalSince1970: 1_797_724_800)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t2.addingTimeInterval(60)
        for mac in [macA, macB] {
            try await mac.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, 'Old', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                    """, arguments: [claireID.uuidString, claireEmail])
            }
        }
        _ = try macA.db.updatePerson(claireID, PersonChanges(name: "New"), at: t1)

        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
            ]
        )
        try await macA.store.assign(.new("New"), to: .group(1), in: key,
                                    externalID: claireID.uuidString, editedAt: 100, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)

        // Rev 1: B receives -> pair {Old, New}.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        XCTAssertEqual(
            try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames?[claireID.uuidString],
            SyncLastAccepted.PreservedPersonName(local: "Old", incoming: "New")
        )

        // A renames to "Newest" and ItemSync jumps B directly Old -> Newest.
        _ = try macA.db.updatePerson(claireID, PersonChanges(name: "Newest"), at: t2)
        var itemServer: [ItemSyncKey: ItemRecord] = [:]
        try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
        XCTAssertEqual(try macB.db.person(claireID)?.name, "Newest")

        // A renames to "Final" and publishes meeting Rev 2 BEFORE ItemSync delivers "Final".
        _ = try macA.db.updatePerson(claireID, PersonChanges(name: "Final"), at: t3)
        try await refreshTranscript(in: macA, recordingID: recID)
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // B receives meeting Rev 2: must NOT upload anything back, A stays "Final".
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let bSaves = await transportB.saveCalls.count
        XCTAssertEqual(bSaves, 0, "B had no manual edit and must not upload back")
        XCTAssertEqual(try macA.db.person(claireID)?.name, "Final", "Final on A must not be overwritten")
        XCTAssertEqual(
            try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames?[claireID.uuidString],
            SyncLastAccepted.PreservedPersonName(local: "Newest", incoming: "Final")
        )

        // ItemSync now delivers "Final" -> pair is forgotten, and next meeting rev updates B's transcript.
        try syncItemStores(itemStoreA, itemStoreB, server: &itemServer)
        XCTAssertEqual(try macB.db.person(claireID)?.name, "Final")
        XCTAssertNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames)

        try macA.db.rename(noteID, to: "Final Transcript Refresh")
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        let bSavesFinal = await transportB.saveCalls.count
        XCTAssertEqual(bSavesFinal, 0)
        let transcriptB = try XCTUnwrap(try macB.db.note(noteID)?.transcript)
        XCTAssertTrue(transcriptB.contains("**Final**"), transcriptB)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    private struct BenchSeed {
        let db: AppDatabase
        let personIDs: [UUID]
        let emails: [String]
        let preservedNoteIDs: [UUID]
    }

    private func seedPreservedBenchDatabase(
        name: String,
        meetingCount: Int,
        personCount: Int,
        preservedCount: Int
    ) async throws -> BenchSeed {
        let accountHash = FakeCloudTransport.defaultAccountHash
        let stamp = "2026-12-01T00:00:00.000Z"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        let dir = root.appending(path: name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase(url: dir.appending(path: "since.sqlite"), itemSyncEnabled: true)
        var personIDs: [UUID] = []
        var emails: [String] = []
        personIDs.reserveCapacity(personCount)
        emails.reserveCapacity(personCount)
        for i in 0..<personCount {
            let email = "bench.\(i)@example.com"
            emails.append(email)
            personIDs.append(AppDatabase.personID(for: email))
        }
        let baseNote = SyncLastAccepted.Note(
            plaudID: "local:bench",
            title: "Bench",
            start: stamp,
            durationSeconds: 60,
            transcriptStatus: TranscriptStatus.ready.rawValue,
            transcriptBodySHA256: "abc",
            transcriptSHA256: "abc",
            callApp: nil
        )
        let plainAccepted = SyncLastAccepted(
            note: baseNote,
            manualTitle: nil,
            summary: nil,
            meeting: nil,
            noteMeeting: nil,
            meetingPeople: [],
            continuations: [],
            recordingContentSHA256: "c",
            recordingAssignmentsSHA256: "a",
            peopleNames: [:],
            preservedPeopleNames: nil,
            seenRevisions: ["mac-a": 1]
        )
        let plainJSON = String(decoding: try encoder.encode(plainAccepted), as: UTF8.self)
        var preservedNoteIDs: [UUID] = []
        preservedNoteIDs.reserveCapacity(preservedCount)
        var preservedPayloads: [(noteID: UUID, pid: String, json: String)] = []
        preservedPayloads.reserveCapacity(preservedCount)
        var index: [String: [String]] = [:]
        for m in 0..<preservedCount {
            let noteID = UUID()
            preservedNoteIDs.append(noteID)
            let pid = personIDs[m].uuidString
            let pair = SyncLastAccepted.PreservedPersonName(local: "Old \(m)", incoming: "New \(m)")
            let preservedAccepted = SyncLastAccepted(
                note: baseNote,
                manualTitle: nil,
                summary: nil,
                meeting: nil,
                noteMeeting: nil,
                meetingPeople: [],
                continuations: [],
                recordingContentSHA256: "c",
                recordingAssignmentsSHA256: "a",
                peopleNames: [:],
                preservedPeopleNames: [pid: pair],
                seenRevisions: ["mac-a": 1]
            )
            let json = String(decoding: try encoder.encode(preservedAccepted), as: UTF8.self)
            preservedPayloads.append((noteID, pid, json))
            index[noteID.uuidString] = [pid]
        }
        let indexData: Data = index.isEmpty ? Data("{}".utf8) : try encoder.encode(index)
        let capturedPersonIDs = personIDs
        let capturedEmails = emails
        let capturedPreserved = preservedPayloads

        try await db.writer.write { conn in
            for i in 0..<personCount {
                try conn.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, ?, ?, ?)
                    """, arguments: [capturedPersonIDs[i].uuidString, capturedEmails[i], "Old \(i)", stamp, stamp])
            }
            for m in 0..<meetingCount {
                let noteID: String
                let acceptedJSON: String
                if m < capturedPreserved.count {
                    noteID = capturedPreserved[m].noteID.uuidString
                    acceptedJSON = capturedPreserved[m].json
                } else {
                    noteID = UUID().uuidString
                    acceptedJSON = plainJSON
                }
                try conn.execute(sql: """
                    INSERT INTO syncMeetings(
                        noteID, accountHash, origin, revision, writer, baseRevision, baseWriter,
                        contentSHA256, format, minReader, stage, deletedAt, lastAccepted, sortTime, updatedAt, audioRefs,
                        dirtySeq, dirtyAt, archive
                    ) VALUES (?, ?, 'received', 1, 'mac-a', NULL, NULL, 'sha', 1, 1, 'synced', NULL, ?, ?, ?, '[]', 0, NULL, 0)
                    """, arguments: [noteID, accountHash, acceptedJSON, stamp, stamp])
            }
            try conn.execute(
                sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
                arguments: [AppDatabase.preservedPeopleNotesIndexKey, indexData]
            )
        }
        return BenchSeed(db: db, personIDs: personIDs, emails: emails, preservedNoteIDs: preservedNoteIDs)
    }

    private func makeBenchRemotePersonRecords(personIDs: [UUID], emails: [String]) -> [ItemRecord] {
        let stamp = "2026-12-01T00:00:00.000Z"
        let remoteStamp = "2026-12-20T00:00:00.000Z"
        let micros: Int64 = 1_797_724_800_000_000
        let editedStamp = ItemFieldStamp.edited(updatedAt: micros, writer: "mac-a")
        var records: [ItemRecord] = []
        records.reserveCapacity(personIDs.count)
        for i in 0..<personIDs.count {
            let newName = (i % 2 == 0) ? "New \(i)" : "Jump \(i)"
            var fields: [String: ItemField] = [:]
            fields["email"] = ItemField(value: .string(emails[i]), stamp: editedStamp)
            fields["name"] = ItemField(value: .string(newName), stamp: editedStamp)
            fields["role"] = ItemField(value: .string(""), stamp: editedStamp)
            fields["about"] = ItemField(value: .string(""), stamp: editedStamp)
            fields["companyManual"] = ItemField(value: .bool(false), stamp: editedStamp)
            fields["createdAt"] = ItemField(value: .string(stamp), stamp: editedStamp)
            fields["updatedAt"] = ItemField(value: .string(remoteStamp), stamp: editedStamp)
            let record = ItemRecord(
                kind: ItemSyncKind.person,
                id: personIDs[i].uuidString,
                version: ItemSyncVersion(revision: 1, writer: "mac-a"),
                content: ItemContent(fields: fields)
            )
            records.append(record)
        }
        return records
    }

    func testPreservedPeopleReconciliationPerformanceWith500NamesAnd10000Meetings() async throws {
        let meetingCount = 10_000
        let personCount = 500
        let accountHash = FakeCloudTransport.defaultAccountHash

        let zeroCase = try await seedPreservedBenchDatabase(
            name: "bench-zero",
            meetingCount: meetingCount,
            personCount: personCount,
            preservedCount: 0
        )
        let storeZero = ItemSyncStore(database: zeroCase.db, writer: "mac-b", accountHash: accountHash, enabled: true)
        let recordsZero = makeBenchRemotePersonRecords(personIDs: zeroCase.personIDs, emails: zeroCase.emails)
        let startZero = ContinuousClock.now
        _ = try storeZero.applyRemoteBatch(recordsZero)
        let elapsedZero = ContinuousClock.now - startZero
        let msZero = Double(elapsedZero.components.seconds) * 1000.0 + Double(elapsedZero.components.attoseconds) / 1e15

        let pairedCase = try await seedPreservedBenchDatabase(
            name: "bench-paired",
            meetingCount: meetingCount,
            personCount: personCount,
            preservedCount: 500
        )
        let storePaired = ItemSyncStore(database: pairedCase.db, writer: "mac-b", accountHash: accountHash, enabled: true)
        let recordsPaired = makeBenchRemotePersonRecords(personIDs: pairedCase.personIDs, emails: pairedCase.emails)
        let startPaired = ContinuousClock.now
        _ = try storePaired.applyRemoteBatch(recordsPaired)
        let elapsedPaired = ContinuousClock.now - startPaired
        let msPaired = Double(elapsedPaired.components.seconds) * 1000.0 + Double(elapsedPaired.components.attoseconds) / 1e15

        print(String(format: "BENCH preserved-people 500 names / 10000 meetings: zero-pairs=%.2f ms, 500-pairs=%.2f ms", msZero, msPaired))

        let evenSync = try XCTUnwrap(try pairedCase.db.syncMeeting(pairedCase.preservedNoteIDs[0]))
        XCTAssertNil(evenSync.lastAccepted?.preservedPeopleNames)
        XCTAssertEqual(evenSync.lastAccepted?.peopleNames?[pairedCase.personIDs[0].uuidString], "New 0")
        let oddSync = try XCTUnwrap(try pairedCase.db.syncMeeting(pairedCase.preservedNoteIDs[1]))
        XCTAssertEqual(
            oddSync.lastAccepted?.preservedPeopleNames?[pairedCase.personIDs[1].uuidString],
            SyncLastAccepted.PreservedPersonName(local: "Jump 1", incoming: "New 1")
        )
    }

    private nonisolated func makeSingleRemotePersonRecord(
        id: UUID,
        email: String,
        name: String,
        revision: Int64,
        micros: Int64,
        updatedAt: String
    ) -> ItemRecord {
        let stamp = "2026-12-01T00:00:00.000Z"
        let editedStamp = ItemFieldStamp.edited(updatedAt: micros, writer: "mac-a")
        var fields: [String: ItemField] = [:]
        fields["email"] = ItemField(value: .string(email), stamp: editedStamp)
        fields["name"] = ItemField(value: .string(name), stamp: editedStamp)
        fields["role"] = ItemField(value: .string(""), stamp: editedStamp)
        fields["about"] = ItemField(value: .string(""), stamp: editedStamp)
        fields["companyManual"] = ItemField(value: .bool(false), stamp: editedStamp)
        fields["createdAt"] = ItemField(value: .string(stamp), stamp: editedStamp)
        fields["updatedAt"] = ItemField(value: .string(updatedAt), stamp: editedStamp)
        return ItemRecord(
            kind: ItemSyncKind.person,
            id: id.uuidString,
            version: ItemSyncVersion(revision: revision, writer: "mac-a"),
            content: ItemContent(fields: fields)
        )
    }

    private func seedOneSpeakerRecording(
        on rig: MacRig,
        email: String,
        name: String,
        at date: Date
    ) async throws -> (noteID: UUID, recID: UUID, personID: UUID) {
        let personID = AppDatabase.personID(for: email)
        let stamp = AppDatabase.timestamp(date)
        try await rig.db.writer.write { db in
            try db.execute(sql: """
                INSERT OR IGNORE INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, ?, ?, ?)
                """, arguments: [personID.uuidString, email, name, stamp, stamp])
        }
        let (recID, noteID, key) = try await recordAndProcess(
            in: rig,
            startedAt: date,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Speaker line", levelIndex: 0),
            ]
        )
        try await rig.store.assign(
            .new(name),
            to: .group(1),
            in: key,
            externalID: personID.uuidString,
            editedAt: 100,
            writer: "mac-a"
        )
        try await refreshTranscript(in: rig, recordingID: recID)
        return (noteID, recID, personID)
    }

    func testMidImportManualRenameAndClearAtAfterRecordingAndAfterAppDBWinAndUpload() async throws {
        let cases: [(label: String, hook: SyncImportStep, incomingName: String, manualName: String)] = [
            ("afterRec-rename", .afterRecordingDB, "Claire Final", "Claire Manual"),
            ("afterRec-clear", .afterRecordingDB, "Claire Final", ""),
            ("afterApp-rename", .afterAppDB, "Claire Final", "Claire Manual"),
            ("afterApp-clear", .afterAppDB, "Claire Final", ""),
            ("afterApp-same-incoming-rename", .afterAppDB, "Claire Old", "Claire Manual"),
        ]
        let accountHash = FakeCloudTransport.defaultAccountHash
        let t1 = Date(timeIntervalSince1970: 1_797_724_800)
        let t2 = t1.addingTimeInterval(60)
        let tEdit = t2.addingTimeInterval(60)

        for tc in cases {
            let macA = try await makeItemSyncMac("mid-\(tc.label)-a")
            let macB = try await makeItemSyncMac("mid-\(tc.label)-b")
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
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let email = "claire.mid.\(tc.label)@example.com"
            let personID = AppDatabase.personID(for: email)
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, 'Claire Old', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                    """, arguments: [personID.uuidString, email])
            }

            let (noteID, recID, _) = try await seedOneSpeakerRecording(
                on: macA,
                email: email,
                name: "Claire New",
                at: t1
            )
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceA.syncNow()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()
            await serviceB.syncNow()

            XCTAssertEqual(
                try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames?[personID.uuidString],
                SyncLastAccepted.PreservedPersonName(local: "Claire Old", incoming: "Claire New"),
                "\(tc.label): initial pair"
            )
            let savesBBefore = await transportB.saveCalls.count
            XCTAssertEqual(savesBBefore, 0, "\(tc.label): no initial upload from B")

            let revBeforeFinal = try XCTUnwrap(try macB.db.syncMeeting(noteID)?.revision)

            // Mac A renames to `tc.incomingName` and publishes next revision.
            _ = try macA.db.updatePerson(personID, PersonChanges(name: tc.incomingName), at: t2)
            try await refreshTranscript(in: macA, recordingID: recID)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            let savesA = await transportA.saveCalls
            let rev2Outgoing = try XCTUnwrap(savesA.last)
            XCTAssertGreaterThan(rev2Outgoing.metadata.revision, revBeforeFinal, "\(tc.label): A must publish a newer revision")
            let rev2Pkg = SyncMeetingPackage(metadata: rev2Outgoing.metadata, compressedContent: rev2Outgoing.compressedContent)

            // Import Rev 2 on Mac B directly, injecting a manual rename/clear at `tc.hook`.
            let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: true)
            let dbB = macB.db
            let hookStep = tc.hook
            let manualValue = tc.manualName
            _ = try await transferB.importPackage(
                rev2Pkg,
                accountHash: accountHash,
                localWriter: "mac-b",
                now: tEdit,
                beforeStep: { step in
                    if step == hookStep {
                        _ = try dbB.updatePerson(personID, PersonChanges(name: manualValue), at: tEdit)
                    }
                }
            )

            XCTAssertEqual(try macB.db.person(personID)?.name, tc.manualName, "\(tc.label): B card must keep manual edit")
            XCTAssertNil(
                try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames?[personID.uuidString],
                "\(tc.label): import must NOT restore stale preserved pair after mid-import manual edit"
            )
            XCTAssertEqual(
                try macB.db.syncMeeting(noteID)?.stage,
                .pending,
                "\(tc.label): mid-import manual edit must leave meeting pending upload"
            )

            // Sync B -> A and inspect both the uploaded cloud package and Mac A's card.
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            let bUploads = await transportB.saveCalls
            XCTAssertEqual(bUploads.count, 1, "\(tc.label): B must upload manual edit")
            if let uploaded = bUploads.last, let compressed = uploaded.compressedContent {
                let content = try SyncMeetingContent.decompress(compressed, expectedSHA256: uploaded.metadata.contentSHA256)
                let row = (content.app["people"] ?? []).first { $0["id"]?.stringValue == personID.uuidString }
                XCTAssertEqual(row?["name"]?.stringValue, tc.manualName, "\(tc.label): uploaded package must carry manual name")
            }

            await serviceA.syncNow()
            await serviceA.waitForIdle()
            XCTAssertEqual(try macA.db.person(personID)?.name, tc.manualName, "\(tc.label): Mac A must receive manual name")
            XCTAssertEqual(try macB.db.person(personID)?.name, tc.manualName, "\(tc.label): Mac B must keep manual name")

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }
    }

    func testStalePreservedPairWhoseLocalNoLongerMatchesCardIsTreatedAsEdit() async throws {
        let macA = try await makeItemSyncMac("stale-pair-a")
        let macB = try await makeItemSyncMac("stale-pair-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let email = "owen.stale@example.com"
        let personID = AppDatabase.personID(for: email)
        let t1 = Date(timeIntervalSince1970: 1_797_724_800)
        let t2 = t1.addingTimeInterval(60)
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Owen Old', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                """, arguments: [personID.uuidString, email])
        }
        let (noteID, recID, _) = try await seedOneSpeakerRecording(
            on: macA,
            email: email,
            name: "Owen New",
            at: t1
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceA.syncNow()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        await serviceB.syncNow()

        // Simulate state from an earlier build where people.name changed without clearing the preserved pair.
        try await macB.db.writer.write { db in
            try db.execute(
                sql: "UPDATE people SET name = 'Owen Manual', updatedAt = '2026-12-02T00:00:00.000Z' WHERE id = ?",
                arguments: [personID.uuidString]
            )
        }

        // Export on B must emit live "Owen Manual" (not stale preserved.incoming "Owen New").
        let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: true)
        let exported = try await transferB.exportPackage(noteID: noteID, writer: "mac-b", revision: 2)
        let exportedContent = try SyncMeetingContent.decompress(
            try XCTUnwrap(exported.compressedContent),
            expectedSHA256: exported.metadata.contentSHA256
        )
        let exportedRow = (exportedContent.app["people"] ?? []).first { $0["id"]?.stringValue == personID.uuidString }
        XCTAssertEqual(exportedRow?["name"]?.stringValue, "Owen Manual")

        // When A publishes Rev 2 with "Owen Final", B must treat mismatched card as a real edit and upload it.
        _ = try macA.db.updatePerson(personID, PersonChanges(name: "Owen Final"), at: t2)
        try await refreshTranscript(in: macA, recordingID: recID)
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        XCTAssertEqual(try macB.db.person(personID)?.name, "Owen Manual")
        XCTAssertEqual(try macA.db.person(personID)?.name, "Owen Manual")
        XCTAssertNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames?[personID.uuidString])

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testItemSyncBatchWithTwoVersionsOfSamePersonAppliesChangesInOrder() async throws {
        let macA = try await makeItemSyncMac("batch-order-a")
        let macB = try await makeItemSyncMac("batch-order-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let accountHash = FakeCloudTransport.defaultAccountHash
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let email = "iris.batch@example.com"
        let personID = AppDatabase.personID(for: email)
        let t1 = Date(timeIntervalSince1970: 1_797_724_800)
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Iris Old', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
                """, arguments: [personID.uuidString, email])
        }
        let (noteID, _, _) = try await seedOneSpeakerRecording(
            on: macA,
            email: email,
            name: "Iris New",
            at: t1
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceA.syncNow()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        await serviceB.syncNow()

        XCTAssertEqual(
            try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames?[personID.uuidString],
            SyncLastAccepted.PreservedPersonName(local: "Iris Old", incoming: "Iris New")
        )

        // Apply two sequential versions of the same person ("Iris New" -> "Iris Newest") in ONE batch.
        // Because "Iris New" matches preserved.incoming, the pair must be forgotten — identical to one-by-one.
        let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)
        let rec1 = makeSingleRemotePersonRecord(
            id: personID,
            email: email,
            name: "Iris New",
            revision: 1,
            micros: 1_797_725_000_000_000,
            updatedAt: "2026-12-20T00:01:00.000Z"
        )
        let rec2 = makeSingleRemotePersonRecord(
            id: personID,
            email: email,
            name: "Iris Newest",
            revision: 2,
            micros: 1_797_726_000_000_000,
            updatedAt: "2026-12-20T00:02:00.000Z"
        )
        _ = try itemStoreB.applyRemoteBatch([rec1, rec2])

        XCTAssertEqual(try macB.db.person(personID)?.name, "Iris Newest")
        XCTAssertNil(
            try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames?[personID.uuidString],
            "Batch New -> Newest must forget the {Old, New} pair just like applying one by one"
        )
        XCTAssertEqual(
            try macB.db.syncMeeting(noteID)?.lastAccepted?.peopleNames?[personID.uuidString],
            "Iris New"
        )

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testDeletingReceivedMeetingRemovesEntryFromPreservedPeopleIndex() async throws {
        let macA = try await makeItemSyncMac("del-idx-a")
        let macB = try await makeItemSyncMac("del-idx-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let accountHash = FakeCloudTransport.defaultAccountHash
        let email = "nora.delete@example.com"
        let personID = AppDatabase.personID(for: email)
        let stamp = "2026-12-01T00:00:00.000Z"
        let plaudID = "plaud:del-index-1"
        let noteID = AppDatabase.noteID(for: plaudID)
        let calID = UUID()

        try await macA.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, 'Nora New', ?, ?)
                """, arguments: [personID.uuidString, email, stamp, stamp])
            try db.execute(sql: """
                INSERT INTO notes(id, plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256)
                VALUES (?, ?, 'Delete Index Test', ?, 60, 'ready', 'body', 'sha')
                """, arguments: [noteID.uuidString, plaudID, stamp])
            try db.execute(sql: """
                INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                VALUES (?, ?, ?, 'cal', 'Work', 'Delete Index Test', ?, ?, '')
                """, arguments: [calID.uuidString, calID.uuidString, stamp, stamp, stamp])
            try db.execute(sql: "INSERT INTO noteMeetings(noteID, meetingID, link) VALUES (?, ?, 'manual')",
                           arguments: [noteID.uuidString, calID.uuidString])
            try db.execute(sql: "INSERT INTO meetingPeople(meetingID, personID, declined, organizer) VALUES (?, ?, 0, 0)",
                           arguments: [calID.uuidString, personID.uuidString])
        }
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, 'Nora Old', ?, ?)
                """, arguments: [personID.uuidString, email, stamp, stamp])
        }

        let transferA = SyncMeetingTransfer(database: macA.db, store: nil, receivedMeetingEditsEnabled: true)
        let transferB = SyncMeetingTransfer(database: macB.db, store: nil, receivedMeetingEditsEnabled: true)
        let pkg = try await transferA.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        _ = try await transferB.importPackage(pkg, accountHash: accountHash, localWriter: "mac-b")

        let indexBeforeData = try XCTUnwrap(try macB.db.syncStateValue(forKey: AppDatabase.preservedPeopleNotesIndexKey))
        let indexBefore = try JSONDecoder().decode([String: [String]].self, from: indexBeforeData)
        XCTAssertEqual(indexBefore[noteID.uuidString], [personID.uuidString])

        let noteB = try XCTUnwrap(try macB.db.note(noteID))
        try await macB.db.delete(noteB)

        let indexAfterData = try macB.db.syncStateValue(forKey: AppDatabase.preservedPeopleNotesIndexKey)
        let indexAfter: [String: [String]]
        if let indexAfterData {
            indexAfter = try JSONDecoder().decode([String: [String]].self, from: indexAfterData)
        } else {
            indexAfter = [:]
        }
        XCTAssertNil(indexAfter[noteID.uuidString], "Deleting a meeting must remove its noteID from sync_preserved_people_notes")
    }

    func testAfterAppDBExternalItemSyncAndCalendarDoNotUploadOrOverwriteA() async throws {
        let accountHash = FakeCloudTransport.defaultAccountHash
        let t1 = Date(timeIntervalSince1970: 1_797_724_800)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t2.addingTimeInterval(60)

        // Scenario 1a: A changes "New" -> "Final", B receives meeting with "Final", then at `.afterAppDB`
        // a late ItemSync card delivers "New". B must NOT upload "New" or overwrite "Final" on A.
        do {
            let macA = try await makeItemSyncMac("ext-afterapp-item-a")
            let macB = try await makeItemSyncMac("ext-afterapp-item-b")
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
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let email = "claire.ext.item@example.com"
            let (noteID, recID, personID) = try await seedOneSpeakerRecording(
                on: macA, email: email, name: "Claire New", at: t1
            )
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()
            XCTAssertEqual(try macB.db.person(personID)?.name, "Claire New")

            _ = try macA.db.updatePerson(personID, PersonChanges(name: "Claire Final"), at: t2)
            try await refreshTranscript(in: macA, recordingID: recID)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            let savesA = await transportA.saveCalls
            let rev2Out = try XCTUnwrap(savesA.last)
            let rev2Pkg = SyncMeetingPackage(metadata: rev2Out.metadata, compressedContent: rev2Out.compressedContent)

            let lateItemRecord = makeSingleRemotePersonRecord(
                id: personID,
                email: email,
                name: "Claire New",
                revision: 1,
                micros: 1_797_724_800_000_000,
                updatedAt: "2026-12-20T00:00:00.000Z"
            )
            let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)
            let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: true)
            _ = try await transferB.importPackage(
                rev2Pkg,
                accountHash: accountHash,
                localWriter: "mac-b",
                now: t3,
                beforeStep: { step in
                    if step == .afterAppDB {
                        _ = try itemStoreB.applyRemoteBatch([lateItemRecord])
                    }
                }
            )

            XCTAssertEqual(try macB.db.syncMeeting(noteID)?.stage, .synced, "Late ItemSync at .afterAppDB must not mark meeting pending")
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            let bSaves = await transportB.saveCalls
            XCTAssertEqual(bSaves.count, 0, "Late ItemSync at .afterAppDB must produce 0 uploads from B")
            XCTAssertEqual(try macA.db.person(personID)?.name, "Claire Final", "Mac A must keep Claire Final")

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }

        // Scenario 1b: A clears name -> "", B receives meeting with "", then at `.afterAppDB`
        // calendar fills the empty card with "Calendar". B must NOT upload "Calendar" or cancel A's clear.
        do {
            let macA = try await makeItemSyncMac("ext-afterapp-cal-a")
            let macB = try await makeItemSyncMac("ext-afterapp-cal-b")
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
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let email = "claire.ext.cal@example.com"
            let (noteID, recID, personID) = try await seedOneSpeakerRecording(
                on: macA, email: email, name: "Claire New", at: t1
            )
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()
            XCTAssertEqual(try macB.db.person(personID)?.name, "Claire New")

            _ = try macA.db.updatePerson(personID, PersonChanges(name: ""), at: t2)
            try await refreshTranscript(in: macA, recordingID: recID)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            let savesA = await transportA.saveCalls
            let rev2Out = try XCTUnwrap(savesA.last)
            let rev2Pkg = SyncMeetingPackage(metadata: rev2Out.metadata, compressedContent: rev2Out.compressedContent)

            let calID = UUID()
            let stamp = AppDatabase.timestamp(t3)
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                    VALUES (?, ?, ?, 'cal', 'Work', 'Cal Backfill', ?, ?, '')
                    """, arguments: [calID.uuidString, calID.uuidString, stamp, stamp, stamp])
            }
            let dbB = macB.db
            let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: true)
            _ = try await transferB.importPackage(
                rev2Pkg,
                accountHash: accountHash,
                localWriter: "mac-b",
                now: t3,
                beforeStep: { step in
                    if step == .afterAppDB {
                        try dbB.writer.write { conn in
                            _ = try AppDatabase.storeMeetingPeople(
                                calID,
                                [CalendarParticipant(email: email, name: "Calendar")],
                                at: t3,
                                in: conn
                            )
                        }
                    }
                }
            )

            XCTAssertEqual(try macB.db.person(personID)?.name, "Calendar")
            XCTAssertEqual(try macB.db.syncMeeting(noteID)?.stage, .synced, "Calendar backfill at .afterAppDB must not mark meeting pending")
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            let bSaves = await transportB.saveCalls
            XCTAssertEqual(bSaves.count, 0, "Calendar backfill at .afterAppDB must produce 0 uploads from B")
            XCTAssertEqual(try macA.db.person(personID)?.name, "", "Mac A must keep cleared empty name")

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }
    }

    func testPlaudArchiveConflictPreservesOldNameAndDoesNotUploadOnNextTitleEdit() async throws {
        let macA = try await makeItemSyncMac("plaud-arch-a")
        let macB = try await makeItemSyncMac("plaud-arch-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let accountHash = FakeCloudTransport.defaultAccountHash
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let email = "claire.plaud.arch@example.com"
        let personID = AppDatabase.personID(for: email)
        let plaudID = "plaud:archive-conflict-1"
        let noteID = AppDatabase.noteID(for: plaudID)
        let calID = UUID()
        let stamp = "2026-12-01T00:00:00.000Z"

        // Seed identical PLAUD note on both Macs; A has "Claire New", B has "Claire Old" and an unpublished
        // archive row (origin='own', archive=1, revision=0).
        for (rig, personName) in [(macA, "Claire New"), (macB, "Claire Old")] {
            try await rig.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?)
                    """, arguments: [personID.uuidString, email, personName, stamp, stamp])
                try db.execute(sql: """
                    INSERT INTO notes(id, plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256)
                    VALUES (?, ?, 'Archive Meeting', ?, 60, 'ready', 'body', 'sha')
                    """, arguments: [noteID.uuidString, plaudID, stamp])
                try db.execute(sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                    VALUES (?, ?, ?, 'cal', 'Work', 'Archive Meeting', ?, ?, '')
                    """, arguments: [calID.uuidString, calID.uuidString, stamp, stamp, stamp])
                try db.execute(sql: "INSERT INTO noteMeetings(noteID, meetingID, link) VALUES (?, ?, 'manual')",
                               arguments: [noteID.uuidString, calID.uuidString])
                try db.execute(sql: "INSERT INTO meetingPeople(meetingID, personID, declined, organizer) VALUES (?, ?, 0, 0)",
                               arguments: [calID.uuidString, personID.uuidString])
            }
        }
        try await macB.db.saveSyncMeeting(SyncMeetingRecord(
            noteID: noteID,
            accountHash: accountHash,
            origin: .own,
            revision: 0,
            writer: "",
            baseRevision: nil,
            baseWriter: nil,
            contentSHA256: "",
            format: SyncMeetingFormat.current,
            minReader: SyncMeetingFormat.legacy,
            stage: .pending,
            deletedAt: nil,
            lastAccepted: nil,
            sortTime: stamp,
            updatedAt: stamp,
            audioRefs: [],
            archive: true
        ))

        // Mac A publishes Rev 1 with "Claire New".
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Mac B fetches Rev 1 -> adopts foreign archive as `.received` and must record preserved pair {Old, New}.
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        let syncB1 = try XCTUnwrap(try macB.db.syncMeeting(noteID))
        XCTAssertEqual(syncB1.origin, .received, "Unpublished PLAUD archive adopted from A must become .received")
        XCTAssertEqual(
            syncB1.lastAccepted?.preservedPeopleNames?[personID.uuidString],
            SyncLastAccepted.PreservedPersonName(local: "Claire Old", incoming: "Claire New"),
            "Step 2 must treat adopted foreign PLAUD archive as .received and record preserved pair"
        )
        let bSavesAfterRev1 = await transportB.saveCalls.count
        XCTAssertEqual(bSavesAfterRev1, 0, "B must not upload after adopting foreign PLAUD archive")

        // Mac A edits the title and publishes Rev 2.
        try await macA.db.writer.write { db in
            try AppDatabase.storeTitle(
                "Archive Meeting Renamed",
                seq: AppDatabase.nextWriteSequence(in: db),
                for: noteID,
                in: db
            )
        }
        _ = try await macA.db.markOwnSyncMeetingDirty(noteID)
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Mac B receives Rev 2; must NOT upload old name back to A.
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let bSavesAfterRev2 = await transportB.saveCalls.count
        XCTAssertEqual(bSavesAfterRev2, 0, "B must not upload old name on next title edit from A")
        XCTAssertEqual(try macA.db.person(personID)?.name, "Claire New", "Mac A must keep Claire New")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    private enum MatrixEditSource: String, CaseIterable {
        case manualRename
        case manualClear
        case itemSync
        case calendar
    }

    private enum MatrixEditMoment: String, CaseIterable {
        case beforeStep2
        case afterRecordingDB
        case afterAppDB
        case afterImport
        case duringUpload
    }

    private enum MatrixRevisionKind: String, CaseIterable {
        case firstRevision
        case repeatRevision
    }

    private func runPersonNameMatrixCell(
        source: MatrixEditSource,
        moment: MatrixEditMoment,
        revision: MatrixRevisionKind
    ) async throws {
        let label = "\(source.rawValue)-\(moment.rawValue)-\(revision.rawValue)"
        let macA = try await makeItemSyncMac("mtx-a-\(label)")
        let macB = try await makeItemSyncMac("mtx-b-\(label)")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let accountHash = FakeCloudTransport.defaultAccountHash
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let p1Email = "p1.\(label)@example.com"
        let p1ID = AppDatabase.personID(for: p1Email)
        let p2Email = "p2.\(label)@example.com"
        let p2ID = AppDatabase.personID(for: p2Email)
        let plaudID = "plaud:mtx-\(label)"
        let calID = UUID()
        let calBackfillID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t1.addingTimeInterval(60)
        let tEdit = t2.addingTimeInterval(60)
        let baseStamp = AppDatabase.timestamp(t0)

        let initialNameB = (source == .calendar) ? "" : "Claire Old"
        let rev1NameA = (source == .calendar) ? "" : "Claire New"
        let rev2NameA = (source == .calendar) ? "" : "Claire Final"
        // Seed Mac A meeting with P1 + P2 (use a real recording for `.duringUpload` so `drainDirtyPeople`
        // exercises the full recording + `saveSyncMeetingAfterUpload` path even when `ItemSync.enabled == false`).
        let noteID: UUID
        if moment == .duringUpload {
            try await macA.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, ?, ?, ?), (?, ?, 'Evan Base', ?, ?)
                    """, arguments: [p1ID.uuidString, p1Email, rev1NameA, baseStamp, baseStamp, p2ID.uuidString, p2Email, baseStamp, baseStamp])
            }
            let (recID, recNoteID, key) = try await recordAndProcess(
                in: macA,
                lines: [
                    .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                    .init(voice: 1, startSec: 3, endSec: 6, text: "P1 line", levelIndex: 0),
                    .init(voice: 2, startSec: 8, endSec: 11, text: "P2 line", levelIndex: 1),
                ]
            )
            try await macA.store.assign(.new(rev1NameA.isEmpty ? p1Email : rev1NameA), to: .group(1), in: key,
                                        externalID: p1ID.uuidString, editedAt: 100, writer: "mac-a")
            try await macA.store.assign(.new("Evan Base"), to: .group(2), in: key,
                                        externalID: p2ID.uuidString, editedAt: 101, writer: "mac-a")
            try await refreshTranscript(in: macA, recordingID: recID)
            noteID = recNoteID
        } else {
            noteID = AppDatabase.noteID(for: plaudID)
            try await macA.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, ?, ?, ?), (?, ?, 'Evan Base', ?, ?)
                    """, arguments: [p1ID.uuidString, p1Email, rev1NameA, baseStamp, baseStamp, p2ID.uuidString, p2Email, baseStamp, baseStamp])
                try db.execute(sql: """
                    INSERT INTO notes(id, plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256)
                    VALUES (?, ?, 'Matrix Meeting', ?, 60, 'ready', 'body', 'sha')
                    """, arguments: [noteID.uuidString, plaudID, baseStamp])
                try db.execute(sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                    VALUES (?, ?, ?, 'cal', 'Work', 'Matrix Meeting', ?, ?, '')
                    """, arguments: [calID.uuidString, calID.uuidString, baseStamp, baseStamp, baseStamp])
                try db.execute(sql: "INSERT INTO noteMeetings(noteID, meetingID, link) VALUES (?, ?, 'manual')",
                               arguments: [noteID.uuidString, calID.uuidString])
                try db.execute(sql: "INSERT INTO meetingPeople(meetingID, personID, declined, organizer) VALUES (?, ?, 0, 0), (?, ?, 0, 0)",
                               arguments: [calID.uuidString, p1ID.uuidString, calID.uuidString, p2ID.uuidString])
            }
        }
        // Seed Mac B pre-existing P1 card + standalone calendar meeting for calendar backfill.
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, ?, ?, ?)
                """, arguments: [p1ID.uuidString, p1Email, initialNameB, baseStamp, baseStamp])
            try db.execute(sql: """
                INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                VALUES (?, ?, ?, 'cal', 'Work', 'Cal Backfill', ?, ?, '')
                """, arguments: [calBackfillID.uuidString, calBackfillID.uuidString, baseStamp, baseStamp, baseStamp])
        }

        let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)
        let dbB = macB.db
        let itemRecordB = makeSingleRemotePersonRecord(
            id: p1ID,
            email: p1Email,
            name: "Claire ItemSync",
            revision: 1,
            micros: Int64(tEdit.timeIntervalSince1970 * 1_000_000),
            updatedAt: AppDatabase.timestamp(tEdit)
        )

        let fireSourceOnB: @Sendable () throws -> Void = {
            switch source {
            case .manualRename:
                _ = try dbB.updatePerson(p1ID, PersonChanges(name: "Claire Manual"), at: tEdit)
            case .manualClear:
                _ = try dbB.updatePerson(p1ID, PersonChanges(name: ""), at: tEdit)
            case .itemSync:
                _ = try itemStoreB.applyRemoteBatch([itemRecordB])
            case .calendar:
                try dbB.writer.write { conn in
                    _ = try AppDatabase.storeMeetingPeople(
                        calBackfillID,
                        [CalendarParticipant(email: p1Email, name: "Calendar")],
                        at: tEdit,
                        in: conn
                    )
                }
            }
        }

        // Publish Rev 1 from A.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let targetPkg: SyncMeetingPackage
        let incomingName: String
        if revision == .firstRevision {
            let savesA = await transportA.saveCalls
            let out1 = try XCTUnwrap(savesA.last)
            targetPkg = SyncMeetingPackage(metadata: out1.metadata, compressedContent: out1.compressedContent)
            incomingName = rev1NameA
            if moment == .duringUpload {
                await serviceB.setEnabled(true)
                await serviceB.waitForIdle()
                await serviceB.syncNow()
                await serviceB.waitForIdle()
            }
        } else {
            // Deliver Rev 1 to B first.
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()
            await serviceB.syncNow()
            await serviceB.waitForIdle()

            // Publish Rev 2 from A (name change or title change for calendar where name stays "").
            if source == .calendar {
                try await macA.db.writer.write { db in
                    try AppDatabase.storeTitle(
                        "Matrix Meeting Rev 2",
                        seq: AppDatabase.nextWriteSequence(in: db),
                        for: noteID,
                        in: db
                    )
                }
                _ = try await macA.db.markOwnSyncMeetingDirty(noteID)
            } else {
                _ = try macA.db.updatePerson(p1ID, PersonChanges(name: rev2NameA), at: t2)
            }
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            let savesA = await transportA.saveCalls
            let out2 = try XCTUnwrap(savesA.last)
            targetPkg = SyncMeetingPackage(metadata: out2.metadata, compressedContent: out2.compressedContent)
            incomingName = rev2NameA
        }

        let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: true)

        if moment == .duringUpload {
            if revision == .repeatRevision {
                _ = try await transferB.importPackage(targetPkg, accountHash: accountHash, localWriter: "mac-b", now: t2)
            }
            let savesBeforeUpload = await transportB.saveCalls.count
            XCTAssertEqual(savesBeforeUpload, 0, "\(label): no upload before P2 edit")

            // Edit P2 on B to trigger an upload of M1, and fire `source` on P1 while that upload is in flight.
            let oneShot = OneShotLostResponse()
            await transportB.setSaveMeetingHook { _ in
                if await oneShot.take() {
                    try fireSourceOnB()
                }
            }
            _ = try macB.db.updatePerson(p2ID, PersonChanges(name: "Evan Edited"), at: tEdit)
            _ = try await macB.db.markSyncMeetingDirty(noteID, at: tEdit, includeReceived: true)
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await transportB.setSaveMeetingHook(nil)
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            let totalUploadsB = await transportB.saveCalls.count
            switch source {
            case .manualRename:
                XCTAssertEqual(totalUploadsB, 2, "\(label): manual rename during upload must trigger follow-up upload")
                XCTAssertEqual(try macA.db.person(p1ID)?.name, "Claire Manual", "\(label): A name")
                XCTAssertEqual(try macB.db.person(p1ID)?.name, "Claire Manual", "\(label): B name")
            case .manualClear:
                XCTAssertEqual(totalUploadsB, 2, "\(label): manual clear during upload must trigger follow-up upload")
                XCTAssertEqual(try macA.db.person(p1ID)?.name, "", "\(label): A name")
                XCTAssertEqual(try macB.db.person(p1ID)?.name, "", "\(label): B name")
            case .itemSync:
                XCTAssertEqual(totalUploadsB, 1, "\(label): ItemSync during upload must produce 0 extra uploads")
                XCTAssertEqual(try macA.db.person(p1ID)?.name, incomingName, "\(label): A keeps incoming")
                XCTAssertEqual(try macB.db.person(p1ID)?.name, "Claire ItemSync", "\(label): B has ItemSync name")
            case .calendar:
                XCTAssertEqual(totalUploadsB, 1, "\(label): Calendar during upload must produce 0 extra uploads")
                XCTAssertEqual(try macA.db.person(p1ID)?.name, "", "\(label): A keeps cleared name")
                XCTAssertEqual(try macB.db.person(p1ID)?.name, "Calendar", "\(label): B has Calendar name")
            }
            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
            return
        }

        // For non-duringUpload moments:
        switch moment {
        case .beforeStep2:
            try fireSourceOnB()
            _ = try await transferB.importPackage(targetPkg, accountHash: accountHash, localWriter: "mac-b", now: tEdit)
        case .afterRecordingDB:
            _ = try await transferB.importPackage(
                targetPkg, accountHash: accountHash, localWriter: "mac-b", now: tEdit,
                beforeStep: { step in if step == .afterRecordingDB { try fireSourceOnB() } }
            )
        case .afterAppDB:
            _ = try await transferB.importPackage(
                targetPkg, accountHash: accountHash, localWriter: "mac-b", now: tEdit,
                beforeStep: { step in if step == .afterAppDB { try fireSourceOnB() } }
            )
        case .afterImport:
            _ = try await transferB.importPackage(targetPkg, accountHash: accountHash, localWriter: "mac-b", now: tEdit)
            try fireSourceOnB()
            if source == .manualRename || source == .manualClear {
                _ = try await macB.db.markSyncMeetingDirty(noteID, at: tEdit, includeReceived: true)
            }
        case .duringUpload:
            break
        }

        if revision == .firstRevision {
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()
        }
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let bUploads = await transportB.saveCalls.count
        let cardA = try macA.db.person(p1ID)?.name
        let cardB = try macB.db.person(p1ID)?.name

        let isPreFirstImport = (revision == .firstRevision) && (moment == .beforeStep2 || moment == .afterRecordingDB)
        switch source {
        case .manualRename:
            if isPreFirstImport {
                // Pre-Rev-1 local name is preserved locally without uploading (indistinguishable from calendar before Rev 1).
                XCTAssertEqual(bUploads, 0, "\(label): uploads")
                XCTAssertEqual(cardA, incomingName, "\(label): A name")
                XCTAssertEqual(cardB, "Claire Manual", "\(label): B name")
            } else {
                XCTAssertEqual(bUploads, 1, "\(label): uploads")
                XCTAssertEqual(cardA, "Claire Manual", "\(label): A name")
                XCTAssertEqual(cardB, "Claire Manual", "\(label): B name")
            }
        case .manualClear:
            if isPreFirstImport {
                // Empty card before Rev 1 is filled by Rev 1's incoming name; 0 uploads.
                XCTAssertEqual(bUploads, 0, "\(label): uploads")
                XCTAssertEqual(cardA, incomingName, "\(label): A name")
                XCTAssertEqual(cardB, incomingName, "\(label): B name")
            } else {
                XCTAssertEqual(bUploads, 1, "\(label): uploads")
                XCTAssertEqual(cardA, "", "\(label): A name")
                XCTAssertEqual(cardB, "", "\(label): B name")
            }
        case .itemSync:
            XCTAssertEqual(bUploads, 0, "\(label): ItemSync must produce 0 uploads")
            XCTAssertEqual(cardA, incomingName, "\(label): A keeps incoming")
            XCTAssertEqual(cardB, "Claire ItemSync", "\(label): B keeps ItemSync name")
        case .calendar:
            XCTAssertEqual(bUploads, 0, "\(label): Calendar must produce 0 uploads")
            XCTAssertEqual(cardA, "", "\(label): A keeps cleared name")
            XCTAssertEqual(cardB, "Calendar", "\(label): B has Calendar name")
        }

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testPersonNameSourceByMomentAndRevisionMatrix() async throws {
        for revision in MatrixRevisionKind.allCases {
            for moment in MatrixEditMoment.allCases {
                for source in MatrixEditSource.allCases {
                    try await runPersonNameMatrixCell(source: source, moment: moment, revision: revision)
                }
            }
        }
    }

    private actor IntCounterBox {
        private var value: Int = 0
        func next() -> Int {
            value += 1
            return value
        }
    }

    func testManualRenameDuringDrainDirtyPeopleOnceAndTwiceNeverLost() async throws {
        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t2.addingTimeInterval(60)
        let t4 = t3.addingTimeInterval(60)

        // Subcase 1: `ownOnly = true` (calendar backfill on B, where B also owns a recording)
        // and a single manual rename arrives during `await store.meetingsReferencing(...)`.
        // Then a second consecutive manual rename verifies both uploads reach A.
        do {
            let macA = try await makeItemSyncMac("drain-race-1-a")
            let macB = try await makeItemSyncMac("drain-race-1-b")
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
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let email = "claire.drain1@example.com"
            let (noteID, recID, personID) = try await seedOneSpeakerRecording(
                on: macA, email: email, name: "Claire Initial", at: t0
            )
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            // Mac B also owns its own synced recording so `markOwnSyncMeetingsDirty(includeReceived: false)`
            // enqueues `personID` into `syncDirtyPeople` with `ownOnly = true`.
            _ = try await recordAndProcess(
                in: macB,
                lines: [.init(voice: nil, startSec: 0, endSec: 2, text: "B own meeting")]
            )
            await serviceB.syncNow()
            await serviceB.waitForIdle()

            // Mac A clears the name to "" and publishes Rev 2; B receives it.
            _ = try macA.db.updatePerson(personID, PersonChanges(name: ""), at: t1)
            try await refreshTranscript(in: macA, recordingID: recID)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            XCTAssertEqual(try macB.db.person(personID)?.name, "")

            let bSavesBefore = await transportB.saveCalls.count

            // Calendar backfill on B fills empty card with "Calendar" -> queues `personID` with `ownOnly = true`.
            let calID = UUID()
            let calStamp = AppDatabase.timestamp(t2)
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                    VALUES (?, ?, ?, 'cal', 'Work', 'Cal Backfill', ?, ?, '')
                    """, arguments: [calID.uuidString, calID.uuidString, calStamp, calStamp, calStamp])
                _ = try AppDatabase.storeMeetingPeople(
                    calID,
                    [CalendarParticipant(email: email, name: "Calendar")],
                    at: t2,
                    in: db
                )
            }
            XCTAssertEqual(try macB.db.person(personID)?.name, "Calendar")

            // While `drainDirtyPeople` awaits `store.meetingsReferencing`, user manually renames person to "Claire Manual 1".
            let calls = IntCounterBox()
            let dbB = macB.db
            await serviceB.setDrainDirtyPersonLookupHook { pid in
                guard pid == personID else { return }
                let n = await calls.next()
                if n == 1 {
                    _ = try? dbB.updatePerson(personID, PersonChanges(name: "Claire Manual 1"), at: t3)
                }
            }

            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceB.setDrainDirtyPersonLookupHook(nil)
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            let bSavesAfter1 = await transportB.saveCalls
            let m1UploadsAfter1 = bSavesAfter1.dropFirst(bSavesBefore).filter { $0.metadata.noteID == noteID }
            XCTAssertEqual(m1UploadsAfter1.count, 1, "Manual rename during ownOnly drain must upload received meeting")
            XCTAssertEqual(try macA.db.person(personID)?.name, "Claire Manual 1", "Mac A must receive Claire Manual 1")
            XCTAssertEqual(try macB.db.person(personID)?.name, "Claire Manual 1", "Mac B must keep Claire Manual 1")
            XCTAssertTrue((try macA.db.note(noteID)?.transcript ?? "").contains("**Claire Manual 1**"))

            // Second consecutive upload from B.
            _ = try macB.db.updatePerson(personID, PersonChanges(name: "Claire Manual 2"), at: t4)
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            let bSavesAfter2 = await transportB.saveCalls
            let m1UploadsAfter2 = bSavesAfter2.dropFirst(bSavesBefore).filter { $0.metadata.noteID == noteID }
            XCTAssertEqual(m1UploadsAfter2.count, 2, "Second consecutive manual rename must also upload")
            XCTAssertEqual(try macA.db.person(personID)?.name, "Claire Manual 2", "Mac A must receive Claire Manual 2")
            XCTAssertEqual(try macB.db.person(personID)?.name, "Claire Manual 2", "Mac B must keep Claire Manual 2")
            XCTAssertTrue((try macA.db.note(noteID)?.transcript ?? "").contains("**Claire Manual 2**"))

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }

        // Subcase 2: Two manual renames during `drainDirtyPeople` await:
        // #1 transitions `ownOnly` from true -> false ("Claire Manual 1"),
        // #2 arrives during the retry await while `ownOnly` is already false ("Claire Manual 2").
        // Both card AND transcript on both Macs must reflect "Claire Manual 2", followed by a 2nd consecutive upload.
        do {
            let macA = try await makeItemSyncMac("drain-race-2-a")
            let macB = try await makeItemSyncMac("drain-race-2-b")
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
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let email = "claire.drain2@example.com"
            let (noteID, recID, personID) = try await seedOneSpeakerRecording(
                on: macA, email: email, name: "Claire Initial", at: t0
            )
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            _ = try await recordAndProcess(
                in: macB,
                lines: [.init(voice: nil, startSec: 0, endSec: 2, text: "B own meeting")]
            )
            await serviceB.syncNow()
            await serviceB.waitForIdle()

            _ = try macA.db.updatePerson(personID, PersonChanges(name: ""), at: t1)
            try await refreshTranscript(in: macA, recordingID: recID)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            await serviceB.syncNow()
            await serviceB.waitForIdle()

            let bSavesBefore = await transportB.saveCalls.count

            let calID = UUID()
            let calStamp = AppDatabase.timestamp(t2)
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                    VALUES (?, ?, ?, 'cal', 'Work', 'Cal Backfill', ?, ?, '')
                    """, arguments: [calID.uuidString, calID.uuidString, calStamp, calStamp, calStamp])
                _ = try AppDatabase.storeMeetingPeople(
                    calID,
                    [CalendarParticipant(email: email, name: "Calendar")],
                    at: t2,
                    in: db
                )
            }

            let calls = IntCounterBox()
            let dbB = macB.db
            await serviceB.setDrainDirtyPersonLookupHook { pid in
                guard pid == personID else { return }
                let n = await calls.next()
                if n == 1 {
                    _ = try? dbB.updatePerson(personID, PersonChanges(name: "Claire Manual 1"), at: t3)
                } else if n == 2 {
                    _ = try? dbB.updatePerson(personID, PersonChanges(name: "Claire Manual 2"), at: t3.addingTimeInterval(5))
                }
            }

            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceB.setDrainDirtyPersonLookupHook(nil)
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            let bSavesAfter1 = await transportB.saveCalls
            let m1UploadsAfter1 = bSavesAfter1.dropFirst(bSavesBefore).filter { $0.metadata.noteID == noteID }
            XCTAssertEqual(m1UploadsAfter1.count, 1, "Two concurrent renames during drain must coalesce and upload latest name")
            XCTAssertEqual(try macA.db.person(personID)?.name, "Claire Manual 2", "Mac A must receive second manual rename")
            XCTAssertEqual(try macB.db.person(personID)?.name, "Claire Manual 2", "Mac B must keep second manual rename")
            let transcriptA1 = try XCTUnwrap(try macA.db.note(noteID)?.transcript)
            XCTAssertTrue(transcriptA1.contains("**Claire Manual 2**"), "Mac A transcript must have second manual rename, got: \(transcriptA1)")
            XCTAssertFalse(transcriptA1.contains("**Claire Manual 1**"), "Mac A transcript must not keep stale first rename")
            let transcriptB1 = try XCTUnwrap(try macB.db.note(noteID)?.transcript)
            XCTAssertTrue(transcriptB1.contains("**Claire Manual 2**"), "Mac B transcript must have second manual rename, got: \(transcriptB1)")

            // Second consecutive upload from B.
            _ = try macB.db.updatePerson(personID, PersonChanges(name: "Claire Manual 3"), at: t4)
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            let bSavesAfter2 = await transportB.saveCalls
            let m1UploadsAfter2 = bSavesAfter2.dropFirst(bSavesBefore).filter { $0.metadata.noteID == noteID }
            XCTAssertEqual(m1UploadsAfter2.count, 2, "Second consecutive upload must succeed")
            XCTAssertEqual(try macA.db.person(personID)?.name, "Claire Manual 3")
            XCTAssertEqual(try macB.db.person(personID)?.name, "Claire Manual 3")
            XCTAssertTrue((try macA.db.note(noteID)?.transcript ?? "").contains("**Claire Manual 3**"))

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }
    }

    func testExportReceivedMeetingAfterLateItemSyncWithSecondParticipantEditPreservesFinal() async throws {
        let macA = try await makeItemSyncMac("ext-export-item-a")
        let macB = try await makeItemSyncMac("ext-export-item-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let accountHash = FakeCloudTransport.defaultAccountHash
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t2.addingTimeInterval(60)
        let stamp0 = AppDatabase.timestamp(t0)

        let p1Email = "claire.extexp@example.com"
        let p1ID = AppDatabase.personID(for: p1Email)
        let p2Email = "julian.extexp@example.com"
        let p2ID = AppDatabase.personID(for: p2Email)

        try await macA.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Final', ?, ?), (?, ?, 'Julian Base', ?, ?)
                """, arguments: [p1ID.uuidString, p1Email, stamp0, stamp0, p2ID.uuidString, p2Email, stamp0, stamp0])
        }
        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "Julian line", levelIndex: 1),
            ]
        )
        try await macA.store.assign(.new("Final"), to: .group(1), in: key, externalID: p1ID.uuidString, editedAt: 100, writer: "mac-a")
        try await macA.store.assign(.new("Julian Base"), to: .group(2), in: key, externalID: p2ID.uuidString, editedAt: 101, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)

        // Rev 1: A publishes with P1="Final", P2="Julian Base"; B receives fully.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        XCTAssertEqual(try macB.db.person(p1ID)?.name, "Final")
        XCTAssertEqual(try macB.db.person(p2ID)?.name, "Julian Base")
        XCTAssertNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames)

        // Late ItemSync delivers older card "New" for P1 on B (no pair created).
        let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)
        let lateCard = makeSingleRemotePersonRecord(
            id: p1ID,
            email: p1Email,
            name: "New",
            revision: 1,
            micros: Int64(t1.timeIntervalSince1970 * 1_000_000),
            updatedAt: AppDatabase.timestamp(t1)
        )
        _ = try itemStoreB.applyRemoteBatch([lateCard])
        XCTAssertEqual(try macB.db.person(p1ID)?.name, "New")
        XCTAssertNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames, "Late ItemSync must not create preserved pairs")

        // Upload #1 from B: user manually renames P2 -> "Julian".
        _ = try macB.db.updatePerson(p2ID, PersonChanges(name: "Julian"), at: t2)
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let bUploads1 = await transportB.saveCalls
        XCTAssertEqual(bUploads1.count, 1)
        if let pkg1 = bUploads1.last, let compressed = pkg1.compressedContent {
            let content = try SyncMeetingContent.decompress(compressed, expectedSHA256: pkg1.metadata.contentSHA256)
            let p1Row = (content.app["people"] ?? []).first { $0["id"]?.stringValue == p1ID.uuidString }
            let p2Row = (content.app["people"] ?? []).first { $0["id"]?.stringValue == p2ID.uuidString }
            XCTAssertEqual(p1Row?["name"]?.stringValue, "Final", "Upload #1 must emit accepted name Final, not external New")
            XCTAssertEqual(p2Row?["name"]?.stringValue, "Julian", "Upload #1 must emit edited P2 name")
            let pkgTranscript = content.app["notes"]?.first?["transcript"]?.stringValue ?? ""
            XCTAssertTrue(pkgTranscript.contains("**Final**"), "Upload #1 transcript must contain Final, got: \(pkgTranscript)")
            XCTAssertFalse(pkgTranscript.contains("**New**"), "Upload #1 transcript must not leak New")
            XCTAssertTrue(pkgTranscript.contains("**Julian**"), "Upload #1 transcript must contain Julian")
        }
        XCTAssertEqual(try macA.db.person(p1ID)?.name, "Final", "Mac A must keep Final after upload #1")
        XCTAssertEqual(try macA.db.person(p2ID)?.name, "Julian", "Mac A must receive Julian after upload #1")
        XCTAssertEqual(try macB.db.person(p1ID)?.name, "New", "Mac B card keeps ItemSync value until ItemSync updates it")
        XCTAssertEqual(try macB.db.person(p2ID)?.name, "Julian")
        XCTAssertNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.preservedPeopleNames, "No preserved pair needed after upload #1")
        XCTAssertEqual(try macB.db.syncMeeting(noteID)?.lastAccepted?.peopleNames?[p1ID.uuidString], "Final")

        // Upload #2 from B: user manually renames P2 -> "Julian 2"; Final must STILL survive!
        _ = try macB.db.updatePerson(p2ID, PersonChanges(name: "Julian 2"), at: t3)
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let bUploads2 = await transportB.saveCalls
        XCTAssertEqual(bUploads2.count, 2)
        if let pkg2 = bUploads2.last, let compressed = pkg2.compressedContent {
            let content = try SyncMeetingContent.decompress(compressed, expectedSHA256: pkg2.metadata.contentSHA256)
            let p1Row = (content.app["people"] ?? []).first { $0["id"]?.stringValue == p1ID.uuidString }
            let p2Row = (content.app["people"] ?? []).first { $0["id"]?.stringValue == p2ID.uuidString }
            XCTAssertEqual(p1Row?["name"]?.stringValue, "Final", "Upload #2 must still emit accepted name Final")
            XCTAssertEqual(p2Row?["name"]?.stringValue, "Julian 2")
            let pkgTranscript = content.app["notes"]?.first?["transcript"]?.stringValue ?? ""
            XCTAssertTrue(pkgTranscript.contains("**Final**"), "Upload #2 transcript must contain Final, got: \(pkgTranscript)")
            XCTAssertFalse(pkgTranscript.contains("**New**"), "Upload #2 transcript must not leak New")
            XCTAssertTrue(pkgTranscript.contains("**Julian 2**"))
        }
        XCTAssertEqual(try macA.db.person(p1ID)?.name, "Final", "Mac A must keep Final after upload #2")
        XCTAssertEqual(try macA.db.person(p2ID)?.name, "Julian 2", "Mac A must receive Julian 2 after upload #2")
        XCTAssertEqual(try macB.db.person(p2ID)?.name, "Julian 2")
        XCTAssertTrue((try macA.db.note(noteID)?.transcript ?? "").contains("**Final**"))
        XCTAssertTrue((try macA.db.note(noteID)?.transcript ?? "").contains("**Julian 2**"))

        // Manual edit of P1 on B clears the external marker and uploads the manual name.
        _ = try macB.db.updatePerson(p1ID, PersonChanges(name: "Claire Manual"), at: t3.addingTimeInterval(60))
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.person(p1ID)?.name, "Claire Manual")
        XCTAssertEqual(try macB.db.person(p1ID)?.name, "Claire Manual")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testExportReceivedMeetingAfterCalendarBackfillWithSecondParticipantEditPreservesClear() async throws {
        let macA = try await makeItemSyncMac("ext-export-cal-a")
        let macB = try await makeItemSyncMac("ext-export-cal-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t2.addingTimeInterval(60)
        let stamp0 = AppDatabase.timestamp(t0)

        let p1Email = "claire.calexp@example.com"
        let p1ID = AppDatabase.personID(for: p1Email)
        let p2Email = "julian.calexp@example.com"
        let p2ID = AppDatabase.personID(for: p2Email)

        try await macA.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, '', ?, ?), (?, ?, 'Julian Base', ?, ?)
                """, arguments: [p1ID.uuidString, p1Email, stamp0, stamp0, p2ID.uuidString, p2Email, stamp0, stamp0])
        }
        let (recID, _, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "Julian line", levelIndex: 1),
            ]
        )
        try await macA.store.assign(.new(p1Email), to: .group(1), in: key, externalID: p1ID.uuidString, editedAt: 100, writer: "mac-a")
        try await macA.store.assign(.new("Julian Base"), to: .group(2), in: key, externalID: p2ID.uuidString, editedAt: 101, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)

        // Rev 1: A publishes cleared P1="" and P2="Julian Base"; B receives fully.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        XCTAssertEqual(try macB.db.person(p1ID)?.name, "")
        XCTAssertEqual(try macB.db.person(p2ID)?.name, "Julian Base")

        // Calendar fills empty card P1 on B with "Calendar".
        let calID = UUID()
        let calStamp = AppDatabase.timestamp(t1)
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                VALUES (?, ?, ?, 'cal', 'Work', 'Cal Backfill', ?, ?, '')
                """, arguments: [calID.uuidString, calID.uuidString, calStamp, calStamp, calStamp])
            _ = try AppDatabase.storeMeetingPeople(
                calID,
                [CalendarParticipant(email: p1Email, name: "Calendar")],
                at: t1,
                in: db
            )
        }
        XCTAssertEqual(try macB.db.person(p1ID)?.name, "Calendar")

        // Upload #1 from B: user manually renames P2 -> "Julian".
        _ = try macB.db.updatePerson(p2ID, PersonChanges(name: "Julian"), at: t2)
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let bUploads1 = await transportB.saveCalls
        XCTAssertEqual(bUploads1.count, 1)
        if let pkg1 = bUploads1.last, let compressed = pkg1.compressedContent {
            let content = try SyncMeetingContent.decompress(compressed, expectedSHA256: pkg1.metadata.contentSHA256)
            let p1Row = (content.app["people"] ?? []).first { $0["id"]?.stringValue == p1ID.uuidString }
            let p2Row = (content.app["people"] ?? []).first { $0["id"]?.stringValue == p2ID.uuidString }
            XCTAssertEqual(p1Row?["name"]?.stringValue, "", "Upload #1 must keep cleared P1 name, not Calendar")
            XCTAssertEqual(p2Row?["name"]?.stringValue, "Julian")
            let pkgTranscript = content.app["notes"]?.first?["transcript"]?.stringValue ?? ""
            XCTAssertFalse(pkgTranscript.contains("**Calendar**"), "Upload #1 transcript must not leak Calendar, got: \(pkgTranscript)")
            XCTAssertTrue(pkgTranscript.contains("**\(p1Email)**"), "Upload #1 transcript must render cleared P1 as visible email")
            XCTAssertTrue(pkgTranscript.contains("**Julian**"))
        }
        XCTAssertEqual(try macA.db.person(p1ID)?.name, "", "Mac A must keep cleared name after upload #1")
        XCTAssertEqual(try macA.db.person(p2ID)?.name, "Julian")
        XCTAssertEqual(try macB.db.person(p1ID)?.name, "Calendar")

        // Upload #2 from B: user manually renames P2 -> "Julian 2"; cleared P1 must STILL survive!
        _ = try macB.db.updatePerson(p2ID, PersonChanges(name: "Julian 2"), at: t3)
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let bUploads2 = await transportB.saveCalls
        XCTAssertEqual(bUploads2.count, 2)
        if let pkg2 = bUploads2.last, let compressed = pkg2.compressedContent {
            let content = try SyncMeetingContent.decompress(compressed, expectedSHA256: pkg2.metadata.contentSHA256)
            let p1Row = (content.app["people"] ?? []).first { $0["id"]?.stringValue == p1ID.uuidString }
            let p2Row = (content.app["people"] ?? []).first { $0["id"]?.stringValue == p2ID.uuidString }
            XCTAssertEqual(p1Row?["name"]?.stringValue, "", "Upload #2 must still keep cleared P1 name")
            XCTAssertEqual(p2Row?["name"]?.stringValue, "Julian 2")
            let pkgTranscript = content.app["notes"]?.first?["transcript"]?.stringValue ?? ""
            XCTAssertFalse(pkgTranscript.contains("**Calendar**"), "Upload #2 transcript must not leak Calendar, got: \(pkgTranscript)")
            XCTAssertTrue(pkgTranscript.contains("**\(p1Email)**"))
            XCTAssertTrue(pkgTranscript.contains("**Julian 2**"))
        }
        XCTAssertEqual(try macA.db.person(p1ID)?.name, "", "Mac A must keep cleared name after upload #2")
        XCTAssertEqual(try macA.db.person(p2ID)?.name, "Julian 2")
        XCTAssertEqual(try macB.db.person(p2ID)?.name, "Julian 2")

        // Manual edit of P1 on B clears the external marker and uploads the manual name.
        _ = try macB.db.updatePerson(p1ID, PersonChanges(name: "Claire Manual"), at: t3.addingTimeInterval(60))
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.person(p1ID)?.name, "Claire Manual")
        XCTAssertEqual(try macB.db.person(p1ID)?.name, "Claire Manual")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testManualNameSaveMatchingConcurrentItemSyncAndCalendarClearsMarkerAndUploads() async throws {
        let accountHash = FakeCloudTransport.defaultAccountHash
        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t2.addingTimeInterval(60)
        let stamp0 = AppDatabase.timestamp(t0)

        // Subcase A: Card opened on B with "Final", user types "New", late ItemSync writes "New"
        // before Save. Saving with `originalName: "Final"` must clear the external marker and upload "New",
        // and a follow-up edit of a second participant must keep "New" on both Macs.
        do {
            let macA = try await makeItemSyncMac("match-item-a")
            let macB = try await makeItemSyncMac("match-item-b")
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
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let p1Email = "claire.match.item@example.com"
            let p1ID = AppDatabase.personID(for: p1Email)
            let p2Email = "julian.match.item@example.com"
            let p2ID = AppDatabase.personID(for: p2Email)

            try await macA.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, 'Final', ?, ?), (?, ?, 'Julian Base', ?, ?)
                    """, arguments: [p1ID.uuidString, p1Email, stamp0, stamp0, p2ID.uuidString, p2Email, stamp0, stamp0])
            }
            let (recID, noteID, key) = try await recordAndProcess(
                in: macA,
                lines: [
                    .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                    .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
                    .init(voice: 2, startSec: 8, endSec: 11, text: "Julian line", levelIndex: 1),
                ]
            )
            try await macA.store.assign(.new("Final"), to: .group(1), in: key, externalID: p1ID.uuidString, editedAt: 100, writer: "mac-a")
            try await macA.store.assign(.new("Julian Base"), to: .group(2), in: key, externalID: p2ID.uuidString, editedAt: 101, writer: "mac-a")
            try await refreshTranscript(in: macA, recordingID: recID)

            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "Final")

            let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)
            _ = try itemStoreB.applyRemoteBatch([makeSingleRemotePersonRecord(
                id: p1ID,
                email: p1Email,
                name: "New",
                revision: 1,
                micros: Int64(t1.timeIntervalSince1970 * 1_000_000),
                updatedAt: AppDatabase.timestamp(t1)
            )])
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "New")

            let peopleB = PeopleModel(store: DatabasePeopleStore(database: macB.db))
            XCTAssertTrue(peopleB.setName("New", for: p1ID, originalName: "Final"))

            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            _ = try macB.db.updatePerson(p2ID, PersonChanges(name: "Julian"), at: t2)
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            XCTAssertEqual(try macA.db.person(p1ID)?.name, "New", "ItemSync match: Mac A must receive manual New, not keep Final")
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "New", "ItemSync match: Mac B must keep New")
            XCTAssertEqual(try macA.db.person(p2ID)?.name, "Julian")
            XCTAssertEqual(try macB.db.person(p2ID)?.name, "Julian")
            XCTAssertTrue((try macA.db.note(noteID)?.transcript ?? "").contains("**New**"))
            XCTAssertTrue((try macB.db.note(noteID)?.transcript ?? "").contains("**New**"))

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }

        // Subcase B: Card opened on B with "", user types "Calendar", calendar backfill writes "Calendar"
        // before Save. Saving with `originalName: ""` must clear the external marker and upload "Calendar".
        do {
            let macA = try await makeItemSyncMac("match-cal-a")
            let macB = try await makeItemSyncMac("match-cal-b")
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
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let p1Email = "claire.match.cal@example.com"
            let p1ID = AppDatabase.personID(for: p1Email)
            let p2Email = "julian.match.cal@example.com"
            let p2ID = AppDatabase.personID(for: p2Email)

            try await macA.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, '', ?, ?), (?, ?, 'Julian Base', ?, ?)
                    """, arguments: [p1ID.uuidString, p1Email, stamp0, stamp0, p2ID.uuidString, p2Email, stamp0, stamp0])
            }
            let (recID, noteID, key) = try await recordAndProcess(
                in: macA,
                lines: [
                    .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                    .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
                    .init(voice: 2, startSec: 8, endSec: 11, text: "Julian line", levelIndex: 1),
                ]
            )
            try await macA.store.assign(.new(p1Email), to: .group(1), in: key, externalID: p1ID.uuidString, editedAt: 100, writer: "mac-a")
            try await macA.store.assign(.new("Julian Base"), to: .group(2), in: key, externalID: p2ID.uuidString, editedAt: 101, writer: "mac-a")
            try await refreshTranscript(in: macA, recordingID: recID)

            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "")

            let calID = UUID()
            let calStamp = AppDatabase.timestamp(t1)
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                    VALUES (?, ?, ?, 'cal', 'Work', 'Cal Match', ?, ?, '')
                    """, arguments: [calID.uuidString, calID.uuidString, calStamp, calStamp, calStamp])
                _ = try AppDatabase.storeMeetingPeople(
                    calID,
                    [CalendarParticipant(email: p1Email, name: "Calendar")],
                    at: t1,
                    in: db
                )
            }
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "Calendar")

            let peopleB = PeopleModel(store: DatabasePeopleStore(database: macB.db))
            XCTAssertTrue(peopleB.setName("Calendar", for: p1ID, originalName: ""))

            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            _ = try macB.db.updatePerson(p2ID, PersonChanges(name: "Julian"), at: t3)
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            XCTAssertEqual(try macA.db.person(p1ID)?.name, "Calendar", "Calendar match: Mac A must receive manual Calendar")
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "Calendar", "Calendar match: Mac B must keep Calendar")
            XCTAssertEqual(try macA.db.person(p2ID)?.name, "Julian")
            XCTAssertEqual(try macB.db.person(p2ID)?.name, "Julian")
            XCTAssertTrue((try macA.db.note(noteID)?.transcript ?? "").contains("**Calendar**"))
            XCTAssertTrue((try macB.db.note(noteID)?.transcript ?? "").contains("**Calendar**"))

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }

        // Subcase C: Explicit agent/API `savePerson` with `name` (no `originalName`) matching external value
        // also counts as manual, clears marker, and uploads.
        do {
            let macA = try await makeItemSyncMac("match-agent-a")
            let macB = try await makeItemSyncMac("match-agent-b")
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
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let p1Email = "claire.match.agent@example.com"
            let (noteID, _, p1ID) = try await seedOneSpeakerRecording(
                on: macA, email: p1Email, name: "Final", at: t0
            )
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)
            _ = try itemStoreB.applyRemoteBatch([makeSingleRemotePersonRecord(
                id: p1ID,
                email: p1Email,
                name: "New",
                revision: 1,
                micros: Int64(t1.timeIntervalSince1970 * 1_000_000),
                updatedAt: AppDatabase.timestamp(t1)
            )])
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "New")

            _ = try macB.db.savePerson(email: p1Email, PersonChanges(name: "New"), at: t2)
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            XCTAssertEqual(try macA.db.person(p1ID)?.name, "New", "Explicit agent save of matching name must upload to A")
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "New")
            XCTAssertTrue((try macA.db.note(noteID)?.transcript ?? "").contains("**New**"))

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }
    }

    func testSavingOtherFieldOrUnchangedNamePreservesExternalMarker() async throws {
        let accountHash = FakeCloudTransport.defaultAccountHash
        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t2.addingTimeInterval(60)
        let stamp0 = AppDatabase.timestamp(t0)

        let macA = try await makeItemSyncMac("preserve-marker-a")
        let macB = try await makeItemSyncMac("preserve-marker-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let p1Email = "claire.keepmarker@example.com"
        let p1ID = AppDatabase.personID(for: p1Email)
        let p2Email = "julian.keepmarker@example.com"
        let p2ID = AppDatabase.personID(for: p2Email)

        try await macA.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, ?, 'Final', ?, ?), (?, ?, 'Julian Base', ?, ?)
                """, arguments: [p1ID.uuidString, p1Email, stamp0, stamp0, p2ID.uuidString, p2Email, stamp0, stamp0])
        }
        let (recID, noteID, key) = try await recordAndProcess(
            in: macA,
            lines: [
                .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                .init(voice: 1, startSec: 3, endSec: 6, text: "Claire line", levelIndex: 0),
                .init(voice: 2, startSec: 8, endSec: 11, text: "Julian line", levelIndex: 1),
            ]
        )
        try await macA.store.assign(.new("Final"), to: .group(1), in: key, externalID: p1ID.uuidString, editedAt: 100, writer: "mac-a")
        try await macA.store.assign(.new("Julian Base"), to: .group(2), in: key, externalID: p2ID.uuidString, editedAt: 101, writer: "mac-a")
        try await refreshTranscript(in: macA, recordingID: recID)

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)
        _ = try itemStoreB.applyRemoteBatch([makeSingleRemotePersonRecord(
            id: p1ID,
            email: p1Email,
            name: "New",
            revision: 1,
            micros: Int64(t1.timeIntervalSince1970 * 1_000_000),
            updatedAt: AppDatabase.timestamp(t1)
        )])
        XCTAssertEqual(try macB.db.person(p1ID)?.name, "New")

        // Save other fields without touching name, and save name equal to `originalName`:
        // none of these is a manual name edit and none may clear the external marker.
        _ = try macB.db.updatePerson(p1ID, PersonChanges(role: "Staff Engineer"), at: t2)
        _ = try macB.db.savePerson(email: p1Email, PersonChanges(about: "Updated bio"), at: t2)
        let peopleB = PeopleModel(store: DatabasePeopleStore(database: macB.db))
        XCTAssertTrue(peopleB.setName("New", for: p1ID, originalName: "New"))

        await serviceB.syncNow()
        await serviceB.waitForIdle()
        let savesBeforeP2 = await transportB.saveCalls.count
        XCTAssertEqual(savesBeforeP2, 0, "Saving non-name fields or unchanged name must produce 0 uploads")

        _ = try macB.db.updatePerson(p2ID, PersonChanges(name: "Julian"), at: t3)
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        XCTAssertEqual(try macA.db.person(p1ID)?.name, "Final", "External marker must survive non-name saves")
        XCTAssertEqual(try macB.db.person(p1ID)?.name, "New")
        XCTAssertEqual(try macA.db.person(p2ID)?.name, "Julian")
        XCTAssertEqual(try macB.db.person(p2ID)?.name, "Julian")
        XCTAssertTrue((try macA.db.note(noteID)?.transcript ?? "").contains("**Final**"))

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testManualClearFollowedByCalendarBeforeUploadSyncsCalendarToBothMacs() async throws {
        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t2.addingTimeInterval(60)

        let macA = try await makeItemSyncMac("clear-cal-a")
        let macB = try await makeItemSyncMac("clear-cal-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let email = "claire.clearcal@example.com"
        let (noteID, _, personID) = try await seedOneSpeakerRecording(
            on: macA, email: email, name: "Final", at: t0
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        XCTAssertEqual(try macB.db.person(personID)?.name, "Final")

        // User manually clears "Final" -> "".
        _ = try macB.db.updatePerson(personID, PersonChanges(name: ""), at: t1)
        XCTAssertEqual(try macB.db.person(personID)?.name, "")

        // Before upload, calendar fills empty card with "Calendar".
        let calID = UUID()
        let calStamp = AppDatabase.timestamp(t2)
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                VALUES (?, ?, ?, 'cal', 'Work', 'Cal After Clear', ?, ?, '')
                """, arguments: [calID.uuidString, calID.uuidString, calStamp, calStamp, calStamp])
            _ = try AppDatabase.storeMeetingPeople(
                calID,
                [CalendarParticipant(email: email, name: "Calendar")],
                at: t2,
                in: db
            )
        }
        XCTAssertEqual(try macB.db.person(personID)?.name, "Calendar")

        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        XCTAssertEqual(try macA.db.person(personID)?.name, "Calendar", "Mac A must receive Calendar, not stay Final")
        XCTAssertEqual(try macB.db.person(personID)?.name, "Calendar", "Mac B must keep Calendar")
        XCTAssertTrue((try macA.db.note(noteID)?.transcript ?? "").contains("**Calendar**"))
        XCTAssertTrue((try macB.db.note(noteID)?.transcript ?? "").contains("**Calendar**"))

        // Once the manual clear HAS been uploaded, a later calendar fill DOES set the external marker again.
        _ = try macB.db.updatePerson(personID, PersonChanges(name: ""), at: t3)
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.person(personID)?.name, "")
        XCTAssertEqual(try macB.db.person(personID)?.name, "")

        try await macB.db.writer.write { db in
            _ = try AppDatabase.storeMeetingPeople(
                calID,
                [CalendarParticipant(email: email, name: "Calendar Later")],
                at: t3.addingTimeInterval(30),
                in: db
            )
        }
        let extAfter = try await macB.db.writer.read { try AppDatabase.loadExternalPersonNames(in: $0) }
        XCTAssertEqual(extAfter[personID.uuidString], "Calendar Later", "Calendar fill after upload completes must set external marker")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testDrainDirtyPeopleBoundsPassesAndDrainsRemainderInFollowUpPass() async throws {
        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let macA = try await makeItemSyncMac("drain-cap-a")
        let macB = try await makeItemSyncMac("drain-cap-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let email = "claire.draincap@example.com"
        let (noteID, _, personID) = try await seedOneSpeakerRecording(
            on: macA, email: email, name: "Claire Start", at: t0
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Inject 10 consecutive concurrent renames (exceeding the 8-pass cap inside one `drainDirtyPeople` call).
        // The remainder stays queued and is drained automatically by the follow-up sync pass.
        _ = try macB.db.updatePerson(personID, PersonChanges(name: "Claire Burst 0"), at: t1)
        let calls = IntCounterBox()
        let dbB = macB.db
        await serviceB.setDrainDirtyPersonLookupHook { pid in
            guard pid == personID else { return }
            let n = await calls.next()
            if n <= 10 {
                _ = try? dbB.updatePerson(personID, PersonChanges(name: "Claire Burst \(n)"), at: t1.addingTimeInterval(Double(n)))
            }
        }

        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceB.setDrainDirtyPersonLookupHook(nil)
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let remainingDirty = try await macB.db.pendingDirtyPeople()
        XCTAssertTrue(remainingDirty.isEmpty, "Follow-up pass must drain remaining dirty people")
        let bSaves = await transportB.saveCalls
        XCTAssertGreaterThanOrEqual(bSaves.count, 1)
        for (idx, save) in bSaves.enumerated() {
            if let compressed = save.compressedContent {
                let content = try SyncMeetingContent.decompress(compressed, expectedSHA256: save.metadata.contentSHA256)
                let pkgName = (content.app["people"] ?? []).first { $0["id"]?.stringValue == personID.uuidString }?["name"]?.stringValue ?? ""
                let pkgTranscript = content.app["notes"]?.first?["transcript"]?.stringValue ?? ""
                XCTAssertTrue(
                    pkgTranscript.contains("**\(pkgName)**"),
                    "Upload #\(idx + 1) must not ship mismatched people.name (\(pkgName)) vs transcript (\(pkgTranscript))"
                )
            }
        }
        XCTAssertEqual(try macA.db.person(personID)?.name, "Claire Burst 10")
        XCTAssertEqual(try macB.db.person(personID)?.name, "Claire Burst 10")
        XCTAssertTrue((try macA.db.note(noteID)?.transcript ?? "").contains("**Claire Burst 10**"))

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testTwoMeetingsDifferentPeoplePendingMarkDoesNotStickAfterUploadAndItemSyncOrCalendar() async throws {
        let accountHash = FakeCloudTransport.defaultAccountHash
        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t2.addingTimeInterval(60)

        // Subcase A (ItemSync): B renames P1 (in M1) and P2 (in M2), both upload, queue is empty.
        // Then ItemSync delivers "P1 Intermediate" on B while A renames P1 -> "P1 Corrected".
        // B must NOT have a stuck pending-manual mark for P1 and must NOT upload "P1 Intermediate" back to A.
        do {
            let macA = try await makeItemSyncMac("two-diff-item-a")
            let macB = try await makeItemSyncMac("two-diff-item-b")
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
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let p1Email = "p1.twodiff.item@example.com"
            let p2Email = "p2.twodiff.item@example.com"
            let (_, rec1, p1ID) = try await seedOneSpeakerRecording(on: macA, email: p1Email, name: "P1 Init", at: t0.addingTimeInterval(300))
            let (_, _, p2ID) = try await seedOneSpeakerRecording(on: macA, email: p2Email, name: "P2 Init", at: t0)

            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            // B renames P1 and P2; both M1 and M2 upload in the same pass.
            _ = try macB.db.updatePerson(p1ID, PersonChanges(name: "P1 Manual"), at: t1)
            _ = try macB.db.updatePerson(p2ID, PersonChanges(name: "P2 Manual"), at: t1)
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            XCTAssertEqual(try macA.db.person(p1ID)?.name, "P1 Manual")
            XCTAssertEqual(try macA.db.person(p2ID)?.name, "P2 Manual")

            let bSavesBefore = await transportB.saveCalls.count

            // External ItemSync delivers "P1 Intermediate" to B; A sets "P1 Corrected" and publishes M1.
            let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)
            _ = try itemStoreB.applyRemoteBatch([makeSingleRemotePersonRecord(
                id: p1ID,
                email: p1Email,
                name: "P1 Intermediate",
                revision: 2,
                micros: Int64(t2.timeIntervalSince1970 * 1_000_000),
                updatedAt: AppDatabase.timestamp(t2)
            )])
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "P1 Intermediate")

            _ = try macA.db.updatePerson(p1ID, PersonChanges(name: "P1 Corrected"), at: t3)
            try await refreshTranscript(in: macA, recordingID: rec1)
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            let bSavesAfter = await transportB.saveCalls.count
            XCTAssertEqual(bSavesAfter, bSavesBefore, "ItemSync: B must upload 0 times after M1 and M2 already finished uploading")
            XCTAssertEqual(try macA.db.person(p1ID)?.name, "P1 Corrected", "ItemSync: Mac A must keep P1 Corrected")

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }

        // Subcase B (Calendar): B clears P1 (in M1) to "" and renames P2 (in M2), both upload, queue is empty.
        // Then calendar fills empty P1 card with "P1 Calendar" while A sets "P1 Corrected" on M1.
        // B must NOT upload "P1 Calendar" back to A.
        do {
            let macA = try await makeItemSyncMac("two-diff-cal-a")
            let macB = try await makeItemSyncMac("two-diff-cal-b")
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
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let p1Email = "p1.twodiff.cal@example.com"
            let p2Email = "p2.twodiff.cal@example.com"
            let (_, rec1, p1ID) = try await seedOneSpeakerRecording(on: macA, email: p1Email, name: "P1 Init", at: t0.addingTimeInterval(300))
            let (_, _, p2ID) = try await seedOneSpeakerRecording(on: macA, email: p2Email, name: "P2 Init", at: t0)

            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            _ = try macB.db.updatePerson(p1ID, PersonChanges(name: ""), at: t1)
            _ = try macB.db.updatePerson(p2ID, PersonChanges(name: "P2 Manual"), at: t1)
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            XCTAssertEqual(try macA.db.person(p1ID)?.name, "")
            XCTAssertEqual(try macA.db.person(p2ID)?.name, "P2 Manual")

            let bSavesBefore = await transportB.saveCalls.count

            let calID = UUID()
            let calStamp = AppDatabase.timestamp(t2)
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                    VALUES (?, ?, ?, 'cal', 'Work', 'Cal Stuck Check', ?, ?, '')
                    """, arguments: [calID.uuidString, calID.uuidString, calStamp, calStamp, calStamp])
                _ = try AppDatabase.storeMeetingPeople(
                    calID,
                    [CalendarParticipant(email: p1Email, name: "P1 Calendar")],
                    at: t2,
                    in: db
                )
            }
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "P1 Calendar")

            _ = try macA.db.updatePerson(p1ID, PersonChanges(name: "P1 Corrected"), at: t3)
            try await refreshTranscript(in: macA, recordingID: rec1)
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            let bSavesAfter = await transportB.saveCalls.count
            XCTAssertEqual(bSavesAfter, bSavesBefore, "Calendar: B must upload 0 times after M1 and M2 already finished uploading")
            XCTAssertEqual(try macA.db.person(p1ID)?.name, "P1 Corrected", "Calendar: Mac A must keep P1 Corrected")

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }
    }

    func testUploadFailureAndMeetingDeletionClearsPendingManualMark() async throws {
        let accountHash = FakeCloudTransport.defaultAccountHash
        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t2.addingTimeInterval(60)

        let macA = try await makeItemSyncMac("fail-del-a")
        let macB = try await makeItemSyncMac("fail-del-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let clockB = MutableClock(Date())
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 },
            now: { clockB.now() }
        )

        let p1Email = "p1.faildel@example.com"
        let (_, rec1, p1ID) = try await seedOneSpeakerRecording(on: macA, email: p1Email, name: "P1 Init", at: t0.addingTimeInterval(300))
        let (note2, _, _) = try await seedOneSpeakerRecording(on: macA, email: p1Email, name: "P1 Init", at: t0)

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Rename P1 on B; allow M1 to upload while M2 fails transiently.
        _ = try macB.db.updatePerson(p1ID, PersonChanges(name: "P1 Manual"), at: t1)
        await transportB.setSaveMeetingHook { outgoing in
            if outgoing.metadata.noteID == note2 {
                throw CloudSyncTransportError(domain: "ck", code: 3, category: .networkTransient)
            }
        }
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await transportB.setSaveMeetingHook(nil)
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.person(p1ID)?.name, "P1 Manual")

        // Delete the failed pending meeting M2 on B.
        let note2Row = try XCTUnwrap(try macB.db.note(note2))
        try await macB.db.commitNoteDeletion(note2Row, at: t2)
        clockB.advance(by: 60)

        let bSavesBefore = await transportB.saveCalls.count

        // External ItemSync delivers "P1 Intermediate" on B while A sets "P1 Corrected".
        let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)
        _ = try itemStoreB.applyRemoteBatch([makeSingleRemotePersonRecord(
            id: p1ID,
            email: p1Email,
            name: "P1 Intermediate",
            revision: 2,
            micros: Int64(t2.timeIntervalSince1970 * 1_000_000),
            updatedAt: AppDatabase.timestamp(t2)
        )])
        _ = try macA.db.updatePerson(p1ID, PersonChanges(name: "P1 Corrected"), at: t3)
        try await refreshTranscript(in: macA, recordingID: rec1)
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let bSavesAfter = await transportB.saveCalls.count
        XCTAssertEqual(bSavesAfter, bSavesBefore, "Deleting failed M2 must clear any pending manual mark so B uploads 0 times")
        XCTAssertEqual(try macA.db.person(p1ID)?.name, "P1 Corrected", "Mac A must keep P1 Corrected")
        let leftoverB = try await macB.db.pendingManualPeopleByNote()
        XCTAssertTrue(leftoverB.isEmpty, "No pending manual marks may remain on B after deleting M2")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testSharedPersonInTwoMeetingsExternalWriteBetweenPartialUploadsConvergesWithoutReupload() async throws {
        let accountHash = FakeCloudTransport.defaultAccountHash
        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t2.addingTimeInterval(60)

        // Subcase A: Clear + Calendar between M1 upload and M2 upload.
        // M1 uploads "", M2 fails once, Calendar writes "Calendar" on B, M2 uploads "Calendar" with
        // matching transcript. Both Macs converge across card, M1, and M2 with 0 extra re-uploads from B
        // and 0 leftover pending manual marks.
        do {
            let macA = try await makeItemSyncMac("shared-cal-a")
            let macB = try await makeItemSyncMac("shared-cal-b")
            defer { Task { try? await macA.close(); try? await macB.close() } }

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let clockB = MutableClock(Date())
            let serviceA = CloudSyncService(
                database: macA.db,
                recordingStore: { macA.store },
                transportFactory: { transportA },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 },
                now: { clockB.now() }
            )

            let email = "p1.shared.cal@example.com"
            let (note1, _, p1ID) = try await seedOneSpeakerRecording(on: macA, email: email, name: "P1 Init", at: t0.addingTimeInterval(300))
            let (note2, _, _) = try await seedOneSpeakerRecording(on: macA, email: email, name: "P1 Init", at: t0)

            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            _ = try macB.db.updatePerson(p1ID, PersonChanges(name: ""), at: t1)
            await transportB.setSaveMeetingHook { outgoing in
                if outgoing.metadata.noteID == note2 {
                    throw CloudSyncTransportError(domain: "ck", code: 3, category: .networkTransient)
                }
            }
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await transportB.setSaveMeetingHook(nil)

            // M1 uploaded and cleared its mark; M2 still holds its per-meeting manual mark.
            let pendingMid = try await macB.db.pendingManualPeopleByNote()
            XCTAssertNil(pendingMid[note1], "Uploaded M1 must clear its pending manual mark")
            XCTAssertNotNil(pendingMid[note2]?[p1ID.uuidString], "Pending M2 must retain its pending manual mark")

            // Calendar backfills empty P1 card with "Calendar" between the two uploads.
            let calID = UUID()
            let calStamp = AppDatabase.timestamp(t2)
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                    VALUES (?, ?, ?, 'cal', 'Work', 'Shared Cal', ?, ?, '')
                    """, arguments: [calID.uuidString, calID.uuidString, calStamp, calStamp, calStamp])
                _ = try AppDatabase.storeMeetingPeople(
                    calID,
                    [CalendarParticipant(email: email, name: "Calendar")],
                    at: t2,
                    in: db
                )
            }
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "Calendar")

            clockB.advance(by: 60)
            await serviceB.syncNow()
            await serviceB.waitForIdle()

            // Verify M2's uploaded package carries consistent "Calendar" in both people and transcript.
            let bSavesAfterM2 = await transportB.saveCalls
            if let m2Pkg = bSavesAfterM2.last(where: { $0.metadata.noteID == note2 }),
               let compressed = m2Pkg.compressedContent {
                let content = try SyncMeetingContent.decompress(compressed, expectedSHA256: m2Pkg.metadata.contentSHA256)
                let pkgName = (content.app["people"] ?? []).first { $0["id"]?.stringValue == p1ID.uuidString }?["name"]?.stringValue
                let pkgTranscript = content.app["notes"]?.first?["transcript"]?.stringValue ?? ""
                XCTAssertEqual(pkgName, "Calendar")
                XCTAssertTrue(pkgTranscript.contains("**Calendar**"), "M2 package transcript must match Calendar, got: \(pkgTranscript)")
            } else {
                XCTFail("Expected M2 upload after retry")
            }

            let bSavesAtConvergeStart = await transportB.saveCalls.count
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            let finalNameA = try macA.db.person(p1ID)?.name
            let finalNameB = try macB.db.person(p1ID)?.name
            XCTAssertEqual(finalNameA, finalNameB, "Subcase A: both Macs must converge on the same card name")
            let expectedDisplay = (finalNameA?.isEmpty == false) ? finalNameA! : email
            XCTAssertTrue((try macA.db.note(note1)?.transcript ?? "").contains("**\(expectedDisplay)**"))
            XCTAssertTrue((try macA.db.note(note2)?.transcript ?? "").contains("**\(expectedDisplay)**"))
            XCTAssertTrue((try macB.db.note(note1)?.transcript ?? "").contains("**\(expectedDisplay)**"))
            XCTAssertTrue((try macB.db.note(note2)?.transcript ?? "").contains("**\(expectedDisplay)**"))
            let bSavesEnd = await transportB.saveCalls.count
            XCTAssertEqual(bSavesEnd, bSavesAtConvergeStart, "Subcase A: B must not re-upload after M2 uploaded")
            let pendingEndB = try await macB.db.pendingManualPeopleByNote()
            XCTAssertTrue(pendingEndB.isEmpty, "Subcase A: no pending manual marks may remain on B")

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }

        // Subcase B: Rename + ItemSync "External" between M1 upload and M2 upload.
        do {
            let macA = try await makeItemSyncMac("shared-item-a")
            let macB = try await makeItemSyncMac("shared-item-b")
            defer { Task { try? await macA.close(); try? await macB.close() } }

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let clockB = MutableClock(Date())
            let serviceA = CloudSyncService(
                database: macA.db,
                recordingStore: { macA.store },
                transportFactory: { transportA },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 },
                now: { clockB.now() }
            )

            let email = "p1.shared.item@example.com"
            let (note1, rec1, p1ID) = try await seedOneSpeakerRecording(on: macA, email: email, name: "P1 Init", at: t0.addingTimeInterval(300))
            let (note2, rec2, _) = try await seedOneSpeakerRecording(on: macA, email: email, name: "P1 Init", at: t0)

            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            _ = try macB.db.updatePerson(p1ID, PersonChanges(name: "P1 Manual"), at: t1)
            await transportB.setSaveMeetingHook { outgoing in
                if outgoing.metadata.noteID == note2 {
                    throw CloudSyncTransportError(domain: "ck", code: 3, category: .networkTransient)
                }
            }
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await transportB.setSaveMeetingHook(nil)

            // Mac A sets "P1 External" and ItemSync delivers it to B before M2 uploads.
            _ = try macA.db.updatePerson(p1ID, PersonChanges(name: "P1 External"), at: t2)
            try await refreshTranscript(in: macA, recordingID: rec1)
            try await refreshTranscript(in: macA, recordingID: rec2)
            let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)
            _ = try itemStoreB.applyRemoteBatch([makeSingleRemotePersonRecord(
                id: p1ID,
                email: email,
                name: "P1 External",
                revision: 2,
                micros: Int64(t2.timeIntervalSince1970 * 1_000_000),
                updatedAt: AppDatabase.timestamp(t2)
            )])

            clockB.advance(by: 60)
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            let bSavesMid = await transportB.saveCalls
            let bSavesAfterM2 = bSavesMid.count
            if let m2Pkg = bSavesMid.last(where: { $0.metadata.noteID == note2 }),
               let compressed = m2Pkg.compressedContent {
                let content = try SyncMeetingContent.decompress(compressed, expectedSHA256: m2Pkg.metadata.contentSHA256)
                let pkgName = (content.app["people"] ?? []).first { $0["id"]?.stringValue == p1ID.uuidString }?["name"]?.stringValue
                let pkgTranscript = content.app["notes"]?.first?["transcript"]?.stringValue ?? ""
                XCTAssertEqual(pkgName, "P1 External")
                XCTAssertTrue(pkgTranscript.contains("**P1 External**"), "Subcase B: M2 uploaded transcript must match P1 External, got: \(pkgTranscript)")
            } else {
                XCTFail("Subcase B: expected M2 upload after retry")
            }

            await serviceA.syncNow()
            await serviceA.waitForIdle()
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            XCTAssertEqual(try macA.db.person(p1ID)?.name, "P1 External")
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "P1 External")
            XCTAssertTrue((try macA.db.note(note1)?.transcript ?? "").contains("**P1 External**"))
            XCTAssertTrue((try macA.db.note(note2)?.transcript ?? "").contains("**P1 External**"))
            XCTAssertTrue((try macB.db.note(note1)?.transcript ?? "").contains("**P1 External**"))
            let bSavesEnd = await transportB.saveCalls.count
            XCTAssertEqual(bSavesEnd, bSavesAfterM2, "Subcase B: B must not re-upload after M2 uploaded")
            let pendingEndB = try await macB.db.pendingManualPeopleByNote()
            XCTAssertTrue(pendingEndB.isEmpty, "Subcase B: no pending manual marks may remain on B")

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }

        // Subcase C (Order 5): M1 uploaded "", A fetches M1 and sets "P1 Corrected" (M1 Rev 3),
        // Calendar writes "Calendar" on B, and B fetches M1 Rev 3 BEFORE M2 uploads.
        // M1 must NOT treat "Calendar" as a manual edit (0 re-uploads of M1), M2 uploads "Calendar",
        // A reconciles M2 to "P1 Corrected", and both Macs converge on "P1 Corrected" with 0 leftover marks.
        do {
            let macA = try await makeItemSyncMac("shared-order5-a")
            let macB = try await makeItemSyncMac("shared-order5-b")
            defer { Task { try? await macA.close(); try? await macB.close() } }

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let clockB = MutableClock(Date())
            let serviceA = CloudSyncService(
                database: macA.db,
                recordingStore: { macA.store },
                transportFactory: { transportA },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 },
                now: { clockB.now() }
            )

            let email = "p1.shared.order5@example.com"
            let (note1, rec1, p1ID) = try await seedOneSpeakerRecording(on: macA, email: email, name: "P1 Init", at: t0.addingTimeInterval(300))
            let (note2, _, _) = try await seedOneSpeakerRecording(on: macA, email: email, name: "P1 Init", at: t0)

            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            _ = try macB.db.updatePerson(p1ID, PersonChanges(name: ""), at: t1)
            await transportB.setSaveMeetingHook { outgoing in
                if outgoing.metadata.noteID == note2 {
                    throw CloudSyncTransportError(domain: "ck", code: 3, category: .networkTransient)
                }
            }
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await transportB.setSaveMeetingHook(nil)

            // Mac A fetches M1 (""), then user on A renames P1 -> "P1 Corrected" and publishes M1 Rev 3.
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            XCTAssertEqual(try macA.db.person(p1ID)?.name, "")
            _ = try macA.db.updatePerson(p1ID, PersonChanges(name: "P1 Corrected"), at: t2)
            try await refreshTranscript(in: macA, recordingID: rec1)
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            // Calendar backfills empty P1 card with "Calendar" on B before B fetches M1 Rev 3 / retries M2.
            let calID = UUID()
            let calStamp = AppDatabase.timestamp(t3)
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                    VALUES (?, ?, ?, 'cal', 'Work', 'Order5 Cal', ?, ?, '')
                    """, arguments: [calID.uuidString, calID.uuidString, calStamp, calStamp, calStamp])
                _ = try AppDatabase.storeMeetingPeople(
                    calID,
                    [CalendarParticipant(email: email, name: "Calendar")],
                    at: t3,
                    in: db
                )
            }
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "Calendar")

            let m1UploadsBefore = await transportB.saveCalls.filter { $0.metadata.noteID == note1 }.count
            let m2UploadsBefore = await transportB.saveCalls.filter { $0.metadata.noteID == note2 }.count
            clockB.advance(by: 60)
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            // Neither M1 nor M2 should overwrite Mac A's newer manual "P1 Corrected" with automatic "Calendar".
            let m1UploadsAfter = await transportB.saveCalls.filter { $0.metadata.noteID == note1 }.count
            let m2UploadsAfter = await transportB.saveCalls.filter { $0.metadata.noteID == note2 }.count
            XCTAssertEqual(m1UploadsAfter, m1UploadsBefore, "Subcase C: M1 must upload 0 times when B fetches M1 Rev 3 after Calendar write")
            XCTAssertEqual(m2UploadsAfter, m2UploadsBefore, "Subcase C: M2 must upload 0 times when A already published newer P1 Corrected")
            XCTAssertEqual(try macA.db.person(p1ID)?.name, "P1 Corrected")
            XCTAssertTrue((try macA.db.note(note1)?.transcript ?? "").contains("**P1 Corrected**"))
            XCTAssertTrue((try macA.db.note(note2)?.transcript ?? "").contains("**P1 Corrected**"))
            let pendingEndB = try await macB.db.pendingManualPeopleByNote()
            XCTAssertTrue(pendingEndB.isEmpty, "Subcase C: no pending manual marks may remain on B")

            // ItemSync converges B's card to "P1 Corrected" with zero uploads from B.
            let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)
            _ = try itemStoreB.applyRemoteBatch([makeSingleRemotePersonRecord(
                id: p1ID,
                email: email,
                name: "P1 Corrected",
                revision: 3,
                micros: Int64(t3.timeIntervalSince1970 * 1_000_000) + 1_000_000,
                updatedAt: AppDatabase.timestamp(t3.addingTimeInterval(1))
            )])
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "P1 Corrected")
            let bSavesAfterItemSync = await transportB.saveCalls.filter { $0.metadata.noteID == note1 || $0.metadata.noteID == note2 }.count
            XCTAssertEqual(bSavesAfterItemSync, m1UploadsBefore + m2UploadsBefore, "Subcase C: ItemSync convergence must trigger 0 uploads from B")

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }
    }

    func testAbortedImportFollowedByManualClearCalendarAndNewerPeerRevision() async throws {
        let accountHash = FakeCloudTransport.defaultAccountHash
        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t2.addingTimeInterval(60)
        let t4 = t3.addingTimeInterval(60)
        let stamp0 = AppDatabase.timestamp(t0)

        // Subcase A (Blocker): B imports Rev 2 ("Initial") and aborts after `.afterAppDB`.
        // Before retry: user clears P1 -> "", Calendar fills P1 -> "Calendar".
        // A edits P1 -> "Corrected" (Rev 3). B retries import with Rev 3.
        // B must drop P1 from pending manual marks, NOT upload "Calendar" over "Corrected",
        // and leave both server and Mac A with "Corrected".
        do {
            let macA = try await makeItemSyncMac("abort-cal-a")
            let macB = try await makeItemSyncMac("abort-cal-b")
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
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let email = "p1.abortcal@example.com"
            let (noteID, recID, p1ID) = try await seedOneSpeakerRecording(on: macA, email: email, name: "Initial", at: t0)
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            // Rev 2 on A (title edit, P1 still "Initial").
            try await macA.db.writer.write { db in
                try AppDatabase.storeTitle("Title Rev 2", seq: AppDatabase.nextWriteSequence(in: db), for: noteID, in: db)
            }
            _ = try await macA.db.markOwnSyncMeetingDirty(noteID, at: t1)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            let rev2Records = await server.fetch(since: 0).records
            let rev2Rec = try XCTUnwrap(rev2Records.last(where: { $0.recordName == noteID.uuidString }))
            let rev2Meta = try XCTUnwrap(rev2Rec.metadata)
            let rev2Pkg = SyncMeetingPackage(metadata: rev2Meta, compressedContent: rev2Rec.compressedContent)

            // B imports Rev 2 and aborts after `.afterAppDB`.
            let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: true)
            do {
                _ = try await transferB.importPackage(
                    rev2Pkg,
                    accountHash: accountHash,
                    localWriter: "mac-b",
                    now: t1,
                    beforeStep: { step in
                        if step == .afterAppDB { throw SimulatedImportAbortError() }
                    }
                )
                XCTFail("Expected simulated abort")
            } catch is SimulatedImportAbortError {}

            // Before retry: user on B clears P1 -> "", then Calendar fills P1 -> "Calendar".
            _ = try macB.db.updatePerson(p1ID, PersonChanges(name: ""), at: t2)
            let calID = UUID()
            let calStamp = AppDatabase.timestamp(t2.addingTimeInterval(5))
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                    VALUES (?, ?, ?, 'cal', 'Work', 'Abort Cal', ?, ?, '')
                    """, arguments: [calID.uuidString, calID.uuidString, calStamp, calStamp, calStamp])
                _ = try AppDatabase.storeMeetingPeople(
                    calID,
                    [CalendarParticipant(email: email, name: "Calendar")],
                    at: t2.addingTimeInterval(5),
                    in: db
                )
            }
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "Calendar")

            // A renames P1 -> "Corrected" and publishes Rev 3.
            _ = try macA.db.updatePerson(p1ID, PersonChanges(name: "Corrected"), at: t3)
            try await refreshTranscript(in: macA, recordingID: recID)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            let rev3RecordsA = await server.fetch(since: 0).records
            let rev3Rec = try XCTUnwrap(rev3RecordsA.last(where: { $0.recordName == noteID.uuidString }))
            let rev3Meta = try XCTUnwrap(rev3Rec.metadata)
            let rev3Pkg = SyncMeetingPackage(metadata: rev3Meta, compressedContent: rev3Rec.compressedContent)

            let bSavesBefore = await transportB.saveCalls.count

            // B retries import with Rev 3, then runs full sync.
            _ = try await transferB.importPackage(rev3Pkg, accountHash: accountHash, localWriter: "mac-b", now: t3)
            XCTAssertEqual(try macB.db.syncMeeting(noteID)?.stage, .synced, "Subcase A: Rev 3 retry must stay synced")
            XCTAssertNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.pendingManualPeople, "Subcase A: P1 mark must be cleared on Rev 3 retry")

            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            let bSavesAfter = await transportB.saveCalls.count
            XCTAssertEqual(bSavesAfter, bSavesBefore, "Subcase A: B must upload 0 times (must not overwrite Corrected with Calendar)")
            XCTAssertEqual(try macA.db.person(p1ID)?.name, "Corrected", "Subcase A: Mac A must keep Corrected")
            let finalRecordsA = await server.fetch(since: 0).records
            let cloudFinal = try XCTUnwrap(finalRecordsA.last(where: { $0.recordName == noteID.uuidString }))
            let cloudContent = try SyncMeetingContent.decompress(
                try XCTUnwrap(cloudFinal.compressedContent),
                expectedSHA256: try XCTUnwrap(cloudFinal.metadata?.contentSHA256)
            )
            let cloudP1 = (cloudContent.app["people"] ?? []).first { $0["id"]?.stringValue == p1ID.uuidString }?["name"]?.stringValue
            XCTAssertEqual(cloudP1, "Corrected", "Subcase A: server must keep Corrected")
            let pendingAfterA = try await macB.db.pendingManualPeopleByNote()
            XCTAssertTrue(pendingAfterA.isEmpty, "Subcase A: no pending manual marks may remain on B")

            // Converge B's card via ItemSync and verify both Macs match with 0 uploads from B.
            let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)
            _ = try itemStoreB.applyRemoteBatch([makeSingleRemotePersonRecord(
                id: p1ID,
                email: email,
                name: "Corrected",
                revision: 3,
                micros: Int64(t4.timeIntervalSince1970 * 1_000_000),
                updatedAt: AppDatabase.timestamp(t4)
            )])
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "Corrected")
            XCTAssertEqual(try macA.db.person(p1ID)?.name, "Corrected")
            let bSavesFinal = await transportB.saveCalls.count
            XCTAssertEqual(bSavesFinal, bSavesBefore)

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }

        // Subcase B: Same aborted-import scenario with a SECOND participant P2 who has a genuine
        // unsent manual edit ("Julian Manual"). P2's edit must upload while P1 exports "Corrected" (not "Calendar").
        do {
            let macA = try await makeItemSyncMac("abort-cal-p2-a")
            let macB = try await makeItemSyncMac("abort-cal-p2-b")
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
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let p1Email = "p1.abortcal2@example.com"
            let p1ID = AppDatabase.personID(for: p1Email)
            let p2Email = "p2.abortcal2@example.com"
            let p2ID = AppDatabase.personID(for: p2Email)
            try await macA.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt)
                    VALUES (?, ?, 'Initial', ?, ?), (?, ?, 'Julian Base', ?, ?)
                    """, arguments: [p1ID.uuidString, p1Email, stamp0, stamp0, p2ID.uuidString, p2Email, stamp0, stamp0])
            }
            let (recID, noteID, key) = try await recordAndProcess(
                in: macA,
                startedAt: t0,
                lines: [
                    .init(voice: nil, startSec: 0, endSec: 2, text: "Start"),
                    .init(voice: 1, startSec: 3, endSec: 6, text: "P1 line", levelIndex: 0),
                    .init(voice: 2, startSec: 8, endSec: 11, text: "P2 line", levelIndex: 1),
                ]
            )
            try await macA.store.assign(.new("Initial"), to: .group(1), in: key, externalID: p1ID.uuidString, editedAt: 100, writer: "mac-a")
            try await macA.store.assign(.new("Julian Base"), to: .group(2), in: key, externalID: p2ID.uuidString, editedAt: 101, writer: "mac-a")
            try await refreshTranscript(in: macA, recordingID: recID)

            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            try await macA.db.writer.write { db in
                try AppDatabase.storeTitle("Title Rev 2", seq: AppDatabase.nextWriteSequence(in: db), for: noteID, in: db)
            }
            _ = try await macA.db.markOwnSyncMeetingDirty(noteID, at: t1)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            let rev2RecordsB = await server.fetch(since: 0).records
            let rev2Rec = try XCTUnwrap(rev2RecordsB.last(where: { $0.recordName == noteID.uuidString }))
            let rev2Pkg = SyncMeetingPackage(metadata: try XCTUnwrap(rev2Rec.metadata), compressedContent: rev2Rec.compressedContent)

            let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: true)
            do {
                _ = try await transferB.importPackage(
                    rev2Pkg,
                    accountHash: accountHash,
                    localWriter: "mac-b",
                    now: t1,
                    beforeStep: { step in
                        if step == .afterAppDB { throw SimulatedImportAbortError() }
                    }
                )
                XCTFail("Expected simulated abort")
            } catch is SimulatedImportAbortError {}

            // Clear P1 + Calendar fill on P1, PLUS genuine manual rename on P2.
            _ = try macB.db.updatePerson(p1ID, PersonChanges(name: ""), at: t2)
            _ = try macB.db.updatePerson(p2ID, PersonChanges(name: "Julian Manual"), at: t2)
            let calID = UUID()
            let calStamp = AppDatabase.timestamp(t2.addingTimeInterval(5))
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                    VALUES (?, ?, ?, 'cal', 'Work', 'Abort Cal P2', ?, ?, '')
                    """, arguments: [calID.uuidString, calID.uuidString, calStamp, calStamp, calStamp])
                _ = try AppDatabase.storeMeetingPeople(
                    calID,
                    [CalendarParticipant(email: p1Email, name: "Calendar")],
                    at: t2.addingTimeInterval(5),
                    in: db
                )
            }

            // A renames P1 -> "Corrected" (Rev 3).
            _ = try macA.db.updatePerson(p1ID, PersonChanges(name: "Corrected"), at: t3)
            try await refreshTranscript(in: macA, recordingID: recID)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            let rev3RecordsB = await server.fetch(since: 0).records
            let rev3Rec = try XCTUnwrap(rev3RecordsB.last(where: { $0.recordName == noteID.uuidString }))
            let rev3Pkg = SyncMeetingPackage(metadata: try XCTUnwrap(rev3Rec.metadata), compressedContent: rev3Rec.compressedContent)

            _ = try await transferB.importPackage(rev3Pkg, accountHash: accountHash, localWriter: "mac-b", now: t3)
            XCTAssertEqual(try macB.db.syncMeeting(noteID)?.stage, .pending, "Subcase B: P2 manual edit must keep meeting pending")
            XCTAssertNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.pendingManualPeople?[p1ID.uuidString], "Subcase B: P1 must be dropped from pendingManualPeople")
            XCTAssertNotNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.pendingManualPeople?[p2ID.uuidString], "Subcase B: P2 must remain in pendingManualPeople")

            // Direct export BEFORE drainDirtyPeople must ALSO emit P1="Corrected" and P2="Julian Manual".
            let preDrainPkg = try await transferB.exportPackage(noteID: noteID, writer: "mac-b", revision: 4)
            let preDrainContent = try SyncMeetingContent.decompress(
                try XCTUnwrap(preDrainPkg.compressedContent),
                expectedSHA256: preDrainPkg.metadata.contentSHA256
            )
            XCTAssertEqual((preDrainContent.app["people"] ?? []).first { $0["id"]?.stringValue == p1ID.uuidString }?["name"]?.stringValue, "Corrected")
            XCTAssertEqual((preDrainContent.app["people"] ?? []).first { $0["id"]?.stringValue == p2ID.uuidString }?["name"]?.stringValue, "Julian Manual")

            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            XCTAssertEqual(try macA.db.person(p1ID)?.name, "Corrected", "Subcase B: Mac A must keep P1 Corrected")
            XCTAssertEqual(try macA.db.person(p2ID)?.name, "Julian Manual", "Subcase B: Mac A must receive P2 Julian Manual")
            XCTAssertEqual(try macB.db.person(p2ID)?.name, "Julian Manual")
            let finalRecordsB = await server.fetch(since: 0).records
            let cloudFinal = try XCTUnwrap(finalRecordsB.last(where: { $0.recordName == noteID.uuidString }))
            let cloudContent = try SyncMeetingContent.decompress(
                try XCTUnwrap(cloudFinal.compressedContent),
                expectedSHA256: try XCTUnwrap(cloudFinal.metadata?.contentSHA256)
            )
            XCTAssertEqual((cloudContent.app["people"] ?? []).first { $0["id"]?.stringValue == p1ID.uuidString }?["name"]?.stringValue, "Corrected")
            XCTAssertEqual((cloudContent.app["people"] ?? []).first { $0["id"]?.stringValue == p2ID.uuidString }?["name"]?.stringValue, "Julian Manual")
            let pendingAfterB = try await macB.db.pendingManualPeopleByNote()
            XCTAssertTrue(pendingAfterB.isEmpty)

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }

        // Subcase C: Same aborted-import scenario, followed by a NEW manual rename of P1 AFTER Calendar.
        // The new manual rename ("Manual After Cal") must keep its mark and win on both Macs and server.
        do {
            let macA = try await makeItemSyncMac("abort-cal-after-a")
            let macB = try await makeItemSyncMac("abort-cal-after-b")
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
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 }
            )

            let email = "p1.abortcal3@example.com"
            let (noteID, recID, p1ID) = try await seedOneSpeakerRecording(on: macA, email: email, name: "Initial", at: t0)
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            try await macA.db.writer.write { db in
                try AppDatabase.storeTitle("Title Rev 2", seq: AppDatabase.nextWriteSequence(in: db), for: noteID, in: db)
            }
            _ = try await macA.db.markOwnSyncMeetingDirty(noteID, at: t1)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            let rev2RecordsB = await server.fetch(since: 0).records
            let rev2Rec = try XCTUnwrap(rev2RecordsB.last(where: { $0.recordName == noteID.uuidString }))
            let rev2Pkg = SyncMeetingPackage(metadata: try XCTUnwrap(rev2Rec.metadata), compressedContent: rev2Rec.compressedContent)

            let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: true)
            do {
                _ = try await transferB.importPackage(
                    rev2Pkg,
                    accountHash: accountHash,
                    localWriter: "mac-b",
                    now: t1,
                    beforeStep: { step in
                        if step == .afterAppDB { throw SimulatedImportAbortError() }
                    }
                )
                XCTFail("Expected simulated abort")
            } catch is SimulatedImportAbortError {}

            _ = try macB.db.updatePerson(p1ID, PersonChanges(name: ""), at: t2)
            let calID = UUID()
            let calStamp = AppDatabase.timestamp(t2.addingTimeInterval(5))
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                    VALUES (?, ?, ?, 'cal', 'Work', 'Abort Cal After', ?, ?, '')
                    """, arguments: [calID.uuidString, calID.uuidString, calStamp, calStamp, calStamp])
                _ = try AppDatabase.storeMeetingPeople(
                    calID,
                    [CalendarParticipant(email: email, name: "Calendar")],
                    at: t2.addingTimeInterval(5),
                    in: db
                )
            }
            // Manual rename AFTER Calendar clears the external marker and must win.
            _ = try macB.db.updatePerson(p1ID, PersonChanges(name: "Manual After Cal"), at: t2.addingTimeInterval(15))

            _ = try macA.db.updatePerson(p1ID, PersonChanges(name: "Corrected"), at: t3)
            try await refreshTranscript(in: macA, recordingID: recID)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            let rev3RecordsC = await server.fetch(since: 0).records
            let rev3Rec = try XCTUnwrap(rev3RecordsC.last(where: { $0.recordName == noteID.uuidString }))
            let rev3Pkg = SyncMeetingPackage(metadata: try XCTUnwrap(rev3Rec.metadata), compressedContent: rev3Rec.compressedContent)

            _ = try await transferB.importPackage(rev3Pkg, accountHash: accountHash, localWriter: "mac-b", now: t3)
            XCTAssertEqual(try macB.db.syncMeeting(noteID)?.stage, .pending, "Subcase C: manual rename after calendar must keep meeting pending")
            XCTAssertNotNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.pendingManualPeople?[p1ID.uuidString])

            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            XCTAssertEqual(try macA.db.person(p1ID)?.name, "Manual After Cal", "Subcase C: Mac A must receive Manual After Cal")
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "Manual After Cal", "Subcase C: Mac B must keep Manual After Cal")
            let finalRecordsC = await server.fetch(since: 0).records
            let cloudFinal = try XCTUnwrap(finalRecordsC.last(where: { $0.recordName == noteID.uuidString }))
            let cloudContent = try SyncMeetingContent.decompress(
                try XCTUnwrap(cloudFinal.compressedContent),
                expectedSHA256: try XCTUnwrap(cloudFinal.metadata?.contentSHA256)
            )
            XCTAssertEqual((cloudContent.app["people"] ?? []).first { $0["id"]?.stringValue == p1ID.uuidString }?["name"]?.stringValue, "Manual After Cal")
            let pendingAfterC = try await macB.db.pendingManualPeopleByNote()
            XCTAssertTrue(pendingAfterC.isEmpty)

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }
    }

    private actor MutableStoreBox {
        private var current: MeetingStore
        private var fetchCount = 0
        init(_ initial: MeetingStore) { self.current = initial }
        func get() -> MeetingStore {
            fetchCount += 1
            return current
        }
        func set(_ store: MeetingStore) { current = store }
        func count() -> Int { fetchCount }
        func resetCount() { fetchCount = 0 }
    }

    private final class LogEventCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [CloudSyncLogEvent] = []
        func append(_ event: CloudSyncLogEvent) { lock.withLock { items.append(event) } }
        func snapshot() -> [CloudSyncLogEvent] { lock.withLock { items } }
    }

    func testDrainDirtyPeoplePersistentReadErrorUsesBackoffAndRecoversWhenErrorClears() async throws {
        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let macA = try await makeItemSyncMac("drain-err-a")
        let macB = try await makeItemSyncMac("drain-err-b")
        let brokenDir = root.appending(path: "drain-err-broken")
        try FileManager.default.createDirectory(at: brokenDir, withIntermediateDirectories: true)
        let brokenStore = try await MeetingStore.open(in: EngineDirectory(root: brokenDir.appending(path: "Recordings")))
        try await brokenStore.close()
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let storeBox = MutableStoreBox(macB.store)
        let logCollector = LogEventCollector()
        let clockB = MutableClock(Date())
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { await storeBox.get() },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            retryBaseSeconds: 30,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 },
            now: { clockB.now() },
            log: { logCollector.append($0) }
        )

        let email = "claire.drainerr@example.com"
        let (noteID, _, personID) = try await seedOneSpeakerRecording(on: macA, email: email, name: "Claire Init", at: t0)
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Rename P1 on B while B's recording store fails reads persistently.
        _ = try macB.db.updatePerson(personID, PersonChanges(name: "Claire After Recovery"), at: t1)
        await storeBox.set(brokenStore)
        await storeBox.resetCount()
        let bSavesBefore = await transportB.saveCalls.count

        await serviceB.syncNow()
        await serviceB.waitForIdle()

        // Must NOT spin continuously: only a single pass ran, backoff retry was scheduled,
        // queue entry is preserved, and 0 inconsistent uploads occurred.
        let passCountDuringError = await storeBox.count()
        XCTAssertEqual(passCountDuringError, 1, "Persistent read error in drainDirtyPeople must not spin in immediate follow-up passes")
        let queuedDuringError = try await macB.db.pendingDirtyPeople()
        XCTAssertTrue(queuedDuringError.contains { $0.personID == personID }, "Queue entry must not be lost during read error")
        let bSavesDuringError = await transportB.saveCalls.count
        XCTAssertEqual(bSavesDuringError, bSavesBefore, "No meeting may upload while dirty person lookup fails")
        XCTAssertTrue(logCollector.snapshot().contains { $0.kind == .retryScheduled }, "Read error must schedule normal backoff retry")

        // Restore the store, advance past backoff, and verify the queued edit drains and syncs to Mac A.
        await storeBox.set(macB.store)
        clockB.advance(by: 60)
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let queuedAfterRecovery = try await macB.db.pendingDirtyPeople()
        XCTAssertTrue(queuedAfterRecovery.isEmpty, "Dirty person queue must drain once read error clears")
        XCTAssertEqual(try macA.db.person(personID)?.name, "Claire After Recovery")
        XCTAssertEqual(try macB.db.person(personID)?.name, "Claire After Recovery")
        XCTAssertTrue((try macA.db.note(noteID)?.transcript ?? "").contains("**Claire After Recovery**"))
        let pendingAfterRecovery = try await macB.db.pendingManualPeopleByNote()
        XCTAssertTrue(pendingAfterRecovery.isEmpty)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testCalendarFillAfterMatchedEmptyImportDoesNotReviveSettledManualVersion() async throws {
        let accountHash = FakeCloudTransport.defaultAccountHash
        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t2.addingTimeInterval(60)

        let macA = try await makeItemSyncMac("cal-revive-a")
        let macB = try await makeItemSyncMac("cal-revive-b")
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
            receivedMeetingEditsEnabled: true
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )

        let email = "claire.calrevive@example.com"
        let (noteID, recID, personID) = try await seedOneSpeakerRecording(on: macA, email: email, name: "Claire Init", at: t0)
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // B also has its own synced recording so calendar backfill calls `markOwnSyncMeetingsDirty(includeReceived: false)`.
        _ = try await recordAndProcess(
            in: macB,
            startedAt: t0.addingTimeInterval(10),
            lines: [.init(voice: nil, startSec: 0, endSec: 2, text: "B own meeting")]
        )
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Both Mac A and Mac B manually clear P1 -> "".
        _ = try macA.db.updatePerson(personID, PersonChanges(name: ""), at: t1)
        try await refreshTranscript(in: macA, recordingID: recID)
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        _ = try macB.db.updatePerson(personID, PersonChanges(name: ""), at: t1)

        // Before `drainDirtyPeople` runs on B, B imports M1 Rev 2 ("") from A (matching local ""),
        // settling B's queued manual version `v`.
        let rev2Records = await server.fetch(since: 0).records
        let rev2Rec = try XCTUnwrap(rev2Records.last(where: { $0.recordName == noteID.uuidString }))
        let rev2Pkg = SyncMeetingPackage(metadata: try XCTUnwrap(rev2Rec.metadata), compressedContent: rev2Rec.compressedContent)
        let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: true)
        _ = try await transferB.importPackage(rev2Pkg, accountHash: accountHash, localWriter: "mac-b", now: t2)

        // Calendar fills empty P1 card on B with "Calendar" before `drainDirtyPeople` runs.
        // This bumps the queue row's general version, but MUST NOT advance or revive its manual version.
        let calID = UUID()
        let calStamp = AppDatabase.timestamp(t3)
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                VALUES (?, ?, ?, 'cal', 'Work', 'Cal Revive', ?, ?, '')
                """, arguments: [calID.uuidString, calID.uuidString, calStamp, calStamp, calStamp])
            _ = try AppDatabase.storeMeetingPeople(
                calID,
                [CalendarParticipant(email: email, name: "Calendar")],
                at: t3,
                in: db
            )
        }
        XCTAssertEqual(try macB.db.person(personID)?.name, "Calendar")

        let receivedUploadsBefore = await transportB.saveCalls.filter { $0.metadata.noteID == noteID }.count
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let receivedUploadsAfter = await transportB.saveCalls.filter { $0.metadata.noteID == noteID }.count
        XCTAssertEqual(receivedUploadsAfter, receivedUploadsBefore, "Calendar backfill must not revive settled manual version or upload received M1")
        XCTAssertEqual(try macA.db.person(personID)?.name, "", "Mac A must keep cleared name")
        let finalRecords = await server.fetch(since: 0).records
        let finalM1 = try XCTUnwrap(finalRecords.last(where: { $0.recordName == noteID.uuidString }))
        let finalM1Content = try SyncMeetingContent.decompress(
            try XCTUnwrap(finalM1.compressedContent),
            expectedSHA256: try XCTUnwrap(finalM1.metadata?.contentSHA256)
        )
        let serverP1 = (finalM1Content.app["people"] ?? []).first { $0["id"]?.stringValue == personID.uuidString }?["name"]?.stringValue
        XCTAssertEqual(serverP1, "", "Server M1 must keep cleared name, not Calendar")
        XCTAssertEqual(try macB.db.person(personID)?.name, "Calendar", "B's local card keeps calendar value")
        let pendingLeft = try await macB.db.pendingManualPeopleByNote()
        XCTAssertTrue(pendingLeft.isEmpty)
        let dirtyLeft = try await macB.db.pendingDirtyPeople()
        XCTAssertTrue(dirtyLeft.isEmpty)
        XCTAssertNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.settledDirtyPeopleVersions)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testAbortedImportRetryOfSamePackageDoesNotReapplyStalePendingManualMark() async throws {
        let accountHash = FakeCloudTransport.defaultAccountHash
        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t2.addingTimeInterval(60)
        let t4 = t3.addingTimeInterval(60)

        // Subcase A: M1 on B already holds `lastAccepted.pendingManualPeople[P1]` (from manual clear + failed upload)
        // and Calendar filled "Calendar". A publishes Rev 2 ("Corrected"). B's import of Rev 2 aborts at `.afterAppDB`
        // (dropping P1 in `pendingPeople`), then B retries the SAME Rev 2 package. Retry must read marks ONLY from
        // `pendingPeople` (not stale `existingSync`), stay `.synced`, and upload 0 times.
        do {
            let macA = try await makeItemSyncMac("same-retry-a")
            let macB = try await makeItemSyncMac("same-retry-b")
            defer { Task { try? await macA.close(); try? await macB.close() } }

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let clockB = MutableClock(Date())
            let serviceA = CloudSyncService(
                database: macA.db,
                recordingStore: { macA.store },
                transportFactory: { transportA },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 },
                now: { clockB.now() }
            )

            let email = "claire.sameretry@example.com"
            let (noteID, recID, p1ID) = try await seedOneSpeakerRecording(on: macA, email: email, name: "Initial", at: t0)
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            // B clears P1 -> "", drainDirtyPeople marks M1 with `pendingManualPeople[P1]`, upload fails transiently.
            _ = try macB.db.updatePerson(p1ID, PersonChanges(name: ""), at: t1)
            await transportB.setSaveMeetingHook { _ in
                throw CloudSyncTransportError(domain: "ck", code: 3, category: .networkTransient)
            }
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await transportB.setSaveMeetingHook(nil)
            XCTAssertNotNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.pendingManualPeople?[p1ID.uuidString])

            // Calendar fills empty card with "Calendar".
            let calID = UUID()
            let calStamp = AppDatabase.timestamp(t2)
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                    VALUES (?, ?, ?, 'cal', 'Work', 'Same Retry Cal', ?, ?, '')
                    """, arguments: [calID.uuidString, calID.uuidString, calStamp, calStamp, calStamp])
                _ = try AppDatabase.storeMeetingPeople(
                    calID,
                    [CalendarParticipant(email: email, name: "Calendar")],
                    at: t2,
                    in: db
                )
            }

            // A publishes Rev 2 ("Corrected").
            _ = try macA.db.updatePerson(p1ID, PersonChanges(name: "Corrected"), at: t3)
            try await refreshTranscript(in: macA, recordingID: recID)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            let rev2Records = await server.fetch(since: 0).records
            let rev2Rec = try XCTUnwrap(rev2Records.last(where: { $0.recordName == noteID.uuidString }))
            let rev2Pkg = SyncMeetingPackage(metadata: try XCTUnwrap(rev2Rec.metadata), compressedContent: rev2Rec.compressedContent)

            // Attempt 1 aborts at `.afterAppDB`.
            let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: true)
            do {
                _ = try await transferB.importPackage(
                    rev2Pkg,
                    accountHash: accountHash,
                    localWriter: "mac-b",
                    now: t3,
                    beforeStep: { step in
                        if step == .afterAppDB { throw SimulatedImportAbortError() }
                    }
                )
                XCTFail("Expected simulated abort")
            } catch is SimulatedImportAbortError {}

            // Attempt 2 retries the EXACT SAME Rev 2 package.
            let bSavesBefore = await transportB.saveCalls.count
            _ = try await transferB.importPackage(rev2Pkg, accountHash: accountHash, localWriter: "mac-b", now: t3)
            XCTAssertEqual(try macB.db.syncMeeting(noteID)?.stage, .synced, "Subcase A: retrying same Rev 2 after abort must stay synced")
            XCTAssertNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.pendingManualPeople, "Subcase A: stale pendingManualPeople must not return from existingSync")

            clockB.advance(by: 60)
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            let bSavesAfter = await transportB.saveCalls.count
            XCTAssertEqual(bSavesAfter, bSavesBefore, "Subcase A: B must upload 0 times after retrying same Rev 2")
            XCTAssertEqual(try macA.db.person(p1ID)?.name, "Corrected")
            let finalRecords = await server.fetch(since: 0).records
            let finalRec = try XCTUnwrap(finalRecords.last(where: { $0.recordName == noteID.uuidString }))
            let finalContent = try SyncMeetingContent.decompress(
                try XCTUnwrap(finalRec.compressedContent),
                expectedSHA256: try XCTUnwrap(finalRec.metadata?.contentSHA256)
            )
            XCTAssertEqual((finalContent.app["people"] ?? []).first { $0["id"]?.stringValue == p1ID.uuidString }?["name"]?.stringValue, "Corrected")
            let pendingEnd = try await macB.db.pendingManualPeopleByNote()
            XCTAssertTrue(pendingEnd.isEmpty)

            // Converge B's card via ItemSync and verify both Macs match.
            let itemStoreB = ItemSyncStore(database: macB.db, writer: "mac-b", accountHash: accountHash, enabled: true)
            _ = try itemStoreB.applyRemoteBatch([makeSingleRemotePersonRecord(
                id: p1ID,
                email: email,
                name: "Corrected",
                revision: 3,
                micros: Int64(t4.timeIntervalSince1970 * 1_000_000),
                updatedAt: AppDatabase.timestamp(t4)
            )])
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "Corrected")
            XCTAssertEqual(try macA.db.person(p1ID)?.name, "Corrected")

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }

        // Subcase B: Same abort, followed by a NEW manual rename on B AFTER abort before retrying the same Rev 2.
        // The post-abort manual rename must NOT be lost and must win on both Macs and server.
        do {
            let macA = try await makeItemSyncMac("same-retry-man-a")
            let macB = try await makeItemSyncMac("same-retry-man-b")
            defer { Task { try? await macA.close(); try? await macB.close() } }

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let clockB = MutableClock(Date())
            let serviceA = CloudSyncService(
                database: macA.db,
                recordingStore: { macA.store },
                transportFactory: { transportA },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 },
                now: { clockB.now() }
            )

            let email = "claire.sameretry.man@example.com"
            let (noteID, recID, p1ID) = try await seedOneSpeakerRecording(on: macA, email: email, name: "Initial", at: t0)
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            _ = try macB.db.updatePerson(p1ID, PersonChanges(name: ""), at: t1)
            await transportB.setSaveMeetingHook { _ in
                throw CloudSyncTransportError(domain: "ck", code: 3, category: .networkTransient)
            }
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await transportB.setSaveMeetingHook(nil)

            let calID = UUID()
            let calStamp = AppDatabase.timestamp(t2)
            try await macB.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                    VALUES (?, ?, ?, 'cal', 'Work', 'Same Retry Man Cal', ?, ?, '')
                    """, arguments: [calID.uuidString, calID.uuidString, calStamp, calStamp, calStamp])
                _ = try AppDatabase.storeMeetingPeople(
                    calID,
                    [CalendarParticipant(email: email, name: "Calendar")],
                    at: t2,
                    in: db
                )
            }

            _ = try macA.db.updatePerson(p1ID, PersonChanges(name: "Corrected"), at: t3)
            try await refreshTranscript(in: macA, recordingID: recID)
            await serviceA.syncNow()
            await serviceA.waitForIdle()
            let rev2Records = await server.fetch(since: 0).records
            let rev2Rec = try XCTUnwrap(rev2Records.last(where: { $0.recordName == noteID.uuidString }))
            let rev2Pkg = SyncMeetingPackage(metadata: try XCTUnwrap(rev2Rec.metadata), compressedContent: rev2Rec.compressedContent)

            let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: true)
            do {
                _ = try await transferB.importPackage(
                    rev2Pkg,
                    accountHash: accountHash,
                    localWriter: "mac-b",
                    now: t3,
                    beforeStep: { step in
                        if step == .afterAppDB { throw SimulatedImportAbortError() }
                    }
                )
                XCTFail("Expected simulated abort")
            } catch is SimulatedImportAbortError {}

            // Manual edit AFTER abort before retrying the same package.
            _ = try macB.db.updatePerson(p1ID, PersonChanges(name: "Manual After Abort"), at: t3.addingTimeInterval(5))
            _ = try await transferB.importPackage(rev2Pkg, accountHash: accountHash, localWriter: "mac-b", now: t3.addingTimeInterval(10))
            XCTAssertEqual(try macB.db.syncMeeting(noteID)?.stage, .pending)
            XCTAssertNotNil(try macB.db.syncMeeting(noteID)?.lastAccepted?.pendingManualPeople?[p1ID.uuidString])

            clockB.advance(by: 60)
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            XCTAssertEqual(try macA.db.person(p1ID)?.name, "Manual After Abort")
            XCTAssertEqual(try macB.db.person(p1ID)?.name, "Manual After Abort")
            let finalRecords = await server.fetch(since: 0).records
            let finalRec = try XCTUnwrap(finalRecords.last(where: { $0.recordName == noteID.uuidString }))
            let finalContent = try SyncMeetingContent.decompress(
                try XCTUnwrap(finalRec.compressedContent),
                expectedSHA256: try XCTUnwrap(finalRec.metadata?.contentSHA256)
            )
            XCTAssertEqual((finalContent.app["people"] ?? []).first { $0["id"]?.stringValue == p1ID.uuidString }?["name"]?.stringValue, "Manual After Abort")
            let pendingEnd = try await macB.db.pendingManualPeopleByNote()
            XCTAssertTrue(pendingEnd.isEmpty)

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }
    }

    func testDrainDirtyPeopleDatabaseErrorsPreserveQueueAndRecoverViaRetryTimer() async throws {
        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)

        // Subcase A: Failure while marking `syncMeetings` dirty must NOT remove the `syncDirtyPeople` entry;
        // once the DB error clears, the automatic backoff retry timer (WITHOUT manual `syncNow()`) must drain
        // and upload the manual rename to Mac A and server.
        // Subcase B: Failure while deleting from `syncDirtyPeople` must NOT spin in immediate `.localChange`
        // loops; it must schedule backoff retry and recover automatically via the retry timer.
        for subcase in ["fail-mark-dirty", "fail-delete-queue"] {
            let macA = try await makeItemSyncMac("drain-dberr-\(subcase)-a")
            let macB = try await makeItemSyncMac("drain-dberr-\(subcase)-b")
            defer { Task { try? await macA.close(); try? await macB.close() } }

            let storeBox = MutableStoreBox(macB.store)
            let logCollector = LogEventCollector()
            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let serviceA = CloudSyncService(
                database: macA.db,
                recordingStore: { macA.store },
                transportFactory: { transportA },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                receivedMeetingEditsEnabled: true
            )
            let serviceB = CloudSyncService(
                database: macB.db,
                recordingStore: { await storeBox.get() },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                retryBaseSeconds: 0.15,
                retryMaxSeconds: 0.5,
                receivedMeetingEditsEnabled: true,
                availableDiskBytes: { _ in 0 },
                log: { logCollector.append($0) }
            )

            let email = "claire.\(subcase)@example.com"
            let (noteID, _, personID) = try await seedOneSpeakerRecording(on: macA, email: email, name: "Claire Init", at: t0)
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            // Rename P1 manually on B, then inject a real SQLite failure trigger during drain.
            _ = try macB.db.updatePerson(personID, PersonChanges(name: "Claire Timer Recovered"), at: t1)
            try await macB.db.writer.write { db in
                if subcase == "fail-mark-dirty" {
                    try db.execute(sql: """
                        CREATE TRIGGER test_fail_sync_meetings_update
                        BEFORE UPDATE ON syncMeetings
                        BEGIN
                            SELECT RAISE(ABORT, 'injected mark dirty failure');
                        END;
                        """)
                } else {
                    try db.execute(sql: """
                        CREATE TRIGGER test_fail_dirty_people_delete
                        BEFORE DELETE ON syncDirtyPeople
                        BEGIN
                            SELECT RAISE(ABORT, 'injected queue delete failure');
                        END;
                        """)
                }
            }
            await storeBox.resetCount()

            await serviceB.syncNow()
            await serviceB.waitForIdle()

            // Must finish after 1 pass (no tight spin), keep queue row intact, and schedule backoff retry.
            let passesDuringFault = await storeBox.count()
            XCTAssertEqual(passesDuringFault, 1, "\(subcase): DB error during drain must not spin in immediate follow-up passes")
            let queuedDuringFault = try await macB.db.pendingDirtyPeople()
            XCTAssertTrue(queuedDuringFault.contains { $0.personID == personID }, "\(subcase): queue entry must remain intact after DB error")
            XCTAssertTrue(logCollector.snapshot().contains { $0.kind == .retryScheduled }, "\(subcase): DB error must schedule backoff retry")

            // Remove the fault trigger and wait for the AUTOMATIC retry timer (NO manual `syncNow()` on B!).
            try await macB.db.writer.write { db in
                if subcase == "fail-mark-dirty" {
                    try db.execute(sql: "DROP TRIGGER test_fail_sync_meetings_update")
                } else {
                    try db.execute(sql: "DROP TRIGGER test_fail_dirty_people_delete")
                }
            }

            let deadline = Date().addingTimeInterval(5.0)
            while Date() < deadline {
                let remaining = try await macB.db.pendingDirtyPeople()
                let saves = await transportB.saveCalls
                if remaining.isEmpty && saves.contains(where: { $0.metadata.noteID == noteID }) {
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            await serviceB.waitForIdle()

            let queuedAfterTimer = try await macB.db.pendingDirtyPeople()
            XCTAssertTrue(queuedAfterTimer.isEmpty, "\(subcase): automatic retry timer must drain syncDirtyPeople without manual syncNow")
            await serviceA.syncNow()
            await serviceA.waitForIdle()

            XCTAssertEqual(try macA.db.person(personID)?.name, "Claire Timer Recovered", "\(subcase): Mac A must receive edit via automatic retry timer")
            XCTAssertEqual(try macB.db.person(personID)?.name, "Claire Timer Recovered")
            let finalRecords = await server.fetch(since: 0).records
            let finalRec = try XCTUnwrap(finalRecords.last(where: { $0.recordName == noteID.uuidString }))
            let finalContent = try SyncMeetingContent.decompress(
                try XCTUnwrap(finalRec.compressedContent),
                expectedSHA256: try XCTUnwrap(finalRec.metadata?.contentSHA256)
            )
            XCTAssertEqual((finalContent.app["people"] ?? []).first { $0["id"]?.stringValue == personID.uuidString }?["name"]?.stringValue, "Claire Timer Recovered")
            let pendingEnd = try await macB.db.pendingManualPeopleByNote()
            XCTAssertTrue(pendingEnd.isEmpty)

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }
    }

    func testPerformAudioUploadsSkipsDeferredDirtyPeopleMeetings() async throws {
        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let macB = try await makeItemSyncMac("audio-defer-b")
        defer { Task { try? await macB.close() } }

        let server = FakeCloudServer()
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true
        )

        let p0Email = "a.burst.audiodefer@example.com"
        let (_, _, p0ID) = try await seedOneSpeakerRecording(on: macB, email: p0Email, name: "Burst Start", at: t0)
        let email = "z.claire.audiodefer@example.com"
        let (noteID, _, personID) = try await seedOneSpeakerRecording(on: macB, email: email, name: "Claire Start", at: t0.addingTimeInterval(10))

        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                UPDATE syncMeetings
                SET stage = 'audioPending', audioRefs = '[]', dirtyAt = NULL
                WHERE noteID = ?
                """, arguments: [noteID.uuidString])
        }

        let savesBefore = await transportB.saveCalls.count

        // Trigger 10 concurrent renames on `p0ID` so pass 8 hits `maxDirtyPeopleDrainPasses`.
        // On call 8, rename `personID` (in `.audioPending` meeting `noteID`) so `personID` is queued
        // after pass 8 finishes without `noteID` leaving `.audioPending` — `noteID` is placed in
        // `deferredDirtyPeopleNoteIDsInCurrentPass`, and `performAudioUploads` must skip it in pass 1.
        _ = try macB.db.updatePerson(p0ID, PersonChanges(name: "Burst 0"), at: t1)
        let calls = IntCounterBox()
        let dbB = macB.db
        await serviceB.setDrainDirtyPersonLookupHook { pid in
            guard pid == p0ID else { return }
            let n = await calls.next()
            if n <= 10 {
                _ = try? dbB.updatePerson(p0ID, PersonChanges(name: "Burst \(n)"), at: t1.addingTimeInterval(Double(n)))
            }
            if n == 8 {
                _ = try? dbB.updatePerson(personID, PersonChanges(name: "Claire Audio Updated"), at: t1.addingTimeInterval(20))
            }
        }

        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceB.setDrainDirtyPersonLookupHook(nil)

        let allNewSaves = await transportB.saveCalls.dropFirst(savesBefore).filter { $0.metadata.noteID == noteID }
        XCTAssertGreaterThanOrEqual(allNewSaves.count, 1)
        for (idx, save) in allNewSaves.enumerated() {
            if let compressed = save.compressedContent {
                let content = try SyncMeetingContent.decompress(compressed, expectedSHA256: save.metadata.contentSHA256)
                let pkgName = (content.app["people"] ?? []).first { $0["id"]?.stringValue == personID.uuidString }?["name"]?.stringValue ?? ""
                let pkgTranscript = content.app["notes"]?.first?["transcript"]?.stringValue ?? ""
                XCTAssertTrue(
                    pkgTranscript.contains("**\(pkgName)**"),
                    "Upload #\(idx + 1) from performAudioUploads/performUploads must not ship mismatched people.name (\(pkgName)) vs transcript (\(pkgTranscript))"
                )
            }
        }
        let finalRecords = await server.fetch(since: 0).records
        let finalRec = try XCTUnwrap(finalRecords.last(where: { $0.recordName == noteID.uuidString }))
        let finalContent = try SyncMeetingContent.decompress(
            try XCTUnwrap(finalRec.compressedContent),
            expectedSHA256: try XCTUnwrap(finalRec.metadata?.contentSHA256)
        )
        XCTAssertEqual((finalContent.app["people"] ?? []).first { $0["id"]?.stringValue == personID.uuidString }?["name"]?.stringValue, "Claire Audio Updated")
        XCTAssertTrue((finalContent.app["notes"]?.first?["transcript"]?.stringValue ?? "").contains("**Claire Audio Updated**"))
        let remainingDirty = try await macB.db.pendingDirtyPeople()
        XCTAssertTrue(remainingDirty.isEmpty)

        await serviceB.setEnabled(false)
    }

    func testPersistentDrainErrorWithDeferredAudioMeetingBoundsPassCountAndDeliversAfterRecovery() async throws {
        let t0 = Date(timeIntervalSince1970: 1_797_724_800)
        let t1 = t0.addingTimeInterval(60)
        let macA = try await makeItemSyncMac("audio-err-bound-a")
        let macB = try await makeItemSyncMac("audio-err-bound-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let storeBox = MutableStoreBox(macB.store)
        let logCollector = LogEventCollector()
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            receivedMeetingEditsEnabled: true,
            availableDiskBytes: { _ in 0 }
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { await storeBox.get() },
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            retryBaseSeconds: 0.25,
            retryMaxSeconds: 0.5,
            receivedMeetingEditsEnabled: true,
            log: { logCollector.append($0) }
        )

        let email = "claire.audioerrbound@example.com"
        let (noteID, _, personID) = try await seedOneSpeakerRecording(on: macB, email: email, name: "Claire Start", at: t0)
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        // Put B's own meeting back into `.audioPending` (audio waiting to upload in `performAudioUploads`),
        // then rename P1 while `syncDirtyPeople` deletion fails persistently.
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                UPDATE syncMeetings
                SET stage = 'audioPending', audioRefs = '[]', dirtyAt = NULL
                WHERE noteID = ?
                """, arguments: [noteID.uuidString])
        }
        _ = try macB.db.updatePerson(personID, PersonChanges(name: "Claire Audio Recovered"), at: t1)
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER test_fail_audio_drain_delete
                BEFORE DELETE ON syncDirtyPeople
                BEGIN
                    SELECT RAISE(ABORT, 'persistent queue delete failure');
                END;
                """)
        }

        await storeBox.resetCount()
        let savesBefore = await transportB.saveCalls.count
        await serviceB.syncNow()

        // Let real backoff time elapse (0.6s with retryBase=0.25s, retryMax=0.5s):
        // passes must stay strictly bounded (no spin loop!) and 0 inconsistent packages may upload.
        try await Task.sleep(for: .milliseconds(600))
        let passesDuringError = await storeBox.count()
        XCTAssertGreaterThanOrEqual(passesDuringError, 1)
        XCTAssertLessThanOrEqual(passesDuringError, 4, "Persistent drain error with deferred audioPending meeting must stay bounded by backoff, ran \(passesDuringError) passes in 600ms")
        let savesDuringError = await transportB.saveCalls.count
        XCTAssertEqual(savesDuringError, savesBefore, "Deferred audioPending meeting must not upload while dirty person drain fails")
        let queuedDuringError = try await macB.db.pendingDirtyPeople()
        XCTAssertTrue(queuedDuringError.contains { $0.personID == personID })
        XCTAssertTrue(logCollector.snapshot().contains { $0.kind == .retryScheduled })

        // Clear the persistent error and wait for automatic timer recovery (no manual `syncNow()` on B).
        try await macB.db.writer.write { db in
            try db.execute(sql: "DROP TRIGGER test_fail_audio_drain_delete")
        }
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            let remaining = try await macB.db.pendingDirtyPeople()
            let syncRow = try macB.db.syncMeeting(noteID)
            if remaining.isEmpty && syncRow?.stage == .synced && !(syncRow?.audioRefs.isEmpty ?? true) {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let remainingDirty = try await macB.db.pendingDirtyPeople()
        XCTAssertTrue(remainingDirty.isEmpty, "Queue must drain automatically after error clears")
        let finalSyncB = try XCTUnwrap(try macB.db.syncMeeting(noteID))
        XCTAssertEqual(finalSyncB.stage, .synced)
        XCTAssertFalse(finalSyncB.audioRefs.isEmpty, "Deferred audioPending meeting must publish audio after recovery")
        let allNewSaves = await transportB.saveCalls.dropFirst(savesBefore).filter { $0.metadata.noteID == noteID }
        XCTAssertGreaterThanOrEqual(allNewSaves.count, 1)
        for (idx, save) in allNewSaves.enumerated() {
            if let compressed = save.compressedContent {
                let content = try SyncMeetingContent.decompress(compressed, expectedSHA256: save.metadata.contentSHA256)
                let pkgName = (content.app["people"] ?? []).first { $0["id"]?.stringValue == personID.uuidString }?["name"]?.stringValue ?? ""
                let pkgTranscript = content.app["notes"]?.first?["transcript"]?.stringValue ?? ""
                XCTAssertTrue(
                    pkgTranscript.contains("**\(pkgName)**"),
                    "Upload #\(idx + 1) must not ship mismatched people.name (\(pkgName)) vs transcript (\(pkgTranscript))"
                )
            }
        }
        XCTAssertEqual(try macA.db.person(personID)?.name, "Claire Audio Recovered")
        XCTAssertTrue((try macA.db.note(noteID)?.transcript ?? "").contains("**Claire Audio Recovered**"))

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    private nonisolated static func createRealV24RecordingSchema(in db: Database) throws {
        // Exact v1..v24 migration chain from MeetingDatabase (stops before v25 edit-stamp columns and v26 timeline).
        let steps: [String] = [
            MeetingDatabase.recordingSchema,
            MeetingDatabase.analysisSchema,
            """
            ALTER TABLE gaps ADD COLUMN kind TEXT NOT NULL DEFAULT 'loss'
                CHECK(kind IN ('loss','macAccessDenied','macNoData','stopEdge'));
            """,
            MeetingDatabase.reviewSchema,
            """
            CREATE TABLE gaps_v5(meeting TEXT NOT NULL, channel TEXT NOT NULL, startUS INTEGER NOT NULL, endUS INTEGER NOT NULL,
              kind TEXT NOT NULL DEFAULT 'loss' CHECK(kind IN ('loss','macAccessDenied','macNoData','startEdge','stopEdge')),
              PRIMARY KEY(meeting,channel,startUS), CHECK(endUS > startUS),
              FOREIGN KEY(meeting,channel) REFERENCES tracks(meeting,channel));
            INSERT INTO gaps_v5(meeting,channel,startUS,endUS,kind) SELECT meeting,channel,startUS,endUS,kind FROM gaps;
            DROP TABLE gaps;
            ALTER TABLE gaps_v5 RENAME TO gaps;
            """,
            """
            CREATE TABLE gaps_v6(meeting TEXT NOT NULL, channel TEXT NOT NULL, startUS INTEGER NOT NULL, endUS INTEGER NOT NULL,
              kind TEXT NOT NULL DEFAULT 'loss' CHECK(kind IN ('loss','macAccessDenied','macNoData','startEdge','stopEdge','sleep','wakeEdge')),
              reason TEXT CHECK(reason IN ('overflow','diskDelay','databaseBusy','noPackets','unreadable')),
              unreadablePart INTEGER,
              PRIMARY KEY(meeting,channel,startUS), CHECK(endUS > startUS),
              FOREIGN KEY(meeting,channel) REFERENCES tracks(meeting,channel));
            INSERT INTO gaps_v6(meeting,channel,startUS,endUS,kind) SELECT meeting,channel,startUS,endUS,kind FROM gaps;
            DROP TABLE gaps;
            ALTER TABLE gaps_v6 RENAME TO gaps;
            CREATE INDEX unreadable_parts ON gaps(meeting,channel,unreadablePart) WHERE unreadablePart IS NOT NULL;
            """,
            MeetingDatabase.versionedRunsSchema,
            """
            ALTER TABLE assignments ADD COLUMN transferred INTEGER NOT NULL DEFAULT 0 CHECK(transferred IN (0,1));
            ALTER TABLE runs ADD COLUMN untransferred INTEGER NOT NULL DEFAULT 0 CHECK(untransferred >= 0);
            """,
            """
            ALTER TABLE turns ADD COLUMN guessed INTEGER
                CHECK(guessed IS NULL OR (channel='remote' AND guessed IN (0,1)));
            """,
            """
            ALTER TABLE runs ADD COLUMN echo TEXT;
            ALTER TABLE runs ADD COLUMN rawMicSaved INTEGER NOT NULL DEFAULT 0 CHECK(rawMicSaved IN (0,1));
            """,
            MeetingDatabase.referenceSchema,
            """
            CREATE TABLE meetingDevices(
              meeting TEXT NOT NULL REFERENCES meetings(id), role TEXT NOT NULL CHECK(role IN ('microphone','output')),
              startUS INTEGER NOT NULL CHECK(startUS >= 0 AND (role='output' OR startUS=0)),
              name TEXT NOT NULL, connection TEXT NOT NULL CHECK(connection IN ('builtIn','usb','bluetooth','monitor','other')),
              latencyUS INTEGER NOT NULL CHECK(latencyUS >= 0));
            CREATE INDEX meetingDeviceTimeline ON meetingDevices(meeting,role,startUS);
            CREATE UNIQUE INDEX meetingMicrophone ON meetingDevices(meeting) WHERE role='microphone';
            """,
            "ALTER TABLE assignments ADD COLUMN lastWord INTEGER",
            """
            CREATE TABLE echoParts(
              run TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
              startUS INTEGER NOT NULL CHECK(startUS >= 0),
              leadUS INTEGER NOT NULL CHECK(leadUS BETWEEN -1000000 AND 1000000),
              measured INTEGER NOT NULL CHECK(measured IN (0,1)),
              PRIMARY KEY(run,startUS));
            """,
            """
            ALTER TABLE people ADD COLUMN externalID TEXT;
            ALTER TABLE people ADD COLUMN linkedAtAssignment INTEGER;
            ALTER TABLE assignments ADD COLUMN selectedWords BLOB;
            CREATE INDEX assignmentPerson ON assignments(person);
            """,
            """
            CREATE TABLE deletedMeetings(id TEXT PRIMARY KEY NOT NULL,
              pending INTEGER NOT NULL DEFAULT 1 CHECK(pending IN (0,1)));
            """,
            """
            CREATE TABLE recordingJoins(
              part TEXT PRIMARY KEY NOT NULL,
              run TEXT NOT NULL UNIQUE REFERENCES runs(id) ON DELETE CASCADE,
              offsetUS INTEGER NOT NULL CHECK(offsetUS >= 0));
            """,
            """
            CREATE TABLE splitJournal(
              id TEXT PRIMARY KEY NOT NULL, source TEXT NOT NULL, target TEXT NOT NULL,
              cutUS INTEGER NOT NULL, outcome TEXT NOT NULL, files BLOB NOT NULL, people BLOB, unreadable BLOB,
              state TEXT NOT NULL CHECK(state IN ('prepared','pending-app','done')));
            """,
            MeetingDatabase.cutSchema,
            MeetingDatabase.voiceMemorySchema,
            MeetingDatabase.voiceNamesSchema,
            MeetingDatabase.voiceRejectionsSchema,
            """
            CREATE TABLE recordingJoins_v23(
              part TEXT PRIMARY KEY NOT NULL,
              run TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
              offsetUS INTEGER NOT NULL CHECK(offsetUS >= 0));
            INSERT INTO recordingJoins_v23(part, run, offsetUS) SELECT part, run, offsetUS FROM recordingJoins;
            DROP TABLE recordingJoins;
            ALTER TABLE recordingJoins_v23 RENAME TO recordingJoins;
            CREATE INDEX recordingJoinsRun ON recordingJoins(run);
            """,
            MeetingDatabase.packedAudioSchema
        ]
        for (idx, sql) in steps.enumerated() {
            if idx == 11, try !db.tableExists("syntheticVoiceMeetings") {
                try db.execute(sql: MeetingDatabase.syntheticMeetingSchema)
            }
            try db.execute(sql: sql)
        }
        try db.execute(sql: "PRAGMA user_version = 24")
    }

    private nonisolated static func insertSnapshotRowsIntoRealV24Database(_ tables: [String: [SyncRow]], in db: Database) throws {
        let insertOrder = [
            "meetings", "tracks", "parts", "gaps", "meetingDevices", "recordingRanges",
            "runs", "people", "words", "activity", "echoParts", "turns",
            "assignments", "clippedWords", "voiceGroups", "voiceNames", "voiceRejections", "recordingJoins"
        ]
        for table in insertOrder {
            guard let rows = tables[table], !rows.isEmpty else { continue }
            let validColumns = Set(try db.columns(in: table).map(\.name))
            for row in rows {
                let cols = row.keys.filter { validColumns.contains($0) }.sorted()
                let placeholders = Array(repeating: "?", count: cols.count).joined(separator: ",")
                let args = cols.map { row[$0]!.databaseValue }
                try db.execute(
                    sql: "INSERT INTO \(table)(\(cols.joined(separator: ","))) VALUES (\(placeholders))",
                    arguments: StatementArguments(args)
                )
            }
        }
    }

    private nonisolated static func computeRealV24AssignmentsSHA256(in db: Database) throws -> String {
        // Compute canonical JSON SHA-256 directly from the REAL v24 SQLite tables and columns in `db`
        // (no `editedAt` or `writer` columns exist in `assignments` or `voiceRejections`).
        func readRows(_ table: String, orderBy: String) throws -> [SyncRow] {
            let colNames = try db.columns(in: table).map(\.name)
            return try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY \(orderBy)").map { row in
                var out: SyncRow = [:]
                for col in colNames {
                    out[col] = SyncValue(row[col])
                }
                return out
            }
        }
        var people = try readRows("people", orderBy: "id ASC")
        var assignments = try readRows("assignments", orderBy: "id ASC")
        var rejections = try readRows("voiceRejections", orderBy: "id ASC")

        // Mirror v24 relative ID normalization: combined ascending order (assignments before rejections on tie).
        struct Entry { let index: Int; let oldID: Int64; let isRejection: Bool }
        var entries: [Entry] = []
        for (i, r) in assignments.enumerated() {
            entries.append(Entry(index: i, oldID: r["id"]?.int64Value ?? Int64(i + 1), isRejection: false))
        }
        for (i, r) in rejections.enumerated() {
            entries.append(Entry(index: i, oldID: r["id"]?.int64Value ?? Int64(i + 1), isRejection: true))
        }
        entries.sort { a, b in
            if a.oldID != b.oldID { return a.oldID < b.oldID }
            if a.isRejection != b.isRejection { return !a.isRejection && b.isRejection }
            return a.index < b.index
        }
        var oldToNew: [Int64: Int64] = [:]
        for (pos, entry) in entries.enumerated() {
            let nextID = Int64(pos + 1)
            if entry.isRejection {
                rejections[entry.index]["id"] = .int(nextID)
            } else {
                oldToNew[entry.oldID] = nextID
                assignments[entry.index]["id"] = .int(nextID)
            }
        }
        for i in people.indices {
            if let oldLink = people[i]["linkedAtAssignment"]?.int64Value, let mapped = oldToNew[oldLink] {
                people[i]["linkedAtAssignment"] = .int(mapped)
            }
        }
        let canonical: [String: [SyncRow]] = [
            "people": people,
            "assignments": assignments,
            "voiceRejections": rejections
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(canonical)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
