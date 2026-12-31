import AppKit
import Foundation
import GRDB
import MarkdownEngine
import SwiftUI
import XCTest
@testable import SinceMeetings
@testable import SinceKit

extension RecordingEditTests {
    final class SplitKeyWindow: NSWindow { override var isKeyWindow: Bool { true } }

    func findSplitEditor(_ root: NSView) -> NSTextView? {
        if let text = root as? NSTextView, text.delegate is NativeTextViewCoordinator { return text }
        for view in root.subviews { if let text = findSplitEditor(view) { return text } }
        return nil
    }

    func mountSplitEditor(_ model: NotesModel, id: UUID, text: String? = nil) async throws -> (NSWindow, NSTextView) {
        _ = NSApplication.shared
        if let text { try model.setBody(text, for: id) }
        let owner = UUID()
        try model.mountPage(owner: owner, id: id)
        let page = try XCTUnwrap(model.page)
        let host = NSHostingView(rootView: NotesEditor(model: model, owner: owner, id: page.id,
                                                       document: page.document, text: try XCTUnwrap(page.editorText)))
        let window = SplitKeyWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
                                    styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
            if model.cardID == id, let editor = findSplitEditor(host) { return (window, editor) }
        }
        XCTFail("NotesEditor must attach its real engine NSTextView")
        return (window, try XCTUnwrap(findSplitEditor(host)))
    }
    private func splitEvent(_ id: String, offsetSeconds: TimeInterval, calendar: String = "cal-a",
                            title: String? = nil, duration: TimeInterval = 3600,
                            boundary: Date? = nil) -> CalendarEvent {
        let base = boundary ?? Self.start.addingTimeInterval(0.5)
        let eventStart = base.addingTimeInterval(offsetSeconds)
        return CalendarEvent(
            calendarItemExternalID: id,
            calendarID: calendar,
            calendarTitle: "Work",
            title: title ?? id,
            start: eventStart,
            end: eventStart.addingTimeInterval(duration),
            attendees: ["Jordan Vale"]
        )
    }

    private func makeModelWithCalendars(for f: Fixture, events: [CalendarEvent],
                                        calendars: [SourceCalendar] = [SourceCalendar(id: "cal-a", title: "Work", account: "Main")],
                                        disabledIDs: Set<String> = [],
                                        access: CalendarAccess = .fullAccess) async -> (AppModel, CalendarModel) {
        let source = FakeCalendarSource(access: access, calendars: calendars, events: events)
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let preferences = CalendarPreferences(defaults: defaults)
        preferences.disabledIDs = disabledIDs
        let clock = FakeCalendarClock(Self.start.addingTimeInterval(7200), timeZone: .gmt)
        let calendarModel = CalendarModel(source: source, preferences: preferences, clock: clock)
        let model = AppModel(source: ImportSource([[]]), databaseResult: .success(f.db),
                              preferences: MemoryFeedPreferences(.distantPast), timeZone: .gmt,
                              now: { Self.start.addingTimeInterval(7200) }, recordings: f.controller)
        model.configureMeetings(calendarModel)
        await calendarModel.refresh()
        return (model, calendarModel)
    }

    func testSplitAttachesToSingleEmptyCalendarEventWithServiceProfile() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }

        let space = try f.db.createSpace(name: "Engineering")
        try f.db.setCalendarSpace(space.id, calendarID: "cal-a")

        let event = splitEvent("sync-jordan", offsetSeconds: 300, title: "Sync with Jordan")
        let meetingID = try f.db.openMeeting(event)
        XCTAssertEqual(meetingID, event.meetingID)
        // `openMeeting` writes both the service profile row `(id, tileColor)` and a rule-placed space.
        let hasServiceProfileOnly = try await f.db.writer.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM noteProfiles WHERE id = ? AND description IS NULL AND icon IS NULL)
                """, arguments: [meetingID.uuidString]) == true
        }
        XCTAssertTrue(hasServiceProfileOnly)
        XCTAssertEqual(try f.db.cardSpace(meetingID)?.source, .rule)

        let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
        let nextCard = RecordingNote.id(second)
        let snapshot = try f.db.meetingSnapshot()
        XCTAssertEqual(snapshot.links, [NoteMeeting(noteID: nextCard, meetingID: meetingID, link: .auto)])

        let resolved = ResolvedMeetings(snapshot: snapshot)
        XCTAssertEqual(resolved.cards.count, 2)
        let card = try XCTUnwrap(resolved.cardsByID[nextCard])
        XCTAssertEqual(card.meeting?.id, meetingID)
        XCTAssertEqual(card.title, "Sync with Jordan")
        XCTAssertEqual(card.attendees, ["Jordan Vale"])
        XCTAssertEqual(card.recording?.date, Self.start.addingTimeInterval(0.5))
        XCTAssertEqual(try f.db.cardSpace(nextCard)?.spaceID, space.id)
    }

    func testSplitCalendarEventWindowBoundaries() async throws {
        let cases: [(offset: TimeInterval, shouldAttach: Bool)] = [
            (-900, true),
            (900, true),
            (-901, false),
            (901, false)
        ]
        for entry in cases {
            let f = try await fixture()
            let task = try await f.launch()
            let event = splitEvent("edge-\(Int(entry.offset))", offsetSeconds: entry.offset, title: "Edge")
            let meetingID = try f.db.openMeeting(event)
            let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
            let nextCard = RecordingNote.id(second)
            let links = try f.db.meetingSnapshot().links
            if entry.shouldAttach {
                XCTAssertEqual(links, [NoteMeeting(noteID: nextCard, meetingID: meetingID, link: .auto)],
                               "Expected attach at offset \(entry.offset)s")
            } else {
                XCTAssertTrue(links.isEmpty, "Unexpected attach at offset \(entry.offset)s")
            }
            task.cancel()
            await task.value
            try await f.close()
        }

        // One event inside the 15-minute window and another just outside -> attaches to the inside one.
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        let inside = try f.db.openMeeting(splitEvent("inside", offsetSeconds: 300, title: "Inside"))
        _ = try f.db.openMeeting(splitEvent("outside", offsetSeconds: 960, title: "Outside"))
        let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
        XCTAssertEqual(try f.db.meetingSnapshot().links,
                       [NoteMeeting(noteID: RecordingNote.id(second), meetingID: inside, link: .auto)])
    }

    func testSplitNeverAttachesToCalendarEventWithAnyCardContent() async throws {
        enum ContentKind: String, CaseIterable {
            case notes, summary, link, manualTitle, description, icon, document, promise, ownerSpace, customTable
        }
        for kind in ContentKind.allCases {
            let f = try await fixture()
            let task = try await f.launch()
            let event = splitEvent("busy-\(kind.rawValue)", offsetSeconds: 120, title: "Busy \(kind.rawValue)")
            let meetingID = try f.db.openMeeting(event)
            switch kind {
            case .notes:
                try f.db.notesModel.setBody("Prepared agenda", for: meetingID)
            case .summary:
                try await f.db.setSummary(id: meetingID, markdown: "Existing summary")
            case .link:
                try await f.db.addLink(meeting: meetingID.uuidString, url: "https://example.invalid/doc")
            case .manualTitle:
                try f.db.updateCard(meetingID, title: "Custom meeting title")
            case .description:
                try f.db.updateCard(meetingID, description: "Quarterly planning")
            case .icon:
                try f.db.updateCard(meetingID, icon: .emoji("🧭"))
            case .document:
                _ = try f.db.createDocument(meeting: meetingID.uuidString, title: "Spec", body: "Draft")
            case .promise:
                _ = try f.db.createPromise(.init(title: "Send draft", direction: .owe, personName: "Jordan Vale", cardID: meetingID))
            case .ownerSpace:
                let space = try f.db.createSpace(name: "Pinned")
                _ = try f.db.assignSpace(space.id, toCard: meetingID, by: .owner)
            case .customTable:
                try await f.db.writer.write { db in
                    try db.execute(sql: "CREATE TABLE customCardFlags (id TEXT PRIMARY KEY NOT NULL) STRICT")
                    try db.execute(sql: "INSERT INTO customCardFlags VALUES (?)", arguments: [meetingID.uuidString])
                }
                f.db.notesModel.register(CardTextTable(
                    name: "customCardFlags",
                    move: { db, from, to in
                        try db.execute(sql: "UPDATE customCardFlags SET id = ? WHERE id = ?",
                                       arguments: [to.uuidString, from.uuidString])
                    },
                    erase: { db, id in
                        try db.execute(sql: "DELETE FROM customCardFlags WHERE id = ?", arguments: [id.uuidString])
                    },
                    hasText: { db, id in
                        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM customCardFlags WHERE id = ?)",
                                          arguments: [id.uuidString]) ?? false
                    }
                ))
            }

            let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
            let nextCard = RecordingNote.id(second)
            XCTAssertTrue(try f.db.meetingSnapshot().links.isEmpty, "Should not attach when event has \(kind.rawValue)")
            XCTAssertEqual(try f.db.note(nextCard)?.title, "Call")
            if kind == .notes {
                XCTAssertEqual(try f.db.notesModel.body(for: meetingID), "Prepared agenda")
                XCTAssertEqual(try f.db.notesModel.body(for: nextCard), "")
            } else if kind == .summary {
                XCTAssertEqual(try f.db.summary(meetingID)?.body, "Existing summary")
                XCTAssertNil(try f.db.summary(nextCard))
            }
            task.cancel()
            await task.value
            try await f.close()
        }
    }

    func testSplitNeverAttachesToCalendarEventWithExistingRecording() async throws {
        // 1. Existing PLAUD recording attached to the event.
        do {
            let f = try await fixture()
            let task = try await f.launch()
            let event = splitEvent("plaud-occupied", offsetSeconds: 180, title: "Plaud Sync")
            let plaud = try XCTUnwrap(f.db.save(recording: syntheticRecord("plaud-rec", "2026-10-09T09:15:00"),
                                                transcript: "Existing transcript"))
            try await f.db.link(noteID: plaud.id, to: event)
            let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
            let links = try f.db.meetingSnapshot().links
            XCTAssertFalse(links.contains { $0.noteID == RecordingNote.id(second) })
            XCTAssertTrue(links.contains { $0.noteID == plaud.id && $0.meetingID == event.meetingID })
            task.cancel()
            await task.value
            try await f.close()
        }

        // 2. First part itself is already attached to an event starting within 15 min of the split boundary.
        do {
            let f = try await fixture()
            let task = try await f.launch()
            let firstEvent = splitEvent("first-part-event", offsetSeconds: -60, title: "First Call")
            try await f.db.link(noteID: f.card, to: firstEvent)
            let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
            let links = try f.db.meetingSnapshot().links
            XCTAssertEqual(links, [NoteMeeting(noteID: f.card, meetingID: firstEvent.meetingID, link: .manual)])
            XCTAssertFalse(links.contains { $0.noteID == RecordingNote.id(second) })
            task.cancel()
            await task.value
            try await f.close()
        }

        // 3. Pending recording intent already targets the event.
        do {
            let f = try await fixture()
            let task = try await f.launch()
            let event = splitEvent("intent-occupied", offsetSeconds: 180, title: "Starting Sync")
            try await f.db.beginRecording(UUID(), for: CalendarMeeting(event: event), at: event.start)
            let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
            XCTAssertTrue(try f.db.meetingSnapshot().links.isEmpty)
            XCTAssertEqual(try f.db.note(RecordingNote.id(second))?.title, "Call")
            task.cancel()
            await task.value
            try await f.close()
        }
    }

    func testSplitNeverAttachesWhenTwoEventsStartWithinFifteenMinutes() async throws {
        // 1. Two empty events in meetings table.
        do {
            let f = try await fixture()
            let task = try await f.launch()
            _ = try f.db.openMeeting(splitEvent("first-in-window", offsetSeconds: -120, title: "Alpha"))
            _ = try f.db.openMeeting(splitEvent("second-in-window", offsetSeconds: 180, title: "Beta"))
            let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
            XCTAssertTrue(try f.db.meetingSnapshot().links.isEmpty)
            XCTAssertEqual(try f.db.note(RecordingNote.id(second))?.title, "Call")
            task.cancel()
            await task.value
            try await f.close()
        }

        // 2. One empty event and one non-empty event in window -> still ambiguous (2 events), no attach.
        do {
            let f = try await fixture()
            let task = try await f.launch()
            _ = try f.db.openMeeting(splitEvent("empty-event", offsetSeconds: 120, title: "Empty"))
            let busyID = try f.db.openMeeting(splitEvent("busy-event", offsetSeconds: 240, title: "Busy"))
            try f.db.notesModel.setBody("Already has notes", for: busyID)
            let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
            XCTAssertTrue(try f.db.meetingSnapshot().links.isEmpty)
            XCTAssertEqual(try f.db.note(RecordingNote.id(second))?.title, "Call")
            task.cancel()
            await task.value
            try await f.close()
        }

        // 3. One stored event in meetings + a second live-only event from CalendarSource -> 2 events, no attach.
        do {
            let f = try await fixture()
            let stored = splitEvent("stored-event", offsetSeconds: 120, title: "Stored")
            let liveOnly = splitEvent("live-only-event", offsetSeconds: 240, title: "Ongoing Live")
            _ = try f.db.openMeeting(stored)
            let (model, calendarModel) = await makeModelWithCalendars(for: f, events: [stored, liveOnly])
            let task = try await f.launch()
            let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
            XCTAssertTrue(try f.db.meetingSnapshot().links.isEmpty)
            XCTAssertEqual(try f.db.note(RecordingNote.id(second))?.title, "Call")
            task.cancel()
            await task.value
            withExtendedLifetime((model, calendarModel)) {}
            try await f.close()
        }
    }

    func testSplitNeverAttachesWithoutCalendarRowOrFromDisabledCalendar() async throws {
        // 1. Live calendar event exists in CalendarSource, but has no stored row in `meetings`.
        do {
            let f = try await fixture()
            let liveOnly = splitEvent("unreconciled-event", offsetSeconds: 120, title: "Unreconciled")
            let (model, calendarModel) = await makeModelWithCalendars(for: f, events: [liveOnly])
            let task = try await f.launch()
            let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
            let snapshot = try f.db.meetingSnapshot()
            XCTAssertTrue(snapshot.links.isEmpty)
            XCTAssertTrue(snapshot.meetings.isEmpty, "Must not create a meetings row during split")
            XCTAssertEqual(try f.db.note(RecordingNote.id(second))?.title, "Call")
            task.cancel()
            await task.value
            withExtendedLifetime((model, calendarModel)) {}
            try await f.close()
        }

        // 2. Row in `meetings` without calendar identity (`calendarID` / `calendarItemExternalID` empty).
        do {
            let f = try await fixture()
            let task = try await f.launch()
            let boundary = Self.start.addingTimeInterval(0.5)
            try await f.db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, calendarID, title, start, end)
                    VALUES (?, '', '', 'Orphan', ?, ?)
                    """, arguments: [UUID().uuidString, AppDatabase.timestamp(boundary.addingTimeInterval(60)),
                                     AppDatabase.timestamp(boundary.addingTimeInterval(3660))])
            }
            let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
            XCTAssertTrue(try f.db.meetingSnapshot().links.isEmpty)
            XCTAssertEqual(try f.db.note(RecordingNote.id(second))?.title, "Call")
            task.cancel()
            await task.value
            try await f.close()
        }

        // 3. Disabled calendar event is ignored both with live access and in stored-meetings fallback when access is denied.
        for access: CalendarAccess in [.fullAccess, .denied] {
            let f = try await fixture()
            let disabled = splitEvent("disabled-event-\(access)", offsetSeconds: 60, calendar: "cal-off", title: "Hidden")
            let enabled = splitEvent("enabled-event-\(access)", offsetSeconds: 180, calendar: "cal-on", title: "Visible")
            _ = try f.db.openMeeting(disabled)
            let enabledID = try f.db.openMeeting(enabled)
            let calendars = [
                SourceCalendar(id: "cal-off", title: "Hidden", account: "Main"),
                SourceCalendar(id: "cal-on", title: "Visible", account: "Main")
            ]
            let (model, calendarModel) = await makeModelWithCalendars(for: f, events: [disabled, enabled],
                                                          calendars: calendars, disabledIDs: ["cal-off"], access: access)
            let task = try await f.launch()
            let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
            XCTAssertEqual(try f.db.meetingSnapshot().links,
                           [NoteMeeting(noteID: RecordingNote.id(second), meetingID: enabledID, link: .auto)],
                           "Expected enabled event attach when access=\(access)")
            task.cancel()
            await task.value
            withExtendedLifetime((model, calendarModel)) {}
            try await f.close()
        }
    }

    func testSplitPreservesUnsavedNotesInOpenEventEditor() async throws {
        let f = try await fixture()
        retainedDatabases.append(f.db)
        let task = try await f.launch()
        let event = splitEvent("open-dirty-event", offsetSeconds: 120, title: "Open Dirty")
        let meetingID = try f.db.openMeeting(event)
        let (window, editor) = try await mountSplitEditor(f.db.notesModel, id: meetingID)
        editor.insertText("Unsaved agenda notes", replacementRange: editor.selectedRange())
        XCTAssertTrue(f.db.notesModel.isDirty)

        let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
        let nextCard = RecordingNote.id(second)
        XCTAssertTrue(try f.db.meetingSnapshot().links.isEmpty, "Unsaved Notes in open editor must prevent attach")
        XCTAssertEqual(f.db.notesModel.cardID, meetingID)
        XCTAssertEqual(editor.string, "Unsaved agenda notes")
        XCTAssertEqual(try f.db.notesModel.body(for: meetingID), "Unsaved agenda notes")
        XCTAssertEqual(try f.db.notesModel.body(for: nextCard), "")
        try f.db.notesModel.closeEditor()
        window.contentView = nil
        window.close()
        task.cancel()
        await task.value
        try await f.store.close()
    }

    func testSplitPreservesUnsavedHeaderTitleDraftOnEventCard() async throws {
        let f = try await fixture()
        retainedDatabases.append(f.db)
        let event = splitEvent("open-title-draft", offsetSeconds: 120, title: "Original Title")
        let meetingID = try f.db.openMeeting(event)
        let (model, calendarModel) = await makeModelWithCalendars(for: f, events: [event])
        let task = try await f.launch()
        try await Self.wait { model.feedLoaded && model.feedItem(meetingID) != nil }
        model.selectedID = meetingID
        model.beginRenaming()
        XCTAssertEqual(model.renamingNoteID, meetingID)
        model.titleDraft = "Unsaved Header Draft"

        let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
        XCTAssertTrue(try f.db.meetingSnapshot().links.isEmpty, "Unsaved header draft must prevent attach")
        XCTAssertEqual(try f.db.meetingSnapshot().titles[meetingID], "Unsaved Header Draft")
        XCTAssertEqual(try f.db.note(RecordingNote.id(second))?.title, "Call")
        task.cancel()
        await task.value
        withExtendedLifetime((model, calendarModel)) {}
        try await f.store.close()
    }

    func testSplitFollowsOpenEmptyEventEditorToSecondPart() async throws {
        let f = try await fixture()
        retainedDatabases.append(f.db)
        let task = try await f.launch()
        let event = splitEvent("open-empty-event", offsetSeconds: 120, title: "Open Empty")
        let meetingID = try f.db.openMeeting(event)
        let (window, _) = try await mountSplitEditor(f.db.notesModel, id: meetingID)
        XCTAssertFalse(f.db.notesModel.isDirty)

        let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
        let nextCard = RecordingNote.id(second)
        XCTAssertEqual(try f.db.meetingSnapshot().links,
                       [NoteMeeting(noteID: nextCard, meetingID: meetingID, link: .auto)])
        XCTAssertEqual(f.db.notesModel.page?.id, nextCard)
        try f.db.notesModel.closeEditor()
        window.contentView = nil
        window.close()
        task.cancel()
        await task.value
        try await f.store.close()
    }

    func testSplitDefersSourceEditorFlushDuringLockWithoutLosingText() async throws {
        let f = try await fixture()
        retainedDatabases.append(f.db)
        let event = splitEvent("source-editor-event", offsetSeconds: 120, title: "Second Half")
        let meetingID = try f.db.openMeeting(event)
        let (window, editor) = try await mountSplitEditor(f.db.notesModel, id: f.card, text: "Initial")
        let op = UUID(), second = UUID()
        try await f.db.markRecordingEdit(op, source: f.id, second: second)
        let edit = try await f.store.splitRecording(f.id, at: 500_000, into: second, operation: op)
        // Simulate owner typing into the source card while the engine split was in flight.
        editor.insertText(" + typed during split", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        XCTAssertTrue(f.db.notesModel.isDirty)

        try await f.db.applyRecordingEdit(edit, in: f.store)
        try await f.store.finishSplit(op, appCommitted: true)
        XCTAssertEqual(try f.db.meetingSnapshot().links,
                       [NoteMeeting(noteID: RecordingNote.id(second), meetingID: meetingID, link: .auto)])
        XCTAssertEqual(editor.string, "Initial + typed during split")
        XCTAssertEqual(try f.db.notesModel.body(for: f.card), "Initial + typed during split")
        XCTAssertFalse(f.db.notesModel.isDirty)
        XCTAssertNil(f.db.notesModel.error)
        try f.db.notesModel.closeEditor()
        window.contentView = nil
        window.close()
        try await f.store.close()
    }

    func testUnlinkedSecondPartCanChooseEventNormallyThroughMeetingPicker() async throws {
        let f = try await fixture()
        let first = splitEvent("choice-one", offsetSeconds: -120, title: "Standup")
        let secondEvent = splitEvent("choice-two", offsetSeconds: 180, title: "Design Review")
        _ = try f.db.openMeeting(first)
        _ = try f.db.openMeeting(secondEvent)
        let (model, calendarModel) = await makeModelWithCalendars(for: f, events: [first, secondEvent])
        let task = try await f.launch()
        defer { task.cancel() }

        let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
        let nextCard = RecordingNote.id(second)
        XCTAssertTrue(try f.db.meetingSnapshot().links.isEmpty)

        try await Self.wait { model.feedLoaded && model.feedItem(nextCard) != nil }
        model.selectedID = nextCard
        model.openMeetingPicker()
        try await Self.wait { !model.pickerLoading && model.pickerEvents.count == 2 }
        let chosen = try XCTUnwrap(model.pickerEvents.first { $0.calendarItemExternalID == "choice-two" })
        await model.chooseMeeting(chosen)

        XCTAssertNil(model.picker)
        XCTAssertEqual(try f.db.meetingSnapshot().links,
                       [NoteMeeting(noteID: nextCard, meetingID: secondEvent.meetingID, link: .manual)])
        try await Self.wait { model.feedItem(nextCard)?.title == "Design Review" }
        withExtendedLifetime(calendarModel) {}
    }

    func testSplitAfterHeadTrimAndRecoveryBindAndRollBackAtomically() async throws {
        // 1. After head trim (300ms), split at rebased cut (200ms) -> boundary is start + 500ms.
        do {
            let f = try await fixture()
            let task = try await f.launch()
            try await f.controller.editRecording(f.id, .trim(.before, at: 300_000), now: Self.clock)
            let shiftedBoundary = Self.start.addingTimeInterval(0.5)
            // +14 min 59.8s from shifted boundary (within 15 min of shifted boundary, >15 min from original start).
            let event = splitEvent("shifted", offsetSeconds: 899.8, title: "Shifted Sync", boundary: shiftedBoundary)
            let meetingID = try f.db.openMeeting(event)
            let second = try await f.controller.editRecording(f.id, .split(at: 200_000))
            XCTAssertEqual(try f.db.meetingSnapshot().links,
                           [NoteMeeting(noteID: RecordingNote.id(second), meetingID: meetingID, link: .auto)])
            task.cancel()
            await task.value
            try await f.close()
        }

        // 2. Crash in pending-meet -> reopen finishes split and binds single empty event atomically & idempotently.
        do {
            let f = try await fixture()
            let event = splitEvent("recover-event", offsetSeconds: 180, title: "Recovered Sync")
            let meetingID = try f.db.openMeeting(event)
            let op = UUID(), second = UUID()
            try await f.db.markRecordingEdit(op, source: f.id, second: second)
            let edit = try await f.store.splitRecording(f.id, at: 500_000, into: second, operation: op)
            try await f.close()

            let fresh = try await Fixture(root: f.root, id: f.id)
            let task = try await fresh.launch()
            let nextCard = RecordingNote.id(second)
            XCTAssertEqual(try fresh.db.meetingSnapshot().links,
                           [NoteMeeting(noteID: nextCard, meetingID: meetingID, link: .auto)])
            // Re-applying is a safe no-op.
            try await fresh.db.applyRecordingEdit(edit, in: fresh.store)
            XCTAssertEqual(try fresh.db.meetingSnapshot().links,
                           [NoteMeeting(noteID: nextCard, meetingID: meetingID, link: .auto)])
            task.cancel()
            await task.value
            try await fresh.close()
        }

        // 3. Constraint failure rolls back both second card and noteMeetings; retry succeeds and attaches.
        do {
            let f = try await fixture()
            let task = try await f.launch()
            defer { task.cancel() }
            let event = splitEvent("rollback-event", offsetSeconds: 180, title: "Rollback Sync")
            let meetingID = try f.db.openMeeting(event)
            try await f.db.writer.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER refuse_split_link BEFORE INSERT ON noteMeetings
                    BEGIN SELECT RAISE(ABORT, 'Fixture link rejected'); END
                    """)
            }
            do {
                _ = try await f.controller.editRecording(f.id, .split(at: 500_000))
                XCTFail("Expected link constraint failure")
            } catch {
                XCTAssertEqual(f.controller.problem, MeetingRecording.rejectedEdit)
            }
            XCTAssertEqual(try f.db.notes().count, 1)
            XCTAssertTrue(try f.db.meetingSnapshot().links.isEmpty)
            let ids = try await f.store.closedMeetingIDs()
            XCTAssertEqual(ids, [f.id])

            try await f.db.writer.write { try $0.execute(sql: "DROP TRIGGER refuse_split_link") }
            let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
            XCTAssertEqual(try f.db.meetingSnapshot().links,
                           [NoteMeeting(noteID: RecordingNote.id(second), meetingID: meetingID, link: .auto)])
        }
    }
}
