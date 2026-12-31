import Foundation
import GRDB
import os
import XCTest
import WhisprCore
@testable import WhisprAnalysis
@testable import WhisprMeetings
@testable import MeetKit

@MainActor final class VoiceNamingMeetTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let sec: Int64 = 1_000_000
    private let levels: [Int16] = [2_000, 6_000, 10_000]

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func waitFor(_ check: () async throws -> Bool) async throws {
        for _ in 0..<400 {
            if try await check() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        let ok = try await check()
        XCTAssertTrue(ok)
    }

    private func makeEmbedder(calls: OSAllocatedUnfairLock<Int> = .init(initialState: 0)) -> @Sendable ([Int16]) throws -> [Float]? {
        let levels = self.levels
        return { samples in
            calls.withLock { $0 += 1 }
            guard !samples.isEmpty else { return nil }
            let mean = samples.reduce(0) { $0 + abs(Int($1)) } / samples.count
            let index = levels.indices.min { abs(Int(levels[$0]) - mean) < abs(Int(levels[$1]) - mean) }!
            var vector = [Float](repeating: 0, count: levels.count)
            vector[index] = 1
            return VoiceMatching.normalized(vector)
        }
    }

    private struct VoicePart {
        let voice: Int
        let startUS: Int64
        let endUS: Int64
        let level: Int16
        let text: String
    }

    private func recordClosed(_ store: MeetingStore, parts: [VoicePart], durationUS: Int64) async throws -> UUID {
        let totalFrames = Int(durationUS * 3 / 125)
        var remote = [Int16](repeating: 0, count: totalFrames)
        for part in parts {
            let lo = Int(part.startUS * 3 / 125)
            let hi = min(totalFrames, Int(part.endUS * 3 / 125))
            for frame in lo..<hi { remote[frame] = frame.isMultiple(of: 2) ? part.level : -part.level }
        }
        let mic = [Int16](repeating: 40, count: totalFrames)
        let writer = try await store.createRecording()
        var frame = 0
        while frame < totalFrames {
            let count = min(24_000, totalFrames - frame)
            let startUS = Int64(frame) * 125 / 3
            _ = try await writer.accept(Array(mic[frame..<frame + count]), channel: .mic, startUS: startUS)
            _ = try await writer.accept(Array(remote[frame..<frame + count]), channel: .remote, startUS: startUS)
            frame += count
        }
        _ = try await writer.close(endUS: durationUS)
        return writer.id
    }

    private func makeController(db: MeetDatabase, voiceNamingEnabled: Bool) -> MeetingRecording {
        let models = SpeechModels(
            inspect: { [] },
            prepare: { _ in },
            voiceNamingEnabled: voiceNamingEnabled,
            voiceModelReady: { true },
            prepareVoiceModel: {}
        )
        let settings = RecordingSettings(
            root: root,
            preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: models,
            voiceNamingEnabled: voiceNamingEnabled
        )
        return MeetingRecording(database: db, settings: settings)
    }

    private func transcriptText(_ mcp: MeetMCPServer, recordingID: UUID) throws -> String {
        let result = try mcp.call("get_transcript", ["meeting": RecordingNote.id(recordingID).uuidString])
        return result["text"] as? String ?? ""
    }

    func testMeetDevShowsSameVoiceNameInScreenSearchMCPAndHandlesRenameDeleteAndEdits() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let embed = makeEmbedder()
        let aglaya = try db.createSpeaker(named: "Аглая Тестовая")
        let boris = try db.createSpeaker(named: "Борис Тестовый")

        // Pre-existing completed meeting before voice naming (stays unchanged).
        let oldParts = [VoicePart(voice: 1, startUS: 0, endUS: 15 * sec, level: levels[0], text: "Старая встреча")]
        let oldID = try await recordClosed(store, parts: oldParts, durationUS: 16 * sec)
        let oldQueue = ProcessingQueue(
            store: store,
            transcribe: { track, _ in (track.channel == .mic ? [] : [TimedWord(text: "Старая встреча", span: Span(0, 15 * self.sec)!)], 0) },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 15 * self.sec)!)] },
            embedVoice: embed,
            voiceNamingEnabled: false
        )
        try await oldQueue.process(meeting: oldID)

        // Meeting 1: Aglaya speaks 20s and owner signs Voice 1 to Aglaya.
        let m1Parts = [VoicePart(voice: 1, startUS: 0, endUS: 20 * sec, level: levels[0], text: "Первое знакомство")]
        let m1ID = try await recordClosed(store, parts: m1Parts, durationUS: 21 * sec)
        let m1Queue = ProcessingQueue(
            store: store,
            transcribe: { track, _ in (track.channel == .mic ? [] : [TimedWord(text: "Первое знакомство", span: Span(0, 20 * self.sec)!)], 0) },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 20 * self.sec)!)] },
            embedVoice: embed,
            voiceNamingEnabled: true
        )
        try await m1Queue.process(meeting: m1ID)
        let m1Key = try await store.analysisRun(for: m1ID).key
        try await store.assign(.new(aglaya.displayName), to: .group(1), in: m1Key, externalID: aglaya.id.uuidString)

        // Meeting 2: queued for Meet Dev controller to process automatically!
        // Voice 1 = Aglaya (20s + 16s so we can split/trim), Voice 2 = stranger (15s).
        let m2Parts = [
            VoicePart(voice: 1, startUS: 0, endUS: 18 * sec, level: levels[0], text: "Начало доклада"),
            VoicePart(voice: 2, startUS: 20 * sec, endUS: 35 * sec, level: levels[1], text: "Вопрос гостя"),
            VoicePart(voice: 1, startUS: 37 * sec, endUS: 53 * sec, level: levels[0], text: "Финал доклада"),
        ]
        let m2ID = try await recordClosed(store, parts: m2Parts, durationUS: 55 * sec)
        let m2Words = m2Parts.map { TimedWord(text: $0.text, span: Span($0.startUS, $0.endUS)!) }
        let m2Activities = m2Parts.map { Activity(group: $0.voice, span: Span($0.startUS, $0.endUS)!) }
        let devQueue = ProcessingQueue(
            store: store,
            transcribe: { track, _ in (track.channel == .mic ? [] : m2Words, 0) },
            diarize: { _, _, _ in m2Activities },
            embedVoice: embed,
            voiceNamingEnabled: true
        )

        let controller = makeController(db: db, voiceNamingEnabled: true)
        let runTask = Task { await controller.run(store: store, queue: devQueue) }
        defer { runTask.cancel() }

        let mcp = MeetMCPServer(database: db, now: { Date() }, timeZone: .gmt)
        // Wait until Meeting 2 becomes ready in Meet.
        try await waitFor {
            guard let note = try db.note(RecordingNote.id(m2ID)) else { return false }
            return note.transcriptStatus == .ready
        }

        // 1) Screen, Search, and MCP all show the exact same voice name from first ready appearance.
        let screen = try await controller.transcript(for: m2ID)
        XCTAssertEqual(screen.lines.map(\.name), ["Аглая Тестовая", "Speaker 2", "Аглая Тестовая"])
        XCTAssertEqual(screen.talks.map(\.name), ["Аглая Тестовая", "Speaker 2"])
        XCTAssertFalse(screen.review.canUndo)
        XCTAssertTrue(screen.review.groupNames.isEmpty)
        let mcpText = try transcriptText(mcp, recordingID: m2ID)
        XCTAssertTrue(mcpText.contains("Аглая Тестовая"))
        XCTAssertTrue(mcpText.contains("Speaker 2"))
        let searchHits = try db.search("Аглая Тестовая")
        XCTAssertTrue(searchHits.contains { $0.id == RecordingNote.id(m2ID) })

        // Pre-existing meeting remained unchanged (Speaker 1, no voice name).
        try await waitFor { try db.note(RecordingNote.id(oldID))?.transcriptStatus == .ready }
        let oldScreen = try await controller.transcript(for: oldID)
        XCTAssertEqual(oldScreen.lines.map(\.name), ["Speaker 1"])
        XCTAssertFalse(try transcriptText(mcp, recordingID: oldID).contains("Аглая"))

        // 2) Renaming Aglaya updates screen, search, and MCP even though Meeting 2 only has a voiceName.
        var rename = PersonChanges()
        rename.name = "Аглая Переименованная"
        _ = try db.updatePerson(aglaya.id, rename)
        try await waitFor {
            try self.transcriptText(mcp, recordingID: m2ID).contains("Аглая Переименованная")
        }
        let renamedScreen = try await controller.transcript(for: m2ID)
        XCTAssertEqual(renamedScreen.lines.map(\.name), ["Аглая Переименованная", "Speaker 2", "Аглая Переименованная"])
        XCTAssertTrue(try db.search("Аглая Переименованная").contains { $0.id == RecordingNote.id(m2ID) })

        // 3) Split, undo split (merge), trim, and restore preserve voice names across screen, search, and MCP.
        let secondID = try await controller.editRecording(m2ID, .split(at: 26 * sec))
        try await waitFor { try db.note(RecordingNote.id(secondID))?.transcriptStatus == .ready }
        let firstSplitNames = try await controller.transcript(for: m2ID).lines.map(\.name)
        let secondSplitNames = try await controller.transcript(for: secondID).lines.map(\.name)
        XCTAssertEqual(firstSplitNames, ["Аглая Переименованная", "Speaker 2"])
        XCTAssertEqual(secondSplitNames, ["Аглая Переименованная"])
        XCTAssertTrue(try transcriptText(mcp, recordingID: secondID).contains("Аглая Переименованная"))

        _ = try await controller.editRecording(secondID, .undoSplit)
        try await waitFor { try db.note(RecordingNote.id(secondID)) == nil }
        let mergedNames = try await controller.transcript(for: m2ID).lines.map(\.name)
        XCTAssertEqual(mergedNames, ["Аглая Переименованная", "Speaker 2", "Аглая Переименованная"])

        let pieceID = try await controller.editRecording(m2ID, .trim(.after, at: 36 * sec))
        let trimmedNames = try await controller.transcript(for: m2ID).lines.map(\.name)
        XCTAssertEqual(trimmedNames, ["Аглая Переименованная", "Speaker 2"])
        _ = try await controller.editRecording(m2ID, .restore(pieceID))
        let restoredNames = try await controller.transcript(for: m2ID).lines.map(\.name)
        XCTAssertEqual(restoredNames, ["Аглая Переименованная", "Speaker 2", "Аглая Переименованная"])

        // 4) Delete Meeting 1 so Aglaya has NO owner signatures anywhere, then delete Aglaya in Meet:
        // Meeting 2's voice name must be erased from engine, screen, search, and MCP.
        try await controller.delete(m1ID)
        try db.deletePerson(aglaya.id)
        try await waitFor {
            let text = try self.transcriptText(mcp, recordingID: m2ID)
            return !text.contains("Аглая") && text.contains("Speaker 1")
        }
        let afterDeleteScreen = try await controller.transcript(for: m2ID)
        XCTAssertEqual(afterDeleteScreen.lines.map(\.name), ["Speaker 1", "Speaker 2", "Speaker 1"])
        XCTAssertFalse(try db.search("Аглая Переименованная").contains { $0.id == RecordingNote.id(m2ID) })
        let m2KeyAfterDelete = try await store.analysisRun(for: m2ID).key
        let m2VoiceNamesAfterDelete = try await store.review(m2KeyAfterDelete).voiceNames
        XCTAssertTrue(m2VoiceNamesAfterDelete.isEmpty)

        // 5) Owner assigning Boris on Meeting 2 works cleanly after voice naming.
        try await controller.edit(.assign(boris.id, to: .group(1)), in: afterDeleteScreen)
        try await waitFor { try self.transcriptText(mcp, recordingID: m2ID).contains("Борис Тестовый") }

        runTask.cancel()
        await runTask.value
        try await store.close()
    }

    func testReleaseBuildNeverComputesOrDisplaysVoiceNamesOnScreenSearchOrMCP() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let embed = makeEmbedder(calls: calls)
        let aglaya = try db.createSpeaker(named: "Аглая Релизная")

        // Pre-populate Meeting 1 (signed) and Meeting 2 (already has a voiceName row in SQLite, e.g. from Dev).
        let m1Parts = [VoicePart(voice: 1, startUS: 0, endUS: 20 * sec, level: levels[0], text: "Обучение")]
        let m1ID = try await recordClosed(store, parts: m1Parts, durationUS: 21 * sec)
        let seedQueue = ProcessingQueue(
            store: store,
            transcribe: { track, _ in (track.channel == .mic ? [] : [TimedWord(text: "Обучение", span: Span(0, 20 * self.sec)!)], 0) },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 20 * self.sec)!)] },
            embedVoice: embed,
            voiceNamingEnabled: true
        )
        try await seedQueue.process(meeting: m1ID)
        try await store.assign(.new(aglaya.displayName), to: .group(1),
                               in: try await store.analysisRun(for: m1ID).key, externalID: aglaya.id.uuidString)

        let m2Parts = [VoicePart(voice: 1, startUS: 0, endUS: 20 * sec, level: levels[0], text: "Реплика с именем в базе")]
        let m2ID = try await recordClosed(store, parts: m2Parts, durationUS: 21 * sec)
        let seedQueue2 = ProcessingQueue(
            store: store,
            transcribe: { track, _ in (track.channel == .mic ? [] : [TimedWord(text: "Реплика с именем в базе", span: Span(0, 20 * self.sec)!)], 0) },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 20 * self.sec)!)] },
            embedVoice: embed,
            voiceNamingEnabled: true
        )
        try await seedQueue2.process(meeting: m2ID)
        let m2Key = try await store.analysisRun(for: m2ID).key
        let m2SeedVoiceNames = try await store.review(m2Key).voiceNames
        XCTAssertEqual(m2SeedVoiceNames, [1: aglaya.id.uuidString])

        // Meeting 3: queued for Release controller (`voiceNamingEnabled: false`).
        calls.withLock { $0 = 0 }
        let m3Parts = [VoicePart(voice: 1, startUS: 0, endUS: 20 * sec, level: levels[0], text: "Новая в релизе")]
        let m3ID = try await recordClosed(store, parts: m3Parts, durationUS: 21 * sec)
        let releaseQueue = ProcessingQueue(
            store: store,
            transcribe: { track, _ in (track.channel == .mic ? [] : [TimedWord(text: "Новая в релизе", span: Span(0, 20 * self.sec)!)], 0) },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 20 * self.sec)!)] },
            embedVoice: embed,
            voiceNamingEnabled: false
        )

        let controller = makeController(db: db, voiceNamingEnabled: false)
        let runTask = Task { await controller.run(store: store, queue: releaseQueue) }
        defer { runTask.cancel() }

        let mcp = MeetMCPServer(database: db, now: { Date() }, timeZone: .gmt)
        try await waitFor {
            try db.note(RecordingNote.id(m2ID))?.transcriptStatus == .ready
                && db.note(RecordingNote.id(m3ID))?.transcriptStatus == .ready
        }

        // Release mode ran zero voice embeddings and wrote zero voice names for Meeting 3.
        XCTAssertEqual(calls.withLock { $0 }, 0)
        let m3Key = try await store.analysisRun(for: m3ID).key
        let m3VoiceNames = try await store.review(m3Key).voiceNames
        XCTAssertTrue(m3VoiceNames.isEmpty)

        // Neither Meeting 2 (which already had a voiceNames row) nor Meeting 3 shows the voice name
        // on screen, in search, or in MCP responses!
        for id in [m2ID, m3ID] {
            let screen = try await controller.transcript(for: id)
            XCTAssertEqual(screen.lines.map(\.name), ["Speaker 1"])
            XCTAssertEqual(screen.talks.map(\.name), ["Speaker 1"])
            let mcpText = try transcriptText(mcp, recordingID: id)
            XCTAssertFalse(mcpText.contains("Аглая Релизная"))
            XCTAssertTrue(mcpText.contains("Speaker 1"))
            XCTAssertFalse(try db.search("Аглая Релизная").contains { $0.id == RecordingNote.id(id) })
        }

        runTask.cancel()
        await runTask.value
        try await store.close()
    }

    func testMeetDevNotAnnaSuppressesSimilarVoiceRecognizesRealPersonAndSupportsUndo() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let aglaya = try db.createSpeaker(named: "Аглая Тестовая")
        let levels = self.levels
        let vectors: [[Float]] = [
            VoiceMatching.normalized([1.0, 0.0, 0.0])!,
            VoiceMatching.normalized([0.78, 0.625, 0.0])!, // Similar to Aglaya (cos 0.78 >= 0.65)
            VoiceMatching.normalized([0.0, 0.0, 1.0])!,
        ]
        let embed: @Sendable ([Int16]) throws -> [Float]? = { samples in
            guard !samples.isEmpty else { return nil }
            let mean = samples.reduce(0) { $0 + abs(Int($1)) } / samples.count
            let index = levels.indices.min { abs(Int(levels[$0]) - mean) < abs(Int(levels[$1]) - mean) }!
            return vectors[index]
        }

        // Meeting 1: Real Aglaya speaks 20s and is signed by the owner.
        let m1Parts = [VoicePart(voice: 1, startUS: 0, endUS: 20 * sec, level: levels[0], text: "Знакомство")]
        let m1ID = try await recordClosed(store, parts: m1Parts, durationUS: 21 * sec)
        let m1Queue = ProcessingQueue(
            store: store,
            transcribe: { track, _ in (track.channel == .mic ? [] : [TimedWord(text: "Знакомство", span: Span(0, 20 * self.sec)!)], 0) },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 20 * self.sec)!)] },
            embedVoice: embed,
            voiceNamingEnabled: true
        )
        try await m1Queue.process(meeting: m1ID)
        try await store.assign(.new(aglaya.displayName), to: .group(1),
                               in: try await store.analysisRun(for: m1ID).key, externalID: aglaya.id.uuidString)

        // Meeting 2: Similar stranger (level 1) is queued and initially named Aglaya by voice.
        let m2Parts = [VoicePart(voice: 1, startUS: 0, endUS: 20 * sec, level: levels[1], text: "Первый звонок незнакомца")]
        let m2ID = try await recordClosed(store, parts: m2Parts, durationUS: 21 * sec)

        let wordsByMeeting = OSAllocatedUnfairLock<[UUID: [VoicePart]]>(initialState: [m2ID: m2Parts])
        let partsForTrack: @Sendable (AudioTrack) -> [VoicePart] = { track in
            guard let raw = track.parts.first?.file.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent,
                  let meetingID = UUID(uuidString: raw) else { return [] }
            return wordsByMeeting.withLock { map in map[meetingID] ?? [] }
        }
        let devQueue = ProcessingQueue(
            store: store,
            transcribe: { track, _ in
                guard track.channel == .remote else { return ([], 0) }
                let parts = partsForTrack(track)
                return (parts.map { TimedWord(text: $0.text, span: Span($0.startUS, $0.endUS)!) }, 0)
            },
            diarize: { track, _, _ in
                partsForTrack(track).map { Activity(group: $0.voice, span: Span($0.startUS, $0.endUS)!) }
            },
            embedVoice: embed,
            voiceNamingEnabled: true
        )

        let controller = makeController(db: db, voiceNamingEnabled: true)
        let runTask = Task { await controller.run(store: store, queue: devQueue) }
        defer { runTask.cancel() }

        let mcp = MeetMCPServer(database: db, now: { Date() }, timeZone: .gmt)
        try await waitFor { try db.note(RecordingNote.id(m2ID))?.transcriptStatus == .ready }

        // Meeting 2 initially shows Aglaya as a voice-named line (`voiceNamedPerson == aglaya.id`).
        let screen2 = try await controller.transcript(for: m2ID)
        XCTAssertEqual(screen2.lines.map(\.name), ["Аглая Тестовая"])
        XCTAssertEqual(screen2.lines.first?.voiceNamedPerson, aglaya.id)
        XCTAssertFalse(screen2.review.canUndo)

        // Owner presses "Not Аглая Тестовая": voice becomes Speaker 1 in screen, search, and MCP.
        try await controller.edit(.rejectVoice(1, aglaya.id), in: screen2)
        try await waitFor {
            let text = try self.transcriptText(mcp, recordingID: m2ID)
            return !text.contains("Аглая") && text.contains("Speaker 1")
        }
        let screen2Rejected = try await controller.transcript(for: m2ID)
        XCTAssertEqual(screen2Rejected.lines.map(\.name), ["Speaker 1"])
        XCTAssertNil(screen2Rejected.lines.first?.voiceNamedPerson)
        XCTAssertTrue(screen2Rejected.review.canUndo)
        XCTAssertFalse(try db.search("Аглая Тестовая").contains { $0.id == RecordingNote.id(m2ID) })

        // Meeting 3: Next meeting with the same similar stranger stays "Speaker 1".
        let m3Parts = [VoicePart(voice: 1, startUS: 0, endUS: 20 * sec, level: levels[1], text: "Второй звонок незнакомца")]
        let m3ID = try await recordClosed(store, parts: m3Parts, durationUS: 21 * sec)
        wordsByMeeting.withLock { $0[m3ID] = m3Parts }
        try await waitFor { try db.note(RecordingNote.id(m3ID))?.transcriptStatus == .ready }
        let screen3 = try await controller.transcript(for: m3ID)
        XCTAssertEqual(screen3.lines.map(\.name), ["Speaker 1"])
        XCTAssertTrue(try transcriptText(mcp, recordingID: m3ID).contains("Speaker 1"))

        // Meeting 4: Next meeting with real Aglaya is still recognized as "Аглая Тестовая".
        let m4Parts = [VoicePart(voice: 1, startUS: 0, endUS: 20 * sec, level: levels[0], text: "Настоящая Аглая")]
        let m4ID = try await recordClosed(store, parts: m4Parts, durationUS: 21 * sec)
        wordsByMeeting.withLock { $0[m4ID] = m4Parts }
        try await waitFor { try db.note(RecordingNote.id(m4ID))?.transcriptStatus == .ready }
        let screen4 = try await controller.transcript(for: m4ID)
        XCTAssertEqual(screen4.lines.map(\.name), ["Аглая Тестовая"])
        XCTAssertEqual(screen4.lines.first?.voiceNamedPerson, aglaya.id)
        XCTAssertTrue(try transcriptText(mcp, recordingID: m4ID).contains("Аглая Тестовая"))

        // Undoing "Not Аглая Тестовая" on Meeting 2 restores the voice name and erases the stranger's fingerprint.
        try await controller.edit(.undo, in: screen2Rejected)
        try await waitFor { try self.transcriptText(mcp, recordingID: m2ID).contains("Аглая Тестовая") }
        let screen2Restored = try await controller.transcript(for: m2ID)
        XCTAssertEqual(screen2Restored.lines.map(\.name), ["Аглая Тестовая"])
        XCTAssertEqual(screen2Restored.lines.first?.voiceNamedPerson, aglaya.id)
        XCTAssertFalse(screen2Restored.review.canUndo)
        let m2Key = try await store.analysisRun(for: m2ID).key
        let fps = try await store.storedVoiceFingerprints()
        XCTAssertFalse(fps.contains { $0.run == m2Key.runID })

        runTask.cancel()
        await runTask.value
        try await store.close()
    }
}
