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
    private let sec: Int64 = 1_000_000
    private let loudnessLevels: [Int16] = [2_000, 6_000, 10_000, 14_000]

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private struct MacRig {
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
        let people = try await rig.db.writer.read { try AppDatabase.recordingPeople($0) }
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
