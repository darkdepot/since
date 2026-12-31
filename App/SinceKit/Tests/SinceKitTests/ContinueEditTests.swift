import Foundation
import GRDB
import XCTest
import WhisprCore
@testable import WhisprMeetings
@testable import WhisprAnalysis
@testable import MeetKit

private actor ContinueCall: MeetingCapture {
    let writer: MeetingRecorder
    init(writer: MeetingRecorder) { self.writer = writer }
    func pause() {}
    func resume() {}
    func meter() -> RecordingMeter { .init(elapsedUS: 100_000, paused: false, level: 0.4) }
    func stop() async throws -> StoredRecording { try await writer.close(endUS: ContinueEditTests.captureUS) }
}

/// A recording continued with «Continue» keeps the time it did not record through a split,
/// a cut, a restore and an undo split; the window still shows the recording's own time.
@MainActor final class ContinueEditTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    /// Each fictional capture lasts 4 s with two microphone words 2 s apart, so every word is its own line:
    /// «Alpha», «Apple» first, then two more per «Continue».
    nonisolated static let captureUS: Int64 = 4_000_000
    nonisolated private static let words = [("Alpha", "Apple"), ("Bravo", "Banana"), ("Charlie", "Cherry")]

    struct Rig {
        let db: MeetDatabase
        let store: MeetingStore
        let controller: MeetingRecording
        let work: Task<Void, Never>
        let id: UUID
        let start: Date
        var card: UUID { RecordingNote.id(id) }
    }

    private func wait(_ check: () async throws -> Bool) async throws {
        for _ in 0..<500 {
            if try await check() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        let passed = try await check()
        XCTAssertTrue(passed, "Timeout waiting for state")
    }

    /// One recording, then a «Continue» after each of `gaps` seconds, joined and processed as in Meet.
    private func rig(gaps: [TimeInterval]) async throws -> Rig {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let settings = RecordingSettings(root: root, preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                                         models: SpeechModels(inspect: { [] }, prepare: { _ in }))
        let devices = RecordingDevices(microphones: [.init(id: 8, uid: "fixture", name: "Fixture")], outputs: [],
                                       microphoneAccess: .allowed, macAccess: 0)
        let controller = MeetingRecording(database: db, settings: settings, request: { devices }) { _, store, id in
            let writer = try await store.createRecording(id: id)
            for channel in [Channel.mic, .remote] {
                for second in 0..<Int64(4) {
                    _ = try await writer.accept(Array(repeating: channel == .mic ? 71 : 86, count: 24_000), channel: channel,
                                                startUS: second * 1_000_000)
                }
            }
            return ContinueCall(writer: writer)
        }
        let queue = ProcessingQueue(store: store, transcribe: { track, _ in
            guard track.channel == .mic else { return ([], 0) }
            // Each capture writes its 4 s as four parts; the words belong to the capture's first one.
            return (track.parts.filter { $0.startUS % Self.captureUS == 0 }.flatMap { part in
                let (first, second) = Self.words[Int(part.startUS / Self.captureUS)]
                return [TimedWord(text: first, span: Span(part.startUS, part.startUS + 100_000)!),
                        TimedWord(text: second, span: Span(part.startUS + 2_000_000, part.startUS + 2_100_000)!)]
            }, 0)
        }, diarize: { _, _, _ in [] })
        let work = Task { await controller.run(store: store, queue: queue) }
        try await wait { controller.canStart }
        let start = Date()
        let started = await controller.start(at: start, callApp: nil) { nil }
        let id = try XCTUnwrap(started, controller.problem ?? "no problem")
        await controller.stop()
        let card = RecordingNote.id(id)
        func processed(_ word: String) async throws -> Bool {
            guard let note = try db.note(card), note.transcriptStatus == .ready, note.transcript.contains(word),
                  !controller.busy else { return false }
            let complete = try await store.analysisRun(for: id).status == .complete
            let processing = try await store.recordingEditPosition(id).processing
            return complete && !processing
        }
        try await wait { try await processed(Self.words[0].1) }
        for (n, gap) in gaps.enumerated() {
            let next = await controller.start(at: Date().addingTimeInterval(gap), callApp: nil, continuing: id) { nil }
            XCTAssertNotNil(next)
            await controller.stop()
            try await wait { try await processed(Self.words[n + 1].1) }
        }
        try await wait {
            let pending = try await db.recordingContinuations()
            return pending.isEmpty && controller.joiningRecordings.isEmpty
        }
        return Rig(db: db, store: store, controller: controller, work: work, id: id, start: start)
    }

    private func finish(_ rig: Rig) async throws {
        rig.work.cancel()
        await rig.work.value
        try await rig.store.close()
    }

    private func gaps(_ rig: Rig, of recording: UUID? = nil) async throws -> [RecordingContinuation] {
        try await rig.db.recordingContinuations(completedFor: recording ?? rig.id)
    }

    private func date(_ rig: Rig, _ recording: UUID) throws -> Date {
        try XCTUnwrap(rig.db.note(RecordingNote.id(recording))?.date)
    }

    private func dividers(_ rig: Rig, _ recording: UUID) async throws -> [String: [String]] {
        let transcript = try await rig.controller.transcript(for: recording)
        var result = [String: [String]]()
        for (index, gaps) in transcript.gapsBeforeLine {
            let line = index < transcript.lines.count ? transcript.lines[index].turn.text : "end"
            result[line] = gaps.map(\.label)
        }
        return result
    }

    private func assertDate(_ actual: Date, _ expected: Date, file: StaticString = #filePath, line: UInt = #line) {
        // Meet stores card starts with millisecond precision.
        XCTAssertEqual(actual.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 0.002, file: file, line: line)
    }

    /// One voice's words on both sides of a pause can read as one line (a split part has no
    /// engine join to break it); the divider still stands before the first line holding words after the pause.
    func testPauseDividerStandsBeforeTheFirstLineAfterThePause() async throws {
        let key = ReviewKey(meetingID: UUID(), runID: UUID())
        func review(_ spans: [(Int64, Int64)]) throws -> MeetingReview {
            let turns = spans.enumerated().map { index, span in
                Turn(id: "remote-\(index * 3)", span: Span(span.0, span.1)!, speaker: .remote(7), text: "Line \(index)",
                     channel: .remote)
            }
            let meeting = try XCTUnwrap(Meeting(key: key, title: "Weekly Sync", people: [], turns: turns))
            return MeetingReview(meeting: meeting, groupNames: [:], authors: [:], finished: false, canUndo: false)
        }
        let pause = RecordingContinuation(id: UUID(), original: key.meetingID, offsetUS: 3_000_000, gapUS: 180_000_000)
        // Before and after the pause on separate lines: the divider sits between them, as before.
        let apart = try await RecordingTranscript(review: review([(1_000_000, 2_500_000), (3_200_000, 5_000_000)]),
                                                  names: [:], gaps: [pause])
        XCTAssertEqual(apart.gapsBeforeLine, [1: [pause]])
        // One line from 2.8 s to 3.4 s holds words on both sides: the divider stands before it, not after.
        let glued = try await RecordingTranscript(review: review([(1_000_000, 2_000_000), (2_800_000, 3_400_000),
                                                                  (6_000_000, 7_000_000)]),
                                                  names: [:], gaps: [pause])
        XCTAssertEqual(glued.gapsBeforeLine, [1: [pause]])
    }

    func testGapsCountOnlyInsideTheirSpanAndInTheDirectionOfTheMove() {
        var plan = RecordingGapPlan()
        plan.gaps = [(100_000, 1_200_000_000)]
        XCTAssertEqual(plan.gapsUS(from: 0, to: 50_000), 0, "Before the gap")
        XCTAssertEqual(plan.gapsUS(from: 0, to: 100_000), 1_200_000_000, "A boundary at the continuation starts after the gap")
        XCTAssertEqual(plan.gapsUS(from: 100_000, to: 150_000), 0, "A recording that already starts after the gap")
        XCTAssertEqual(plan.gapsUS(from: 150_000, to: 0), -1_200_000_000, "Restoring the start moves the card back")
        plan.gaps.append((200_000, 600_000_000))
        XCTAssertEqual(plan.gapsUS(from: 0, to: 150_000), 1_200_000_000, "One gap before the point")
        XCTAssertEqual(plan.gapsUS(from: 0, to: 250_000), 1_800_000_000, "Two gaps before the point")
        XCTAssertEqual(plan.gapsUS(from: 150_000, to: 250_000), 600_000_000)
    }

    func testCalendarTimeOfEachPartAddsOneOrTwoGapsBeforeItsStart() async throws {
        let rig = try await rig(gaps: [1200, 600])
        let stored = try await gaps(rig)
        XCTAssertEqual(stored.map(\.offsetUS), [4_000_000, 8_000_000])
        XCTAssertEqual(stored.map(\.label), ["20 min not recorded", "10 min not recorded"])
        let first = stored[0].gapUS, second = stored[1].gapUS
        XCTAssertEqual(Double(first) / 1e6, 1200, accuracy: 5)
        let original = try await dividers(rig, rig.id)
        XCTAssertEqual(original, ["Bravo": ["20 min not recorded"], "Charlie": ["10 min not recorded"]])

        // After both «Continue»: both gaps are before the boundary.
        let last = try await rig.controller.editRecording(rig.id, .split(at: 9_000_000))
        assertDate(try date(rig, last), rig.start.addingTimeInterval(9 + Double(first + second) / 1e6))
        let lastDividers = try await dividers(rig, last)
        XCTAssertEqual(lastDividers, [:])

        // Between them: one gap before the boundary, the other goes with the new part at its own time.
        let middle = try await rig.controller.editRecording(rig.id, .split(at: 5_000_000))
        assertDate(try date(rig, rig.id), rig.start)
        assertDate(try date(rig, middle), rig.start.addingTimeInterval(5 + Double(first) / 1e6))
        let firstDividers = try await dividers(rig, rig.id)
        XCTAssertEqual(firstDividers, ["Bravo": ["20 min not recorded"]])
        let middleDividers = try await dividers(rig, middle)
        XCTAssertEqual(middleDividers, ["Charlie": ["10 min not recorded"]])
        let moved = try await gaps(rig, of: middle)
        XCTAssertEqual(moved.map(\.offsetUS), [3_000_000], "The gap keeps its place before «Charlie» on the part's own time")
        try await finish(rig)
    }

    func testGapGoesToItsPartOrPieceAndComesBackWithItsAudio() async throws {
        let rig = try await rig(gaps: [1200])
        let stored = try await gaps(rig)
        let gap = try XCTUnwrap(stored.first)
        let real = Double(gap.gapUS) / 1e6
        let original = try await dividers(rig, rig.id)
        XCTAssertEqual(original, ["Bravo": ["20 min not recorded"]])

        // Split at the continuation: the second part starts when it was recorded; undo puts the divider back.
        let part = try await rig.controller.editRecording(rig.id, .split(at: 4_000_000))
        assertDate(try date(rig, part), rig.start.addingTimeInterval(4 + real))
        let afterSplit = try await dividers(rig, rig.id)
        XCTAssertEqual(afterSplit, [:])
        let partGaps = try await gaps(rig, of: part)
        XCTAssertEqual(partGaps.map(\.offsetUS), [0])
        _ = try await rig.controller.editRecording(rig.id, .undoSplit)
        assertDate(try date(rig, rig.id), rig.start)
        let undone = try await dividers(rig, rig.id)
        XCTAssertEqual(undone, ["Bravo": ["20 min not recorded"]])

        // Cut everything after the first call: the gap waits in the piece and returns with it.
        let tail = try await rig.controller.editRecording(rig.id, .trim(.after, at: 4_000_000))
        let trimmed = try await dividers(rig, rig.id)
        XCTAssertEqual(trimmed, [:])
        let inPiece = try await rig.db.writer.read { db -> (String?, Int64?) in
            let row = try Row.fetchOne(db, sql: "SELECT piece, sourceUS FROM recordingContinuations WHERE recordingID=?",
                                       arguments: [gap.id.uuidString])
            return (row?["piece"], row?["sourceUS"])
        }
        XCTAssertEqual(inPiece.0, tail.uuidString)
        XCTAssertEqual(inPiece.1, 4_000_000)
        _ = try await rig.controller.editRecording(rig.id, .restore(tail))
        let restored = try await dividers(rig, rig.id)
        XCTAssertEqual(restored, ["Bravo": ["20 min not recorded"]])

        // Cut everything before the continuation: the card starts when «Bravo» was recorded.
        let head = try await rig.controller.editRecording(rig.id, .trim(.before, at: 4_000_000))
        assertDate(try date(rig, rig.id), rig.start.addingTimeInterval(4 + real))
        let headless = try await dividers(rig, rig.id)
        XCTAssertEqual(headless, [:])
        _ = try await rig.controller.editRecording(rig.id, .restore(head))
        assertDate(try date(rig, rig.id), rig.start)
        let whole = try await dividers(rig, rig.id)
        XCTAssertEqual(whole, ["Bravo": ["20 min not recorded"]])
        try await finish(rig)
    }

    private func event(_ id: String, at start: Date) -> CalendarEvent {
        CalendarEvent(calendarItemExternalID: id, calendarID: "cal-a", calendarTitle: "Work", title: id,
                      start: start, end: start.addingTimeInterval(3600), attendees: ["Jordan Vale"])
    }

    func testSecondPartFindsTheEventByCalendarTimeAfterThePause() async throws {
        let rig = try await rig(gaps: [1200])
        let stored = try await gaps(rig)
        let real = Double(try XCTUnwrap(stored.first).gapUS) / 1e6
        // By recording time the boundary would be at start + 5 s; by the calendar it is 20 min later.
        _ = try rig.db.openMeeting(event("recording-time", at: rig.start.addingTimeInterval(5 + 60)))
        let expected = try rig.db.openMeeting(event("calendar-time", at: rig.start.addingTimeInterval(5 + real + 300)))
        let part = try await rig.controller.editRecording(rig.id, .split(at: 5_000_000))
        XCTAssertEqual(try rig.db.meetingSnapshot().links,
                       [NoteMeeting(noteID: RecordingNote.id(part), meetingID: expected, link: .auto)])
        try await finish(rig)
    }

    func testNoEventWhenThePauseHasNoStoredGap() async throws {
        let rig = try await rig(gaps: [1200])
        // The engine knows the join, Meet lost its gap: the boundary's calendar time is unknown.
        try await rig.db.writer.write { try $0.execute(sql: "DELETE FROM recordingContinuations") }
        _ = try rig.db.openMeeting(event("near", at: rig.start.addingTimeInterval(4 + 60)))
        func assertNoEvent(_ part: UUID, _ message: String) throws {
            XCTAssertTrue(try rig.db.meetingSnapshot().links.isEmpty, message)
            XCTAssertNotNil(try rig.db.note(RecordingNote.id(part)), message)
        }
        // After the pause and right at it.
        for cut in [Int64(5_000_000), 4_000_000] {
            let part = try await rig.controller.editRecording(rig.id, .split(at: cut))
            try assertNoEvent(part, "split at \(cut)")
            _ = try await rig.controller.editRecording(rig.id, .undoSplit)
        }
        // A cut moves the audio under the engine's stale join offset: 0:03 is now after the pause.
        let head = try await rig.controller.editRecording(rig.id, .trim(.before, at: 2_000_000))
        let afterCut = try await rig.controller.editRecording(rig.id, .split(at: 3_000_000))
        try assertNoEvent(afterCut, "split after a cut")
        _ = try await rig.controller.editRecording(rig.id, .undoSplit)
        _ = try await rig.controller.editRecording(rig.id, .restore(head))
        // The second part of an earlier split has no join of its own but carries the pause.
        let second = try await rig.controller.editRecording(rig.id, .split(at: 2_000_000))
        let third = try await rig.controller.editRecording(second, .split(at: 2_000_000))
        try assertNoEvent(third, "split of the second part")
        try await finish(rig)
    }

    func testEntriesAreGreyWhileAContinuationIsRecordedOrJoined() async throws {
        let rig = try await rig(gaps: [])
        XCTAssertNil(rig.controller.continuationReason(card: rig.card, recording: rig.id))
        let next = await rig.controller.start(at: Date().addingTimeInterval(60), callApp: nil, continuing: rig.id) { nil }
        XCTAssertNotNil(next)
        XCTAssertEqual(rig.controller.continuationReason(card: rig.card, recording: rig.id), TrimRules.recordingReason)
        await rig.controller.stop()
        try await wait {
            let pending = try await rig.db.recordingContinuations()
            guard pending.isEmpty, rig.controller.joiningRecordings.isEmpty,
                  try rig.db.note(rig.card)?.transcript.contains("Banana") == true, !rig.controller.busy else { return false }
            let processing = try await rig.store.recordingEditPosition(rig.id).processing
            return try await rig.store.analysisRun(for: rig.id).status == .complete && !processing
        }

        // A stopped continuation not yet joined: the engine refuses nothing, Meet does, and nothing changes.
        try await rig.db.writer.write { db in
            try db.execute(sql: "INSERT INTO recordingContinuations(recordingID,noteID,offsetUS,gapUS) VALUES (?,?,?,?)",
                           arguments: [UUID().uuidString, rig.card.uuidString, 8_000_000, 60_000_000])
        }
        do {
            _ = try await rig.controller.editRecording(rig.id, .split(at: 5_000_000))
            XCTFail("A split during the join must be refused")
        } catch MeetReadError.invalid(let reason) {
            XCTAssertEqual(reason, MeetingRecording.processingReason)
        }
        XCTAssertEqual(try rig.db.notes().filter { $0.plaudID.hasPrefix(RecordingNote.prefix) }.count, 1)
        XCTAssertEqual(try rig.db.note(rig.card)?.transcript.contains("Banana"), true)
        let locks = try await rig.db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingEditLocks") }
        XCTAssertEqual(locks, 0)

        let note = MeetNoteSummary(id: rig.card, plaudID: RecordingNote.source(rig.id), title: "Call", plaudTitle: "Call",
                                   manualTitle: nil, start: "2026-12-17T11:30:00Z", durationSeconds: 1, transcriptStatus: .ready)
        let facts = RecordingEditSource(durationUS: 8_000_000, firstWordUS: 0, lastWordUS: 6_000_000,
                                        voiceReference: false, ready: true, audioOnDisk: true)
        for reason in [TrimRules.recordingReason, MeetingRecording.processingReason] {
            XCTAssertEqual(TrimRules.availability(recording: note, recordingID: rig.id, source: .loaded(facts), continuing: reason,
                                                  libraryReady: true, editing: false), .unavailable(reason))
        }
        try await finish(rig)
    }

    func testWindowShowsTheRecordingTimeOfAContinuedRecording() async throws {
        let rig = try await rig(gaps: [1200])
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(rig.db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: rig.controller)
        model.selectedID = rig.card
        try await wait { model.selectedNote?.recording?.recordingID == rig.id }
        await model.refreshTrimSource(for: rig.id)
        let note = try XCTUnwrap(model.selectedNote)
        XCTAssertEqual(model.trimAvailability(for: note), .available)
        let transcript = try await rig.controller.transcript(for: rig.id)
        let bravo = try XCTUnwrap(transcript.lines.first { $0.turn.text == "Bravo" })
        model.openTrimEditor(note: note, transcript: transcript, entry: .newMeeting(line: bravo.id))
        let editor = try XCTUnwrap(model.trimEditor)
        // The boundary sits on the recording's own clock: 4 s in, not 20 minutes later.
        XCTAssertEqual(editor.cutUS, 4_000_000)
        XCTAssertEqual(editor.source.durationUS, 8_000_000)
        XCTAssertEqual(TrimTime.text(editor.cutUS), "0:04")
        XCTAssertEqual(editor.lines.map(\.startUS), [0, 2_000_000, 4_000_000, 6_000_000])
        // The labels above the wave and the cards' times, as screen 02 shows them.
        try await wait { editor.wordsReady }
        let cards = TrimCards(editor: editor)
        XCTAssertEqual(cards.first.detail, "0:00–0:04 · Me")
        XCTAssertEqual(cards.second.detail, "0:04–0:08 · Me")
        XCTAssertEqual(cards.before.title, "Last line of meeting 1 · 0:02")
        XCTAssertEqual(cards.after.title, "First line of meeting 2 · 0:04")
        editor.cancel()
        try await finish(rig)
    }
}
