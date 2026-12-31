import Foundation
import GRDB
import XCTest
import WhisprCore
@testable import WhisprAnalysis
@testable import WhisprMeetings
@testable import MeetKit

@MainActor final class CloudSyncVoiceSyncTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: "cloud-voice-sync-\(UUID().uuidString)")
    private let sec: Int64 = 1_000_000
    private let loudnessLevels: [Int16] = [2_000, 6_000, 10_000, 14_000]

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private struct MacRig {
        let dir: URL
        let db: MeetDatabase
        let store: MeetingStore

        func close() async throws {
            try await store.close()
        }
    }

    private func makeMac(_ name: String) async throws -> MacRig {
        let dir = root.appending(path: name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try MeetDatabase(url: dir.appending(path: "meet.sqlite"))
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: dir.appending(path: "LocalCalls")))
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

    private func recordAndProcess(
        in rig: MacRig,
        recordingID: UUID = UUID(),
        startedAt: Date = Date(timeIntervalSince1970: 1_798_538_400),
        syncEligible: Bool = true,
        embed: (@Sendable ([Int16]) throws -> [Float]?)? = nil,
        voiceNamingEnabled: Bool = false,
        lines: [VoiceLine]
    ) async throws -> (recordingID: UUID, noteID: UUID, key: ReviewKey) {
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

    private func refreshTranscript(in rig: MacRig, recordingID: UUID) async throws {
        let run = try await rig.store.analysisRun(for: recordingID)
        let review = try await rig.store.review(run.key)
        let people = try await rig.db.writer.read { try MeetDatabase.recordingPeople($0) }
        let transcript = try await RecordingTranscript(review: review, names: people.names, showVoiceNames: true).text()
        let seconds = Int((review.meeting.turns.map(\.span.endUS).max() ?? 0) / sec)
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
        let sharedID = MeetDatabase.personID(for: email)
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
}
