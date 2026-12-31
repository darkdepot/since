import XCTest
@testable import MeetKit

@MainActor final class SummaryPresentationTests: XCTestCase {
    let id = UUID(uuidString: "ABCDEFAB-CDEF-ABCD-EFAB-CDEFABCDEFAB")!
    let now = calendarDate("2026-11-10T12:00:00Z")
    func summary(_ body: String) -> NoteSummary { .init(id: id, body: body, writtenAt: "2026-10-28T07:12:00.000Z") }
    func testNilEmptySpacesAndNewlinesUseEmptyStateButRealContentIsNotTrimmed() {
        let rows: [NoteSummary?] = [nil, summary(""), summary("  "), summary(" \n\r\t \n")]
        for row in rows { XCTAssertFalse(row?.hasContent == true) }
        let row = summary(" \n# Kept \n")
        XCTAssertTrue(row.hasContent); XCTAssertEqual(row.body, " \n# Kept \n")
        XCTAssertEqual(SummaryPresentation.emptyTitle, "No summary yet")
        XCTAssertEqual(SummaryPresentation.emptyDetail, "Ask your agent to summarize this meeting through MCP. The summary will appear here.")
    }
    func testInitialTabMatrixIncludesFutureOngoingRecordedAndExactEndBoundary() throws {
        let recording = MeetNoteSummary(id: id, plaudID: "fixture", title: "Встреча Quarry", plaudTitle: "Встреча Quarry", manualTitle: nil,
            start: MeetDatabase.timestamp(now.addingTimeInterval(-7200)), durationSeconds: 600, transcriptStatus: .ready)
        let past = MeetMeeting(event: meetingEvent("past", now.addingTimeInterval(-7200)))
        let future = MeetMeeting(event: meetingEvent("future", now.addingTimeInterval(7200)))
        let ongoing = MeetMeeting(event: meetingEvent("ongoing", now.addingTimeInterval(-1800)))
        let exactEnd = MeetMeeting(event: meetingEvent("boundary", now.addingTimeInterval(-3600)))
        XCTAssertEqual(exactEnd.endDate, now)
        for (meeting, record, body, enabled, expected) in [
            (past, Optional<MeetNoteSummary>.none, Optional("Summary"), false, NoteTab.summary),
            (past, nil, nil, false, .transcript), (past, nil, " \n\t", false, .transcript),
            (future, nil, "Summary", false, .transcript), (future, nil, "Summary", true, .notes),
            (ongoing, nil, "Summary", false, .transcript), (ongoing, nil, nil, true, .notes),
            (future, recording, "Summary", true, .notes), (future, recording, nil, true, .notes),
            (exactEnd, nil, "Summary", true, .summary), (exactEnd, nil, nil, true, .transcript)
        ] {
            let note = NoteFeedItem(recording: record, meeting: meeting)
            XCTAssertEqual(NoteTab.initial(for: note, summary: body.map(summary), now: now, notesEnabled: enabled), expected)
        }
        let plain = NoteFeedItem(recording: recording, meeting: nil)
        XCTAssertEqual(NoteTab.initial(for: plain, summary: summary("S"), now: now, notesEnabled: true), .summary)
        XCTAssertEqual(NoteTab.initial(for: plain, summary: nil, now: now, notesEnabled: true), .transcript)
    }
    func testCopyPromptIsExactAndKeepsUppercaseCardID() {
        let expected = "Read the meeting «Встреча Quarry» (2026-10-28, id: ABCDEFAB-CDEF-ABCD-EFAB-CDEFABCDEFAB) through the Since MCP: open it with get_meeting and read the transcript with get_transcript. Then write a summary of the meeting in GitHub-flavored markdown, in the language of the meeting, and save it with save_summary for this meeting (title: «Встреча Quarry», date: 2026-10-28, id: ABCDEFAB-CDEF-ABCD-EFAB-CDEFABCDEFAB). Saving replaces any earlier summary of this meeting. If the Since MCP is not available, tell me instead of guessing."
        XCTAssertEqual(SummaryPresentation.prompt(title: "Встреча Quarry", date: "2026-10-28", id: id), expected)
    }
    func testSignatureUsesWrittenTimeAppZoneAndYearOnlyOutsideCurrentLocalYear() throws {
        let db = try MeetDatabase(url: nil)
        let zone = try XCTUnwrap(TimeZone(identifier: "Etc/GMT-8"))
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now), timeZone: zone, now: { self.now })
        XCTAssertEqual(model.summarySignature(summary("S")), "Written by your agent via MCP · Oct 28, 15:12")
        XCTAssertEqual(model.summarySignature(.init(id: id, body: "S", writtenAt: "2025-10-28T07:12:00.000Z")), "Written by your agent via MCP · Oct 28, 2025, 15:12")
        let la = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        XCTAssertEqual(SummaryPresentation.dateFormat(writtenAt: calendarDate("2025-12-31T08:00:00Z"), now: calendarDate("2026-01-01T01:00:00Z"), timeZone: la), "MMM d, HH:mm")
    }
    func testCopyWritesOriginalMarkdownAndRepeatRestartsConfirmationAndDisappearCancelsIt() async {
        let sleeper = ManualSummarySleep()
        let feedback = SummaryCopyFeedback(sleep: sleeper.sleep)
        let raw = "| Статья | Доля |\n| --- | ---: |\n| Билеты | 62% |\n\n```csv\na,b\n1,2\n```\n\n![Demo](https://example.com/a.png)\n"
        var writes: [String] = []
        feedback.perform(raw, write: { writes.append($0) })
        await sleeper.waitForCount(1)
        XCTAssertEqual(writes, [raw]); XCTAssertNotEqual(raw, SummaryDisplay.prepare(raw))
        XCTAssertTrue(feedback.copied)
        feedback.perform(raw, write: { writes.append($0) })
        await sleeper.waitForCount(2)
        sleeper.finish(0); await Task.yield()
        XCTAssertTrue(feedback.copied, "Finishing cancelled first delay must not reset the second click")
        sleeper.finish(1)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(feedback.copied)
        let prompt = SummaryPresentation.prompt(title: "Встреча Quarry", date: "2026-10-28", id: id)
        feedback.perform(prompt, write: { writes.append($0) })
        await sleeper.waitForCount(3)
        XCTAssertEqual(writes, [raw, raw, prompt])
        XCTAssertEqual(sleeper.durations, [.milliseconds(2000), .milliseconds(2000), .milliseconds(2000)])
        feedback.cancel(); XCTAssertFalse(feedback.copied)
        sleeper.finish(2); await Task.yield(); XCTAssertFalse(feedback.copied)
    }
}
@MainActor private final class ManualSummarySleep {
    private var pending: [Int: CheckedContinuation<Void, Error>] = [:]
    private(set) var durations: [Duration] = []
    func sleep(_ duration: Duration) async throws {
        let index = durations.count; durations.append(duration)
        try await withCheckedThrowingContinuation { pending[index] = $0 }
    }
    func finish(_ index: Int) { pending.removeValue(forKey: index)?.resume() }
    func waitForCount(_ count: Int) async {
        for _ in 0..<200 { if durations.count >= count { return }; await Task.yield() }
        XCTAssertEqual(durations.count, count)
    }
}
