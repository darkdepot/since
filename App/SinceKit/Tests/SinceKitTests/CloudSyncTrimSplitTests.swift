import Foundation
import GRDB
import os
import XCTest
import SinceCore
@testable import SinceAnalysis
@testable import SinceMeetings
@testable import SinceKit

@MainActor final class CloudSyncTrimSplitTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: "cloud-trim-split-\(UUID().uuidString)")
    private let sec: Int64 = 1_000_000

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

    private func tone(frames: Int, frequency: Double, amplitude: Double = 10_000) -> [Int16] {
        (0..<frames).map { i in
            let v = sin(2.0 * Double.pi * frequency * Double(i) / Double(PCMClock.rate)) * amplitude
            return Int16(max(-32_767, min(32_767, Int(v.rounded()))))
        }
    }

    private func rms(_ samples: [Int16]) -> Double {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        return sqrt(sum / Double(samples.count))
    }

    private func renderAudio(_ store: MeetingStore, recordingID: UUID, channel: Channel, durationUS: Int64) async throws -> [Int16] {
        let samples = OSAllocatedUnfairLock(initialState: [Int16]())
        try await store.render(recordingID, channel: channel, range: Span(0, durationUS)!) { chunk in
            samples.withLock { $0.append(contentsOf: chunk) }
        }
        return samples.withLock { $0 }
    }

    private func durationUS(_ store: MeetingStore, _ id: UUID) async throws -> Int64 {
        try await store.recording(id).durationUS
    }

    /// Records a 4-part (4-second) synthetic meeting with distinct tones per second and 4 remote + 4 mic turns.
    private func recordFourSecondMeeting(
        in rig: MacRig,
        recordingID: UUID = UUID(),
        startedAt: Date = Date(timeIntervalSince1970: 1_798_538_400)
    ) async throws -> (recordingID: UUID, noteID: UUID, key: ReviewKey) {
        let partFrames = PCMClock.rate // 1s per part, 4 parts = 4s
        let writer = try await rig.store.createRecording(id: recordingID)
        let micFreqs = [200.0, 350.0, 500.0, 650.0]
        let remoteFreqs = [280.0, 420.0, 580.0, 740.0]
        for i in 0..<4 {
            let startUS = Int64(i) * sec
            _ = try await writer.accept(tone(frames: partFrames, frequency: micFreqs[i]), channel: .mic, startUS: startUS)
            _ = try await writer.accept(tone(frames: partFrames, frequency: remoteFreqs[i]), channel: .remote, startUS: startUS)
        }
        _ = try await writer.close(endUS: 4 * sec)

        let micWords = [
            TimedWord(text: "первая", span: Span(100_000, 400_000)!),
            TimedWord(text: "вторая", span: Span(1_100_000, 1_400_000)!),
            TimedWord(text: "третья", span: Span(2_100_000, 2_400_000)!),
            TimedWord(text: "четвертая", span: Span(3_100_000, 3_400_000)!),
        ]
        let remoteWords = [
            TimedWord(text: "север", span: Span(500_000, 620_000)!),
            TimedWord(text: "пункт", span: Span(630_000, 750_000)!),
            TimedWord(text: "один", span: Span(760_000, 920_000)!),
            TimedWord(text: "восток", span: Span(1_500_000, 1_620_000)!),
            TimedWord(text: "пункт", span: Span(1_630_000, 1_750_000)!),
            TimedWord(text: "два", span: Span(1_760_000, 1_920_000)!),
            TimedWord(text: "юг", span: Span(2_500_000, 2_620_000)!),
            TimedWord(text: "пункт", span: Span(2_630_000, 2_750_000)!),
            TimedWord(text: "три", span: Span(2_760_000, 2_920_000)!),
            TimedWord(text: "запад", span: Span(3_500_000, 3_620_000)!),
            TimedWord(text: "пункт", span: Span(3_630_000, 3_750_000)!),
            TimedWord(text: "четыре", span: Span(3_760_000, 3_920_000)!),
        ]
        let activities = [
            Activity(group: 1, span: Span(500_000, 950_000)!),
            Activity(group: 2, span: Span(1_500_000, 1_950_000)!),
            Activity(group: 1, span: Span(2_500_000, 2_950_000)!),
            Activity(group: 2, span: Span(3_500_000, 3_950_000)!),
        ]
        let queue = ProcessingQueue(
            store: rig.store,
            transcribe: { track, _ in (track.channel == .mic ? micWords : remoteWords, 0) },
            diarize: { _, _, _ in activities }
        )
        try await queue.process(meeting: recordingID)
        let key = try await rig.store.analysisRun(for: recordingID).key

        try await rig.db.beginRecording(
            recordingID,
            for: nil,
            at: startedAt,
            callApp: "Zoom",
            syncEligible: true,
            syncAccountHash: FakeCloudTransport.defaultAccountHash
        )
        try await rig.db.attachRecording(recordingID)
        try await refreshTranscript(in: rig, recordingID: recordingID, durationSec: 4)
        return (recordingID, RecordingNote.id(recordingID), key)
    }

    private func refreshTranscript(in rig: MacRig, recordingID: UUID, durationSec: Int? = nil) async throws {
        let run = try await rig.store.analysisRun(for: recordingID)
        let review = try await rig.store.review(run.key)
        let people = try await rig.db.writer.read { try AppDatabase.recordingPeople($0) }
        let transcript = try await RecordingTranscript(review: review, names: people.names, showVoiceNames: true).text()
        let recDuration = try await rig.store.recording(recordingID).durationUS
        let seconds = durationSec ?? max(1, Int((recDuration + 500_000) / sec))
        try await rig.db.updateRecording(recordingID, status: .ready, seconds: seconds, text: transcript)
    }

    private func makeController(for rig: MacRig, receivedEdits: Bool = true) async throws -> (controller: MeetingRecording, task: Task<Void, Never>) {
        let settings = RecordingSettings(
            root: rig.dir.appending(path: "Recordings"),
            preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: SpeechModels(inspect: { [] }, prepare: { _ in })
        )
        let controller = MeetingRecording(
            database: rig.db,
            settings: settings,
            receivedMeetingEditsEnabled: receivedEdits
        )
        let task = Task { await controller.run(store: rig.store) }
        for _ in 0..<200 where controller.store == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(controller.store)
        return (controller, task)
    }

    private struct VerifiedSyncService {
        let raw: CloudSyncService
        let server: FakeCloudServer

        func setEnabled(_ enabled: Bool, trigger: CloudSyncTrigger = .toggleOn) async {
            await raw.setEnabled(enabled, trigger: trigger)
        }

        func syncNow() async {
            await raw.syncNow()
        }

        func localMeetingsChanged() async {
            await raw.localMeetingsChanged()
        }

        func currentStatus() async -> CloudSyncStatus {
            await raw.currentStatus()
        }

        func waitForIdle(file: StaticString = #filePath, line: UInt = #line) async {
            await raw.waitForIdle()
            await CloudSyncTrimSplitTests.assertAllPublishedAudioRefsExist(on: server, file: file, line: line)
        }
    }

    private static func assertAllPublishedAudioRefsExist(
        on server: FakeCloudServer,
        context: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let records = await server.fetch(since: 0).records
        for record in records where record.recordType == CloudSyncSchema.meetingRecordType {
            guard let meta = record.metadata, meta.deletedAt == nil else { continue }
            for ref in meta.audio {
                let stored = await server.getAudio(recordName: ref.recordName)
                XCTAssertNotNil(
                    stored,
                    "Published meeting \(meta.noteID) rev \(meta.revision) references missing audio \(ref.recordName) on server\(context.isEmpty ? "" : " (\(context))")",
                    file: file,
                    line: line
                )
            }
        }
    }

    /// Deterministically changes the `.m4a` SHA-256 on disk (without altering decoded PCM frames)
    /// by appending a standard ISO BMFF `free` atom, then updates `packedAudio.sha256` in SQLite.
    private static func mutatePackedAudioHashDeterministically(
        in rig: MacRig,
        recordingID: UUID,
        channels: [Channel] = [.mic, .remote],
        tag: UInt32
    ) async throws {
        var bigEndianTag = tag.bigEndian
        let tagBytes = withUnsafeBytes(of: &bigEndianTag) { Array($0) }
        // 12-byte ISO BMFF `free` box: [size=12 (4B), "free" (4B), payload tag (4B)].
        let freeAtom = Data([0x00, 0x00, 0x00, 0x0C, 0x66, 0x72, 0x65, 0x65] + tagBytes)
        let dbQueue = try DatabaseQueue(path: rig.dir.appending(path: "Recordings/recordings.sqlite").path)
        for ch in channels {
            guard let packed = try await rig.store.packedAudio(for: recordingID, channel: ch) else {
                XCTFail("Expected packed audio for \(recordingID) \(ch.rawValue)")
                continue
            }
            XCTAssertNotEqual(packed.state, .remote, "Expected local .m4a file for \(ch.rawValue)")
            let originalSHA = packed.sha256.lowercased()
            let handle = try FileHandle(forUpdating: packed.file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: freeAtom)
            try handle.synchronize()

            let (newSHA, _) = try CloudSyncSchema.fileDigestAndSize(at: packed.file)
            XCTAssertNotEqual(newSHA, originalSHA, "Appending free atom must produce a distinct SHA-256")
            try PackedAudioCodec.verifyIntegrity(
                file: packed.file,
                expectedSHA256: newSHA,
                expectedFrames: packed.frames
            )
            try await dbQueue.write { db in
                try db.execute(
                    sql: "UPDATE packedAudio SET sha256 = ?, verifiedAt = NULL WHERE meeting = ? AND channel = ?",
                    arguments: [newSHA, recordingID.uuidString, ch.rawValue]
                )
            }
        }
    }

    private func makeService(
        for rig: MacRig,
        transport: FakeCloudTransport,
        receivedEdits: Bool = true,
        supportedFormat: Int = SyncMeetingFormat.current
    ) -> VerifiedSyncService {
        VerifiedSyncService(
            raw: CloudSyncService(
                database: rig.db,
                recordingStore: { rig.store },
                transportFactory: { transport },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                supportedFormat: supportedFormat,
                receivedMeetingEditsEnabled: receivedEdits
            ),
            server: transport.initialServer
        )
    }

    private func allNoteIDs(in rig: MacRig) throws -> Set<UUID> {
        let ids = try rig.db.writer.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM notes")
        }
        return Set(ids.compactMap(UUID.init(uuidString:)))
    }

    // MARK: - AC1: Trim & Restore on Mac B propagate audio, text, and duration to Mac A

    func testAC1ReceivedMeetingTrimAndRestorePropagateAudioTextAndDurationToOriginMac() async throws {
        let macA = try await makeMac("ac1-a")
        let macB = try await makeMac("ac1-b")
        let macK1 = try await makeMac("ac1-k1")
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
        let serviceA = makeService(for: macA, transport: transportA)
        let serviceB = makeService(for: macB, transport: transportB)
        let serviceK1 = makeService(for: macK1, transport: transportK1, receivedEdits: false, supportedFormat: 1)

        let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)

        // Mac A uploads origin meeting + packed audio.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        // Mac B fetches meeting AND downloads packed audio (zero WAVs on Mac B).
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        let hasWAVsOnB = try await macB.store.hasLocalPartFiles(recID)
        XCTAssertFalse(hasWAVsOnB)
        let editSourceB = try await macB.store.recordingEditSource(recID)
        XCTAssertTrue(editSourceB.audioOnDisk)
        XCTAssertEqual(editSourceB.durationUS, 4 * sec)

        // Mac B trims `.before` at 1.0s via MeetingRecording!
        let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
        defer { taskB.cancel() }
        let pieceID = try await controllerB.editRecording(recID, .trim(.before, at: 1 * sec), editedAt: 1000, writer: "mac-b")
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        // Verify Mac B published raised `minReader = 2` and new trimmed audio.
        let bSaves = await transportB.saveCalls
        let bTrimSave = try XCTUnwrap(bSaves.last)
        XCTAssertEqual(bTrimSave.metadata.minReader, SyncMeetingFormat.receivedEditMinReader)
        XCTAssertEqual(bTrimSave.metadata.audio.count, 2)
        XCTAssertTrue(bTrimSave.metadata.audio.allSatisfy { $0.frames == 3 * Int64(PCMClock.rate) })

        // Legacy K1 reader refuses `minReader = 2` with "Update Since".
        await serviceK1.setEnabled(true)
        await serviceK1.waitForIdle()
        XCTAssertNil(try macK1.db.note(noteID))
        let k1WaitReason = await serviceK1.currentStatus().waitReason
        XCTAssertEqual(k1WaitReason, CloudSyncStatus.updateRequiredMessage)
        await serviceK1.setEnabled(false)

        // Mac A fetches Mac B's trim, clears stale WAVs, and downloads trimmed audio!
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let noteA = try XCTUnwrap(try macA.db.note(noteID))
        let noteB = try XCTUnwrap(try macB.db.note(noteID))
        XCTAssertEqual(noteA.start, noteB.start)
        XCTAssertEqual(noteA.durationSeconds, noteB.durationSeconds)
        XCTAssertEqual(noteA.transcript, noteB.transcript)
        XCTAssertFalse(noteA.transcript.contains("первая"))
        XCTAssertFalse(noteA.transcript.contains("север"))
        XCTAssertTrue(noteA.transcript.contains("вторая"))
        XCTAssertTrue(noteA.transcript.contains("запад"))

        let durA1 = try await durationUS(macA.store, recID)
        let durB1 = try await durationUS(macB.store, recID)
        XCTAssertEqual(durA1, 3 * sec)
        XCTAssertEqual(durB1, 3 * sec)
        for ch in [Channel.mic, .remote] {
            let pcmA = try await renderAudio(macA.store, recordingID: recID, channel: ch, durationUS: 3 * sec)
            let pcmB = try await renderAudio(macB.store, recordingID: recID, channel: ch, durationUS: 3 * sec)
            XCTAssertEqual(pcmA.count, 3 * PCMClock.rate)
            XCTAssertEqual(pcmA.count, pcmB.count)
            XCTAssertGreaterThan(rms(pcmA), 3_000)
            XCTAssertGreaterThan(rms(pcmB), 3_000)
        }

        // Now Mac B restores the cut piece -> propagates back to Mac A!
        _ = try await controllerB.editRecording(recID, .restore(pieceID), editedAt: 2000, writer: "mac-b")
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let restoredA = try XCTUnwrap(try macA.db.note(noteID))
        let restoredB = try XCTUnwrap(try macB.db.note(noteID))
        XCTAssertEqual(restoredA.start, restoredB.start)
        XCTAssertEqual(restoredA.durationSeconds, restoredB.durationSeconds)
        XCTAssertEqual(restoredA.transcript, restoredB.transcript)
        XCTAssertTrue(restoredA.transcript.contains("первая"))
        XCTAssertTrue(restoredA.transcript.contains("север"))
        let durA2 = try await durationUS(macA.store, recID)
        let durB2 = try await durationUS(macB.store, recID)
        XCTAssertEqual(durA2, 4 * sec)
        XCTAssertEqual(durB2, 4 * sec)

        // Repeat sync writes nothing (zero ping-pong).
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
    }

    // MARK: - AC2: Split gives two meetings on both Macs, and Undo Split returns to one

    func testAC2ReceivedMeetingSplitCreatesTwoMeetingsAndUndoSplitConvergesBackToOne() async throws {
        let macA = try await makeMac("ac2-a")
        let macB = try await makeMac("ac2-b")
        defer {
            Task {
                try? await macA.close()
                try? await macB.close()
            }
        }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = makeService(for: macA, transport: transportA)
        let serviceB = makeService(for: macB, transport: transportB)

        let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Mac B splits the received meeting at 2.0s.
        let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
        defer { taskB.cancel() }
        let secondRecID = try await controllerB.editRecording(recID, .split(at: 2 * sec), editedAt: 1000, writer: "mac-b")
        let secondNoteID = RecordingNote.id(secondRecID)

        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Both Macs have EXACTLY 2 meetings, zero 3rd meeting.
        let notesA = try allNoteIDs(in: macA)
        let notesB = try allNoteIDs(in: macB)
        XCTAssertEqual(notesA, Set([noteID, secondNoteID]))
        XCTAssertEqual(notesB, Set([noteID, secondNoteID]))

        for (id, rec, expectedWord, absentWord) in [
            (noteID, recID, "первая", "четвертая"),
            (secondNoteID, secondRecID, "четвертая", "первая"),
        ] {
            let nA = try XCTUnwrap(try macA.db.note(id))
            let nB = try XCTUnwrap(try macB.db.note(id))
            XCTAssertEqual(nA.start, nB.start)
            XCTAssertEqual(nA.durationSeconds, nB.durationSeconds)
            XCTAssertEqual(nA.transcript, nB.transcript)
            XCTAssertTrue(nA.transcript.contains(expectedWord))
            XCTAssertFalse(nA.transcript.contains(absentWord))
            let dA = try await durationUS(macA.store, rec)
            let dB = try await durationUS(macB.store, rec)
            XCTAssertEqual(dA, 2 * sec)
            XCTAssertEqual(dB, 2 * sec)
            let pcmA = try await renderAudio(macA.store, recordingID: rec, channel: .remote, durationUS: 2 * sec)
            XCTAssertGreaterThan(rms(pcmA), 3_000)
        }

        // Now Mac B runs Undo split -> M2 retires via tombstone, M1 restores full 4s on both Macs!
        _ = try await controllerB.editRecording(recID, .undoSplit, editedAt: 2000, writer: "mac-b")
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        XCTAssertEqual(try allNoteIDs(in: macA), Set([noteID]))
        XCTAssertEqual(try allNoteIDs(in: macB), Set([noteID]))
        let closedA = try await macA.store.closedMeetingIDs()
        let closedB = try await macB.store.closedMeetingIDs()
        XCTAssertEqual(closedA, [recID])
        XCTAssertEqual(closedB, [recID])
        let dA = try await durationUS(macA.store, recID)
        let dB = try await durationUS(macB.store, recID)
        XCTAssertEqual(dA, 4 * sec)
        XCTAssertEqual(dB, 4 * sec)
        let mergedA = try XCTUnwrap(try macA.db.note(noteID))
        let mergedB = try XCTUnwrap(try macB.db.note(noteID))
        XCTAssertEqual(mergedA.transcript, mergedB.transcript)
        XCTAssertTrue(mergedA.transcript.contains("первая"))
        XCTAssertTrue(mergedA.transcript.contains("четвертая"))
    }

    // MARK: - AC3: Concurrent trims & split-vs-trim converge identically without extra 3rd meeting

    func testAC3ConcurrentDifferentTrimsConvergeIdenticallyInBothSyncOrders() async throws {
        for aUploadsFirst in [true, false] {
            let tag = aUploadsFirst ? "ac3-trim-a-first" : "ac3-trim-b-first"
            let macA = try await makeMac("\(tag)-a")
            let macB = try await makeMac("\(tag)-b")
            defer {
                Task {
                    try? await macA.close()
                    try? await macB.close()
                }
            }

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let serviceA = makeService(for: macA, transport: transportA)
            let serviceB = makeService(for: macB, transport: transportB)

            let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            // Offline edits: Mac A trims `.before` 1.0s (earlier: 1000); Mac B trims `.after` 3.0s (later: 2000 -> WINS).
            let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
            let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
            defer { taskA.cancel(); taskB.cancel() }
            _ = try await controllerA.editRecording(recID, .trim(.before, at: 1 * sec), editedAt: 1000, writer: "mac-a")
            _ = try await controllerB.editRecording(recID, .trim(.after, at: 3 * sec), editedAt: 2000, writer: "mac-b")

            if aUploadsFirst {
                await serviceA.syncNow(); await serviceA.waitForIdle()
                await serviceB.syncNow(); await serviceB.waitForIdle()
                await serviceA.syncNow(); await serviceA.waitForIdle()
            } else {
                await serviceB.syncNow(); await serviceB.waitForIdle()
                await serviceA.syncNow(); await serviceA.waitForIdle()
                await serviceB.syncNow(); await serviceB.waitForIdle()
            }

            let nA = try XCTUnwrap(try macA.db.note(noteID))
            let nB = try XCTUnwrap(try macB.db.note(noteID))
            XCTAssertEqual(nA.start, nB.start, "order=\(tag)")
            XCTAssertEqual(nA.durationSeconds, nB.durationSeconds, "order=\(tag)")
            XCTAssertEqual(nA.transcript, nB.transcript, "order=\(tag)")
            XCTAssertTrue(nA.transcript.contains("первая"), "winning .after trim must keep start (\(tag))")
            XCTAssertFalse(nA.transcript.contains("четвертая"), "winning .after trim must drop tail (\(tag))")
            let dA = try await durationUS(macA.store, recID)
            let dB = try await durationUS(macB.store, recID)
            XCTAssertEqual(dA, 3 * sec, "order=\(tag)")
            XCTAssertEqual(dB, 3 * sec, "order=\(tag)")

            // Audio on both Macs is intact & playable.
            for ch in [Channel.mic, .remote] {
                let pcmA = try await renderAudio(macA.store, recordingID: recID, channel: ch, durationUS: 3 * sec)
                let pcmB = try await renderAudio(macB.store, recordingID: recID, channel: ch, durationUS: 3 * sec)
                XCTAssertEqual(pcmA.count, 3 * PCMClock.rate, "order=\(tag)")
                XCTAssertEqual(pcmB.count, 3 * PCMClock.rate, "order=\(tag)")
                XCTAssertGreaterThan(rms(pcmA), 3_000, "order=\(tag)")
            }

            // Extra sync pass produces zero extra uploads (idempotency).
            let savesA = await transportA.saveCalls.count
            let savesB = await transportB.saveCalls.count
            await serviceA.syncNow(); await serviceA.waitForIdle()
            await serviceB.syncNow(); await serviceB.waitForIdle()
            let savesAAfter = await transportA.saveCalls.count
            let savesBAfter = await transportB.saveCalls.count
            XCTAssertEqual(savesAAfter, savesA, "order=\(tag)")
            XCTAssertEqual(savesBAfter, savesB, "order=\(tag)")
        }
    }

    func testAC3LosingSplitPartIsRetiredByCreatingMacAndSequentialPostSplitTrimKeepsSecondPart() async throws {
        // Case 1: Mac A splits (earlier, 1000) and uploads M + M2 before Mac B reconnects;
        // Mac B trims M `.after` 3s (later, 2000 -> WINS!). M2 MUST be retired on both Macs (zero extra meeting!).
        do {
            let macA = try await makeMac("ac3-split-loses-a")
            let macB = try await makeMac("ac3-split-loses-b")
            defer {
                Task {
                    try? await macA.close()
                    try? await macB.close()
                }
            }
            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let serviceA = makeService(for: macA, transport: transportA)
            let serviceB = makeService(for: macB, transport: transportB)

            let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
            await serviceA.setEnabled(true); await serviceA.waitForIdle()
            await serviceB.setEnabled(true); await serviceB.waitForIdle()

            let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
            let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
            defer { taskA.cancel(); taskB.cancel() }

            // Mac A splits (earlier) AND uploads both M and M2 while Mac B is offline!
            _ = try await controllerA.editRecording(recID, .split(at: 2 * sec), editedAt: 1000, writer: "mac-a")
            await serviceA.syncNow(); await serviceA.waitForIdle()

            // Mac B trims `.after` 3s (later -> WINS!), then reconnects.
            _ = try await controllerB.editRecording(recID, .trim(.after, at: 3 * sec), editedAt: 2000, writer: "mac-b")
            await serviceB.syncNow(); await serviceB.waitForIdle()
            // Mac A fetches B's winning trim, locally retires M2, AND uploads M2's retirement tombstone.
            await serviceA.syncNow(); await serviceA.waitForIdle()
            // Mac B fetches M2's retirement tombstone and removes M2.
            await serviceB.syncNow(); await serviceB.waitForIdle()

            XCTAssertEqual(try allNoteIDs(in: macA), Set([noteID]))
            XCTAssertEqual(try allNoteIDs(in: macB), Set([noteID]))
            let closedA = try await macA.store.closedMeetingIDs()
            let closedB = try await macB.store.closedMeetingIDs()
            XCTAssertEqual(closedA, [recID])
            XCTAssertEqual(closedB, [recID])
            let dA = try await durationUS(macA.store, recID)
            let dB = try await durationUS(macB.store, recID)
            XCTAssertEqual(dA, 3 * sec)
            XCTAssertEqual(dB, 3 * sec)
        }

        // Case 2: Sequential post-split trim (Mac A splits M -> M + M2, syncs to B, THEN Mac B trims M `.before` 0.5s):
        // M's `meetingTimeline.history` contains `splitOp`, so M2 MUST survive on BOTH Macs!
        do {
            let macA = try await makeMac("ac3-seq-split-a")
            let macB = try await makeMac("ac3-seq-split-b")
            defer {
                Task {
                    try? await macA.close()
                    try? await macB.close()
                }
            }
            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let serviceA = makeService(for: macA, transport: transportA)
            let serviceB = makeService(for: macB, transport: transportB)

            let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
            await serviceA.setEnabled(true); await serviceA.waitForIdle()
            await serviceB.setEnabled(true); await serviceB.waitForIdle()

            let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
            let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
            defer { taskA.cancel(); taskB.cancel() }

            let secondRecID = try await controllerA.editRecording(recID, .split(at: 2 * sec), editedAt: 1000, writer: "mac-a")
            let secondNoteID = RecordingNote.id(secondRecID)
            await serviceA.syncNow(); await serviceA.waitForIdle()
            await serviceB.syncNow(); await serviceB.waitForIdle()

            // Mac B now trims M (the first part) sequentially after receiving the split.
            _ = try await controllerB.editRecording(recID, .trim(.before, at: 500_000), editedAt: 2000, writer: "mac-b")
            await serviceB.syncNow(); await serviceB.waitForIdle()
            await serviceA.syncNow(); await serviceA.waitForIdle()

            XCTAssertEqual(try allNoteIDs(in: macA), Set([noteID, secondNoteID]))
            XCTAssertEqual(try allNoteIDs(in: macB), Set([noteID, secondNoteID]))
            let dA1 = try await durationUS(macA.store, recID)
            let dB1 = try await durationUS(macB.store, recID)
            let dA2 = try await durationUS(macA.store, secondRecID)
            let dB2 = try await durationUS(macB.store, secondRecID)
            XCTAssertEqual(dA1, 1_500_000)
            XCTAssertEqual(dB1, 1_500_000)
            XCTAssertEqual(dA2, 2 * sec)
            XCTAssertEqual(dB2, 2 * sec)
        }

        // Case 3: Two concurrent offline splits (Mac A splits at 1s editedAt=1000 & uploads M+M2A;
        // Mac B splits at 3s editedAt=2000 -> Mac B WINS!). Both Macs converge to EXACTLY 2 meetings
        // (M and M2B), with ZERO 3rd meeting (M2A retired by Mac A)!
        do {
            let macA = try await makeMac("ac3-two-splits-a")
            let macB = try await makeMac("ac3-two-splits-b")
            defer {
                Task {
                    try? await macA.close()
                    try? await macB.close()
                }
            }
            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let serviceA = makeService(for: macA, transport: transportA)
            let serviceB = makeService(for: macB, transport: transportB)

            let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
            await serviceA.setEnabled(true); await serviceA.waitForIdle()
            await serviceB.setEnabled(true); await serviceB.waitForIdle()

            let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
            let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
            defer { taskA.cancel(); taskB.cancel() }

            // Mac A splits at 1s (earlier) and uploads both M and M2A.
            _ = try await controllerA.editRecording(recID, .split(at: 1 * sec), editedAt: 1000, writer: "mac-a")
            await serviceA.syncNow(); await serviceA.waitForIdle()

            // Mac B splits at 3s (later -> WINS!) producing M2B, then syncs.
            let winningSecondRecID = try await controllerB.editRecording(recID, .split(at: 3 * sec), editedAt: 2000, writer: "mac-b")
            let winningSecondNoteID = RecordingNote.id(winningSecondRecID)
            await serviceB.syncNow(); await serviceB.waitForIdle()
            // Mac A fetches winning M + M2B, retires losing M2A locally & uploads M2A tombstone.
            await serviceA.syncNow(); await serviceA.waitForIdle()
            // Mac B fetches M2A tombstone and removes M2A.
            await serviceB.syncNow(); await serviceB.waitForIdle()

            XCTAssertEqual(try allNoteIDs(in: macA), Set([noteID, winningSecondNoteID]))
            XCTAssertEqual(try allNoteIDs(in: macB), Set([noteID, winningSecondNoteID]))
            let dA1 = try await durationUS(macA.store, recID)
            let dB1 = try await durationUS(macB.store, recID)
            let dA2 = try await durationUS(macA.store, winningSecondRecID)
            let dB2 = try await durationUS(macB.store, winningSecondRecID)
            XCTAssertEqual(dA1, 3 * sec)
            XCTAssertEqual(dB1, 3 * sec)
            XCTAssertEqual(dA2, 1 * sec)
            XCTAssertEqual(dB2, 1 * sec)
        }
    }

    // MARK: - AC4: Speaker names edited during a peer's trim survive on both Macs

    func testAC4ConcurrentSpeakerNamesSurvivePeerTrimInBothOrders() async throws {
        for trimmerUploadsFirst in [true, false] {
            let tag = trimmerUploadsFirst ? "ac4-trimmer-first" : "ac4-namer-first"
            let macA = try await makeMac("\(tag)-a")
            let macB = try await makeMac("\(tag)-b")
            defer {
                Task {
                    try? await macA.close()
                    try? await macB.close()
                }
            }
            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let serviceA = makeService(for: macA, transport: transportA)
            let serviceB = makeService(for: macB, transport: transportB)

            let (recID, noteID, keyA) = try await recordFourSecondMeeting(in: macA)
            await serviceA.setEnabled(true); await serviceA.waitForIdle()
            await serviceB.setEnabled(true); await serviceB.waitForIdle()

            // Offline:
            // - Mac A assigns group 1 ("Вера Тест") AND single-line override on "запад" ("Глеб Тест").
            // - Mac B trims `.before` at 1.0s (shifting "восток", "юг", "запад" earlier by 1.0s).
            let vera = try macA.db.createSpeaker(named: "Вера Тест")
            let gleb = try macA.db.createSpeaker(named: "Глеб Тест")
            try await macA.store.assign(.new(vera.displayName), to: .group(1), in: keyA,
                                        externalID: vera.id.uuidString, editedAt: 1500, writer: "mac-a")
            let revBeforeA = try await macA.store.review(keyA)
            let westTurn = try XCTUnwrap(revBeforeA.meeting.turns.first { $0.text.contains("запад") })
            try await macA.store.assign(.new(gleb.displayName), to: .turn(westTurn.id), in: keyA,
                                        externalID: gleb.id.uuidString, editedAt: 1600, writer: "mac-a")
            try await refreshTranscript(in: macA, recordingID: recID)
            try await macA.db.markSyncMeetingDirty(noteID, includeReceived: true)

            let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
            defer { taskB.cancel() }
            _ = try await controllerB.editRecording(recID, .trim(.before, at: 1 * sec), editedAt: 2000, writer: "mac-b")

            if trimmerUploadsFirst {
                await serviceB.syncNow(); await serviceB.waitForIdle()
                await serviceA.syncNow(); await serviceA.waitForIdle()
                await serviceB.syncNow(); await serviceB.waitForIdle()
            } else {
                await serviceA.syncNow(); await serviceA.waitForIdle()
                await serviceB.syncNow(); await serviceB.waitForIdle()
                await serviceA.syncNow(); await serviceA.waitForIdle()
            }

            let keyB = try await macB.store.analysisRun(for: recID).key
            for (rig, key, label) in [(macA, keyA, "A"), (macB, keyB, "B")] {
                let d = try await durationUS(rig.store, recID)
                XCTAssertEqual(d, 3 * sec, "\(tag)/\(label)")
                let rev = try await rig.store.review(key)
                XCTAssertEqual(rev.groupNames[1]?.externalID, vera.id.uuidString, "\(tag)/\(label)")
                let west = try XCTUnwrap(rev.meeting.turns.first { $0.text.contains("запад") }, "\(tag)/\(label)")
                XCTAssertEqual(rev.authors[west.id]?.externalID, gleb.id.uuidString, "\(tag)/\(label)")
                let note = try XCTUnwrap(try rig.db.note(noteID))
                XCTAssertTrue(note.transcript.contains("Вера Тест"), "\(tag)/\(label) transcript: \(note.transcript)")
                XCTAssertTrue(note.transcript.contains("Глеб Тест"), "\(tag)/\(label) transcript: \(note.transcript)")
                XCTAssertFalse(note.transcript.contains("север"), "\(tag)/\(label)")
            }
        }
    }

    // MARK: - AC5: Crash during sync import steps never corrupts recording

    func testAC5CrashAtImportStepsRecoversCleanlyOnRetry() async throws {
        enum CrashError: Error { case injected }

        for crashStep in [SyncImportStep.afterRecordingDB, .afterAppDB] {
            let tag = crashStep == .afterRecordingDB ? "afterRec" : "afterApp"
            let macA = try await makeMac("ac5-\(tag)-a")
            let macB = try await makeMac("ac5-\(tag)-b")
            defer {
                Task {
                    try? await macA.close()
                    try? await macB.close()
                }
            }

            let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
            let transferA = SyncMeetingTransfer(database: macA.db, store: macA.store, receivedMeetingEditsEnabled: true)
            let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: true)

            let basePkg = try await transferA.exportPackage(noteID: noteID, writer: "mac-a", revision: 1, baseRevision: nil, baseWriter: nil, audio: [])
            _ = try await transferB.importPackage(basePkg, accountHash: FakeCloudTransport.defaultAccountHash, localWriter: "mac-b")

            // Mac A trims `.before` 1s and exports rev 2.
            let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
            defer { taskA.cancel() }
            _ = try await controllerA.editRecording(recID, .trim(.before, at: 1 * sec), editedAt: 1000, writer: "mac-a")
            let trimmedPkg = try await transferA.exportPackage(noteID: noteID, writer: "mac-a", revision: 2, baseRevision: 1, baseWriter: "mac-a", audio: [])

            // Crash Mac B mid-import at `crashStep`.
            do {
                _ = try await transferB.importPackage(
                    trimmedPkg,
                    accountHash: FakeCloudTransport.defaultAccountHash,
                    localWriter: "mac-b",
                    beforeStep: { step in
                        if step == crashStep { throw CrashError.injected }
                    }
                )
                XCTFail("Expected injected crash at \(tag)")
            } catch CrashError.injected {}

            // Retry import cleanly -> converges identically with zero corruption!
            let retry = try await transferB.importPackage(
                trimmedPkg,
                accountHash: FakeCloudTransport.defaultAccountHash,
                localWriter: "mac-b"
            )
            if case .applied(let id) = retry {
                XCTAssertEqual(id, noteID)
            } else if case .unchanged(let id) = retry {
                XCTAssertEqual(id, noteID)
            } else {
                XCTFail("Unexpected retry outcome \(retry)")
            }
            let dB = try await durationUS(macB.store, recID)
            XCTAssertEqual(dB, 3 * sec)
            let noteA = try XCTUnwrap(try macA.db.note(noteID))
            let noteB = try XCTUnwrap(try macB.db.note(noteID))
            XCTAssertEqual(noteB.start, noteA.start)
            XCTAssertEqual(noteB.durationSeconds, noteA.durationSeconds)
            XCTAssertEqual(noteB.transcript, noteA.transcript)
        }
    }

    // MARK: - U15: Feature-flag gating & received-meeting UI menu rules

    func testU15FeatureFlagGatingHidesReceivedEditsByDefaultAndOpensWhenEnabledWithDownloadedAudio() async throws {
        // U15 invariant: `ItemSync.enabled` stays false until T11.
        XCTAssertFalse(ItemSync.enabled)

        let macA = try await makeMac("u15-a")
        let macB = try await makeMac("u15-b")
        defer {
            Task {
                try? await macA.close()
                try? await macB.close()
            }
        }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = makeService(for: macA, transport: transportA, receivedEdits: true)
        let serviceB = makeService(for: macB, transport: transportB, receivedEdits: true)

        let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
        await serviceA.setEnabled(true); await serviceA.waitForIdle()
        await serviceB.setEnabled(true); await serviceB.waitForIdle()

        let downloadedSource = try await macB.store.recordingEditSource(recID)
        XCTAssertTrue(downloadedSource.audioOnDisk)
        let remoteOnlySource = RecordingEditSource(
            durationUS: downloadedSource.durationUS,
            firstWordUS: downloadedSource.firstWordUS,
            lastWordUS: downloadedSource.lastWordUS,
            voiceReference: false,
            ready: true,
            audioOnDisk: false
        )

        let (disabledController, disabledTask) = try await makeController(for: macB, receivedEdits: false)
        let (enabledController, enabledTask) = try await makeController(for: macB, receivedEdits: true)
        defer { disabledTask.cancel(); enabledTask.cancel() }

        let modelDisabled = AppModel(
            source: ImportSource([[]]),
            databaseResult: .success(macB.db),
            preferences: MemoryFeedPreferences(.distantPast),
            recordings: disabledController
        )
        let modelEnabled = AppModel(
            source: ImportSource([[]]),
            databaseResult: .success(macB.db),
            preferences: MemoryFeedPreferences(.distantPast),
            recordings: enabledController
        )
        for _ in 0..<50 where !(modelDisabled.feedLoaded && modelEnabled.feedLoaded) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let itemDisabled = try XCTUnwrap(modelDisabled.feedItems.first { $0.id == noteID })
        let itemEnabled = try XCTUnwrap(modelEnabled.feedItems.first { $0.id == noteID })
        let summary = try XCTUnwrap(itemEnabled.recording)
        XCTAssertTrue(summary.isReceivedSync)

        // Default (`ItemSync.enabled == false`): received meeting trim/split entries stay hidden and controller rejects edit!
        XCTAssertEqual(
            TrimRules.availability(
                recording: summary,
                recordingID: recID,
                source: .loaded(downloadedSource),
                continuing: nil,
                libraryReady: true,
                editing: false,
                receivedMeetingEditsEnabled: false
            ),
            .hidden
        )
        do {
            _ = try await disabledController.editRecording(recID, .trim(.before, at: 1 * sec))
            XCTFail("Expected foreignReason when receivedMeetingEditsEnabled == false")
        } catch let error as CardReadError {
            XCTAssertEqual(error.localizedDescription, TrimRules.foreignReason)
        }

        // Enabled (`receivedMeetingEditsEnabled == true`):
        // - Without downloaded audio -> `.unavailable(audioMissingReason)`.
        XCTAssertEqual(
            TrimRules.availability(
                recording: summary,
                recordingID: recID,
                source: .loaded(remoteOnlySource),
                continuing: nil,
                libraryReady: true,
                editing: false,
                receivedMeetingEditsEnabled: true
            ),
            .unavailable(TrimRules.audioMissingReason)
        )
        // - With downloaded audio -> `.available`!
        XCTAssertEqual(
            TrimRules.availability(
                recording: summary,
                recordingID: recID,
                source: .loaded(downloadedSource),
                continuing: nil,
                libraryReady: true,
                editing: false,
                receivedMeetingEditsEnabled: true
            ),
            .available
        )

        // Verify `AppModel.recordingEditActions` gating for a received meeting after trimming (Restore trimmed…).
        _ = try await enabledController.editRecording(recID, .trim(.before, at: 1 * sec), editedAt: 1000, writer: "mac-b")
        modelDisabled.selectedID = noteID
        modelEnabled.selectedID = noteID
        for _ in 0..<50 where modelEnabled.selectedRecordingEdits.recordingID != recID {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(modelDisabled.recordingEditActions(for: itemDisabled).isEmpty)
        XCTAssertFalse(modelEnabled.recordingEditActions(for: itemEnabled).isEmpty)
    }

    // MARK: - Round-1 Review Regression Tests (P1 #1..#7, P2 #8..#11)

    func testCoalescedReceivedTrimAndKeptLocalAreNeverOverwrittenByStaleAudioDownload() async throws {
        let macA = try await makeMac("r1-p1-1-a")
        let macB = try await makeMac("r1-p1-1-b")
        defer {
            Task {
                try? await macA.close()
                try? await macB.close()
            }
        }
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = makeService(for: macA, transport: transportA)
        // Production 60-second edit coalesce window on Mac B!
        let serviceB = VerifiedSyncService(
            raw: CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 60,
                receivedMeetingEditsEnabled: true
            ),
            server: server
        )

        let (recID, _, _) = try await recordFourSecondMeeting(in: macA)
        await serviceA.setEnabled(true); await serviceA.waitForIdle()
        await serviceB.setEnabled(true); await serviceB.waitForIdle()

        // Mac B trims `.before` 1s -> stage becomes `.pending` with `dirtyAt` inside the 60s coalesce window.
        let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
        defer { taskB.cancel() }
        _ = try await controllerB.editRecording(recID, .trim(.before, at: 1 * sec), editedAt: 2000, writer: "mac-b")
        let trimmedPackedBefore = try await macB.store.packedAudio(for: recID, channel: .remote)
        XCTAssertEqual(trimmedPackedBefore?.frames, 3 * Int64(PCMClock.rate))

        // Trigger sync BEFORE coalesce expires: upload is deferred, AND stale 4s server audio MUST NOT download/overwrite!
        let fetchAudioBefore = await transportB.fetchAudioCalls.count
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        let fetchAudioAfter = await transportB.fetchAudioCalls.count
        XCTAssertEqual(fetchAudioAfter, fetchAudioBefore)
        let trimmedPackedAfter = try await macB.store.packedAudio(for: recID, channel: .remote)
        XCTAssertEqual(trimmedPackedAfter?.sha256, trimmedPackedBefore?.sha256)
        XCTAssertEqual(trimmedPackedAfter?.frames, 3 * Int64(PCMClock.rate))

        // Even when Mac A uploads an earlier losing trim (editedAt=1000 -> keptLocal on Mac B),
        // Mac B MUST keep its own trimmed 3s audio and never download Mac A's losing audio!
        let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
        defer { taskA.cancel() }
        _ = try await controllerA.editRecording(recID, .trim(.after, at: 3_500_000), editedAt: 1000, writer: "mac-a")
        await serviceA.syncNow(); await serviceA.waitForIdle()

        await serviceB.syncNow(); await serviceB.waitForIdle()
        let trimmedPackedAfterLosing = try await macB.store.packedAudio(for: recID, channel: .remote)
        XCTAssertEqual(trimmedPackedAfterLosing?.sha256, trimmedPackedBefore?.sha256)
        XCTAssertEqual(trimmedPackedAfterLosing?.state, .ready)
    }

    func testLegacyPreV26SplitSecondPartSurvivesSequentialPeerTrimOnFirstPart() async throws {
        let macA = try await makeMac("r1-p1-3-a")
        let macB = try await makeMac("r1-p1-3-b")
        defer {
            Task {
                try? await macA.close()
                try? await macB.close()
            }
        }
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = makeService(for: macA, transport: transportA)
        let serviceB = makeService(for: macB, transport: transportB)

        let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
        let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
        let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
        defer { taskA.cancel(); taskB.cancel() }

        // Split on Mac A, then simulate pre-v26 legacy state (no `meetingTimeline` rows on either part).
        let secondRecID = try await controllerA.editRecording(recID, .split(at: 2 * sec))
        let secondNoteID = RecordingNote.id(secondRecID)
        try await macA.store.disk.db.write { db in
            try db.execute(sql: "DELETE FROM meetingTimeline")
        }

        await serviceA.setEnabled(true); await serviceA.waitForIdle()
        await serviceB.setEnabled(true); await serviceB.waitForIdle()

        // Mac B trims the first part only and syncs back to Mac A.
        _ = try await controllerB.editRecording(recID, .trim(.before, at: 500_000), editedAt: 2000, writer: "mac-b")
        await serviceB.syncNow(); await serviceB.waitForIdle()
        await serviceA.syncNow(); await serviceA.waitForIdle()

        // P1 #3: Legacy second part MUST survive intact on both Macs!
        XCTAssertEqual(try allNoteIDs(in: macA), Set([noteID, secondNoteID]))
        XCTAssertEqual(try allNoteIDs(in: macB), Set([noteID, secondNoteID]))
        let dA1 = try await durationUS(macA.store, recID)
        let dA2 = try await durationUS(macA.store, secondRecID)
        XCTAssertEqual(dA1, 1_500_000)
        XCTAssertEqual(dA2, 2 * sec)
    }

    func testRemoteUndoSplitPreservesOwnerNotesOnPeerMac() async throws {
        let macA = try await makeMac("r1-p1-4-a")
        let macB = try await makeMac("r1-p1-4-b")
        defer {
            Task {
                try? await macA.close()
                try? await macB.close()
            }
        }
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = makeService(for: macA, transport: transportA)
        let serviceB = makeService(for: macB, transport: transportB)

        let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
        await serviceA.setEnabled(true); await serviceA.waitForIdle()
        await serviceB.setEnabled(true); await serviceB.waitForIdle()

        let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
        defer { taskA.cancel() }
        let secondRecID = try await controllerA.editRecording(recID, .split(at: 2 * sec), editedAt: 1000, writer: "mac-a")
        let secondNoteID = RecordingNote.id(secondRecID)
        await serviceA.syncNow(); await serviceA.waitForIdle()
        await serviceB.syncNow(); await serviceB.waitForIdle()

        // Owner writes notes on the second part on Mac B while Mac A undoes the split.
        try macB.db.notesModel.setBody("Важная заметка второй части", for: secondNoteID)
        _ = try await controllerA.editRecording(recID, .undoSplit, editedAt: 2000, writer: "mac-a")
        await serviceA.syncNow(); await serviceA.waitForIdle()
        await serviceB.syncNow(); await serviceB.waitForIdle()

        // P1 #4: Second part is retired on Mac B AND owner's note moved safely onto M1!
        XCTAssertEqual(try allNoteIDs(in: macB), Set([noteID]))
        let movedBody = try await macB.db.writer.read { db in
            try String.fetchOne(db, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [noteID.uuidString])
        }
        XCTAssertTrue(movedBody?.contains("Важная заметка второй части") == true, "body=\(movedBody ?? "nil")")
    }

    func testCrashRecoveryRetiresLosingSplitAfterStep1AndReconcileNeverResurrectsRetiredPart() async throws {
        enum CrashError: Error { case injected }

        let macA = try await makeMac("r1-p1-56-a")
        let macB = try await makeMac("r1-p1-56-b")
        defer {
            Task {
                try? await macA.close()
                try? await macB.close()
            }
        }
        let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
        let transferA = SyncMeetingTransfer(database: macA.db, store: macA.store, receivedMeetingEditsEnabled: true)
        let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store, receivedMeetingEditsEnabled: true)
        let basePkg = try await transferA.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        _ = try await transferB.importPackage(basePkg, accountHash: FakeCloudTransport.defaultAccountHash, localWriter: "mac-b")
        // Copy packed audio to Mac B so Mac B can trim.
        _ = try await macA.store.packMeeting(recID)
        for ch in [Channel.mic, .remote] {
            let packed = try await macA.store.packedAudio(for: recID, channel: ch)
            let p = try XCTUnwrap(packed)
            let tmp = macB.dir.appending(path: "dl-\(ch.rawValue).m4a")
            try FileManager.default.copyItem(at: p.file, to: tmp)
            _ = try await macB.store.installDownloadedPackedAudio(recID, channel: ch, from: tmp, expectedSHA256: p.sha256, expectedFrames: p.frames)
        }

        let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
        let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
        defer { taskA.cancel(); taskB.cancel() }

        // Mac A splits (earlier, 1000); Mac B trims `.after` 3s (later, 2000 -> WINS!).
        let losingSecondRecID = try await controllerA.editRecording(recID, .split(at: 2 * sec), editedAt: 1000, writer: "mac-a")
        let losingSecondNoteID = RecordingNote.id(losingSecondRecID)
        _ = try await controllerB.editRecording(recID, .trim(.after, at: 3 * sec), editedAt: 2000, writer: "mac-b")
        let winningPkg = try await transferB.exportPackage(noteID: noteID, writer: "mac-b", revision: 2, baseRevision: 1, baseWriter: "mac-a")

        // P1 #5: Crash Mac A right after Step 1 (`recordings.sqlite` replaced) before Step 2 (`since.sqlite`).
        do {
            _ = try await transferA.importPackage(
                winningPkg,
                accountHash: FakeCloudTransport.defaultAccountHash,
                localWriter: "mac-a",
                beforeStep: { step in
                    if step == .afterRecordingDB { throw CrashError.injected }
                }
            )
            XCTFail("Expected injected crash")
        } catch CrashError.injected {}

        // Retry same package: losing split child MUST still be retired and card duration updated!
        _ = try await transferA.importPackage(winningPkg, accountHash: FakeCloudTransport.defaultAccountHash, localWriter: "mac-a")
        XCTAssertEqual(try allNoteIDs(in: macA), Set([noteID]))
        let closedA = try await macA.store.closedMeetingIDs()
        XCTAssertEqual(closedA, [recID])
        XCTAssertEqual(try macA.db.note(noteID)?.durationSeconds, 3)

        // P1 #6: Simulate a crash right after `since.sqlite` retired a split child (leaving it orphaned in `recordings.sqlite`).
        let secondB = try await controllerB.editRecording(recID, .split(at: 1_500_000), editedAt: 3000, writer: "mac-b")
        let secondNoteB = RecordingNote.id(secondB)
        try await macB.db.writer.write { db in
            try db.execute(sql: "DELETE FROM notes WHERE id = ?", arguments: [secondNoteB.uuidString])
            try db.execute(sql: "DELETE FROM recordingEdits WHERE target = ?", arguments: [secondB.uuidString])
            let retired = SyncMeetingRecord(
                noteID: secondNoteB,
                accountHash: FakeCloudTransport.defaultAccountHash,
                origin: .received,
                revision: 2,
                writer: "mac-a",
                baseRevision: 1,
                baseWriter: "mac-b",
                contentSHA256: "",
                format: SyncMeetingFormat.current,
                minReader: SyncMeetingFormat.receivedEditMinReader,
                stage: .synced,
                deletedAt: AppDatabase.timestamp(Date()),
                lastAccepted: nil,
                sortTime: "",
                updatedAt: AppDatabase.timestamp(Date()),
                audioRefs: []
            )
            try AppDatabase.saveSyncMeeting(retired, in: db)
        }
        try await controllerB.reconcile(secondB, in: macB.store)
        XCTAssertNil(try macB.db.note(secondNoteB))
        let closedB = try await macB.store.closedMeetingIDs()
        XCTAssertFalse(closedB.contains(secondB))
        _ = losingSecondNoteID
    }

    func testUndoSplitDuringInFlightFirstUploadStillPublishesRetirementTombstone() async throws {
        let macA = try await makeMac("r1-p2-9-a")
        let macB = try await makeMac("r1-p2-9-b")
        defer {
            Task {
                try? await macA.close()
                try? await macB.close()
            }
        }
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = makeService(for: macA, transport: transportA)
        let serviceB = makeService(for: macB, transport: transportB)

        let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
        await serviceA.setEnabled(true); await serviceA.waitForIdle()
        await serviceB.setEnabled(true); await serviceB.waitForIdle()

        let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
        defer { taskA.cancel() }
        let secondRecID = try await controllerA.editRecording(recID, .split(at: 2 * sec), editedAt: 1000, writer: "mac-a")
        let secondNoteID = RecordingNote.id(secondRecID)

        // Simulate M2's first upload already in flight (`stage == .uploading`, `revision == 0`)
        // when the user runs Undo Split!
        try await macA.db.updateSyncMeetingStage(secondNoteID, stage: .uploading)
        let transferA = SyncMeetingTransfer(database: macA.db, store: macA.store, receivedMeetingEditsEnabled: true)
        let inFlightPkg = try await transferA.exportPackage(noteID: secondNoteID, writer: "mac-a", revision: 1)

        // User runs Undo Split while M2's first upload is in flight!
        _ = try await controllerA.editRecording(recID, .undoSplit, editedAt: 2000, writer: "mac-a")

        // Now the in-flight first upload finishes on server (`saveMeeting` + `saveSyncMeetingAfterUpload`).
        _ = try await transportA.saveMeeting(CloudSyncOutgoingMeeting(metadata: inFlightPkg.metadata, compressedContent: inFlightPkg.compressedContent, serverRecordArchive: nil))
        let uploadedRecord = SyncMeetingRecord(
            noteID: secondNoteID,
            accountHash: FakeCloudTransport.defaultAccountHash,
            origin: .own,
            revision: 1,
            writer: "mac-a",
            baseRevision: 0,
            baseWriter: "",
            contentSHA256: inFlightPkg.metadata.contentSHA256,
            format: inFlightPkg.metadata.format,
            minReader: inFlightPkg.metadata.minReader,
            stage: .synced,
            deletedAt: nil,
            lastAccepted: nil,
            sortTime: "",
            updatedAt: AppDatabase.timestamp(Date()),
            audioRefs: []
        )
        _ = try await macA.db.saveSyncMeetingAfterUpload(uploadedRecord, startingDirtySeq: 0, enqueueAudioDeletions: [])

        // P2 #9: `saveSyncMeetingAfterUpload` MUST preserve the retirement tombstone (`deletedAt != nil`, `stage == .pending`).
        let afterUpload = try XCTUnwrap(try macA.db.syncMeeting(secondNoteID))
        XCTAssertNotNil(afterUpload.deletedAt)
        XCTAssertEqual(afterUpload.stage, .pending)

        // Next sync on Mac A publishes the tombstone; Mac B ends up with ONLY M1 (zero zombie M2!).
        await serviceA.syncNow(); await serviceA.waitForIdle()
        await serviceB.syncNow(); await serviceB.waitForIdle()
        XCTAssertEqual(try allNoteIDs(in: macB), Set([noteID]))
    }

    func testStaleTrimBasisRejectsConfirmAfterRemoteTimelineImport() async throws {
        let macA = try await makeMac("r1-p2-10-a")
        let macB = try await makeMac("r1-p2-10-b")
        defer {
            Task {
                try? await macA.close()
                try? await macB.close()
            }
        }
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = makeService(for: macA, transport: transportA)
        let serviceB = makeService(for: macB, transport: transportB)

        let (recID, _, keyA) = try await recordFourSecondMeeting(in: macA)
        await serviceA.setEnabled(true); await serviceA.waitForIdle()
        await serviceB.setEnabled(true); await serviceB.waitForIdle()

        // Mac A opens Trim editor and captures basis (including `partsSignature`) BEFORE Mac B trims.
        let sourceBefore = try await macA.store.recordingEditSource(recID)
        let revBefore = try await macA.db.writer.read { try AppDatabase.recordingRevision(recID, in: $0) }
        XCTAssertFalse(sourceBefore.partsSignature.isEmpty)

        // Meanwhile Mac B trims `.before` 1s and syncs -> Mac A imports it (same `runID`, same `recordingRevision`!).
        let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
        let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
        defer { taskA.cancel(); taskB.cancel() }
        _ = try await controllerB.editRecording(recID, .trim(.before, at: 1 * sec), editedAt: 2000, writer: "mac-b")
        await serviceB.syncNow(); await serviceB.waitForIdle()
        await serviceA.syncNow(); await serviceA.waitForIdle()

        // P2 #10: Confirming with stale basis MUST fail with `AppDatabase.recordingChanged`!
        do {
            _ = try await controllerA.editRecording(
                recID,
                .trim(.after, at: 2 * sec),
                basis: (revBefore, keyA, sourceBefore.partsSignature)
            )
            XCTFail("Expected recordingChanged rejection for stale trim basis after remote trim")
        } catch let error as CardReadError {
            XCTAssertEqual(error.localizedDescription, AppDatabase.recordingChanged)
        }
        let dA = try await durationUS(macA.store, recID)
        XCTAssertEqual(dA, 3 * sec)
    }

    func testArchiveEvictedOwnMeetingIsNotRedownloadedWhenReceivedEditsEnabled() async throws {
        let macA = try await makeMac("r1-p2-11-a")
        defer {
            Task { try? await macA.close() }
        }
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let serviceA = makeService(for: macA, transport: transportA, receivedEdits: true)

        let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
        await serviceA.setEnabled(true); await serviceA.waitForIdle()

        // Simulate archive migration completion on origin Mac: mark `archive = true` and evict local `.m4a`
        // leaving `packedAudio.state == .remote` while original WAVs remain on disk.
        try await macA.db.writer.write { db in
            try db.execute(sql: "UPDATE syncMeetings SET archive = 1 WHERE noteID = ?", arguments: [noteID.uuidString])
        }
        try await macA.store.evictArchivePackedAudio(recID, channels: [.mic, .remote], markRemote: true)
        let remoteMic = try await macA.store.packedAudio(for: recID, channel: .mic)
        XCTAssertEqual(remoteMic?.state, .remote)

        // P2 #11: Next sync pass MUST NOT re-download own archive `.m4a`!
        let fetchesBefore = await transportA.fetchAudioCalls.count
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        let fetchesAfter = await transportA.fetchAudioCalls.count
        XCTAssertEqual(fetchesAfter, fetchesBefore)
    }

    func testMidPageAudioDownloadNeverOverwritesMeetingTrimmedDuringEarlierItemDownload() async throws {
        // Round-2 P1 #1: `performAudioDownloads` selects a page of two synced received meetings (M1, M2).
        // While M1's audio is downloading, the user trims M2 (whose audio was already on disk) with a 60s
        // coalesce delay. The active download pass MUST NOT overwrite M2's freshly trimmed `.m4a` with stale audioRefs!
        let macA = try await makeMac("r2-p1-1-a")
        let macB = try await makeMac("r2-p1-1-b")
        defer {
            Task {
                try? await macA.close()
                try? await macB.close()
            }
        }
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = makeService(for: macA, transport: transportA)
        let serviceB = VerifiedSyncService(
            raw: CloudSyncService(
                database: macB.db,
                recordingStore: { macB.store },
                transportFactory: { transportB },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 60,
                receivedMeetingEditsEnabled: true
            ),
            server: server
        )

        // M2 (older, already downloaded on Mac B) and M1 (newer, sortTime DESC -> downloaded first in the page!).
        let t2 = Date(timeIntervalSince1970: 1_798_538_400)
        let t1 = Date(timeIntervalSince1970: 1_798_542_000)
        let (rec2, note2, _) = try await recordFourSecondMeeting(in: macA, startedAt: t2)
        await serviceA.setEnabled(true); await serviceA.waitForIdle()
        await serviceB.setEnabled(true); await serviceB.waitForIdle()

        // Confirm M2 is synced & downloaded on Mac B.
        let m2MicBefore = try await macB.store.packedAudio(for: rec2, channel: .mic)
        XCTAssertEqual(m2MicBefore?.state, .ready)

        // Now Mac A publishes M1 (newer) so Mac B's next pass fetches M1 and puts [M1, M2] in one audio download page!
        let (rec1, note1, _) = try await recordFourSecondMeeting(in: macA, startedAt: t1)
        await serviceA.syncNow(); await serviceA.waitForIdle()

        let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
        defer { taskB.cancel() }

        // Hook M1's first `fetchAudio`: while M1 is downloading, trim M2 on Mac B!
        let trimmedFlag = OSAllocatedUnfairLock(initialState: false)
        let trimmedMicSHA = OSAllocatedUnfairLock<String?>(initialState: nil)
        let syncM1 = try macA.db.syncMeeting(note1)
        let m1RecordNames = Set((syncM1?.audioRefs ?? []).map(\.recordName))
        await transportB.setFetchAudioHook { recordName in
            guard m1RecordNames.contains(recordName) else { return }
            let shouldTrim = trimmedFlag.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            guard shouldTrim else { return }
            _ = try await controllerB.editRecording(rec2, .trim(.after, at: 2_000_000), editedAt: 5000, writer: "mac-b")
            let micAfter = try await macB.store.packedAudio(for: rec2, channel: .mic)
            trimmedMicSHA.withLock { $0 = micAfter?.sha256 }
        }

        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await transportB.setFetchAudioHook(nil)

        XCTAssertTrue(trimmedFlag.withLock { $0 }, "Expected M2 trim to run while M1 audio was downloading")
        let expectedSHA = try XCTUnwrap(trimmedMicSHA.withLock { $0 })
        // M1 finished downloading, AND M2 kept its trimmed 2-second `.m4a` completely untouched!
        let m1MicAfter = try await macB.store.packedAudio(for: rec1, channel: .mic)
        XCTAssertEqual(m1MicAfter?.state, .ready)
        let m2MicAfter = try await macB.store.packedAudio(for: rec2, channel: .mic)
        XCTAssertEqual(m2MicAfter?.state, .ready)
        XCTAssertEqual(m2MicAfter?.frames, 2 * Int64(PCMClock.rate))
        XCTAssertEqual(m2MicAfter?.sha256, expectedSHA)
        let m2Sync = try XCTUnwrap(try macB.db.syncMeeting(note2))
        XCTAssertEqual(m2Sync.stage, .pending)
        XCTAssertNotNil(m2Sync.dirtyAt)
    }

    func testRemoteUndoSplitPreservesSecondPartNotesWhenParentCardWasLocallyDeleted() async throws {
        // Round-2 P1 #3: Mac B receives both split parts (M1, M2), deletes M1 locally (`deletedPlaudIDs`),
        // and writes owner notes on M2. Mac A runs Undo Split and publishes M2's retirement tombstone.
        // Because M1 is absent on Mac B, Mac B MUST preserve M2's card and owner notes instead of erasing them!
        let macA = try await makeMac("r2-p1-3-a")
        let macB = try await makeMac("r2-p1-3-b")
        defer {
            Task {
                try? await macA.close()
                try? await macB.close()
            }
        }
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = makeService(for: macA, transport: transportA)
        let serviceB = makeService(for: macB, transport: transportB)

        let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
        await serviceA.setEnabled(true); await serviceA.waitForIdle()
        await serviceB.setEnabled(true); await serviceB.waitForIdle()

        let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
        defer { taskA.cancel() }
        let secondRecID = try await controllerA.editRecording(recID, .split(at: 2 * sec), editedAt: 1000, writer: "mac-a")
        let secondNoteID = RecordingNote.id(secondRecID)
        await serviceA.syncNow(); await serviceA.waitForIdle()
        await serviceB.syncNow(); await serviceB.waitForIdle()
        XCTAssertEqual(try allNoteIDs(in: macB), Set([noteID, secondNoteID]))

        // Mac B locally deletes M1 (recording its plaudID in `deletedPlaudIDs`) and writes an owner note on M2!
        let parentPlaudID = RecordingNote.prefix + recID.uuidString
        try await macB.db.writer.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO deletedPlaudIDs(id, plaudID) VALUES (?, ?)",
                           arguments: [noteID.uuidString, parentPlaudID])
            try db.execute(sql: "DELETE FROM notes WHERE id = ?", arguments: [noteID.uuidString])
        }
        try macB.db.notesModel.setBody("Заметка только на второй части", for: secondNoteID)

        // Mac A undoes the split (retiring M2 with a tombstone).
        _ = try await controllerA.editRecording(recID, .undoSplit, editedAt: 2000, writer: "mac-a")
        await serviceA.syncNow(); await serviceA.waitForIdle()
        await serviceB.syncNow(); await serviceB.waitForIdle()

        // M2's card and owner notes MUST still exist on Mac B (never silently erased when parent card is gone),
        // and the remote tombstone is recorded so Mac B never resurrects M2 in cloud!
        XCTAssertTrue(try allNoteIDs(in: macB).contains(secondNoteID))
        let preservedBody = try await macB.db.writer.read { db in
            try String.fetchOne(db, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [secondNoteID.uuidString])
        }
        XCTAssertEqual(preservedBody, "Заметка только на второй части")
        let syncM2 = try XCTUnwrap(try macB.db.syncMeeting(secondNoteID))
        XCTAssertNotNil(syncM2.deletedAt)
        XCTAssertEqual(syncM2.stage, .synced)
    }

    // MARK: - Tone Verification Helpers

    /// Evaluates spectral energy at candidate frequencies (Goertzel-style correlation) and returns
    /// the strongest matching frequency from `candidates`.
    private func dominantFrequency(in samples: [Int16], candidates: [Double]) -> Double {
        let rate = Double(PCMClock.rate)
        var bestFreq = candidates.first ?? 0
        var bestMag = -1.0
        for freq in candidates {
            let w = 2.0 * Double.pi * freq / rate
            var re = 0.0
            var im = 0.0
            for (idx, s) in samples.enumerated() {
                let x = Double(s)
                let angle = w * Double(idx)
                re += x * cos(angle)
                im += x * sin(angle)
            }
            let mag = hypot(re, im)
            if mag > bestMag {
                bestMag = mag
                bestFreq = freq
            }
        }
        return bestFreq
    }

    /// Verifies both `mic` and `remote` channels of `recordingID` in `store` match exact expected
    /// per-segment tones (not silence and not shifted/wrong segments).
    private func assertAudioTones(
        in store: MeetingStore,
        recordingID: UUID,
        expectedDurationUS: Int64,
        expectedMicFreqs: [Double],
        expectedRemoteFreqs: [Double],
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let micCandidates = [200.0, 350.0, 500.0, 650.0]
        let remoteCandidates = [280.0, 420.0, 580.0, 740.0]
        let actualDur = try await durationUS(store, recordingID)
        XCTAssertEqual(actualDur, expectedDurationUS, "\(context): duration mismatch", file: file, line: line)

        for (channel, expectedFreqs, candidates) in [
            (Channel.mic, expectedMicFreqs, micCandidates),
            (Channel.remote, expectedRemoteFreqs, remoteCandidates)
        ] {
            let pcm = try await renderAudio(store, recordingID: recordingID, channel: channel, durationUS: expectedDurationUS)
            let expectedFrames = Int((expectedDurationUS * Int64(PCMClock.rate)) / sec)
            XCTAssertEqual(pcm.count, expectedFrames, "\(context) \(channel.rawValue): frame count mismatch", file: file, line: line)
            let totalRMS = rms(pcm)
            XCTAssertGreaterThan(totalRMS, 3_000, "\(context) \(channel.rawValue): audio collapsed to silence (RMS=\(totalRMS))", file: file, line: line)

            for (segIndex, expectedFreq) in expectedFreqs.enumerated() {
                let startFrame = segIndex * PCMClock.rate + 2_400
                let endFrame = min(pcm.count, (segIndex + 1) * PCMClock.rate - 2_400)
                guard endFrame - startFrame >= 2_400 else { continue }
                let slice = Array(pcm[startFrame..<endFrame])
                let segRMS = rms(slice)
                XCTAssertGreaterThan(segRMS, 3_000, "\(context) \(channel.rawValue) seg \(segIndex): silent segment (RMS=\(segRMS))", file: file, line: line)
                let detected = dominantFrequency(in: slice, candidates: candidates)
                XCTAssertEqual(detected, expectedFreq, "\(context) \(channel.rawValue) seg \(segIndex): wrong tone", file: file, line: line)
            }
        }
    }

    // MARK: - Concurrent Unsent Origin Speaker Rename + Peer Trim (Start, End, 0.2s End)

    func testOriginUnsentSpeakerRenameWithPeerTrimPreservesAudioTonesNotSilence() async throws {
        struct TrimCase {
            let label: String
            let edit: MeetingRecording.RecordingEdit
            let expectedDurationUS: Int64
            let expectedMicFreqs: [Double]
            let expectedRemoteFreqs: [Double]
        }
        let cases: [TrimCase] = [
            TrimCase(
                label: "trim-start-1s",
                edit: .trim(.before, at: 1 * sec),
                expectedDurationUS: 3 * sec,
                expectedMicFreqs: [350.0, 500.0, 650.0],
                expectedRemoteFreqs: [420.0, 580.0, 740.0]
            ),
            TrimCase(
                label: "trim-end-1s",
                edit: .trim(.after, at: 3 * sec),
                expectedDurationUS: 3 * sec,
                expectedMicFreqs: [200.0, 350.0, 500.0],
                expectedRemoteFreqs: [280.0, 420.0, 580.0]
            ),
            TrimCase(
                label: "trim-end-0.2s",
                edit: .trim(.after, at: 3_800_000),
                expectedDurationUS: 3_800_000,
                expectedMicFreqs: [200.0, 350.0, 500.0, 650.0],
                expectedRemoteFreqs: [280.0, 420.0, 580.0, 740.0]
            ),
        ]

        for c in cases {
            let macA = try await makeMac("b1-\(c.label)-a")
            let macB = try await makeMac("b1-\(c.label)-b")
            defer {
                Task {
                    try? await macA.close()
                    try? await macB.close()
                }
            }

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let serviceA = makeService(for: macA, transport: transportA)
            let serviceB = makeService(for: macB, transport: transportB)

            let (recID, noteID, keyA) = try await recordFourSecondMeeting(in: macA)
            await serviceA.setEnabled(true); await serviceA.waitForIdle()
            await serviceB.setEnabled(true); await serviceB.waitForIdle()

            // Offline on origin Mac A (still holding WAVs): rename Speaker 1 without syncing yet.
            let personA = try macA.db.createSpeaker(named: "Антон Первов")
            try await macA.store.assign(.new(personA.displayName), to: .group(1), in: keyA,
                                        externalID: personA.id.uuidString, editedAt: 1500, writer: "mac-a")
            try await refreshTranscript(in: macA, recordingID: recID)
            _ = try await macA.db.markSyncMeetingDirty(noteID, includeReceived: true)

            // Offline on receiver Mac B: trim audio and sync FIRST.
            let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
            defer { taskB.cancel() }
            _ = try await controllerB.editRecording(recID, c.edit, editedAt: 2000, writer: "mac-b")
            await serviceB.syncNow(); await serviceB.waitForIdle()

            // Mac A syncs (imports B's trim, merges A's speaker rename, uploads merged metadata, downloads B's audio).
            await serviceA.syncNow(); await serviceA.waitForIdle()
            // Mac B syncs (receives A's speaker rename; must keep its real audio tones).
            await serviceB.syncNow(); await serviceB.waitForIdle()

            // Verify real audio tones (NOT silence!) on BOTH Mac A and Mac B.
            try await assertAudioTones(
                in: macA.store, recordingID: recID, expectedDurationUS: c.expectedDurationUS,
                expectedMicFreqs: c.expectedMicFreqs, expectedRemoteFreqs: c.expectedRemoteFreqs,
                context: "\(c.label) macA"
            )
            try await assertAudioTones(
                in: macB.store, recordingID: recID, expectedDurationUS: c.expectedDurationUS,
                expectedMicFreqs: c.expectedMicFreqs, expectedRemoteFreqs: c.expectedRemoteFreqs,
                context: "\(c.label) macB"
            )

            // Verify speaker rename survived on BOTH Macs.
            let noteA = try XCTUnwrap(try macA.db.note(noteID))
            let noteB = try XCTUnwrap(try macB.db.note(noteID))
            XCTAssertTrue(noteA.transcript.contains("Антон Первов"), "\(c.label): speaker lost on A")
            XCTAssertTrue(noteB.transcript.contains("Антон Первов"), "\(c.label): speaker lost on B")
            XCTAssertEqual(noteA.transcript, noteB.transcript, "\(c.label): transcript diverged")

            // Idempotency: a follow-up sync on both Macs sends ZERO extra saves or audio uploads.
            let savesABefore = await transportA.saveCalls.count
            let audioABefore = await transportA.saveAudioCalls.count
            let savesBBefore = await transportB.saveCalls.count
            let audioBBefore = await transportB.saveAudioCalls.count
            await serviceA.syncNow(); await serviceA.waitForIdle()
            await serviceB.syncNow(); await serviceB.waitForIdle()
            let savesAAfter = await transportA.saveCalls.count
            let audioAAfter = await transportA.saveAudioCalls.count
            let savesBAfter = await transportB.saveCalls.count
            let audioBAfter = await transportB.saveAudioCalls.count
            XCTAssertEqual(savesAAfter, savesABefore, "\(c.label): extra save on A")
            XCTAssertEqual(audioAAfter, audioABefore, "\(c.label): extra audio save on A")
            XCTAssertEqual(savesBAfter, savesBBefore, "\(c.label): extra save on B")
            XCTAssertEqual(audioBAfter, audioBBefore, "\(c.label): extra audio save on B")
        }
    }

    // MARK: - Late Speaker Rename on Retired Split Second Part (Both Sync Orders)

    func testLateSpeakerRenameOnRetiredSplitChildSurvivesUndoSplitInBothOrders() async throws {
        for aSyncsFirst in [true, false] {
            let label = aSyncsFirst ? "a-first" : "b-first"
            let macA = try await makeMac("b2-\(label)-a")
            let macB = try await makeMac("b2-\(label)-b")
            defer {
                Task {
                    try? await macA.close()
                    try? await macB.close()
                }
            }

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let serviceA = makeService(for: macA, transport: transportA)
            let serviceB = makeService(for: macB, transport: transportB)

            let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
            await serviceA.setEnabled(true); await serviceA.waitForIdle()
            await serviceB.setEnabled(true); await serviceB.waitForIdle()

            // Mac A splits at 2s; both parts sync to Mac B.
            let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
            defer { taskA.cancel() }
            let secondRecID = try await controllerA.editRecording(recID, .split(at: 2 * sec), editedAt: 1000, writer: "mac-a")
            let secondNoteID = RecordingNote.id(secondRecID)
            await serviceA.syncNow(); await serviceA.waitForIdle()
            await serviceB.syncNow(); await serviceB.waitForIdle()
            XCTAssertEqual(try allNoteIDs(in: macA), Set([noteID, secondNoteID]))
            XCTAssertEqual(try allNoteIDs(in: macB), Set([noteID, secondNoteID]))

            // Offline divergence:
            // - Mac B renames Speaker 2 -> "Ирина Второва" in M2.
            let personB = try macB.db.createSpeaker(named: "Ирина Второва")
            let keyM2B = try await macB.store.analysisRun(for: secondRecID).key
            try await macB.store.assign(.new(personB.displayName), to: .group(2), in: keyM2B,
                                        externalID: personB.id.uuidString, editedAt: 1800, writer: "mac-b")
            try await refreshTranscript(in: macB, recordingID: secondRecID)
            _ = try await macB.db.markSyncMeetingDirty(secondNoteID, includeReceived: true)

            // - Mac A runs Undo Split before seeing Mac B's rename.
            _ = try await controllerA.editRecording(recID, .undoSplit, editedAt: 2000, writer: "mac-a")

            if aSyncsFirst {
                await serviceA.syncNow(); await serviceA.waitForIdle()
                await serviceB.syncNow(); await serviceB.waitForIdle()
                await serviceA.syncNow(); await serviceA.waitForIdle()
            } else {
                await serviceB.syncNow(); await serviceB.waitForIdle()
                await serviceA.syncNow(); await serviceA.waitForIdle()
                await serviceB.syncNow(); await serviceB.waitForIdle()
            }

            // Only merged M1 remains on BOTH Macs (deleted second part M2 is NOT resurrected).
            XCTAssertEqual(try allNoteIDs(in: macA), Set([noteID]), "\(label): M2 resurrected on A")
            XCTAssertEqual(try allNoteIDs(in: macB), Set([noteID]), "\(label): M2 resurrected on B")

            // Speaker 2's name survives on merged M1 on BOTH Macs.
            let noteA = try XCTUnwrap(try macA.db.note(noteID))
            let noteB = try XCTUnwrap(try macB.db.note(noteID))
            XCTAssertTrue(noteA.transcript.contains("Ирина Второва"), "\(label): speaker lost on A")
            XCTAssertTrue(noteB.transcript.contains("Ирина Второва"), "\(label): speaker lost on B")
            XCTAssertEqual(noteA.transcript, noteB.transcript, "\(label): transcript diverged")

            // Full 4s audio tones remain intact on BOTH Macs.
            try await assertAudioTones(
                in: macA.store, recordingID: recID, expectedDurationUS: 4 * sec,
                expectedMicFreqs: [200.0, 350.0, 500.0, 650.0],
                expectedRemoteFreqs: [280.0, 420.0, 580.0, 740.0],
                context: "\(label) macA"
            )
            try await assertAudioTones(
                in: macB.store, recordingID: recID, expectedDurationUS: 4 * sec,
                expectedMicFreqs: [200.0, 350.0, 500.0, 650.0],
                expectedRemoteFreqs: [280.0, 420.0, 580.0, 740.0],
                context: "\(label) macB"
            )

            // Idempotency: follow-up sync sends ZERO extra saves or audio uploads.
            let savesABefore = await transportA.saveCalls.count
            let audioABefore = await transportA.saveAudioCalls.count
            let savesBBefore = await transportB.saveCalls.count
            let audioBBefore = await transportB.saveAudioCalls.count
            await serviceA.syncNow(); await serviceA.waitForIdle()
            await serviceB.syncNow(); await serviceB.waitForIdle()
            let savesAAfter = await transportA.saveCalls.count
            let audioAAfter = await transportA.saveAudioCalls.count
            let savesBAfter = await transportB.saveCalls.count
            let audioBAfter = await transportB.saveAudioCalls.count
            XCTAssertEqual(savesAAfter, savesABefore, "\(label): extra save on A")
            XCTAssertEqual(audioAAfter, audioABefore, "\(label): extra audio save on A")
            XCTAssertEqual(savesBAfter, savesBBefore, "\(label): extra save on B")
            XCTAssertEqual(audioBAfter, audioBBefore, "\(label): extra audio save on B")
        }
    }

    // MARK: - Upload Guard: Missing Source Audio Defers Upload Without Overwriting Server

    func testMissingLocalAudioDefersUploadWithoutOverwritingServerAudio() async throws {
        let macA = try await makeMac("guard-a")
        let macB = try await makeMac("guard-b")
        defer {
            Task {
                try? await macA.close()
                try? await macB.close()
            }
        }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = makeService(for: macA, transport: transportA)
        let serviceB = makeService(for: macB, transport: transportB)

        let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
        await serviceA.setEnabled(true); await serviceA.waitForIdle()
        await serviceB.setEnabled(true); await serviceB.waitForIdle()

        // Snapshot good server audio refs.
        let goodRefs = try XCTUnwrap(try macA.db.syncMeeting(noteID)?.audioRefs)
        XCTAssertEqual(goodRefs.count, 2)

        // Simulate missing local WAV & packed files on Mac A while its row is queued for `.audioPending`.
        try await macA.store.disk.db.write { db in
            try db.execute(sql: "DELETE FROM packedAudio WHERE meeting=?", arguments: [recID.uuidString])
        }
        for ch in [Channel.mic, .remote] {
            try? FileManager.default.removeItem(at: macA.store.disk.folder(recID, ch))
            try? FileManager.default.removeItem(at: macA.store.disk.packedFile(recID, ch))
        }
        // Clear audioRefs locally and force `.audioPending` so audio upload path executes against missing files.
        try await macA.db.writer.write { db in
            try db.execute(
                sql: "UPDATE syncMeetings SET stage = 'audioPending', audioRefs = '[]' WHERE noteID = ?",
                arguments: [noteID.uuidString]
            )
        }

        let audioSavesBefore = await transportA.saveAudioCalls.count
        await serviceA.syncNow(); await serviceA.waitForIdle()
        let audioSavesAfter = await transportA.saveAudioCalls.count
        XCTAssertEqual(audioSavesAfter, audioSavesBefore, "Must never upload silence when source audio files are missing")

        // Good audio on server and Mac B remains completely intact.
        await serviceB.syncNow(); await serviceB.waitForIdle()
        try await assertAudioTones(
            in: macB.store, recordingID: recID, expectedDurationUS: 4 * sec,
            expectedMicFreqs: [200.0, 350.0, 500.0, 650.0],
            expectedRemoteFreqs: [280.0, 420.0, 580.0, 740.0],
            context: "server-guard macB"
        )
    }

    // MARK: - Tabular Audit: Peer Audio Edit vs Every Local Unsent Edit Kind

    func testPeerAudioEditAgainstLocalUnsentEditsTablePreservesTonesAndConverges() async throws {
        enum LocalEditKind: String, CaseIterable {
            case speakerRename
            case transcriptLineAndRejection
            case noteBody
            case manualTitle
            case localDeletion
            case secondTrim
            case split
            case undoSplit
        }

        for kind in LocalEditKind.allCases {
            let macA = try await makeMac("matrix-\(kind.rawValue)-a")
            let macB = try await makeMac("matrix-\(kind.rawValue)-b")
            defer {
                Task {
                    try? await macA.close()
                    try? await macB.close()
                }
            }

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let serviceA = makeService(for: macA, transport: transportA)
            let serviceB = makeService(for: macB, transport: transportB)

            let (recID, noteID, keyA) = try await recordFourSecondMeeting(in: macA)
            await serviceA.setEnabled(true); await serviceA.waitForIdle()
            await serviceB.setEnabled(true); await serviceB.waitForIdle()

            let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
            let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
            defer { taskA.cancel(); taskB.cancel() }

            // Setup precondition for `undoSplit` and `transcriptLineAndRejection`.
            if kind == .undoSplit {
                _ = try await controllerA.editRecording(recID, .split(at: 2 * sec), editedAt: 1000, writer: "mac-a")
                await serviceA.syncNow(); await serviceA.waitForIdle()
                await serviceB.syncNow(); await serviceB.waitForIdle()
            } else if kind == .transcriptLineAndRejection {
                try await macA.store.disk.db.write { db in
                    try db.execute(
                        sql: "INSERT OR IGNORE INTO voiceNames(run, voice, externalID) VALUES (?, 2, 'ext-lookalike')",
                        arguments: [keyA.runID.uuidString]
                    )
                }
                _ = try await macA.db.markSyncMeetingDirty(noteID, includeReceived: true)
                await serviceA.syncNow(); await serviceA.waitForIdle()
                await serviceB.syncNow(); await serviceB.waitForIdle()
            }

            // Apply local unsent edit on Mac A (origin with WAVs) while offline.
            switch kind {
            case .speakerRename:
                let p = try macA.db.createSpeaker(named: "Дмитрий Сидоров")
                try await macA.store.assign(.new(p.displayName), to: .group(1), in: keyA,
                                            externalID: p.id.uuidString, editedAt: 1500, writer: "mac-a")
                try await refreshTranscript(in: macA, recordingID: recID)
                _ = try await macA.db.markSyncMeetingDirty(noteID, includeReceived: true)
            case .transcriptLineAndRejection:
                let p = try macA.db.createSpeaker(named: "Елена Карпова")
                let reviewA = try await macA.store.review(keyA)
                let turn = try XCTUnwrap(reviewA.meeting.turns.first { $0.text.contains("восток") })
                try await macA.store.assign(.new(p.displayName), to: .turn(turn.id), in: keyA,
                                            externalID: p.id.uuidString, editedAt: 1500, writer: "mac-a")
                try await macA.store.rejectVoiceName("ext-lookalike", for: 2, in: keyA,
                                                     editedAt: 1550, writer: "mac-a")
                try await refreshTranscript(in: macA, recordingID: recID)
                _ = try await macA.db.markSyncMeetingDirty(noteID, includeReceived: true)
            case .noteBody:
                try macA.db.notesModel.setBody("Локальная заметка на Mac A", for: noteID)
            case .manualTitle:
                try macA.db.rename(noteID, to: "Свой заголовок встречи")
            case .localDeletion:
                let plaudID = RecordingNote.prefix + recID.uuidString
                try await macA.db.writer.write { db in
                    try db.execute(sql: "INSERT OR IGNORE INTO deletedPlaudIDs(id, plaudID) VALUES (?, ?)",
                                   arguments: [noteID.uuidString, plaudID])
                    try db.execute(sql: "DELETE FROM notes WHERE id = ?", arguments: [noteID.uuidString])
                }
            case .secondTrim:
                _ = try await controllerA.editRecording(recID, .trim(.before, at: 1 * sec), editedAt: 1500, writer: "mac-a")
            case .split:
                _ = try await controllerA.editRecording(recID, .split(at: 2 * sec), editedAt: 1500, writer: "mac-a")
            case .undoSplit:
                _ = try await controllerA.editRecording(recID, .undoSplit, editedAt: 3000, writer: "mac-a")
            }

            // Apply peer audio edit on Mac B and sync FIRST.
            let peerTrim: MeetingRecording.RecordingEdit = (kind == .undoSplit)
                ? .trim(.after, at: 1 * sec)   // 1s trim on M1 (editedAt=2000 < undoSplit 3000)
                : .trim(.after, at: 3 * sec)   // 3s trim on 4s meeting (editedAt=2000 wins over 1500)
            _ = try await controllerB.editRecording(recID, peerTrim, editedAt: 2000, writer: "mac-b")
            await serviceB.syncNow(); await serviceB.waitForIdle()

            // Mac A syncs, then Mac B syncs.
            await serviceA.syncNow(); await serviceA.waitForIdle()
            await serviceB.syncNow(); await serviceB.waitForIdle()

            // Verify expected tones, text/metadata, and zero resurrection/duplication.
            switch kind {
            case .localDeletion:
                XCTAssertFalse(try allNoteIDs(in: macA).contains(noteID), "localDeletion: resurrected on A")
                try await assertAudioTones(
                    in: macB.store, recordingID: recID, expectedDurationUS: 3 * sec,
                    expectedMicFreqs: [200.0, 350.0, 500.0],
                    expectedRemoteFreqs: [280.0, 420.0, 580.0],
                    context: "matrix localDeletion macB"
                )
            case .undoSplit:
                XCTAssertEqual(try allNoteIDs(in: macA), Set([noteID]), "matrix undoSplit: extra meeting on A")
                XCTAssertEqual(try allNoteIDs(in: macB), Set([noteID]), "matrix undoSplit: extra meeting on B")
                try await assertAudioTones(
                    in: macA.store, recordingID: recID, expectedDurationUS: 4 * sec,
                    expectedMicFreqs: [200.0, 350.0, 500.0, 650.0],
                    expectedRemoteFreqs: [280.0, 420.0, 580.0, 740.0],
                    context: "matrix undoSplit macA"
                )
                try await assertAudioTones(
                    in: macB.store, recordingID: recID, expectedDurationUS: 4 * sec,
                    expectedMicFreqs: [200.0, 350.0, 500.0, 650.0],
                    expectedRemoteFreqs: [280.0, 420.0, 580.0, 740.0],
                    context: "matrix undoSplit macB"
                )
            default:
                XCTAssertEqual(try allNoteIDs(in: macA), Set([noteID]), "matrix \(kind.rawValue): wrong notes on A")
                XCTAssertEqual(try allNoteIDs(in: macB), Set([noteID]), "matrix \(kind.rawValue): wrong notes on B")
                try await assertAudioTones(
                    in: macA.store, recordingID: recID, expectedDurationUS: 3 * sec,
                    expectedMicFreqs: [200.0, 350.0, 500.0],
                    expectedRemoteFreqs: [280.0, 420.0, 580.0],
                    context: "matrix \(kind.rawValue) macA"
                )
                try await assertAudioTones(
                    in: macB.store, recordingID: recID, expectedDurationUS: 3 * sec,
                    expectedMicFreqs: [200.0, 350.0, 500.0],
                    expectedRemoteFreqs: [280.0, 420.0, 580.0],
                    context: "matrix \(kind.rawValue) macB"
                )
                let noteA = try XCTUnwrap(try macA.db.note(noteID))
                let noteB = try XCTUnwrap(try macB.db.note(noteID))
                XCTAssertEqual(noteA.transcript, noteB.transcript, "matrix \(kind.rawValue): transcript diverged")
                switch kind {
                case .speakerRename:
                    XCTAssertTrue(noteA.transcript.contains("Дмитрий Сидоров"))
                    XCTAssertTrue(noteB.transcript.contains("Дмитрий Сидоров"))
                case .transcriptLineAndRejection:
                    XCTAssertTrue(noteA.transcript.contains("Елена Карпова"))
                    XCTAssertTrue(noteB.transcript.contains("Елена Карпова"))
                case .noteBody:
                    let bodyA = try await macA.db.writer.read { db in
                        try String.fetchOne(db, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [noteID.uuidString])
                    }
                    XCTAssertEqual(bodyA, "Локальная заметка на Mac A")
                case .manualTitle:
                    XCTAssertEqual(noteA.title, "Свой заголовок встречи")
                    XCTAssertEqual(noteB.title, "Свой заголовок встречи")
                case .secondTrim, .split, .localDeletion, .undoSplit:
                    break
                }
            }

            // Idempotency check: extra sync pass sends ZERO saves or audio uploads.
            let savesABefore = await transportA.saveCalls.count
            let audioABefore = await transportA.saveAudioCalls.count
            let savesBBefore = await transportB.saveCalls.count
            let audioBBefore = await transportB.saveAudioCalls.count
            await serviceA.syncNow(); await serviceA.waitForIdle()
            await serviceB.syncNow(); await serviceB.waitForIdle()
            let savesAAfter = await transportA.saveCalls.count
            let audioAAfter = await transportA.saveAudioCalls.count
            let savesBAfter = await transportB.saveCalls.count
            let audioBAfter = await transportB.saveAudioCalls.count
            XCTAssertEqual(savesAAfter, savesABefore, "matrix \(kind.rawValue): extra save on A")
            XCTAssertEqual(audioAAfter, audioABefore, "matrix \(kind.rawValue): extra audio save on A")
            XCTAssertEqual(savesBAfter, savesBBefore, "matrix \(kind.rawValue): extra save on B")
            XCTAssertEqual(audioBAfter, audioBBefore, "matrix \(kind.rawValue): extra audio save on B")
        }
    }

    // MARK: - Launch Reconciliation & Queue Passes Perform Zero WAV Disk Reads

    func testLaunchReconciliationAndQueuePassPerformZeroWAVReadsOnSyncedMeetings() async throws {
        let macA = try await makeMac("r1-zero-wav-a")
        defer { Task { try? await macA.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let serviceA = makeService(for: macA, transport: transportA, receivedEdits: true)

        // Create and sync 3 own meetings with original WAVs remaining on disk.
        var noteIDs: [UUID] = []
        for idx in 0..<3 {
            let started = Date(timeIntervalSince1970: 1_798_538_400 + Double(idx * 3600))
            let (_, noteID, _) = try await recordFourSecondMeeting(in: macA, startedAt: started)
            noteIDs.append(noteID)
        }
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        for noteID in noteIDs {
            XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .synced)
        }
        await serviceA.setEnabled(false)

        // Simulate app relaunch with a fresh CloudSyncService + reset fetch token so launch reconciliation
        // inspects every synced meeting (reconcileOwnAudioStageIfNeeded / meetingNeedsAudioSync / queue passes).
        let transportA2 = FakeCloudTransport(server: server, clientID: "mac-a")
        let serviceA2 = makeService(for: macA, transport: transportA2, receivedEdits: true)

        let tracker = PartFile.beginWAVReadTracking(under: macA.dir)
        await serviceA2.setEnabled(true)
        await serviceA2.waitForIdle()
        await serviceA2.syncNow()
        await serviceA2.waitForIdle()
        let wavReads = PartFile.endWAVReadTracking(tracker)

        XCTAssertEqual(wavReads, 0, "Launch reconciliation and queue passes must never read WAV files for already-synced verified meetings")
        for noteID in noteIDs {
            XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .synced)
        }
        let extraSaves = await transportA2.saveCalls.count
        let extraAudioSaves = await transportA2.saveAudioCalls.count
        XCTAssertEqual(extraSaves, 0)
        XCTAssertEqual(extraAudioSaves, 0)
    }

    // MARK: - Own Recording with Quarantined or Deleted Single WAV Packs with Honest Gap & Backoff Grows

    func testOwnMeetingWithQuarantinedOrDeletedSingleWAVUploadsWithHonestGapAndProtectsGoodServerCopy() async throws {
        enum LossMode: String, CaseIterable {
            case quarantined
            case deleted
        }

        for receivedEdits in [false, true] {
            for mode in LossMode.allCases {
                let tag = "r2-\(mode.rawValue)-edits\(receivedEdits)"
                let macA = try await makeMac("\(tag)-a")
                let macB = try await makeMac("\(tag)-b")
                defer {
                    Task {
                        try? await macA.close()
                        try? await macB.close()
                    }
                }

                let server = FakeCloudServer()
                let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
                let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
                let serviceA = makeService(for: macA, transport: transportA, receivedEdits: receivedEdits)
                let serviceB = makeService(for: macB, transport: transportB, receivedEdits: receivedEdits)

                let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
                let rec = try await macA.store.recording(recID)
                let remoteTrack = try XCTUnwrap(rec.tracks.first { $0.channel == .remote })
                let victimPart = remoteTrack.parts[1] // second [1s..2s]

                switch mode {
                case .quarantined:
                    // Corrupt part 1, then read it so MeetingStore marks it unreadable and moves it to Quarantine.
                    try Data("broken-wav".utf8).write(to: victimPart.file, options: .atomic)
                    _ = try await macA.store.samples(recID, channel: .remote, range: Span(0, 4 * sec)!)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: victimPart.file.path), "\(tag): expected victim moved to Quarantine")
                case .deleted:
                    // Delete part 1 directly on disk before first upload.
                    try FileManager.default.removeItem(at: victimPart.file)
                }

                // Upload own meeting from Mac A to Mac B: must succeed with honest unreadable gap (not wedge forever).
                await serviceA.setEnabled(true); await serviceA.waitForIdle()
                XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .synced, "\(tag): upload must complete")
                let packedRemoteA = try await macA.store.packedAudio(for: recID, channel: .remote)
                XCTAssertEqual(packedRemoteA?.state, .ready, "\(tag): packed remote must be ready")
                if mode == .deleted {
                    XCTAssertEqual(packedRemoteA?.keepOriginal, true, "\(tag): keepOriginal must be true for deleted WAV")
                    XCTAssertTrue(packedRemoteA?.unreadableParts.contains(victimPart.number) == true, "\(tag): unreadable part must be recorded")
                }

                await serviceB.setEnabled(true); await serviceB.waitForIdle()
                let recB = try await macB.store.recording(recID)
                let remoteTrackB = try XCTUnwrap(recB.tracks.first { $0.channel == .remote })
                XCTAssertTrue(remoteTrackB.audioGaps.contains(where: { $0.reason == .unreadable }), "\(tag): unreadable gap must propagate to Mac B")

                // Surviving parts (0, 2, 3) carry their real tones on Mac B; victim part 1 is silent gap.
                let pcmB = try await renderAudio(macB.store, recordingID: recID, channel: .remote, durationUS: 4 * sec)
                let candidates = [280.0, 420.0, 580.0, 740.0]
                for (seg, expectedFreq) in [(0, 280.0), (2, 580.0), (3, 740.0)] {
                    let slice = Array(pcmB[(seg * PCMClock.rate + 2_400)..<((seg + 1) * PCMClock.rate - 2_400)])
                    XCTAssertGreaterThan(rms(slice), 3_000, "\(tag): surviving seg \(seg) silent")
                    XCTAssertEqual(dominantFrequency(in: slice, candidates: candidates), expectedFreq, "\(tag): wrong tone seg \(seg)")
                }
            }
        }

        // Good server copy of the same timeline must NOT be degraded when a local WAV is later lost on Mac A.
        let macA = try await makeMac("r2-no-degrade-a")
        let macB = try await makeMac("r2-no-degrade-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = makeService(for: macA, transport: transportA, receivedEdits: true)
        let serviceB = makeService(for: macB, transport: transportB, receivedEdits: true)

        let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
        await serviceA.setEnabled(true); await serviceA.waitForIdle()
        await serviceB.setEnabled(true); await serviceB.waitForIdle()

        // Drop local packedAudio and delete 1 WAV on Mac A while server already has the healthy 4-part audio.
        let rec = try await macA.store.recording(recID)
        let victim = try XCTUnwrap(rec.tracks.first { $0.channel == .remote }?.parts[1])
        try FileManager.default.removeItem(at: victim.file)
        try await macA.store.disk.db.write { db in
            try db.execute(sql: "DELETE FROM packedAudio WHERE meeting = ? AND channel = 'remote'", arguments: [recID.uuidString])
        }
        try? FileManager.default.removeItem(at: macA.store.disk.packedFile(recID, .remote))
        try await macA.db.writer.write { db in
            try db.execute(sql: "UPDATE syncMeetings SET stage = 'audioPending' WHERE noteID = ?", arguments: [noteID.uuidString])
        }

        let audioSavesBefore = await transportA.saveAudioCalls.count
        await serviceA.syncNow(); await serviceA.waitForIdle()
        let audioSavesAfter = await transportA.saveAudioCalls.count
        XCTAssertEqual(audioSavesAfter, audioSavesBefore, "Must not overwrite healthy server copy with degraded audio")
        await serviceB.syncNow(); await serviceB.waitForIdle()
        try await assertAudioTones(
            in: macB.store, recordingID: recID, expectedDurationUS: 4 * sec,
            expectedMicFreqs: [200.0, 350.0, 500.0, 650.0],
            expectedRemoteFreqs: [280.0, 420.0, 580.0, 740.0],
            context: "r2-no-degrade macB"
        )
    }

    func testDeferredMissingAudioUsesExponentialBackoffAndDoesNotBlockHealthyMeetings() async throws {
        let macA = try await makeMac("r2-backoff-a")
        defer { Task { try? await macA.close() } }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        let recordedDelays = OSAllocatedUnfairLock(initialState: [Int]())

        let serviceA = VerifiedSyncService(
            raw: CloudSyncService(
                database: macA.db,
                recordingStore: { macA.store },
                transportFactory: { transportA },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0,
                retryBaseSeconds: 5.0,
                retryMaxSeconds: 300.0,
                receivedMeetingEditsEnabled: true,
                now: { clock.withLock { $0 } },
                sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
                log: { event in
                    if event.kind == .retryScheduled, let d = event.retryDelaySeconds {
                        recordedDelays.withLock { $0.append(d) }
                    }
                }
            ),
            server: server
        )

        // Meeting 1 (newer): remove all WAVs before first upload so audio packing defers.
        let (recBad, noteBad, _) = try await recordFourSecondMeeting(
            in: macA, startedAt: Date(timeIntervalSince1970: 1_798_542_000)
        )
        for ch in [Channel.mic, .remote] {
            try? FileManager.default.removeItem(at: macA.store.disk.folder(recBad, ch))
        }
        // Meeting 2 (older): completely healthy, must still upload despite meeting 1 failing.
        let (_, noteGood, _) = try await recordFourSecondMeeting(
            in: macA, startedAt: Date(timeIntervalSince1970: 1_798_538_400)
        )

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(noteGood)?.stage, .synced, "Healthy meeting must upload despite another meeting deferring")
        XCTAssertEqual(try macA.db.syncMeeting(noteBad)?.stage, .audioPending)

        // Trigger two more passes past each retry deadline and verify backoff strictly grows (5 -> 10 -> 20, not 5 -> 5 -> 5).
        for step in 0..<2 {
            clock.withLock { $0 = $0.addingTimeInterval(Double(60 * (step + 1))) }
            await serviceA.syncNow()
            await serviceA.waitForIdle()
        }
        let delays = recordedDelays.withLock { $0 }
        XCTAssertGreaterThanOrEqual(delays.count, 3, "Expected at least 3 scheduled retry delays, got \(delays)")
        XCTAssertGreaterThan(delays[1], delays[0], "Backoff must grow on 2nd failure: \(delays)")
        XCTAssertGreaterThan(delays[2], delays[1], "Backoff must grow on 3rd failure: \(delays)")
        await serviceA.setEnabled(false)
    }

    // MARK: - Transient Failure in Late Split-Child Speaker Transfer Retries Without Losing Names

    func testTransientBusyErrorDuringRetiredSplitSpeakerTransferRetriesCleanlyInBothOrders() async throws {
        for aSyncsFirst in [true, false] {
            let label = aSyncsFirst ? "r3-a-first" : "r3-b-first"
            let macA = try await makeMac("\(label)-a")
            let macB = try await makeMac("\(label)-b")
            defer {
                Task {
                    try? await macA.close()
                    try? await macB.close()
                }
            }

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
            let serviceA = VerifiedSyncService(
                raw: CloudSyncService(
                    database: macA.db,
                    recordingStore: { macA.store },
                    transportFactory: { transportA },
                    pollInterval: .seconds(3600),
                    editCoalesceSeconds: 0,
                    receivedMeetingEditsEnabled: true,
                    now: { clock.withLock { $0 } },
                    sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
                ),
                server: server
            )
            let serviceB = VerifiedSyncService(
                raw: CloudSyncService(
                    database: macB.db,
                    recordingStore: { macB.store },
                    transportFactory: { transportB },
                    pollInterval: .seconds(3600),
                    editCoalesceSeconds: 0,
                    receivedMeetingEditsEnabled: true,
                    now: { clock.withLock { $0 } },
                    sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
                ),
                server: server
            )

            let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
            await serviceA.setEnabled(true); await serviceA.waitForIdle()
            await serviceB.setEnabled(true); await serviceB.waitForIdle()

            let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
            defer { taskA.cancel() }
            let secondRecID = try await controllerA.editRecording(recID, .split(at: 2 * sec), editedAt: 1000, writer: "mac-a")
            let secondNoteID = RecordingNote.id(secondRecID)
            await serviceA.syncNow(); await serviceA.waitForIdle()
            await serviceB.syncNow(); await serviceB.waitForIdle()

            // Offline: Mac B renames Speaker 2 in M2; Mac A undoes split.
            let personB = try macB.db.createSpeaker(named: "Ирина Второва")
            let keyM2B = try await macB.store.analysisRun(for: secondRecID).key
            try await macB.store.assign(.new(personB.displayName), to: .group(2), in: keyM2B,
                                        externalID: personB.id.uuidString, editedAt: 1800, writer: "mac-b")
            try await refreshTranscript(in: macB, recordingID: secondRecID)
            _ = try await macB.db.markSyncMeetingDirty(secondNoteID, includeReceived: true)
            _ = try await controllerA.editRecording(recID, .undoSplit, editedAt: 2000, writer: "mac-a")

            let busyJournalID = UUID().uuidString
            func insertBusyJournal(in store: MeetingStore, source: UUID) async throws {
                try await store.disk.db.write { db in
                    try db.execute(sql: """
                        INSERT INTO splitJournal(id, source, target, cutUS, outcome, files, state)
                        VALUES (?, ?, ?, 0, 'saved', X'', 'prepared')
                        """, arguments: [busyJournalID, source.uuidString, UUID().uuidString])
                }
            }
            func clearBusyJournal(in store: MeetingStore) async throws {
                try await store.disk.db.write { db in
                    try db.execute(sql: "DELETE FROM splitJournal WHERE id = ?", arguments: [busyJournalID])
                }
            }

            if aSyncsFirst {
                // A publishes merged M1 + M2 tombstone.
                await serviceA.syncNow(); await serviceA.waitForIdle()
                // Inject transient `busy` on M2 on Mac B during the first sync attempt!
                try await insertBusyJournal(in: macB.store, source: secondRecID)
                await serviceB.syncNow(); await serviceB.waitForIdle()
                // M2 MUST NOT be deleted yet while speaker transfer failed transiently!
                XCTAssertTrue(try allNoteIDs(in: macB).contains(secondNoteID), "\(label): M2 deleted despite transient busy failure")
                // Clear transient busy, advance clock past retry backoff, and retry.
                try await clearBusyJournal(in: macB.store)
                clock.withLock { $0 = $0.addingTimeInterval(60) }
                await serviceB.syncNow(); await serviceB.waitForIdle()
                await serviceA.syncNow(); await serviceA.waitForIdle()
            } else {
                // B publishes M2 rename first.
                await serviceB.syncNow(); await serviceB.waitForIdle()
                // Inject transient `busy` on M1 on Mac A during the first sync attempt!
                try await insertBusyJournal(in: macA.store, source: recID)
                await serviceA.syncNow(); await serviceA.waitForIdle()
                // M2 tombstone MUST NOT have been finalized/advanced on Mac A while absorption failed transiently!
                let syncA2AfterBusy = try XCTUnwrap(try macA.db.syncMeeting(secondNoteID))
                XCTAssertEqual(syncA2AfterBusy.stage, .pending, "\(label): tombstone finalized despite transient busy failure")
                // Clear transient busy, advance clock past retry backoff, and retry.
                try await clearBusyJournal(in: macA.store)
                clock.withLock { $0 = $0.addingTimeInterval(60) }
                await serviceA.syncNow(); await serviceA.waitForIdle()
                await serviceB.syncNow(); await serviceB.waitForIdle()
            }

            // After retry: speaker name is preserved on merged M1 on BOTH Macs, M2 is gone, no extra uploads.
            XCTAssertEqual(try allNoteIDs(in: macA), Set([noteID]), "\(label): M2 present on A")
            XCTAssertEqual(try allNoteIDs(in: macB), Set([noteID]), "\(label): M2 present on B")
            let noteA = try XCTUnwrap(try macA.db.note(noteID))
            let noteB = try XCTUnwrap(try macB.db.note(noteID))
            XCTAssertTrue(noteA.transcript.contains("Ирина Второва"), "\(label): speaker lost on A")
            XCTAssertTrue(noteB.transcript.contains("Ирина Второва"), "\(label): speaker lost on B")
            XCTAssertEqual(noteA.transcript, noteB.transcript, "\(label): transcript diverged")

            let savesABefore = await transportA.saveCalls.count
            let savesBBefore = await transportB.saveCalls.count
            await serviceA.syncNow(); await serviceA.waitForIdle()
            await serviceB.syncNow(); await serviceB.waitForIdle()
            let savesAAfter = await transportA.saveCalls.count
            let savesBAfter = await transportB.saveCalls.count
            XCTAssertEqual(savesAAfter, savesABefore, "\(label): extra save on A")
            XCTAssertEqual(savesBAfter, savesBBefore, "\(label): extra save on B")
        }

        // Permanent payload error (corrupted late child packet) must NOT stall tombstone retirement forever.
        let macA = try await makeMac("r3-perm-a")
        defer { Task { try? await macA.close() } }
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let serviceA = makeService(for: macA, transport: transportA)
        let (recID, _, _) = try await recordFourSecondMeeting(in: macA)
        await serviceA.setEnabled(true); await serviceA.waitForIdle()
        let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
        defer { taskA.cancel() }
        let secondRecID = try await controllerA.editRecording(recID, .split(at: 2 * sec), editedAt: 1000, writer: "mac-a")
        let secondNoteID = RecordingNote.id(secondRecID)
        await serviceA.syncNow(); await serviceA.waitForIdle()
        _ = try await controllerA.editRecording(recID, .undoSplit, editedAt: 2000, writer: "mac-a")

        // Inject a permanently corrupted late M2 record (bad checksum) from peer B onto server.
        let badMeta = SyncMeetingMetadata(
            noteID: secondNoteID,
            format: SyncMeetingFormat.current,
            minReader: SyncMeetingFormat.receivedEditMinReader,
            revision: 3,
            writer: "mac-b",
            baseRevision: 2,
            baseWriter: "mac-a",
            deletedAt: nil,
            contentSHA256: String(repeating: "0", count: 64),
            audio: []
        )
        await server.put(CloudSyncIncomingRecord(
            recordName: secondNoteID.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName,
            metadata: badMeta,
            compressedContent: Data("corrupted-bytes".utf8),
            serverRecordArchive: nil
        ))

        await serviceA.syncNow(); await serviceA.waitForIdle()
        let syncA2 = try XCTUnwrap(try macA.db.syncMeeting(secondNoteID))
        XCTAssertEqual(syncA2.stage, .synced, "Permanent corrupt payload must not stall tombstone retirement")
        XCTAssertNotNil(syncA2.deletedAt)
        XCTAssertGreaterThan(syncA2.revision, 3)
    }

    // MARK: - Server Audio Reference Liveness & Verification Invariants

    func testReusedTimelineWithDistinctPackedHashPreservesAudioAcrossThreeMacsForSpeakerTitleAndNoteEdits() async throws {
        enum OriginEditKind: String, CaseIterable {
            case speakerRename
            case manualTitle
            case noteBody
        }
        enum SyncOrder: String, CaseIterable {
            case peerThenOrigin
            case originThenPeer
        }

        var tagCounter: UInt32 = 100
        for editKind in OriginEditKind.allCases {
            for order in SyncOrder.allCases {
                tagCounter += 1
                let label = "\(editKind.rawValue)/\(order.rawValue)"
                let macA = try await makeMac("reused-a-\(editKind.rawValue)-\(order.rawValue)")
                let macB = try await makeMac("reused-b-\(editKind.rawValue)-\(order.rawValue)")
                let macC = try await makeMac("reused-c-\(editKind.rawValue)-\(order.rawValue)")
                defer {
                    Task {
                        try? await macA.close()
                        try? await macB.close()
                        try? await macC.close()
                    }
                }

                let server = FakeCloudServer()
                let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
                let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
                let transportC = FakeCloudTransport(server: server, clientID: "mac-c")
                let serviceA = makeService(for: macA, transport: transportA)
                let serviceB = makeService(for: macB, transport: transportB)
                let serviceC = makeService(for: macC, transport: transportC)

                let (recID, noteID, keyA) = try await recordFourSecondMeeting(in: macA)
                await serviceA.setEnabled(true); await serviceA.waitForIdle()
                await serviceB.setEnabled(true); await serviceB.waitForIdle()

                // Origin Mac A makes an unsent metadata/speaker/note edit while holding original WAVs + verifiedAt != nil.
                switch editKind {
                case .speakerRename:
                    let person = try macA.db.createSpeaker(named: "Виктор Павлов")
                    try await macA.store.assign(.new(person.displayName), to: .group(2), in: keyA,
                                                externalID: person.id.uuidString, editedAt: 1500, writer: "mac-a")
                    try await refreshTranscript(in: macA, recordingID: recID)
                    _ = try await macA.db.markSyncMeetingDirty(noteID, includeReceived: true)
                case .manualTitle:
                    try macA.db.rename(noteID, to: "Итоги недели")
                case .noteBody:
                    try macA.db.notesModel.setBody("Заметка на исходном Mac", for: noteID)
                }

                let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
                defer { taskB.cancel() }

                switch order {
                case .peerThenOrigin:
                    // Mac B splits -> syncs (deletes A's original audio on server) -> undoes split ->
                    // deterministically produces a different `.m4a` SHA for the exact same 4s audio -> syncs.
                    _ = try await controllerB.editRecording(recID, .split(at: 2 * sec), editedAt: 2000, writer: "mac-b")
                    await serviceB.syncNow(); await serviceB.waitForIdle()
                    _ = try await controllerB.editRecording(recID, .undoSplit, editedAt: 3000, writer: "mac-b")
                    try await Self.mutatePackedAudioHashDeterministically(in: macB, recordingID: recID, tag: tagCounter)
                    await serviceB.syncNow(); await serviceB.waitForIdle()

                    // Now Mac A syncs, followed by Mac B and a brand-new Mac C.
                    await serviceA.syncNow(); await serviceA.waitForIdle()
                    await serviceB.syncNow(); await serviceB.waitForIdle()
                    await serviceC.setEnabled(true); await serviceC.waitForIdle()

                case .originThenPeer:
                    // Mac B splits and undoes split locally with distinct SHA before either Mac syncs.
                    _ = try await controllerB.editRecording(recID, .split(at: 2 * sec), editedAt: 2000, writer: "mac-b")
                    // Sync A first so A's edit publishes onto server, then B syncs its split+undoSplit.
                    await serviceA.syncNow(); await serviceA.waitForIdle()
                    await serviceB.syncNow(); await serviceB.waitForIdle()
                    _ = try await controllerB.editRecording(recID, .undoSplit, editedAt: 3000, writer: "mac-b")
                    try await Self.mutatePackedAudioHashDeterministically(in: macB, recordingID: recID, tag: tagCounter)
                    await serviceB.syncNow(); await serviceB.waitForIdle()

                    // Now A syncs, B syncs, and brand-new Mac C joins and downloads audio.
                    await serviceA.syncNow(); await serviceA.waitForIdle()
                    await serviceB.syncNow(); await serviceB.waitForIdle()
                    await serviceC.setEnabled(true); await serviceC.waitForIdle()
                }

                // Every Mac (A, B, C) must have playable 4s audio with exact per-second tones and A's edit intact.
                for (macName, rig) in [("A", macA), ("B", macB), ("C", macC)] {
                    XCTAssertEqual(try allNoteIDs(in: rig), Set([noteID]), "\(label) Mac \(macName): unexpected notes")
                    try await assertAudioTones(
                        in: rig.store,
                        recordingID: recID,
                        expectedDurationUS: 4 * sec,
                        expectedMicFreqs: [200.0, 350.0, 500.0, 650.0],
                        expectedRemoteFreqs: [280.0, 420.0, 580.0, 740.0],
                        context: "\(label) Mac \(macName)"
                    )
                    let note = try XCTUnwrap(try rig.db.note(noteID))
                    switch editKind {
                    case .speakerRename:
                        XCTAssertTrue(note.transcript.contains("Виктор Павлов"), "\(label) Mac \(macName): speaker lost")
                    case .manualTitle:
                        XCTAssertEqual(note.title, "Итоги недели", "\(label) Mac \(macName): title lost")
                    case .noteBody:
                        let body = try await rig.db.writer.read { db in
                            try String.fetchOne(db, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [noteID.uuidString])
                        }
                        if macName == "A" {
                            XCTAssertEqual(body, "Заметка на исходном Mac", "\(label) Mac A: note body lost")
                        }
                    }
                }

                // Idempotency: repeated sync passes on A, B, C perform zero saves and zero audio uploads (no ping-pong).
                let aSaves = await transportA.saveCalls.count
                let aAudio = await transportA.saveAudioCalls.count
                let bSaves = await transportB.saveCalls.count
                let bAudio = await transportB.saveAudioCalls.count
                let cSaves = await transportC.saveCalls.count
                let cAudio = await transportC.saveAudioCalls.count

                await serviceA.syncNow(); await serviceA.waitForIdle()
                await serviceB.syncNow(); await serviceB.waitForIdle()
                await serviceC.syncNow(); await serviceC.waitForIdle()
                await serviceA.syncNow(); await serviceA.waitForIdle()

                let aSavesAfter = await transportA.saveCalls.count
                let aAudioAfter = await transportA.saveAudioCalls.count
                let bSavesAfter = await transportB.saveCalls.count
                let bAudioAfter = await transportB.saveAudioCalls.count
                let cSavesAfter = await transportC.saveCalls.count
                let cAudioAfter = await transportC.saveAudioCalls.count

                XCTAssertEqual(aSavesAfter, aSaves, "\(label): ping-pong save on A")
                XCTAssertEqual(aAudioAfter, aAudio, "\(label): ping-pong audio save on A")
                XCTAssertEqual(bSavesAfter, bSaves, "\(label): ping-pong save on B")
                XCTAssertEqual(bAudioAfter, bAudio, "\(label): ping-pong audio save on B")
                XCTAssertEqual(cSavesAfter, cSaves, "\(label): ping-pong save on C")
                XCTAssertEqual(cAudioAfter, cAudio, "\(label): ping-pong audio save on C")
            }
        }
    }

    func testDistinctPackedAudioHashAcrossSplitTrimRestoreAndConsecutivePeerEditsConvergesAcrossThreeMacs() async throws {
        enum PeerScenario: String, CaseIterable {
            case splitWithoutUndo
            case trimAndRestore
            case twoConsecutiveTrims
        }

        var tagCounter: UInt32 = 200
        for scenario in PeerScenario.allCases {
            tagCounter += 1
            let label = scenario.rawValue
            let macA = try await makeMac("scen-a-\(label)")
            let macB = try await makeMac("scen-b-\(label)")
            let macC = try await makeMac("scen-c-\(label)")
            defer {
                Task {
                    try? await macA.close()
                    try? await macB.close()
                    try? await macC.close()
                }
            }

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let transportC = FakeCloudTransport(server: server, clientID: "mac-c")
            let serviceA = makeService(for: macA, transport: transportA)
            let serviceB = makeService(for: macB, transport: transportB)
            let serviceC = makeService(for: macC, transport: transportC)

            let (recID, noteID, keyA) = try await recordFourSecondMeeting(in: macA)
            await serviceA.setEnabled(true); await serviceA.waitForIdle()
            await serviceB.setEnabled(true); await serviceB.waitForIdle()

            // Unsent speaker rename on origin Mac A.
            let person = try macA.db.createSpeaker(named: "Анна Морозова")
            try await macA.store.assign(.new(person.displayName), to: .group(1), in: keyA,
                                        externalID: person.id.uuidString, editedAt: 1500, writer: "mac-a")
            try await refreshTranscript(in: macA, recordingID: recID)
            _ = try await macA.db.markSyncMeetingDirty(noteID, includeReceived: true)

            let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
            defer { taskB.cancel() }

            var secondRecID: UUID?
            switch scenario {
            case .splitWithoutUndo:
                let child = try await controllerB.editRecording(recID, .split(at: 2 * sec), editedAt: 2000, writer: "mac-b")
                secondRecID = child
                try await Self.mutatePackedAudioHashDeterministically(in: macB, recordingID: recID, tag: tagCounter)
                try await Self.mutatePackedAudioHashDeterministically(in: macB, recordingID: child, tag: tagCounter + 50)
                await serviceB.syncNow(); await serviceB.waitForIdle()

            case .trimAndRestore:
                let pieceID = try await controllerB.editRecording(recID, .trim(.before, at: 1 * sec), editedAt: 2000, writer: "mac-b")
                await serviceB.syncNow(); await serviceB.waitForIdle()
                _ = try await controllerB.editRecording(recID, .restore(pieceID), editedAt: 3000, writer: "mac-b")
                try await Self.mutatePackedAudioHashDeterministically(in: macB, recordingID: recID, tag: tagCounter)
                await serviceB.syncNow(); await serviceB.waitForIdle()

            case .twoConsecutiveTrims:
                _ = try await controllerB.editRecording(recID, .trim(.before, at: 1 * sec), editedAt: 2000, writer: "mac-b")
                await serviceB.syncNow(); await serviceB.waitForIdle()
                _ = try await controllerB.editRecording(recID, .trim(.after, at: 2 * sec), editedAt: 3000, writer: "mac-b")
                try await Self.mutatePackedAudioHashDeterministically(in: macB, recordingID: recID, tag: tagCounter)
                await serviceB.syncNow(); await serviceB.waitForIdle()
            }

            // Origin Mac A syncs, then Mac B syncs, then new Mac C joins.
            await serviceA.syncNow(); await serviceA.waitForIdle()
            await serviceB.syncNow(); await serviceB.waitForIdle()
            await serviceC.setEnabled(true); await serviceC.waitForIdle()

            for (macName, rig) in [("A", macA), ("B", macB), ("C", macC)] {
                switch scenario {
                case .splitWithoutUndo:
                    let childID = try XCTUnwrap(secondRecID)
                    let childNoteID = RecordingNote.id(childID)
                    XCTAssertEqual(try allNoteIDs(in: rig), Set([noteID, childNoteID]), "\(label) Mac \(macName)")
                    try await assertAudioTones(
                        in: rig.store, recordingID: recID, expectedDurationUS: 2 * sec,
                        expectedMicFreqs: [200.0, 350.0], expectedRemoteFreqs: [280.0, 420.0],
                        context: "\(label) part1 Mac \(macName)"
                    )
                    try await assertAudioTones(
                        in: rig.store, recordingID: childID, expectedDurationUS: 2 * sec,
                        expectedMicFreqs: [500.0, 650.0], expectedRemoteFreqs: [580.0, 740.0],
                        context: "\(label) part2 Mac \(macName)"
                    )
                case .trimAndRestore:
                    XCTAssertEqual(try allNoteIDs(in: rig), Set([noteID]), "\(label) Mac \(macName)")
                    try await assertAudioTones(
                        in: rig.store, recordingID: recID, expectedDurationUS: 4 * sec,
                        expectedMicFreqs: [200.0, 350.0, 500.0, 650.0],
                        expectedRemoteFreqs: [280.0, 420.0, 580.0, 740.0],
                        context: "\(label) Mac \(macName)"
                    )
                case .twoConsecutiveTrims:
                    XCTAssertEqual(try allNoteIDs(in: rig), Set([noteID]), "\(label) Mac \(macName)")
                    try await assertAudioTones(
                        in: rig.store, recordingID: recID, expectedDurationUS: 2 * sec,
                        expectedMicFreqs: [350.0, 500.0], expectedRemoteFreqs: [420.0, 580.0],
                        context: "\(label) Mac \(macName)"
                    )
                }
                let note = try XCTUnwrap(try rig.db.note(noteID))
                XCTAssertTrue(note.transcript.contains("Анна Морозова"), "\(label) Mac \(macName): speaker lost")
            }

            // Idempotency: zero extra saves or audio uploads across all three Macs.
            let aSaves = await transportA.saveCalls.count
            let aAudio = await transportA.saveAudioCalls.count
            let bSaves = await transportB.saveCalls.count
            let bAudio = await transportB.saveAudioCalls.count
            let cSaves = await transportC.saveCalls.count
            let cAudio = await transportC.saveAudioCalls.count

            await serviceA.syncNow(); await serviceA.waitForIdle()
            await serviceB.syncNow(); await serviceB.waitForIdle()
            await serviceC.syncNow(); await serviceC.waitForIdle()

            let aSavesAfter = await transportA.saveCalls.count
            let aAudioAfter = await transportA.saveAudioCalls.count
            let bSavesAfter = await transportB.saveCalls.count
            let bAudioAfter = await transportB.saveAudioCalls.count
            let cSavesAfter = await transportC.saveCalls.count
            let cAudioAfter = await transportC.saveAudioCalls.count

            XCTAssertEqual(aSavesAfter, aSaves, "\(label): extra save on A")
            XCTAssertEqual(aAudioAfter, aAudio, "\(label): extra audio save on A")
            XCTAssertEqual(bSavesAfter, bSaves, "\(label): extra save on B")
            XCTAssertEqual(bAudioAfter, bAudio, "\(label): extra audio save on B")
            XCTAssertEqual(cSavesAfter, cSaves, "\(label): extra save on C")
            XCTAssertEqual(cAudioAfter, cAudio, "\(label): extra audio save on C")
        }
    }

    func testSaveConflictWhenPeerReplacedServerAudioReuploadsUnverifiedTrackInsteadOfPublishingDanglingRef() async throws {
        let macA = try await makeMac("conflict-audio-a")
        let macB = try await makeMac("conflict-audio-b")
        let macC = try await makeMac("conflict-audio-c")
        defer {
            Task {
                try? await macA.close()
                try? await macB.close()
                try? await macC.close()
            }
        }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let transportC = FakeCloudTransport(server: server, clientID: "mac-c")
        let serviceA = makeService(for: macA, transport: transportA)
        let serviceB = makeService(for: macB, transport: transportB)
        let serviceC = makeService(for: macC, transport: transportC)

        let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
        await serviceA.setEnabled(true); await serviceA.waitForIdle()
        await serviceB.setEnabled(true); await serviceB.waitForIdle()

        // Capture Mac A's initial mic audio ref (verifiedAt != nil and currently on server rev 2).
        let rev2Refs = try XCTUnwrap(try macA.db.syncMeeting(noteID)?.audioRefs)
        let micRefRev2 = try XCTUnwrap(rev2Refs.first(where: { $0.channel == "mic" }))

        // Change ONLY Mac A's remote packed audio hash so A's packAndVerifyAudioTracks skips uploading mic
        // (because mic is still in A's known rev 2 server refs with verifiedAt != nil) and uploads ONLY remote.
        try await Self.mutatePackedAudioHashDeterministically(in: macA, recordingID: recID, channels: [.remote], tag: 301)
        try await macA.db.updateSyncMeetingStage(noteID, stage: .audioPending)

        // Prepare Mac B's concurrent replacement (split + undoSplit with distinct SHA and EARLIER editedAt = 1000
        // so Mac A's timeline remains active when conflict merges, while B replaces and deletes micRefRev2 on server!).
        let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
        defer { taskB.cancel() }

        let hookFired = OSAllocatedUnfairLock(initialState: false)
        let splitPoint = 2 * sec
        let rawServiceB = serviceB.raw
        await transportA.setSaveMeetingHook { outgoing in
            guard outgoing.metadata.noteID == noteID,
                  outgoing.metadata.audio.contains(where: { $0.recordName == micRefRev2.recordName }) else {
                return
            }
            let shouldFire = hookFired.withLock { fired -> Bool in
                if fired { return false }
                fired = true
                return true
            }
            guard shouldFire else { return }

            // Right as Mac A attempts to publish rev 3 relying on micRefRev2 without re-uploading it,
            // Mac B splits, syncs (deleting micRefRev2 from server), undoes split with distinct SHA, and syncs!
            _ = try await controllerB.editRecording(recID, .split(at: splitPoint), editedAt: 1000, writer: "mac-b")
            await rawServiceB.syncNow()
            await rawServiceB.waitForIdle()
            _ = try await controllerB.editRecording(recID, .undoSplit, editedAt: 1200, writer: "mac-b")
            try await CloudSyncTrimSplitTests.mutatePackedAudioHashDeterministically(in: macB, recordingID: recID, tag: 302)
            await rawServiceB.syncNow()
            await rawServiceB.waitForIdle()

            // Confirm micRefRev2 is now GONE from server, and queue the live server record as A's save conflict.
            let gone = await server.getAudio(recordName: micRefRev2.recordName)
            XCTAssertNil(gone, "Test setup: Mac B must have deleted Mac A's original mic audio from server")
            let latestServerRecord = await server.fetch(since: 0).records.first(where: {
                $0.recordType == CloudSyncSchema.meetingRecordType && $0.metadata?.noteID == noteID
            })
            if let latestServerRecord {
                await transportA.queueSaveConflict(latestServerRecord)
            }
        }

        // Mac A runs sync: hits conflict, MUST notice micRefRev2 is no longer on server and was NOT uploaded in this pass,
        // re-upload & readback-verify micRefRev2 before publishing, and NEVER leave a dangling ref on server!
        await serviceA.syncNow(); await serviceA.waitForIdle()
        XCTAssertTrue(hookFired.withLock { $0 }, "Conflict hook must have fired during A's save")
        await transportA.setSaveMeetingHook(nil)

        // Mac B and fresh Mac C sync and must download complete 4s audio with exact per-second tones.
        await serviceB.syncNow(); await serviceB.waitForIdle()
        await serviceC.setEnabled(true); await serviceC.waitForIdle()

        for (macName, rig) in [("A", macA), ("B", macB), ("C", macC)] {
            try await assertAudioTones(
                in: rig.store, recordingID: recID, expectedDurationUS: 4 * sec,
                expectedMicFreqs: [200.0, 350.0, 500.0, 650.0],
                expectedRemoteFreqs: [280.0, 420.0, 580.0, 740.0],
                context: "save-conflict Mac \(macName)"
            )
        }

        // Idempotency check.
        let aSaves = await transportA.saveCalls.count
        let aAudio = await transportA.saveAudioCalls.count
        let bSaves = await transportB.saveCalls.count
        let bAudio = await transportB.saveAudioCalls.count
        await serviceA.syncNow(); await serviceA.waitForIdle()
        await serviceB.syncNow(); await serviceB.waitForIdle()
        let aSavesAfter = await transportA.saveCalls.count
        let aAudioAfter = await transportA.saveAudioCalls.count
        let bSavesAfter = await transportB.saveCalls.count
        let bAudioAfter = await transportB.saveAudioCalls.count
        XCTAssertEqual(aSavesAfter, aSaves)
        XCTAssertEqual(aAudioAfter, aAudio)
        XCTAssertEqual(bSavesAfter, bSaves)
        XCTAssertEqual(bAudioAfter, bAudio)
    }

    func testStaleQueuedAudioDeletionAndEvictedArchivePreserveReReferencedAudio() async throws {
        // Part 1: Cross-Mac stale deletion queue must NOT delete an audio record re-referenced by another Mac,
        // even when the Mac with the stale deletion triggers a non-fetch local change or experiences a fetch failure.
        do {
            let macA = try await makeMac("stale-del-a")
            let macB = try await makeMac("stale-del-b")
            let macC = try await makeMac("stale-del-c")
            defer {
                Task {
                    try? await macA.close()
                    try? await macB.close()
                    try? await macC.close()
                }
            }

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let transportC = FakeCloudTransport(server: server, clientID: "mac-c")
            let clockB = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
            let serviceA = makeService(for: macA, transport: transportA)
            let serviceB = VerifiedSyncService(
                raw: CloudSyncService(
                    database: macB.db,
                    recordingStore: { macB.store },
                    transportFactory: { transportB },
                    pollInterval: .seconds(3600),
                    editCoalesceSeconds: 0,
                    receivedMeetingEditsEnabled: true,
                    now: { clockB.withLock { $0 } },
                    sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
                ),
                server: server
            )
            let serviceC = makeService(for: macC, transport: transportC)

            let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
            await serviceA.setEnabled(true); await serviceA.waitForIdle()
            await serviceB.setEnabled(true); await serviceB.waitForIdle()

            let originalRefs = try XCTUnwrap(try macA.db.syncMeeting(noteID)?.audioRefs)
            let originalNames = Set(originalRefs.map(\.recordName))
            XCTAssertEqual(originalNames.count, 2)

            // Mac B trims M1 (editedAt = 1000) and publishes rev 3, but its audio deletion fails transiently
            // so Mac A's original audio names stay queued in Mac B's `syncAudioDeletions`.
            let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
            defer { taskB.cancel() }
            let netErr = CloudSyncTransportError(domain: "ck", code: 4, category: .networkTransient)
            await transportB.queueDeleteAudioErrors([netErr])
            _ = try await controllerB.editRecording(recID, .trim(.before, at: 1 * sec), editedAt: 1000, writer: "mac-b")
            await serviceB.syncNow(); await serviceB.waitForIdle()

            let queuedOnB = Set(try await macB.db.pendingAudioDeletions())
            XCTAssertEqual(queuedOnB, originalNames, "Failed deletions must stay queued on Mac B")
            clockB.withLock { $0 = $0.addingTimeInterval(600) }

            // Meanwhile Mac A wins with a later edit (trim+restore) and re-publishes a meeting revision
            // whose live audio names are also queued for deletion on Mac B.
            let (controllerA, taskA) = try await makeController(for: macA, receivedEdits: true)
            defer { taskA.cancel() }
            let pA = try await controllerA.editRecording(recID, .trim(.before, at: 1 * sec), editedAt: 2000, writer: "mac-a")
            _ = try await controllerA.editRecording(recID, .restore(pA), editedAt: 3000, writer: "mac-a")
            await serviceA.syncNow(); await serviceA.waitForIdle()

            let serverRefsAfterA = try XCTUnwrap(try macA.db.syncMeeting(noteID)?.audioRefs)
            let liveNames = Set(serverRefsAfterA.map(\.recordName))
            for name in liveNames {
                try await macB.db.saveSyncMeeting(
                    try XCTUnwrap(try macB.db.syncMeeting(noteID)),
                    enqueueAudioDeletions: [name]
                )
            }

            // 1a. Mac B experiences a transient fetch failure: MUST NOT run deletions on stale state!
            await transportB.queueFetchErrors([netErr])
            await serviceB.syncNow(); await serviceB.waitForIdle()
            for name in liveNames {
                let stored = await server.getAudio(recordName: name)
                XCTAssertNotNil(stored, "Failed fetch on B must not delete live server audio \(name)")
            }

            // Advance past retry backoff so the next pass actually runs.
            clockB.withLock { $0 = $0.addingTimeInterval(600) }

            // 1b. Mac B triggers a non-fetch local change (`localMeetingsChanged`): MUST NOT delete live server audio!
            await serviceB.localMeetingsChanged()
            await serviceB.waitForIdle()
            for name in liveNames {
                let stored = await server.getAudio(recordName: name)
                XCTAssertNotNil(stored, "Non-fetch localChange on B must not delete live server audio \(name)")
            }

            // 1c. Normal sync on B and fresh Mac C downloads complete 4s audio with exact tones.
            clockB.withLock { $0 = $0.addingTimeInterval(600) }
            await serviceB.syncNow(); await serviceB.waitForIdle()
            await serviceC.setEnabled(true); await serviceC.waitForIdle()
            let remainingB = try await macB.db.pendingAudioDeletions()
            XCTAssertTrue(remainingB.isEmpty, "Re-referenced deletions must be cleared")

            for (macName, rig) in [("A", macA), ("B", macB), ("C", macC)] {
                try await assertAudioTones(
                    in: rig.store, recordingID: recID, expectedDurationUS: 4 * sec,
                    expectedMicFreqs: [200.0, 350.0, 500.0, 650.0],
                    expectedRemoteFreqs: [280.0, 420.0, 580.0, 740.0],
                    context: "stale-del Mac \(macName)"
                )
            }
        }

        // Part 2: Archive meeting with evicted `.m4a` (`state == .remote`, `verifiedAt != nil`) must NEVER skip
        // uploading if the server audio was replaced/deleted by another Mac.
        do {
            let macA = try await makeMac("evicted-arch-a")
            let macB = try await makeMac("evicted-arch-b")
            let macC = try await makeMac("evicted-arch-c")
            defer {
                Task {
                    try? await macA.close()
                    try? await macB.close()
                    try? await macC.close()
                }
            }

            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let transportC = FakeCloudTransport(server: server, clientID: "mac-c")
            let serviceA = makeService(for: macA, transport: transportA)
            let serviceB = makeService(for: macB, transport: transportB)
            let serviceC = makeService(for: macC, transport: transportC)

            let (recID, noteID, keyA) = try await recordFourSecondMeeting(in: macA)
            // Mark meeting as archive-origin by removing pre-enqueued `syncMeetings` row before enabling sync.
            try await macA.db.writer.write { db in
                try db.execute(sql: "DELETE FROM syncMeetings WHERE noteID = ?", arguments: [noteID.uuidString])
            }
            await serviceA.setEnabled(true); await serviceA.waitForIdle()
            let archPackedAOpt = try await macA.store.packedAudio(for: recID, channel: .mic)
            let archPackedA = try XCTUnwrap(archPackedAOpt)
            XCTAssertEqual(archPackedA.state, .remote, "Archive meeting must evict local .m4a after upload")
            XCTAssertNotNil(archPackedA.verifiedAt)

            await serviceB.setEnabled(true); await serviceB.waitForIdle()

            // Mac B splits -> syncs (deleting A's archived audio) -> undoes split with distinct SHA -> syncs.
            let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
            defer { taskB.cancel() }
            _ = try await controllerB.editRecording(recID, .split(at: 2 * sec), editedAt: 2000, writer: "mac-b")
            await serviceB.syncNow(); await serviceB.waitForIdle()
            _ = try await controllerB.editRecording(recID, .undoSplit, editedAt: 3000, writer: "mac-b")
            try await Self.mutatePackedAudioHashDeterministically(in: macB, recordingID: recID, tag: 401)
            await serviceB.syncNow(); await serviceB.waitForIdle()

            // Meanwhile Mac A edits a speaker name on its archived meeting (still holding WAVs + evicted packedAudio).
            let person = try macA.db.createSpeaker(named: "Олег Никитин")
            try await macA.store.assign(.new(person.displayName), to: .group(2), in: keyA,
                                        externalID: person.id.uuidString, editedAt: 3500, writer: "mac-a")
            try await refreshTranscript(in: macA, recordingID: recID)
            _ = try await macA.db.markSyncMeetingDirty(noteID, includeReceived: true)

            await serviceA.syncNow(); await serviceA.waitForIdle()
            await serviceB.syncNow(); await serviceB.waitForIdle()
            await serviceC.setEnabled(true); await serviceC.waitForIdle()

            for (macName, rig) in [("A", macA), ("B", macB), ("C", macC)] {
                try await assertAudioTones(
                    in: rig.store, recordingID: recID, expectedDurationUS: 4 * sec,
                    expectedMicFreqs: [200.0, 350.0, 500.0, 650.0],
                    expectedRemoteFreqs: [280.0, 420.0, 580.0, 740.0],
                    context: "evicted-archive Mac \(macName)"
                )
            }
        }
    }

    func testPeerTrimmedOwnArchiveMeetingDoesNotEvictAndRedownloadOnRepeatedPasses() async throws {
        let macA = try await makeMac("peer-trim-arch-a")
        let macB = try await makeMac("peer-trim-arch-b")
        defer {
            Task {
                try? await macA.close()
                try? await macB.close()
            }
        }

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = makeService(for: macA, transport: transportA, receivedEdits: true)
        let serviceB = makeService(for: macB, transport: transportB, receivedEdits: true)

        let (recID, noteID, _) = try await recordFourSecondMeeting(in: macA)
        // Migrate as an archive meeting on Mac A (no pre-existing syncMeetings row).
        try await macA.db.writer.write { db in
            try db.execute(sql: "DELETE FROM syncMeetings WHERE noteID = ?", arguments: [noteID.uuidString])
        }
        await serviceA.setEnabled(true); await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.archive, true)
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .synced)
        let initialPackedA = try await macA.store.packedAudio(for: recID, channel: .mic)
        XCTAssertEqual(initialPackedA?.state, .remote)

        // Mac B receives the archived meeting, trims `.before` 1s, and syncs.
        await serviceB.setEnabled(true); await serviceB.waitForIdle()
        let (controllerB, taskB) = try await makeController(for: macB, receivedEdits: true)
        defer { taskB.cancel() }
        _ = try await controllerB.editRecording(recID, .trim(.before, at: 1 * sec), editedAt: 2000, writer: "mac-b")
        await serviceB.syncNow(); await serviceB.waitForIdle()

        // Mac A fetches Mac B's trim, removes stale WAVs, and downloads Mac B's trimmed m4a.
        await serviceA.syncNow(); await serviceA.waitForIdle()

        // Archive sweep must NOT evict the downloaded m4a now that original WAVs are gone.
        for ch in [Channel.mic, .remote] {
            let packedA = try await macA.store.packedAudio(for: recID, channel: ch)
            XCTAssertEqual(packedA?.state, .ready, "Peer-trimmed own archive must keep local .m4a for \(ch.rawValue)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(packedA?.file.path)))
        }
        try await assertAudioTones(
            in: macA.store,
            recordingID: recID,
            expectedDurationUS: 3 * sec,
            expectedMicFreqs: [350.0, 500.0, 650.0],
            expectedRemoteFreqs: [420.0, 580.0, 740.0],
            context: "peer-trimmed own archive on A"
        )

        // Repeated unchanged passes AND fresh startup must perform zero audio downloads or uploads.
        let fetchesBefore = await transportA.fetchAudioCalls.count
        let audioSavesBefore = await transportA.saveAudioCalls.count
        let savesBefore = await transportA.saveCalls.count
        for _ in 0..<3 {
            await serviceA.syncNow()
            await serviceA.waitForIdle()
        }
        let fetchesAfterPasses = await transportA.fetchAudioCalls.count
        let audioSavesAfterPasses = await transportA.saveAudioCalls.count
        let savesAfterPasses = await transportA.saveCalls.count
        XCTAssertEqual(fetchesAfterPasses, fetchesBefore, "Repeated unchanged passes must not re-download own archive audio")
        XCTAssertEqual(audioSavesAfterPasses, audioSavesBefore, "Repeated unchanged passes must not re-upload audio")
        XCTAssertEqual(savesAfterPasses, savesBefore, "Repeated unchanged passes must not re-save meeting")

        await serviceA.setEnabled(false)
        let transportA2 = FakeCloudTransport(server: server, clientID: "mac-a-restart")
        await transportA2.seedCursorToLatest()
        let serviceA2 = makeService(for: macA, transport: transportA2, receivedEdits: true)
        await serviceA2.setEnabled(true, trigger: .startup)
        await serviceA2.raw.recordingBecameReady(noteID: noteID)
        await serviceA2.waitForIdle()
        let fetchesOnRestart = await transportA2.fetchAudioCalls.count
        let audioSavesOnRestart = await transportA2.saveAudioCalls.count
        let savesOnRestart = await transportA2.saveCalls.count
        XCTAssertEqual(fetchesOnRestart, 0, "Fresh startup must not evict or re-download peer-trimmed archive audio")
        XCTAssertEqual(audioSavesOnRestart, 0)
        XCTAssertEqual(savesOnRestart, 0)
        for ch in [Channel.mic, .remote] {
            let packedAfterRestart = try await macA.store.packedAudio(for: recID, channel: ch)
            XCTAssertEqual(packedAfterRestart?.state, .ready)
        }
        await serviceA2.setEnabled(false)
        await serviceB.setEnabled(false)
    }
}
