import Foundation
import GRDB
import SwiftUI
import XCTest
import WhisprCore
@testable import WhisprMeetings
@testable import MeetKit

/// The part's «…» menu, «Restore trimmed» sheet, and the Summary tab of a part
/// or a trimmed recording and the «Restore until …» link of a cut quote.
extension PromiseQuoteSourcesTests {
    private func editState(_ rig: Rig, _ recording: UUID) throws -> RecordingEditState {
        try rig.db.writer.read { try MeetDatabase.recordingEditState(recording: recording, now: Date(), in: $0) }
    }

    private func menu(_ state: RecordingEditState) -> [MeetGlassMenuItem] {
        state.menuItems(undoSplit: {}, restoreTrimmed: {})
    }

    func testUndoSplitOnlyOnPartsAndRestoreTrimmedOnlyWithStoredPieces() async throws {
        let words = phrase("Alpha words here", startingAtUS: 2_000_000, speaker: 7)
            + phrase("Bravo words here", startingAtUS: 22_000_000, speaker: 7)
            + phrase("Charlie words here", startingAtUS: 42_000_000, speaker: 7)
        let rig = try await makeRig(words: words, durationUS: 60_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        let a = rig.recordingID
        XCTAssertEqual(try editState(rig, a), RecordingEditState(recordingID: a))
        XCTAssertEqual(menu(try editState(rig, a)).map(\.id), [])
        _ = try await rig.db.setSummary(id: rig.cardID, markdown: "Old summary")

        let b = try await rig.controller.editRecording(a, .split(at: 20_000_000))
        for part in [a, b] {
            let state = try editState(rig, part)
            XCTAssertEqual(state.undo, .available)
            XCTAssertFalse(state.hasPieces)
            XCTAssertEqual(state.rewrite, .split)
            XCTAssertEqual(menu(state).map(\.title), ["Undo split"])
            XCTAssertEqual(menu(state).map(\.enabled), [true])
        }
        // The last 10 s of the second part hold no words: a stored piece without speech.
        let silence = try await rig.controller.editRecording(b, .trim(.after, at: 30_000_000))
        let trimmed = try editState(rig, b)
        XCTAssertTrue(trimmed.hasPieces)
        XCTAssertEqual(menu(trimmed).map(\.title), ["Undo split", "Restore trimmed…"])
        XCTAssertEqual(menu(trimmed).map(\.lucide), ["undo-2", "rotate-ccw"])
        XCTAssertFalse(try editState(rig, a).hasPieces, "The piece is the second part's")

        // A meeting that was never split shows only «Restore trimmed…» and asks for a new summary
        // only after speech was cut.
        let other = try await addRecording(to: rig, words: phrase("Opening remarks", startingAtUS: 2_000_000)
                                                + phrase("Main topic now", startingAtUS: 20_000_000),
                                           durationUS: 40_000_000, title: "Other Meeting",
                                           start: Self.baseStart.addingTimeInterval(7200))
        _ = try await rig.db.setSummary(id: RecordingNote.id(other), markdown: "Other summary")
        let speech = try await rig.controller.editRecording(other, .trim(.before, at: 10_000_000))
        let cut = try editState(rig, other)
        XCTAssertNil(cut.undo)
        XCTAssertEqual(cut.rewrite, .trimmed)
        XCTAssertEqual(menu(cut).map(\.title), ["Restore trimmed…"])
        try await rig.controller.editRecording(other, .restore(speech))
        XCTAssertEqual(try editState(rig, other), RecordingEditState(recordingID: other))
        XCTAssertEqual(try editState(rig, b).rewrite, .split, "A split part keeps the split text")
        _ = silence
    }

    /// A meeting that never had a summary keeps the usual «No summary yet» after a split or a cut.
    func testEditsOfAMeetingWithoutSummaryDoNotAskToRewriteIt() async throws {
        let words = phrase("Alpha words here", startingAtUS: 2_000_000, speaker: 7)
            + phrase("Bravo words here", startingAtUS: 22_000_000, speaker: 7)
        let rig = try await makeRig(words: words, durationUS: 40_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        let a = rig.recordingID
        let b = try await rig.controller.editRecording(a, .split(at: 20_000_000))
        for part in [a, b] {
            let state = try editState(rig, part)
            XCTAssertEqual(state.undo, .available)
            XCTAssertNil(state.rewrite, "Nothing was hidden, so nothing needs rewriting")
        }
        _ = try await rig.controller.editRecording(b, .trim(.before, at: 5_000_000))
        XCTAssertNil(try editState(rig, b).rewrite)

        let other = try await addRecording(to: rig, words: phrase("Opening remarks", startingAtUS: 2_000_000)
                                                + phrase("Main topic now", startingAtUS: 20_000_000),
                                           durationUS: 40_000_000, title: "Other Meeting",
                                           start: Self.baseStart.addingTimeInterval(7200))
        _ = try await rig.controller.editRecording(other, .trim(.before, at: 10_000_000))
        let cut = try editState(rig, other)
        XCTAssertTrue(cut.hasPieces)
        XCTAssertNil(cut.rewrite, "Speech was cut, but there was no summary to lose")
    }

    /// With a summary before the edit, both parts and a cut meeting ask for a new one as before,
    /// also a part split off a part.
    func testEditsHidingASummaryAskToRewriteItOnEveryPart() async throws {
        let words = phrase("Alpha words here", startingAtUS: 2_000_000, speaker: 7)
            + phrase("Bravo words here", startingAtUS: 22_000_000, speaker: 7)
            + phrase("Charlie words here", startingAtUS: 42_000_000, speaker: 7)
        let rig = try await makeRig(words: words, durationUS: 60_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        _ = try await rig.db.setSummary(id: rig.cardID, markdown: "Old summary")
        let a = rig.recordingID
        let b = try await rig.controller.editRecording(a, .split(at: 20_000_000))
        let c = try await rig.controller.editRecording(b, .split(at: 20_000_000))
        for part in [a, b, c] { XCTAssertEqual(try editState(rig, part).rewrite, .split) }

        let other = try await addRecording(to: rig, words: phrase("Opening remarks", startingAtUS: 2_000_000)
                                                + phrase("Main topic now", startingAtUS: 20_000_000),
                                           durationUS: 40_000_000, title: "Other Meeting",
                                           start: Self.baseStart.addingTimeInterval(7200))
        _ = try await rig.db.setSummary(id: RecordingNote.id(other), markdown: "Other summary")
        _ = try await rig.controller.editRecording(other, .trim(.before, at: 10_000_000))
        XCTAssertEqual(try editState(rig, other).rewrite, .trimmed)
        // The expired cut erases the saved summary with it; the tab still asks as before.
        try await rig.db.expireRecordingPieces(now: Date().addingTimeInterval(31 * 86_400))
        XCTAssertEqual(try editState(rig, other).rewrite, .trimmed)
    }

    func testUnavailableUndoSplitIsGreyWithReasonOnHover() async throws {
        let words = phrase("Alpha words here", startingAtUS: 2_000_000, speaker: 7)
            + phrase("Bravo words here", startingAtUS: 22_000_000, speaker: 7)
            + phrase("Charlie words here", startingAtUS: 42_000_000, speaker: 7)
        let rig = try await makeRig(words: words, durationUS: 60_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        _ = try await rig.db.setSummary(id: rig.cardID, markdown: "Old summary")
        let a = rig.recordingID
        let b = try await rig.controller.editRecording(a, .split(at: 20_000_000))
        let c = try await rig.controller.editRecording(b, .split(at: 20_000_000))
        let later = try editState(rig, a)
        XCTAssertEqual(later.undo, .unavailable("Undo the later split first"))
        let item = try XCTUnwrap(menu(later).first)
        XCTAssertEqual(item.title, "Undo split")
        XCTAssertFalse(item.enabled)
        XCTAssertEqual(item.reason, "Undo the later split first")
        XCTAssertEqual(try editState(rig, b).undo, .available)
        XCTAssertEqual(try editState(rig, c).undo, .available)

        try await rig.controller.delete(c)
        for part in [a, b] {
            let state = try editState(rig, part)
            XCTAssertEqual(state.undo, .unavailable("A part was deleted"))
            XCTAssertEqual(menu(state).first?.reason, "A part was deleted")
            XCTAssertEqual(menu(state).first?.enabled, false)
            XCTAssertEqual(state.rewrite, .split, "A final split still asks for a new summary")
        }
    }

    func testRestoreFromTheListReturnsThePieceAndKeepsEditsMadeAfterTheCut() async throws {
        let words = phrase("Opening remarks first", startingAtUS: 2_000_000, speaker: 7)
            + phrase("Main topic now", startingAtUS: 20_000_000, speaker: 7)
        let rig = try await makeRig(words: words, durationUS: 40_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        let id = rig.recordingID
        let head = try await rig.controller.editRecording(id, .trim(.before, at: 10_000_000))
        let tail = try await rig.controller.editRecording(id, .trim(.after, at: 25_000_000))
        // Edits after the cut: the voice gets a name, the card a new title.
        let cut = try await rig.controller.transcript(for: id)
        try await rig.controller.edit(.create("Sage Wren", for: .group(7)), in: cut)
        try rig.db.updateCard(rig.cardID, title: "Renamed After Cut")

        let list = RestoreTrimmedModel(recordingID: id, controller: rig.controller, database: rig.db,
                                       date: { _ in "Dec 18" })
        var emptied = false
        list.onEmpty = { emptied = true }
        await list.load()
        XCTAssertFalse(list.loading)
        XCTAssertNil(list.error)
        XCTAssertEqual(Set(list.rows.map(\.id)), [head, tail])
        XCTAssertEqual(list.rows.first { $0.id == head }?.title, "Start of recording · 10 s")
        XCTAssertEqual(list.rows.first { $0.id == tail }?.title, "End of recording · 5 s, no speech")
        XCTAssertEqual(list.rows.first?.detail, "Cut Dec 18 · Deleted on Dec 18")

        // Any order: the later cut first. While it runs its button says «Restoring…» and
        // another press starts nothing.
        XCTAssertEqual(list.buttonTitle(tail), "Restore")
        let first = Task { await list.restore(tail) }
        while list.restoring == nil { await Task.yield() }
        XCTAssertEqual(list.buttonTitle(tail), "Restoring…")
        XCTAssertEqual(list.buttonTitle(head), "Restore")
        await list.restore(tail)
        await list.restore(head)
        await first.value
        XCTAssertNil(list.error)
        XCTAssertNil(rig.controller.problem, "No second restore ran into the first")
        XCTAssertEqual(list.rows.map(\.id), [head])
        XCTAssertFalse(emptied)
        await list.restore(head)
        XCTAssertEqual(list.rows.map(\.id), [head], "The leaving sheet keeps its last row")
        XCTAssertTrue(emptied)
        XCTAssertNil(list.restoring)

        let back = try await rig.controller.transcript(for: id)
        XCTAssertEqual(back.lines.first { $0.turn.text.contains("Opening") }?.name, "Sage Wren")
        XCTAssertEqual(back.lines.first { $0.turn.text.contains("Main") }?.name, "Sage Wren")
        XCTAssertEqual(try rig.db.note(rig.cardID)?.title, "Renamed After Cut")
        XCTAssertEqual(try rig.db.note(rig.cardID)?.durationSeconds, 40)
        XCTAssertEqual(try editState(rig, id), RecordingEditState(recordingID: id))
    }

    func testOpenPartAsksForANewSummaryThroughTheModelObservation() async throws {
        let words = phrase("Alpha words here", startingAtUS: 2_000_000, speaker: 7)
            + phrase("Bravo words here", startingAtUS: 22_000_000, speaker: 7)
        let rig = try await makeRig(words: words, durationUS: 40_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        _ = try await rig.db.setSummary(id: rig.cardID, markdown: "Old summary")
        let model = MeetModel(source: ImportSource([[]]), database: rig.db,
                              preferences: MemoryFeedPreferences(Self.baseStart.addingTimeInterval(-86400)),
                              timeZone: .gmt, now: { Self.baseStart.addingTimeInterval(3600) })
        model.selectedID = rig.cardID
        try await RecordingEditTests.wait { model.selectedNote?.recording?.recordingID == rig.recordingID }
        let note = try XCTUnwrap(model.selectedNote)
        XCTAssertNil(model.summaryRewrite(for: note))
        XCTAssertEqual(model.recordingEditActions(for: note).map(\.id), [], "No recording controller in this model")

        _ = try await rig.controller.editRecording(rig.recordingID, .split(at: 20_000_000))
        try await RecordingEditTests.wait { model.summaryRewrite(for: note) == .split }
        XCTAssertNil(model.selectedSummary, "The old summary is hidden by the split")
        XCTAssertEqual(SummaryPresentation.rewriteTitle, "Summary needs rewriting")
        XCTAssertEqual(SummaryPresentation.rewriteDetail(.split),
                       "This meeting was split, so the old summary no longer fits. Ask your agent to summarize this note again through MCP. The summary will appear here.")
        XCTAssertTrue(SummaryPresentation.rewriteDetail(.trimmed)
            .hasPrefix("Part of this recording was trimmed, so the old summary may no longer fit."))
        // Leaving the card drops its state; the next card starts clean.
        model.selectedID = nil
        try await RecordingEditTests.wait { model.selectedRecordingEdits == .none }
    }

    /// Rows follow the place of each cut on the recording, never the order of cutting.
    func testRestoreListShowsCutsInRecordingOrder() async throws {
        let words = phrase("Opening remarks first", startingAtUS: 2_000_000, speaker: 7)
            + phrase("Main topic now", startingAtUS: 20_000_000, speaker: 7)
        let rig = try await makeRig(words: words, durationUS: 40_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        let id = rig.recordingID
        // The end goes first, then the start, then a later cut of the end just before the first one.
        let end = try await rig.controller.editRecording(id, .trim(.after, at: 30_000_000), now: Self.clock)
        let start = try await rig.controller.editRecording(id, .trim(.before, at: 10_000_000), now: Self.clock.addingTimeInterval(60))
        let nearEnd = try await rig.controller.editRecording(id, .trim(.after, at: 15_000_000), now: Self.clock.addingTimeInterval(120))
        let list = RestoreTrimmedModel(recordingID: id, controller: rig.controller, database: rig.db, date: { _ in "Dec 18" })
        await list.load()
        XCTAssertEqual(list.rows.map(\.id), [start, nearEnd, end])
        XCTAssertEqual(list.rows.map(\.title), ["Start of recording · 10 s", "End of recording · 5 s, no speech",
                                                "End of recording · 10 s, no speech"])
    }

    /// Fifteen cuts at the 640 pt minimum window height scroll inside the sheet; Done stays visible.
    func testLongRestoreListScrollsAndKeepsDoneInTheWindow() async throws {
        let rig = try await makeRig(words: phrase("Alpha words here", startingAtUS: 2_000_000, speaker: 7), durationUS: 40_000_000)
        let list = RestoreTrimmedModel(recordingID: rig.recordingID, controller: rig.controller, database: rig.db, date: { _ in "Jan 17" })
        let expires = Self.baseStart.addingTimeInterval(CutPiece.retention)
        list.show((0..<15).map { index in
            TrimmedPieceRow.make(id: UUID(), edge: index == 0 ? .before : nil, durationUS: 4_000_000, hasSpeech: true,
                                 expiresAt: expires, date: { _ in "Jan 17" })
        })
        let window = CGSize(width: 800, height: 640)
        var frames: [String: CGRect] = [:]
        let measured = RestoreTrimmedSheet(list: list, done: {})
            .frame(width: window.width, height: window.height)
            .environment(\.meetNativeControls, false)
            .environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
        _ = try XCTUnwrap(ImageRenderer(content: measured).cgImage)
        let done = try XCTUnwrap(frames["restore-trimmed-done"], "\(frames)")
        let rows = try XCTUnwrap(frames["restore-trimmed-rows"], "\(frames)")
        XCTAssertGreaterThanOrEqual(done.minY, 0)
        XCTAssertLessThanOrEqual(done.maxY, window.height, "Done is inside the window: \(done)")
        XCTAssertLessThan(rows.height, 15 * 52, "The list scrolls instead of growing: \(rows)")
        XCTAssertLessThan(rows.maxY, done.minY)

        // Two cuts still show every row without scrolling.
        list.show(Array(list.rows.prefix(2)))
        _ = try XCTUnwrap(ImageRenderer(content: measured).cgImage)
        let short = try XCTUnwrap(frames["restore-trimmed-rows"])
        XCTAssertGreaterThan(short.height, 2 * 52 - 1, "\(short)")
        XCTAssertLessThan(short.height, 3 * 52, "\(short)")
    }

    /// The feed drops the second card before the engine finishes cleanup;
    /// the open part must land on the joined meeting, never on the feed.
    func testUndoSplitFromTheSecondPartStaysOnTheJoinedMeeting() async throws {
        let words = phrase("Alpha words here", startingAtUS: 2_000_000, speaker: 7)
            + phrase("Bravo words here", startingAtUS: 22_000_000, speaker: 7)
        let rig = try await makeRig(words: words, durationUS: 40_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(rig.db),
                              preferences: MemoryFeedPreferences(Self.baseStart.addingTimeInterval(-86400)),
                              timeZone: .gmt, now: { Self.baseStart.addingTimeInterval(3600) }, recordings: rig.controller)
        let second = try await rig.controller.editRecording(rig.recordingID, .split(at: 20_000_000))
        let secondCard = RecordingNote.id(second)
        model.selectedID = secondCard
        try await RecordingEditTests.wait { model.selectedRecordingEdits.undo == .available }
        var visited: [UUID?] = []
        let watch = Task { @MainActor in
            while !Task.isCancelled {
                if visited.last != model.selectedID { visited.append(model.selectedID) }
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        defer { watch.cancel() }
        model.undoSplit(second)
        try await RecordingEditTests.wait { model.selectedID != secondCard }
        try await RecordingEditTests.wait { model.selectedNote?.recording?.recordingID == rig.recordingID }
        XCTAssertEqual(model.selectedID, rig.cardID)
        XCTAssertFalse(visited.contains(nil), "The feed never opens between the parts: \(visited)")
        XCTAssertNil(model.recordings?.problem)
    }
}

@MainActor final class PartMenuLayoutTests: XCTestCase {
    func testPartMenuGroupsEditsBetweenRenameAndDeleteLikeScreen10() {
        let state = RecordingEditState(recordingID: UUID(), undo: .unavailable("Undo the later split first"), hasPieces: true)
        let edits = state.menuItems(undoSplit: {}, restoreTrimmed: {})
        let bar = MeetWindowTopBar(copyTranscript: TranscriptCopy(transcript: .ready("Text")), rename: {},
                                   deleteRecording: {}, editActions: edits)
        let items = bar.noteActions
        XCTAssertEqual(items.map(\.title), ["Rename", "Copy transcript", "Undo split", "Restore trimmed…", "Delete recording"])
        XCTAssertEqual(items.map(\.separated), [false, false, true, false, true])
        XCTAssertEqual(items.map(\.enabled), [true, true, false, true, true])
        XCTAssertEqual(items[2].reason, "Undo the later split first")
        XCTAssertTrue(items.allSatisfy { $0.iconColor == .textPrimary }, "Icons take the text colour (owner taste)")
        // Keyboard navigation skips the grey item.
        XCTAssertEqual(MeetGlassMenuNavigation.next(from: 1, direction: 1, items: items), 3)

        // An ordinary recording keeps its menu as before: no edits, no extra hairlines.
        let plain = MeetWindowTopBar(copyTranscript: TranscriptCopy(transcript: .ready("Text")), rename: {}, deleteRecording: {})
        XCTAssertEqual(plain.noteActions.map(\.title), ["Rename", "Copy transcript", "Delete recording"])
        XCTAssertEqual(plain.noteActions.map(\.separated), [false, false, false])
    }

    func testTrimmedRowsReadLikeScreen11() {
        let piece = UUID()
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX"); format.timeZone = .gmt; format.dateFormat = "MMM d"
        let expires = calendarDate("2027-01-17T09:00:00Z")
        let start = TrimmedPieceRow.make(id: piece, edge: .before, durationUS: 48_200_000, hasSpeech: true,
                                         expiresAt: expires, date: format.string(from:))
        XCTAssertEqual(start.title, "Start of recording · 48 s")
        XCTAssertEqual(start.detail, "Cut Dec 18 · Deleted on Jan 17")
        let end = TrimmedPieceRow.make(id: piece, edge: .after, durationUS: 4_000_000, hasSpeech: false,
                                       expiresAt: expires, date: format.string(from:))
        XCTAssertEqual(end.title, "End of recording · 4 s, no speech")
    }

    func testRestoreUntilLinkOpensTheSourceMeetingsList() {
        let promises = PromisesModel(store: InMemoryPromisesStore(), timeZone: .gmt, now: { Date() })
        let recording = UUID()
        let cut = PromiseQuoteState.cut(sourceMeetingTitle: "Weekly Sync", restoreUntil: Date(), recordingID: recording, pieceID: UUID())
        XCTAssertNil(promises.restoreAction(cut), "Nothing to open without the app's list")
        var opened: [UUID] = []
        promises.openRestoreTrimmed = { opened.append($0) }
        promises.restoreAction(cut)?()
        XCTAssertEqual(opened, [recording])
        XCTAssertNil(promises.restoreAction(.visible))
        XCTAssertNil(promises.restoreAction(.deleted(sourceMeetingTitle: "Weekly Sync", deletedAt: Date())))
    }
}
