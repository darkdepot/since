import AppKit
import Foundation
import GRDB
import SwiftUI
import XCTest
import WhisprCore
@testable import WhisprMeetings
@testable import MeetKit

private func span(_ start: Int64, _ end: Int64) -> Span { Span(start, end)! }

extension TrimEditorModel {
    /// A window whose words have loaded with none to attach, as after `start()`.
    func ready() -> Self { attach([]); return self }
}

/// Rules of the «Trim or split» entries and window on fictional data.
@MainActor final class TrimEditorRulesTests: XCTestCase {
    private func summary(_ status: TranscriptStatus = .ready, recording: UUID? = UUID()) -> MeetNoteSummary {
        let source = recording.map(RecordingNote.source) ?? "plaud-file-7"
        return MeetNoteSummary(id: UUID(), plaudID: source, title: "Weekly Sync", plaudTitle: "Weekly Sync", manualTitle: nil,
                               start: "2026-12-17T11:30:00Z", durationSeconds: 5086, transcriptStatus: status)
    }

    private func facts(voiceReference: Bool = false, ready: Bool = true, audio: Bool = true,
                       first: Int64? = 5_000_000, last: Int64? = 5_080_000_000) -> RecordingEditSource {
        RecordingEditSource(durationUS: 5_086_000_000, firstWordUS: first, lastWordUS: last,
                            voiceReference: voiceReference, ready: ready, audioOnDisk: audio)
    }

    private func availability(_ note: MeetNoteSummary?, _ source: TrimSourceState? = nil, now: Bool = false,
                              continuing: String? = nil, library: Bool = true, editing: Bool = false) -> TrimAvailability {
        let id = note.flatMap { RecordingNote.recordingID($0.plaudID) }
        return TrimRules.availability(recording: note, recordingID: id, source: source ?? .loaded(facts()),
                                      continuing: now ? TrimRules.recordingReason : continuing,
                                      libraryReady: library, editing: editing)
    }

    func testEntriesAreAvailableOnlyForAFinishedOwnRecordingWithItsAudio() {
        XCTAssertEqual(availability(summary()), .available)
        XCTAssertEqual(availability(nil), .hidden, "A calendar card without a recording has no entry")
        // A foreign (PLAUD) recording: grey with the reason on hover.
        XCTAssertEqual(availability(summary(recording: nil)), .unavailable(TrimRules.foreignReason))
        XCTAssertEqual(TrimRules.foreignReason, "Only recordings made on this Mac can be trimmed or split.")
        // Still processing, in the Meet card or in the engine.
        XCTAssertEqual(availability(summary(.processing)), .unavailable(MeetingRecording.processingReason))
        XCTAssertEqual(availability(summary(.failed)), .unavailable(MeetingRecording.processingReason))
        XCTAssertEqual(availability(summary(), .loaded(facts(ready: false))), .unavailable(MeetingRecording.processingReason))
        XCTAssertEqual(availability(summary(), .loading), .unavailable(nil))
        XCTAssertEqual(availability(summary(), .missing), .unavailable(TrimRules.audioMissingReason))
        XCTAssertEqual(availability(summary(), .loaded(facts(audio: false))), .unavailable(TrimRules.audioMissingReason))
        XCTAssertEqual(availability(summary(), library: false), .unavailable(TrimRules.libraryReason))
        XCTAssertEqual(availability(summary(), editing: true), .unavailable(MeetDatabase.editInProgress))
        XCTAssertTrue(TrimAvailability.unavailable("x").shown)
        XCTAssertFalse(TrimAvailability.unavailable("x").enabled)
        XCTAssertEqual(TrimAvailability.unavailable("x").reason, "x")
    }

    func testVoiceReferenceHasNoEntryAtAll() {
        XCTAssertEqual(availability(summary(), .loaded(facts(voiceReference: true))), .hidden)
        XCTAssertEqual(availability(summary(.processing), .loaded(facts(voiceReference: true, ready: false))), .hidden)
        XCTAssertFalse(TrimAvailability.hidden.shown)
    }

    func testReceivedSyncRecordingHasNoTrimOrSplitEntryEvenBeforeFactsLoad() {
        let received = MeetNoteSummary(
            id: UUID(),
            plaudID: RecordingNote.source(UUID()),
            title: "Synced Call",
            plaudTitle: "Synced Call",
            manualTitle: nil,
            start: "2026-12-17T11:30:00Z",
            durationSeconds: 1800,
            transcriptStatus: .ready,
            isReceivedSync: true
        )
        XCTAssertEqual(availability(received, .loading), .hidden)
        XCTAssertEqual(availability(received, .loaded(facts())), .hidden)
        XCTAssertEqual(availability(received, .missing, library: false), .hidden)
        XCTAssertEqual(availability(summary(), .received), .hidden)
        XCTAssertFalse(availability(received, .loading).shown)
    }

    func testEntriesAreGreyWhileThisMeetingIsBeingRecorded() {
        XCTAssertEqual(availability(summary(), now: true), .unavailable(TrimRules.recordingReason))
        XCTAssertEqual(availability(summary(.recording), .loading), .unavailable(TrimRules.recordingReason))
        XCTAssertEqual(TrimRules.recordingReason, "Stop recording before trimming or splitting it.")
    }

    private static let lines: [TrimEditorModel.Line] = [
        .init(id: "l1", startUS: 2_541_000_000, endUS: 2_544_000_000, speaker: "Robin", text: "Хорошо, тогда до четверга. Хорошего дня. Пока."),
        .init(id: "l2", startUS: 2_547_000_000, endUS: 2_553_500_000, speaker: "Robin", text: "Давайте сверим макет, обновим список, посмотрим, затем обсудим сроки и релиз."),
        .init(id: "l3", startUS: 2_560_000_000, endUS: 2_566_000_000, speaker: "Nora", text: "Принято, записала."),
    ]

    func testEachEntrySetsTheInitialBoundary() {
        let silences = [span(600_000_000, 900_000_000), span(3_000_000_000, 4_020_000_000)]
        func boundary(_ entry: TrimEntry, silences: [Span] = silences) -> Int64 {
            TrimRules.initialBoundary(entry, lines: Self.lines, silences: silences, durationUS: 5_086_000_000)
        }
        XCTAssertEqual(boundary(.newMeeting(line: "l2")), 2_547_000_000, "Line start")
        XCTAssertEqual(boundary(.cutBefore(line: "l2")), 2_547_000_000, "Line start")
        XCTAssertEqual(boundary(.cutAfter(line: "l2")), 2_553_500_000, "Line end: the chosen line stays whole")
        XCTAssertEqual(boundary(.silence(span(600_000_000, 900_000_000))), 750_000_000, "Middle of the silence")
        XCTAssertEqual(boundary(.menu), 3_510_000_000, "Middle of the longest silence")
        XCTAssertEqual(boundary(.menu, silences: []), 2_543_000_000, "Middle of the recording")
        XCTAssertEqual(TrimRules.leading(.newMeeting(line: "l2")), .split)
        XCTAssertEqual(TrimRules.leading(.cutBefore(line: "l2")), .cutBefore)
        XCTAssertEqual(TrimRules.leading(.cutAfter(line: "l2")), .cutAfter)
        XCTAssertEqual(TrimRules.leading(.silence(silences[0])), .split)
        XCTAssertEqual(TrimRules.leading(.menu), .split)
        XCTAssertEqual(TrimRules.clamp(-5, durationUS: 10), 0)
        XCTAssertEqual(TrimRules.clamp(15, durationUS: 10), 10)
    }

    private func editor(_ entry: TrimEntry, source: RecordingEditSource? = nil,
                        commit: @escaping (TrimAction, Int64) async throws -> Void = { _, _ in }) -> TrimEditorModel {
        TrimEditorModel(recordingID: UUID(), title: "Weekly Sync", source: source ?? facts(), lines: Self.lines, entry: entry,
                        player: RecordingPlayback(), loadSilences: { [] },
                        load: { (RecordingWave(durationUS: 5_086_000_000, peaks: [0.5, 0.1]), []) },
                        listen: { _, _ in }, commit: commit).ready()
    }

    func testArrowsMoveTheBoundaryBySecondsAndOptionArrowsByLines() {
        let model = editor(.newMeeting(line: "l2"))
        model.nudge(seconds: -1)
        XCTAssertEqual(model.cutUS, 2_546_000_000)
        model.nudge(seconds: 2)
        XCTAssertEqual(model.cutUS, 2_548_000_000)
        model.step(lines: 1)
        XCTAssertEqual(model.cutUS, 2_560_000_000, "Next line start")
        model.step(lines: -1)
        XCTAssertEqual(model.cutUS, 2_547_000_000)
        model.step(lines: -1)
        model.step(lines: -1)
        XCTAssertEqual(model.cutUS, 2_541_000_000, "Stops at the first line")
        model.nudge(seconds: -100_000)
        XCTAssertEqual(model.cutUS, 0, "Clamped to the recording")
        XCTAssertFalse(model.canConfirm(.cutBefore), "Nothing before 0:00 to cut")
        XCTAssertFalse(model.canConfirm(.split))
        XCTAssertTrue(model.canConfirm(.cutAfter))
        model.nudge(seconds: 100_000)
        XCTAssertEqual(model.cutUS, 5_086_000_000)
        XCTAssertFalse(model.canConfirm(.cutAfter), "Nothing after the end to cut")
        model.moveBoundary(to: 3_000_400_000)
        XCTAssertEqual(model.cutUS, 3_000_000_000, "Dragging lands on whole seconds")
        // «Cut everything after» steps by line ends: a line stays whole.
        let after = editor(.cutAfter(line: "l1"))
        XCTAssertEqual(after.cutUS, 2_544_000_000)
        after.step(lines: 1)
        XCTAssertEqual(after.cutUS, 2_553_500_000)
    }

    func testWindowTextsFollowScreens02To04() {
        let split = editor(.newMeeting(line: "l2"))
        XCTAssertEqual(split.layout, .split)
        XCTAssertEqual(split.primary, .split)
        var cards = TrimCards(editor: split)
        XCTAssertEqual(cards.first.title, "Meeting 1 · stays here")
        XCTAssertEqual(cards.first.detail, "0:00–42:27 · Robin")
        XCTAssertEqual(cards.second.title, "Meeting 2 · new")
        XCTAssertEqual(cards.second.detail, "42:27–1:24:46 · Robin, Nora")
        XCTAssertEqual(cards.before.title, "Last line of meeting 1 · 42:21")
        XCTAssertEqual(cards.before.quote, "Robin: «Хорошо, тогда до четверга. Хорошего дня. Пока.»")
        XCTAssertEqual(cards.after.title, "First line of meeting 2 · 42:27")
        XCTAssertEqual(cards.after.quote, "Robin: «Давайте сверим макет, обновим список, посмотрим»")
        XCTAssertEqual(TrimEditorModel.Line.head("Давайте сверим макет, обновим список, посмотрим, затем обсудим сроки и релиз."),
                       "Давайте сверим макет, обновим список, посмотрим", "Whole clauses from the start, including a comma at the 48th character")
        XCTAssertEqual(TrimEditorModel.Line.tail("Смету мы проверили. Договорились созвониться во вторник. Отчёт отправим до обеда."),
                       "Отчёт отправим до обеда.", "Whole sentences nearest the cut")
        XCTAssertEqual(TrimEditorModel.Line.tail(String(repeating: "слово ", count: 20) + "конец"), "…" + String(repeating: "слово ", count: 7) + "конец")
        XCTAssertEqual(TrimEditorModel.Line.head("Коротко."), "Коротко.")

        let before = editor(.cutBefore(line: "l2"))
        XCTAssertEqual(before.primary, .cutBefore)
        cards = TrimCards(editor: before)
        XCTAssertEqual(cards.first, .init(title: "Cut", detail: "0:00–42:27 · kept on this Mac for 30 days", struck: true))
        XCTAssertEqual(cards.second, .init(title: "This meeting", detail: "42:27–1:24:46 · will start at 0:00", accent: true))
        XCTAssertEqual(cards.before.title, "Last line that goes · 42:21")
        XCTAssertEqual(cards.after.title, "First line that stays · 42:27")

        let after = editor(.cutAfter(line: "l2"))
        XCTAssertEqual(after.primary, .cutAfter)
        cards = TrimCards(editor: after)
        XCTAssertEqual(cards.first, .init(title: "This meeting", detail: "0:00–42:33 · stays"))
        XCTAssertEqual(cards.second, .init(title: "Cut", detail: "42:33–1:24:46 · kept on this Mac for 30 days", struck: true))
        XCTAssertEqual(cards.before.title, "Last line that stays · 42:27")
        XCTAssertEqual(cards.after.title, "First line that goes · 42:40")
        XCTAssertEqual(TrimTime.text(5_086_000_000), "1:24:46")
        XCTAssertEqual(TrimTime.text(0), "0:00")
        XCTAssertEqual(TrimTime.silence(span(0, 1_020_000_000)), "17 min of silence")
    }

    func testSplitIsUnavailableWithoutSpeechInAPartLikeScreen05() async {
        var calls: [TrimAction] = []
        let model = editor(.menu) { action, _ in calls.append(action) }
        model.moveBoundary(to: 5_080_000_001)
        model.nudge(seconds: 0)
        XCTAssertEqual(model.cutUS, 5_080_000_000)
        model.nudge(seconds: 1)
        XCTAssertEqual(model.layout, .blocked(emptyAfter: true))
        XCTAssertFalse(model.canSplit)
        XCTAssertEqual(model.primary, .cutAfter, "The cut that removes the empty part leads")
        let cards = TrimCards(editor: model)
        XCTAssertEqual(cards.second.title, "Meeting 2")
        XCTAssertEqual(cards.second.detail, "1:24:41–1:24:46 · no speech")
        XCTAssertEqual(cards.after.title, "After the mark · 5 s")
        XCTAssertEqual(cards.after.quote, "No speech here, so it can’t become a meeting. Cut it instead.")
        XCTAssertTrue(cards.after.empty)
        XCTAssertTrue(cards.before.title.hasPrefix("Last line before the mark"))
        await model.confirm(.split)
        XCTAssertEqual(calls, [], "Split does nothing without speech")
        XCTAssertEqual(model.phase, .editing)

        model.moveBoundary(to: 3_000_000)
        XCTAssertEqual(model.layout, .blocked(emptyAfter: false))
        XCTAssertEqual(model.primary, .cutBefore)
        XCTAssertEqual(TrimCards(editor: model).before.quote, TrimEditorModel.noSpeech)
    }

    /// A saved edit that finishes when Meet reopens is not reported as «nothing changed», and isn't confirmed again.
    func testSavedEditThatFinishesLaterSaysSoAndConfirmsNothingMore() async {
        var calls = 0
        var closed = false
        let model = editor(.newMeeting(line: "l2")) { _, _ in
            calls += 1
            throw MeetingRecording.EditFinishesLater()
        }
        model.close = { closed = true }
        await model.confirm(.split)
        XCTAssertEqual(model.phase, .finishesLater)
        XCTAssertFalse(closed)
        XCTAssertEqual(MeetingRecording.editFinishesLater, "The edit is saved. It will finish when you reopen Since.")
        for action in [TrimAction.split, .cutBefore, .cutAfter] { XCTAssertFalse(model.canConfirm(action)) }
        await model.confirm(.split)
        XCTAssertEqual(calls, 1)
        model.cancel()
        XCTAssertTrue(closed)
    }

    func testFailureKeepsTheWindowWithItsMessageAndTryAgainRuns() async {
        struct Refused: Error {}
        var fail = true
        var closed = false
        let model = editor(.newMeeting(line: "l2")) { _, _ in if fail { throw Refused() } }
        model.close = { closed = true }
        await model.confirm(.split)
        XCTAssertEqual(model.phase, .failed(.split))
        XCTAssertFalse(closed)
        XCTAssertEqual(TrimEditorModel.splitFailed, "Couldn’t split. Speaker names didn’t carry over.")
        XCTAssertEqual(TrimEditorModel.splitFailedDetail, "The meeting is unchanged, nothing was lost.")
        XCTAssertEqual(TrimEditorModel.trimFailed, "Couldn't trim. Nothing changed.")
        fail = false
        await model.confirm(.split)
        XCTAssertEqual(model.phase, .working(.split), "The leaving window keeps «Splitting…»")
        XCTAssertTrue(closed)

        let trim = editor(.cutBefore(line: "l2")) { _, _ in throw Refused() }
        await trim.confirm(.cutBefore)
        XCTAssertEqual(trim.phase, .failed(.cutBefore))
        trim.nudge(seconds: 1)
        XCTAssertEqual(trim.phase, .editing, "Moving the boundary clears the failure")
    }

    /// «Cut everything before» on a line at 0:00 must not clip its first word.
    func testCutBeforeALineAtTheStartHasNothingToCut() async {
        var calls: [(TrimAction, Int64)] = []
        let first: [TrimEditorModel.Line] = [.init(id: "a", startUS: 0, endUS: 1_100_000, speaker: "Nora", text: "Bravo words here")]
        let model = TrimEditorModel(recordingID: UUID(), title: "Weekly Sync", source: facts(first: 0), lines: first,
                                    entry: .cutBefore(line: "a"), player: RecordingPlayback(), loadSilences: { [] },
                                    load: { (RecordingWave(durationUS: 1, peaks: []), []) }, listen: { _, _ in },
                                    commit: { calls.append(($0, $1)) }).ready()
        XCTAssertEqual(model.cutUS, 0)
        XCTAssertTrue(model.wordsReady && model.boundaryReady)
        XCTAssertFalse(model.canConfirm(.cutBefore))
        await model.confirm(.cutBefore)
        XCTAssertTrue(calls.isEmpty, "No 1 µs cut that would drop the first word")
        // New meeting starts here on the same first line: nothing before it can become a meeting.
        let split = TrimEditorModel(recordingID: UUID(), title: "Weekly Sync", source: facts(first: 0), lines: first,
                                    entry: .newMeeting(line: "a"), player: RecordingPlayback(), loadSilences: { [] },
                                    load: { (RecordingWave(durationUS: 1, peaks: []), []) }, listen: { _, _ in },
                                    commit: { calls.append(($0, $1)) }).ready()
        XCTAssertEqual(split.cutUS, 0)
        XCTAssertFalse(split.canConfirm(.split))
        XCTAssertFalse(split.canConfirm(.cutBefore))
        await split.confirm(.split)
        await split.confirm(.cutBefore)
        XCTAssertTrue(calls.isEmpty, "No split with an empty first part and no first word lost")
        XCTAssertEqual(split.layout, .blocked(emptyAfter: false))
    }

    /// A boundary inside a line shows on each side only the words that land there.
    func testCardsShowOnlyTheWordsOnEachSideOfABoundaryInsideALine() {
        let model = editor(.cutAfter(line: "l3"))
        model.attach([RecordingEditWord(channel: .remote, startUS: 2_560_000_000, text: "Принято,"),
                      RecordingEditWord(channel: .remote, startUS: 2_563_000_000, text: "записала."),
                      RecordingEditWord(channel: .mic, startUS: 2_563_500_000, text: "чужое")])
        model.moveBoundary(to: 2_562_000_000)
        XCTAssertEqual(model.lastLineBefore?.id, "l3")
        XCTAssertEqual(model.quoteBefore, "Nora: «Принято,»")
        XCTAssertEqual(model.firstLineAfter?.id, "l3")
        XCTAssertEqual(model.quoteAfter, "Nora: «записала.»")
        XCTAssertEqual(TrimCards(editor: model).after.title, "First line that goes · 42:43")
        XCTAssertEqual(TrimCards(editor: model).before.title, "Last line that stays · 42:40",
                       "The left card shows where its part of the line starts, not the time after the boundary")
        model.moveBoundary(to: 2_566_000_000)
        XCTAssertEqual(model.quoteBefore, "Nora: «Принято, записала.»", "The whole line stays")
        XCTAssertNil(model.firstLineAfter)
    }

    /// Recording again while the window is open blocks every action.
    func testABlockedWindowConfirmsNothing() async {
        var calls = 0
        let model = editor(.newMeeting(line: "l2")) { _, _ in calls += 1 }
        model.blockedReason = { TrimRules.recordingReason }
        XCTAssertFalse(model.canConfirm(.split))
        XCTAssertFalse(model.canConfirm(.cutBefore))
        await model.confirm(.split)
        XCTAssertEqual(calls, 0)
        model.blockedReason = { nil }
        XCTAssertTrue(model.canConfirm(.split))
    }

    func testMenuEntryMovesToTheLongestSilenceOnceItIsKnown() async {
        let model = TrimEditorModel(recordingID: UUID(), title: "Weekly Sync", source: facts(), lines: Self.lines, entry: .menu,
                                    player: RecordingPlayback(),
                                    loadSilences: { [span(600_000_000, 700_000_000), span(3_000_000_000, 4_000_000_000)] },
                                    load: { (RecordingWave(durationUS: 5_086_000_000, peaks: [0.2]), []) },
                                    listen: { _, _ in }, commit: { _, _ in })
        XCTAssertEqual(model.cutUS, 2_543_000_000)
        XCTAssertFalse(model.canConfirm(.split), "No confirming the provisional boundary")
        await model.start()
        XCTAssertTrue(model.canConfirm(.split))
        XCTAssertEqual(model.cutUS, 3_500_000_000)
        XCTAssertEqual(model.silences.count, 2)
        XCTAssertEqual(model.wave?.peaks, [0.2])
    }

    /// The cards would quote whole lines until the words arrive, so nothing confirms before.
    func testNothingConfirmsUntilTheWordsHaveLoaded() async {
        var calls = 0
        let gate = AsyncStream<Void>.makeStream()
        let model = TrimEditorModel(recordingID: UUID(), title: "Weekly Sync", source: facts(), lines: Self.lines,
                                    entry: .newMeeting(line: "l2"), player: RecordingPlayback(), loadSilences: { [] },
                                    load: { (RecordingWave(durationUS: 5_086_000_000, peaks: []), []) },
                                    listen: { _, _ in }, commit: { _, _ in calls += 1 })
        model.loadWords = {
            for await _ in gate.stream { break }
            return [RecordingEditWord(channel: .remote, startUS: 2_547_000_000, text: "Bravo")]
        }
        let started = Task { await model.start() }
        for _ in 0..<50 where !model.boundaryReady { await Task.yield() }
        XCTAssertTrue(model.boundaryReady)
        XCTAssertFalse(model.wordsReady)
        XCTAssertFalse(model.canConfirm(.split))
        await model.confirm(.split)
        XCTAssertEqual(calls, 0, "No split while the cards still quote whole lines")
        gate.continuation.yield()
        await started.value
        XCTAssertTrue(model.canConfirm(.split))

        var failedCalls: [Int64] = []
        let failing = TrimEditorModel(recordingID: UUID(), title: "Weekly Sync", source: facts(), lines: Self.lines,
                                      entry: .newMeeting(line: "l2"), player: RecordingPlayback(), loadSilences: { [] },
                                      load: { (RecordingWave(durationUS: 5_086_000_000, peaks: []), []) },
                                      listen: { _, _ in }, commit: { failedCalls.append($1) })
        failing.loadWords = { throw CancellationError() }
        await failing.start()
        XCTAssertTrue(failing.wordsReady)
        XCTAssertTrue(failing.wordsFailed)
        XCTAssertTrue(failing.canConfirm(.split), "Words that fail to load leave the line quotes, not a dead window")
        XCTAssertFalse(failing.wordsMissingHere)
    }

    /// After the words fail to load, a boundary inside a line confirms nothing until it moves between lines.
    func testFailedWordsKeepABoundaryInsideALineFromBeingConfirmed() async {
        var calls: [(TrimAction, Int64)] = []
        let model = TrimEditorModel(recordingID: UUID(), title: "Weekly Sync", source: facts(), lines: Self.lines,
                                    entry: .cutAfter(line: "l2"), player: RecordingPlayback(), loadSilences: { [] },
                                    load: { (RecordingWave(durationUS: 5_086_000_000, peaks: []), []) },
                                    listen: { _, _ in }, commit: { calls.append(($0, $1)) })
        // While the words still load the boundary inside the line confirms nothing, without the failure message.
        let gate = AsyncStream<Void>.makeStream()
        model.loadWords = {
            for await _ in gate.stream { break }
            throw CancellationError()
        }
        let started = Task { await model.start() }
        for _ in 0..<50 where !model.boundaryReady { await Task.yield() }
        model.moveBoundary(to: 2_550_000_000)
        XCTAssertFalse(model.wordsReady)
        XCTAssertFalse(model.canConfirm(.cutAfter))
        XCTAssertFalse(model.wordsMissingHere, "«Couldn’t read this line’s words» only after the load failed")
        gate.continuation.yield()
        await started.value
        XCTAssertTrue(model.wordsMissingHere)
        for action in [TrimAction.cutBefore, .cutAfter, .split] {
            XCTAssertFalse(model.canConfirm(action))
            await model.confirm(action)
        }
        XCTAssertTrue(calls.isEmpty, "No cut whose cards quote a whole line while only some of its words stay")
        model.step(lines: 1)
        XCTAssertEqual(model.cutUS, 2_553_500_000, "The end of the line")
        XCTAssertFalse(model.wordsMissingHere)
        XCTAssertTrue(model.canConfirm(.cutAfter))
        await model.confirm(.cutAfter)
        XCTAssertEqual(calls.map(\.1), [2_553_500_000])
        // Loaded words show which part of the line stays, so the same boundary can be confirmed.
        let loaded = editor(.cutAfter(line: "l2"))
        loaded.moveBoundary(to: 2_550_000_000)
        XCTAssertFalse(loaded.wordsMissingHere)
        XCTAssertTrue(loaded.canConfirm(.cutAfter))
    }

    /// The time badge never covers a part label, at any mark, with long names, in the 960 pt window too.
    func testTheTimeBadgeNeverCoversAPartLabel() {
        typealias Place = TrimLabelsPlacement
        let badge: CGFloat = 62
        // Title and detail widths as drawn: a short 1:20 recording and long speaker names.
        let cases: [(first: (title: CGFloat, detail: CGFloat), second: (title: CGFloat, detail: CGFloat))] = [
            ((140, 190), (110, 210)), ((30, 250), (100, 230)), ((140, 420), (110, 460)), ((140, 900), (110, 900)),
        ]
        // The sheet at its full 1040 pt, and inside the narrowest 960 pt window.
        for width in [CGFloat(992), 864] {
            for labels in cases {
                for step in 0...200 {
                    let marker = CGFloat(step) / 200
                    let place = Place.place(width: width, marker: marker, first: labels.first, second: labels.second, badge: badge)
                    let at = "width \(width), mark \(marker), labels \(labels)"
                    XCTAssertEqual(place.badgeX, min(max(width * marker, badge / 2), width - badge / 2), at)
                    XCTAssertEqual(place.title1.width, labels.first.title, "Whole title of part 1: \(at)")
                    XCTAssertEqual(place.title2.width, labels.second.title, "Whole title of part 2: \(at)")
                    for slot in [place.title1, place.detail1, place.title2, place.detail2] {
                        XCTAssertGreaterThanOrEqual(slot.x, 0, at)
                        XCTAssertLessThanOrEqual(slot.end, width + 0.001, at)
                    }
                    XCTAssertGreaterThan(place.detail1.width, 0, at)
                    XCTAssertGreaterThan(place.detail2.width, 0, at)
                    XCTAssertLessThanOrEqual(place.detail1.end + Place.gap, place.title2.x + 0.001, "Labels apart: \(at)")
                    let full = labels.first.title + labels.first.detail + labels.second.title + labels.second.detail + 2 * Place.inner + Place.gap
                    if full <= width {
                        XCTAssertEqual(place.detail1.width, labels.first.detail, "Whole detail of part 1: \(at)")
                        XCTAssertEqual(place.detail2.width, labels.second.detail, "Whole detail of part 2: \(at)")
                    }
                    if place.badgeInRow {
                        let left = place.badgeX - badge / 2, right = place.badgeX + badge / 2
                        XCTAssertLessThanOrEqual(place.detail1.end, left, "Badge clear of part 1: \(at)")
                        XCTAssertTrue(place.detail2.end <= left || place.title2.x >= right, "Badge clear of part 2: \(at)")
                    }
                }
            }
        }
        // The approved screens keep the badge in the row: screen 02 at the middle, screen 05 at the end.
        let middle = Place.place(width: 992, marker: 0.5, first: (140, 190), second: (110, 210), badge: badge)
        XCTAssertTrue(middle.badgeInRow)
        XCTAssertEqual(middle.title2.x, 496 + 31 + Place.gap, "Part 2 starts just past the badge")
        let end = Place.place(width: 992, marker: 0.999, first: (140, 190), second: (110, 210), badge: badge)
        XCTAssertTrue(end.badgeInRow)
        XCTAssertLessThanOrEqual(end.title2.x, 992 * 0.55)
        // At 0:09 of 1:20 part 1 has no room before the mark: the badge moves onto the ruler.
        XCTAssertFalse(Place.place(width: 992, marker: 9.0 / 80, first: (140, 190), second: (110, 210), badge: badge).badgeInRow)
    }

    /// A leaving window shows what it showed when it left and takes nothing more.
    func testALeavingWindowKeepsWhatItShows() async throws {
        var closed = 0
        var recording: String?
        let gate = AsyncStream<Void>.makeStream()
        let model = TrimEditorModel(recordingID: UUID(), title: "Weekly Sync", source: facts(), lines: Self.lines,
                                    entry: .newMeeting(line: "l2"), player: RecordingPlayback(), loadSilences: { [] },
                                    load: { (RecordingWave(durationUS: 5_086_000_000, peaks: [0.4]), []) },
                                    listen: { _, _ in XCTFail("No listening while leaving") }, commit: { _, _ in })
        model.close = { closed += 1 }
        model.blockedReason = { recording }
        model.loadWords = {
            for await _ in gate.stream { break }
            return [RecordingEditWord(channel: .remote, startUS: 2_547_000_000, text: "Давайте")]
        }
        let started = Task { await model.start() }
        for _ in 0..<50 where !model.boundaryReady { await Task.yield() }
        let cut = model.cutUS
        model.cancel()
        XCTAssertEqual(closed, 1)
        XCTAssertTrue(model.left)
        // Loads that finish after the window left change nothing on it.
        gate.continuation.yield()
        await started.value
        XCTAssertFalse(model.wordsReady)
        XCTAssertNil(model.wave)
        XCTAssertTrue(model.lines.allSatisfy(\.words.isEmpty))
        // A recording that starts meanwhile does not turn the footer red.
        recording = TrimRules.recordingReason
        XCTAssertNil(model.shownBlockedReason)
        // Keys, drags and buttons reach nothing.
        model.nudge(seconds: 3); model.step(lines: 1); model.moveBoundary(to: 0); model.play(.after)
        XCTAssertEqual(model.cutUS, cut)
        model.cancel()
        await model.confirm(.cutAfter)
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(model.phase, .editing)

        // After a confirmed split the leaving window keeps «Splitting…».
        let split = editor(.newMeeting(line: "l2"))
        var splitClosed = false
        split.close = { splitClosed = true }
        await split.confirm(.split)
        XCTAssertTrue(splitClosed)
        XCTAssertEqual(split.phase, .working(.split))
        XCTAssertFalse(split.canConfirm(.split))
    }

    /// «Trim or split» comes and goes through the shared MeetModal, with no variant of its own.
    func testTrimOrSplitUsesTheSharedWindowRule() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MeetKit")
        let view = try String(contentsOf: sources.appendingPathComponent("MeetView.swift"), encoding: .utf8)
        XCTAssertTrue(view.contains("MeetModal(model.settingsPresented ? nil : model.trimEditor) { TrimEditorSheet(editor: $0) }"))
        let sheet = try String(contentsOf: sources.appendingPathComponent("Screens/TrimEditorSheet.swift"), encoding: .utf8)
        XCTAssertTrue(sheet.contains(".meetModalExit { editor.cancel() }"))
        for live in ["onExitCommand", "keyboardShortcut(", ".animation(", ".transition(", "editor.player.playing", "editor.player.error", "blockedReason()"] {
            XCTAssertFalse(sheet.contains(live), "The sheet reads only what stays put while it leaves: \(live)")
        }
    }

    func testListeningPlaysFiveSecondsOnEachSideOfTheBoundary() {
        var heard: [(TrimEditorModel.Side, Span)] = []
        let model = TrimEditorModel(recordingID: UUID(), title: "Weekly Sync", source: facts(), lines: Self.lines,
                                    entry: .newMeeting(line: "l2"), player: RecordingPlayback(), loadSilences: { [] },
                                    load: { (RecordingWave(durationUS: 1, peaks: []), []) },
                                    listen: { heard.append(($0, $1)) }, commit: { _, _ in })
        model.play(.before)
        model.play(.after)
        XCTAssertEqual(heard.map(\.0), [.before, .after])
        XCTAssertEqual(heard.map(\.1), [span(2_542_000_000, 2_547_000_000), span(2_547_000_000, 2_552_000_000)])
    }
}

/// Trim and split through the real engine and recording controller on a fictional recording.
extension PromiseQuoteSourcesTests {
    private func trimModel(_ rig: Rig) async throws -> (MeetModel, NoteFeedItem, RecordingTranscript) {
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(rig.db),
                              preferences: MemoryFeedPreferences(Self.baseStart.addingTimeInterval(-86400)),
                              timeZone: .gmt, now: { Self.baseStart.addingTimeInterval(3600) }, recordings: rig.controller)
        model.selectedID = rig.cardID
        try await RecordingEditTests.wait { model.selectedNote?.recording?.recordingID == rig.recordingID }
        await model.refreshTrimSource(for: rig.recordingID)
        let note = try XCTUnwrap(model.selectedNote)
        let transcript = try await rig.controller.transcript(for: rig.recordingID)
        return (model, note, transcript)
    }

    private func threeLines() -> [SyntheticWord] {
        phrase("Alpha words here", startingAtUS: 2_000_000, speaker: 7)
            + phrase("Bravo words here", startingAtUS: 22_000_000, speaker: 7)
            + phrase("Charlie words here", startingAtUS: 42_000_000, speaker: 7)
    }

    private func recordingCards(_ model: MeetModel) -> [NoteFeedItem] {
        model.feedItems.filter { $0.recording?.recordingID != nil }
    }

    func testTrimEntriesOpenTheWindowOnTheirBoundaries() async throws {
        let rig = try await makeRig(words: threeLines(), durationUS: 60_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        let (model, note, transcript) = try await trimModel(rig)
        XCTAssertEqual(model.trimAvailability(for: note), .available)
        guard case .loaded(let source)? = model.trimSource?.state else { return XCTFail("No engine facts") }
        XCTAssertEqual(source.durationUS, 60_000_000)
        XCTAssertEqual(source.firstWordUS, 2_000_000)
        XCTAssertEqual(source.lastWordUS, 42_800_000)

        // «…» menu: «Trim or split…» first in the edit group (screen 10).
        let item = try XCTUnwrap(model.trimMenuItem(for: note, transcript: transcript))
        XCTAssertEqual(item.title, "Trim or split…")
        XCTAssertEqual(item.lucide, "scissors")
        XCTAssertTrue(item.enabled)
        let bar = MeetWindowTopBar(copyTranscript: TranscriptCopy(transcript: .ready("Text")), rename: {},
                                   deleteRecording: {}, editActions: [item] + model.recordingEditActions(for: note))
        XCTAssertEqual(bar.noteActions.map(\.title), ["Rename", "Copy transcript", "Trim or split…", "Delete recording"])
        XCTAssertEqual(bar.noteActions.map(\.separated), [false, false, true, true])
        XCTAssertNil(model.trimMenuItem(for: note, transcript: nil)?.reason, "Without the transcript it waits, grey")
        XCTAssertEqual(model.trimMenuItem(for: note, transcript: nil)?.enabled, false)

        // The line menu (screen 01).
        let bravo = try XCTUnwrap(transcript.lines.first { $0.turn.text == "Bravo words here" })
        var opened: [TrimEntry] = []
        let trim = TranscriptTrim(availability: model.trimAvailability(for: note)) { opened.append($0) }
        let items = RecordingLine.menuItems(line: bravo, trim: trim, editing: false, play: {}, copy: {}, changeSpeaker: {})
        XCTAssertEqual(items.map(\.title), ["Play at 00:22", "Copy utterance", "Change speaker",
                                            "New meeting starts here", "Cut everything before", "Cut everything after"])
        XCTAssertEqual(items.map(\.lucide), ["play", nil, "user", "scissors", "arrow-left-to-line", "arrow-right-to-line"])
        XCTAssertEqual(items.map(\.separated), [false, false, false, true, false, false])
        XCTAssertEqual(items.map(\.submenu), [false, false, true, false, false, false])
        XCTAssertTrue(items.allSatisfy { $0.enabled && $0.iconColor == .textPrimary })
        XCTAssertEqual(RecordingLine.menuWidth, 248)
        items[3].perform(); items[4].perform(); items[5].perform()
        XCTAssertEqual(opened, [.newMeeting(line: bravo.id), .cutBefore(line: bravo.id), .cutAfter(line: bravo.id)])
        let grey = RecordingLine.menuItems(line: bravo, trim: TranscriptTrim(availability: .unavailable(TrimRules.foreignReason)) { _ in },
                                           editing: false, play: {}, copy: {}, changeSpeaker: {})
        XCTAssertEqual(grey.suffix(3).map(\.enabled), [false, false, false])
        XCTAssertEqual(grey.suffix(3).map(\.reason), Array(repeating: TrimRules.foreignReason, count: 3))

        // Each entry's first boundary.
        let entries: [(TrimEntry, Int64, TrimEditorModel.Layout)] = [
            (.newMeeting(line: bravo.id), 22_000_000, .split),
            (.cutBefore(line: bravo.id), 22_000_000, .cutBefore),
            (.cutAfter(line: bravo.id), 23_100_000, .cutAfter),
            (.silence(span(10_000_000, 20_000_000)), 15_000_000, .split),
            (.menu, 30_000_000, .split),
        ]
        for (entry, cut, layout) in entries {
            model.openTrimEditor(note: note, transcript: transcript, entry: entry)
            let editor = try XCTUnwrap(model.trimEditor, "\(entry)")
            XCTAssertEqual(editor.cutUS, cut, "\(entry)")
            XCTAssertEqual(editor.layout, layout, "\(entry)")
            try await RecordingEditTests.wait { editor.wave != nil }
            XCTAssertEqual(editor.wave?.peaks.count, TrimRules.waveBins)
            XCTAssertEqual(editor.silences, [], "The fictional voice is active all along")
            editor.cancel()
            XCTAssertNil(model.trimEditor)
        }
        XCTAssertEqual(try rig.db.note(rig.cardID)?.durationSeconds, 60, "Opening and cancelling changes nothing")

        // The «<n> min of silence» divider sits before the first line after the silence begins.
        let rows = RecordingTranscriptView.silenceRows([span(50_000_000, 59_000_000), span(10_000_000, 20_000_000)],
                                                       lines: transcript.lines)
        XCTAssertEqual(rows[bravo.index], [span(10_000_000, 20_000_000)])
        XCTAssertEqual(rows[transcript.lines.count], [span(50_000_000, 59_000_000)])
        XCTAssertEqual(TrimRules.silenceMinimumUS, 300_000_000, "From 5 min of silence")
    }

    func testVoiceReferenceRecordingHasNoTrimEntry() async throws {
        let rig = try await makeRig(words: threeLines(), durationUS: 60_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        try await rig.store.disk.db.write { db in
            try db.execute(sql: "INSERT INTO voiceReferences(meeting) VALUES (?)", arguments: [rig.recordingID.uuidString])
        }
        let (model, note, transcript) = try await trimModel(rig)
        XCTAssertEqual(model.trimAvailability(for: note), .hidden)
        XCTAssertNil(model.trimMenuItem(for: note, transcript: transcript))
        let line = try XCTUnwrap(transcript.lines.first)
        let items = RecordingLine.menuItems(line: line, trim: TranscriptTrim(availability: model.trimAvailability(for: note)) { _ in },
                                            editing: false, play: {}, copy: {}, changeSpeaker: {})
        XCTAssertEqual(items.map(\.title), ["Play at 00:02", "Copy utterance", "Change speaker"])
        model.openTrimEditor(note: note, transcript: transcript, entry: .menu)
        XCTAssertNil(model.trimEditor)
    }

    func testSplitFromTheLineMenuShowsTwoCardsWithinTwoSecondsAndUndoJoinsThem() async throws {
        let rig = try await makeRig(words: threeLines(), durationUS: 60_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        let (model, note, transcript) = try await trimModel(rig)
        try await RecordingEditTests.wait { self.recordingCards(model).count == 1 }
        let bravo = try XCTUnwrap(transcript.lines.first { $0.turn.text == "Bravo words here" })
        model.selectedTab = .transcript
        model.openTrimEditor(note: note, transcript: transcript, entry: .newMeeting(line: bravo.id))
        let editor = try XCTUnwrap(model.trimEditor)
        try await RecordingEditTests.wait { editor.wordsReady }
        let started = ContinuousClock.now
        await editor.confirm(.split)
        try await RecordingEditTests.wait { self.recordingCards(model).count == 2 }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        XCTAssertNil(model.trimEditor)
        XCTAssertEqual(model.undo.toast?.message, "Split into 2 meetings")
        XCTAssertEqual(model.selectedTab, .summary, "Screen 08: part 1 stays open on Summary")
        XCTAssertEqual(model.selectedID, rig.cardID)

        let second = try XCTUnwrap(recordingCards(model).first { $0.id != rig.cardID }?.recording?.recordingID)
        let part2 = try await rig.controller.transcript(for: second)
        XCTAssertEqual(part2.lines.first?.turn.text, "Bravo words here")
        XCTAssertEqual(part2.lines.first?.turn.span.startUS, 0, "Meeting 2 starts at 0:00")
        let part1 = try await rig.controller.transcript(for: rig.recordingID)
        XCTAssertEqual(part1.lines.map(\.turn.text), ["Alpha words here"])

        // The toast says «Undoing…» without buttons until the parts are one again;
        // pressing «Undo split» again meanwhile starts nothing.
        model.undo.undoManager.undo()
        XCTAssertEqual(model.undo.toast?.message, "Undoing…")
        XCTAssertEqual(model.undo.toast?.working, true)
        model.undoSplit(second)
        model.undoSplit(rig.recordingID)
        model.undo.undoToast()
        XCTAssertEqual(model.undo.toast?.message, "Undoing…", "⌘Z and the toast's Undo do not hide it")
        try await RecordingEditTests.wait { self.recordingCards(model).count == 1 && model.undo.toast == nil }
        XCTAssertNil(rig.controller.problem, "No second undo ran into the first")
        let joined = try await rig.controller.transcript(for: rig.recordingID)
        XCTAssertEqual(joined.lines.count, 3)
    }

    func testCutBeforeLandsAndUndoReturnsThePiece() async throws {
        let rig = try await makeRig(words: threeLines(), durationUS: 60_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        let (model, note, transcript) = try await trimModel(rig)
        let bravo = try XCTUnwrap(transcript.lines.first { $0.turn.text == "Bravo words here" })
        model.openTrimEditor(note: note, transcript: transcript, entry: .cutBefore(line: bravo.id))
        let editor = try XCTUnwrap(model.trimEditor)
        try await RecordingEditTests.wait { editor.wordsReady }
        await editor.confirm(.cutBefore)
        XCTAssertNil(model.trimEditor)
        XCTAssertEqual(model.undo.toast?.message, "Recording trimmed")
        let trimmed = try await rig.controller.transcript(for: rig.recordingID)
        XCTAssertEqual(trimmed.lines.first?.turn.text, "Bravo words here")
        XCTAssertEqual(trimmed.lines.first?.turn.span.startUS, 0, "This meeting starts at 0:00")
        XCTAssertEqual(try rig.db.note(rig.cardID)?.durationSeconds, 38)

        // ⌘Z right after the trim.
        model.undo.undoManager.undo()
        try await RecordingEditTests.wait { try rig.db.note(rig.cardID)?.durationSeconds == 60 }
        var back = try await rig.controller.transcript(for: rig.recordingID)
        for _ in 0..<100 where back.lines.count < 3 {
            try await Task.sleep(for: .milliseconds(20))
            back = try await rig.controller.transcript(for: rig.recordingID)
        }
        XCTAssertEqual(back.lines.map(\.turn.text), ["Alpha words here", "Bravo words here", "Charlie words here"])
    }

    /// The window opened on a trimmed recording; the trim is undone (in Settings) before Confirm.
    /// The old boundary never cuts the restored recording: the window opens again on it.
    private func checkStaleBoundary(_ action: TrimAction, entry: (RecordingTranscript.Line) -> TrimEntry, oldCut: Int64) async throws {
        let rig = try await makeRig(words: threeLines(), durationUS: 60_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        let (model, note, transcript) = try await trimModel(rig)
        try await RecordingEditTests.wait { self.recordingCards(model).count == 1 }
        let bravo = try XCTUnwrap(transcript.lines.first { $0.turn.text == "Bravo words here" })
        try await model.commitTrim(rig.recordingID, cardID: rig.cardID, .cutBefore, at: bravo.turn.span.startUS)
        try await RecordingEditTests.wait { try rig.db.note(rig.cardID)?.durationSeconds == 38 }
        await model.refreshTrimSource(for: rig.recordingID)
        let trimmed = try await rig.controller.transcript(for: rig.recordingID)
        let charlie = try XCTUnwrap(trimmed.lines.first { $0.turn.text == "Charlie words here" })
        model.openTrimEditor(note: note, transcript: trimmed, entry: entry(charlie))
        let stale = try XCTUnwrap(model.trimEditor)
        try await RecordingEditTests.wait { stale.wordsReady }
        XCTAssertEqual(stale.cutUS, oldCut)

        model.undo.undoManager.undo()
        try await RecordingEditTests.wait { try rig.db.note(rig.cardID)?.durationSeconds == 60 }
        var restored = try await rig.controller.transcript(for: rig.recordingID)
        for _ in 0..<100 where restored.lines.count < 3 {
            try await Task.sleep(for: .milliseconds(20))
            restored = try await rig.controller.transcript(for: rig.recordingID)
        }
        XCTAssertEqual(restored.lines.last?.turn.span.endUS, 43_100_000, "Charlie ends at 43.1 s again")
        func count(_ table: String) async throws -> Int {
            try await rig.db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM \(table)") } ?? 0
        }
        let before = try await count("recordingEdits")

        XCTAssertTrue(stale.canConfirm(action))
        await stale.confirm(action)
        let editsAfterStale = try await count("recordingEdits"), locksAfterStale = try await count("recordingEditLocks")
        XCTAssertEqual(editsAfterStale, before, "The old boundary wrote nothing")
        XCTAssertEqual(locksAfterStale, 0)
        XCTAssertEqual(try rig.db.note(rig.cardID)?.durationSeconds, 60)
        XCTAssertEqual(recordingCards(model).count, 1)
        let after = try await rig.controller.transcript(for: rig.recordingID)
        XCTAssertEqual(after.lines.map(\.turn.text), ["Alpha words here", "Bravo words here", "Charlie words here"])

        // The window shows the current recording and asks for the place again.
        let fresh = try XCTUnwrap(model.trimEditor)
        XCTAssertFalse(fresh === stale)
        XCTAssertEqual(fresh.source.durationUS, 60_000_000)
        XCTAssertEqual(fresh.lines.last?.endUS, 43_100_000)
        XCTAssertEqual(fresh.notice, MeetDatabase.recordingChanged)
        XCTAssertEqual(fresh.phase, .editing)

        // On the version it shows, Confirm works.
        try await RecordingEditTests.wait { fresh.boundaryReady && fresh.wordsReady }
        let charlieNow = try XCTUnwrap(fresh.lines.last)
        fresh.moveBoundary(to: action == .split ? charlieNow.startUS : bravo.turn.span.startUS)
        XCTAssertTrue(fresh.canConfirm(action))
        await fresh.confirm(action)
        XCTAssertNil(model.trimEditor)
        let editsAfterConfirm = try await count("recordingEdits")
        XCTAssertGreaterThan(editsAfterConfirm, before)
        // The engine refuses the same old basis inside the transaction too, before any lock is written.
        do {
            try await rig.db.markRecordingEdit(UUID(), source: rig.recordingID, second: nil, revision: transcript.revision)
            XCTFail("A stale revision must be refused")
        } catch MeetReadError.invalid(let reason) {
            XCTAssertEqual(reason, MeetDatabase.recordingChanged)
        }
        let locks = try await count("recordingEditLocks")
        XCTAssertEqual(locks, 0)
    }

    func testStaleBoundaryNeverCutsTheRestoredRecording() async throws {
        try await checkStaleBoundary(.cutAfter, entry: { .cutAfter(line: $0.id) }, oldCut: 21_100_000)
    }

    func testStaleBoundaryNeverSplitsTheRestoredRecording() async throws {
        try await checkStaleBoundary(.split, entry: { .newMeeting(line: $0.id) }, oldCut: 20_000_000)
    }

    func testCutAfterKeepsTheChosenLineWhole() async throws {
        let rig = try await makeRig(words: threeLines(), durationUS: 60_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        let (model, note, transcript) = try await trimModel(rig)
        let bravo = try XCTUnwrap(transcript.lines.first { $0.turn.text == "Bravo words here" })
        model.openTrimEditor(note: note, transcript: transcript, entry: .cutAfter(line: bravo.id))
        let editor = try XCTUnwrap(model.trimEditor)
        try await RecordingEditTests.wait { editor.wordsReady }
        XCTAssertEqual(editor.cutUS, bravo.turn.span.endUS)
        await editor.confirm(.cutAfter)
        XCTAssertNil(model.trimEditor)
        let trimmed = try await rig.controller.transcript(for: rig.recordingID)
        XCTAssertEqual(trimmed.lines.map(\.turn.text), ["Alpha words here", "Bravo words here"])
        XCTAssertEqual(trimmed.lines.last?.turn.span.endUS, bravo.turn.span.endUS)
        XCTAssertEqual(try rig.db.note(rig.cardID)?.durationSeconds, 23)
    }

    /// The cards promise exactly the words the trim keeps.
    func testCutAfterInsideALineKeepsTheWordsTheCardShows() async throws {
        let rig = try await makeRig(words: threeLines(), durationUS: 60_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        let (model, note, transcript) = try await trimModel(rig)
        let bravo = try XCTUnwrap(transcript.lines.first { $0.turn.text == "Bravo words here" })
        model.openTrimEditor(note: note, transcript: transcript, entry: .cutAfter(line: bravo.id))
        let editor = try XCTUnwrap(model.trimEditor)
        try await RecordingEditTests.wait { editor.wordsReady }
        try await RecordingEditTests.wait { editor.wave != nil }
        editor.nudge(seconds: -1)
        XCTAssertEqual(editor.cutUS, 22_100_000)
        XCTAssertEqual(editor.quoteBefore, bravo.name + ": «Bravo»")
        XCTAssertEqual(editor.quoteAfter, bravo.name + ": «words here»")
        await editor.confirm(.cutAfter)
        XCTAssertNil(model.trimEditor)
        let trimmed = try await rig.controller.transcript(for: rig.recordingID)
        XCTAssertEqual(trimmed.lines.last?.turn.text, "Bravo")
    }

    /// One mounted transcript equals the stored one after a head cut, its ⌘Z, a split and Undo split.
    func testOneMountedTranscriptFollowsEveryEditOfItsTimeline() async throws {
        // Both tracks take turns: a head cut moves the line ids of one track and keeps the other's.
        let words = phrase("Alpha words here", startingAtUS: 2_000_000, channel: .mic, speaker: nil)
            + phrase("Bravo words", startingAtUS: 12_000_000)
            + phrase("Charlie words here", startingAtUS: 22_000_000, channel: .mic, speaker: nil)
            + phrase("Delta words", startingAtUS: 32_000_000)
            + phrase("Echo words here", startingAtUS: 42_000_000, channel: .mic, speaker: nil)
            + phrase("Foxtrot words", startingAtUS: 52_000_000)
        let rig = try await makeRig(words: words, durationUS: 60_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        let box = MountedTranscriptBox(try await rig.controller.transcript(for: rig.recordingID))
        let open = MountedWindow(MountedTranscript(box: box, cardID: rig.cardID, controller: rig.controller))
        defer { open.close() }
        _ = open.pixels()
        /// The open page draws exactly what a page opened afresh on the stored transcript draws.
        func check(_ step: String, lines: Int) async throws {
            let stored = try await rig.controller.transcript(for: rig.recordingID)
            XCTAssertEqual(stored.lines.count, lines, step)
            box.transcript = stored
            let fresh = MountedWindow(MountedTranscript(box: MountedTranscriptBox(stored), cardID: rig.cardID, controller: rig.controller))
            defer { fresh.close() }
            XCTAssertEqual(open.shown(box), stored.lines.map(RecordingTranscriptView.ShownRows.row), step)
            XCTAssertTrue(open.pixels() == fresh.pixels(), "\(step): the open page shows stale rows")
        }
        _ = try await rig.controller.editRecording(rig.recordingID, .trim(.before, at: 12_000_000))
        try await check("Head cut", lines: 5)
        let pieces = try await XCTUnwrap(rig.controller.store).cutPieces(rig.recordingID)
        _ = try await rig.controller.editRecording(rig.recordingID, .restore(try XCTUnwrap(pieces.first).id))
        try await check("Head restored", lines: 6)
        _ = try await rig.controller.editRecording(rig.recordingID, .split(at: 32_000_000))
        try await check("Part 1 after a split", lines: 3)
        _ = try await rig.controller.editRecording(rig.recordingID, .undoSplit)
        try await check("Undo split", lines: 6)
    }

    /// The silence divider reads silences again after the timeline moved.
    func testSilenceKeyChangesWithEveryEdit() async throws {
        let rig = try await makeRig(words: threeLines(), durationUS: 60_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        let (model, note, _) = try await trimModel(rig)
        try await RecordingEditTests.wait { self.recordingCards(model).count == 1 }
        /// The key the open page's silence task runs under, on the transcript it shows now.
        func key() async throws -> RecordingTranscriptView.SilenceKey {
            let shown = try await rig.controller.transcript(for: rig.recordingID)
            return RecordingTranscriptView.SilenceKey(shown: true, transcript: shown, controller: rig.controller)
        }
        func confirm(_ entry: (RecordingTranscript) -> TrimEntry, _ action: TrimAction) async throws {
            let transcript = try await rig.controller.transcript(for: rig.recordingID)
            model.openTrimEditor(note: note, transcript: transcript, entry: entry(transcript))
            let editor = try XCTUnwrap(model.trimEditor)
            try await RecordingEditTests.wait { editor.wordsReady }
            await editor.confirm(action)
            XCTAssertNil(model.trimEditor)
        }
        func bravo(_ transcript: RecordingTranscript) -> String { transcript.lines.first { $0.turn.text == "Bravo words here" }!.id }
        var keys = [try await key()]
        func step(_ name: String) async throws {
            let next = try await key()
            XCTAssertFalse(keys.contains(next), "\(name): the dividers keep the silences of an earlier timeline")
            keys.append(next)
        }
        try await confirm({ .cutBefore(line: bravo($0)) }, .cutBefore)
        try await step("Head cut")
        model.undo.undoManager.undo()
        try await RecordingEditTests.wait { try rig.db.note(rig.cardID)?.durationSeconds == 60 }
        try await step("Undo of the head cut")
        try await confirm({ .newMeeting(line: bravo($0)) }, .split)
        try await RecordingEditTests.wait { self.recordingCards(model).count == 2 }
        try await step("Split")
        model.undo.undoManager.undo()
        try await RecordingEditTests.wait { self.recordingCards(model).count == 1 }
        try await step("Undo split")
    }

    func testRefusedEditLeavesTheMeetingUnchangedAndTheWindowExplainsIt() async throws {
        let rig = try await makeRig(words: threeLines(), durationUS: 60_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        let (model, _, _) = try await trimModel(rig)
        // No speech after 50 s: the engine refuses the split.
        do {
            try await model.commitTrim(rig.recordingID, cardID: rig.cardID, .split, at: 50_000_000)
            XCTFail("The engine should refuse")
        } catch {}
        XCTAssertNil(rig.controller.problem, "The window shows its own failure (screen 07), not the recording dialog")
        XCTAssertNil(model.undo.toast)
        XCTAssertEqual(recordingCards(model).count, 1)
        XCTAssertEqual(try rig.db.note(rig.cardID)?.durationSeconds, 60)
        let after = try await rig.controller.transcript(for: rig.recordingID)
        XCTAssertEqual(after.lines.count, 3)
    }

    func testAgentGetsNoTrimOrSplitOperation() throws {
        let db = try MeetDatabase(url: nil)
        let server = MeetMCPServer(database: db)
        let wire = try XCTUnwrap(server.handle(MCPJSON.string(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any])
        let tools = try XCTUnwrap((object["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let names = tools.compactMap { $0["name"] as? String }
        XCTAssertFalse(names.contains { $0.contains("trim") || $0.contains("split") || $0.contains("cut") })
    }
}

/// One transcript view kept mounted while its transcript changes, as on the open Transcript tab.
@MainActor @Observable private final class MountedTranscriptBox {
    var transcript: RecordingTranscript
    var shown: [String] = []
    init(_ transcript: RecordingTranscript) { self.transcript = transcript }
}

@MainActor private final class MountedWindow {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
    init<V: View>(_ view: V) {
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = NSHostingView(rootView: view.environment(\.meetNativeControls, false).environment(\.colorScheme, .light))
    }
    func settle() {
        for _ in 0..<8 { window.contentView?.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }
    func shown(_ box: MountedTranscriptBox) -> [String] { settle(); return box.shown }
    func pixels() -> Data {
        settle()
        guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return Data() }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap.tiffRepresentation ?? Data()
    }
    func close() { window.close() }
}

private struct MountedTranscript: View {
    let box: MountedTranscriptBox
    let cardID: UUID
    let controller: MeetingRecording
    var body: some View {
        ScrollView {
            RecordingTranscriptView(transcript: box.transcript, cardID: cardID, controller: controller, marks: [:], openPromise: { _ in })
        }
        .onPreferenceChange(RecordingTranscriptView.ShownRows.self) { rows in MainActor.assumeIsolated { box.shown = rows } }
    }
}
