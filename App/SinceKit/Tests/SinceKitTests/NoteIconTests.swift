import XCTest
@testable import MeetKit

@MainActor final class NoteIconTests: XCTestCase {
    func testRecentsStartEmptyStayIndependentAndPersistMostRecentSixteen() throws {
        let name = "test-note-icon-recents-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let recent = RecentIcons(defaults: defaults)
        XCTAssertTrue(recent.icons.isEmpty, "Empty means the section is hidden")
        XCTAssertTrue(recent.emojis.isEmpty)
        let icons = Array(IconCatalog.shared.icons.prefix(20).map(\.name))
        // Recency uses supported fixtures; renderability filtering has its own tests.
        let emojis = ["😀", "😃", "😄", "😁", "😆", "😅", "🤣", "😂", "🙂", "🙃",
                      "😉", "😊", "😇", "🥰", "😍", "🤩", "😘", "😗", "😚", "😙"]
        for icon in icons { recent.selectIcon(icon) }
        for emoji in emojis { recent.selectEmoji(emoji) }
        XCTAssertEqual(recent.icons, Array(icons.reversed().prefix(16)))
        XCTAssertEqual(recent.emojis, Array(emojis.reversed().prefix(16)))
        recent.selectIcon(icons[10]); recent.selectEmoji(emojis[10])
        XCTAssertEqual(recent.icons.first, icons[10]); XCTAssertEqual(recent.icons.filter { $0 == icons[10] }.count, 1)
        XCTAssertEqual(recent.emojis.first, emojis[10]); XCTAssertEqual(recent.emojis.filter { $0 == emojis[10] }.count, 1)
        let reopened = RecentIcons(defaults: defaults)
        XCTAssertEqual(reopened.icons, recent.icons); XCTAssertEqual(reopened.emojis, recent.emojis)
    }
    func testLetterUsesTitleAndPersistedColorAcrossRenameAndReset() throws {
        let db = try MeetDatabase(url: nil, profileColor: { .purple })
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "tile", name: "Weekly sync", start: calendarDate("2026-11-14T08:00:00Z"), duration: 60), transcript: "Text"))
        func appearance() throws -> NoteIconAppearance {
            let card = try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(note.id.uuidString)
            return NoteIconAppearance(title: card.title, icon: card.icon, tileColor: card.tileColor)
        }
        XCTAssertEqual(try appearance().glyph, .letter("W")); XCTAssertEqual(try appearance().color, .purple)
        try db.updateCard(note.id, title: "Созвон")
        XCTAssertEqual(try appearance().glyph, .letter("С")); XCTAssertEqual(try appearance().color, .purple)
        try db.updateCard(note.id, icon: .lucide("calendar", color: .red))
        XCTAssertEqual(try appearance().glyph, .lucide("calendar")); XCTAssertEqual(try appearance().color, .red)
        try db.updateCard(note.id, icon: .emoji("🧑🏽‍💻"))
        XCTAssertEqual(try appearance().glyph, .emoji("🧑🏽‍💻"))
        try db.updateCard(note.id, icon: .clear)
        XCTAssertEqual(try appearance().glyph, .letter("С")); XCTAssertEqual(try appearance().color, .purple)
    }
    func testCalendarTitlesReactToSnapshotWithoutChangingLiveIdentityOrMaterializingEvents() async throws {
        let now = calendarDate("2026-11-14T08:00:00Z")
        let event = meetingEvent("upcoming-title", now.addingTimeInterval(3600), title: "Calendar title")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "test-note-icon-calendar-" + UUID().uuidString))
        let calendars = CalendarModel(source: FakeCalendarSource(events: [event]), preferences: CalendarPreferences(defaults: defaults), clock: FakeCalendarClock(now))
        await calendars.refresh()
        let db = try MeetDatabase(url: nil)
        calendars.updateCardTitles(try db.meetingSnapshot())
        XCTAssertEqual(calendars.days.first?.events.first?.title, "Calendar title")
        XCTAssertTrue(try db.meetingSnapshot().meetings.isEmpty)
        try db.updateCard(event.meetingID, title: "Manual upcoming", materializing: MeetMeeting(event: event))
        calendars.updateCardTitles(try db.meetingSnapshot())
        XCTAssertEqual(calendars.days.first?.events.first?.title, "Manual upcoming")
        XCTAssertEqual(calendars.liveMeeting(event.meetingID)?.title, "Calendar title")
        try db.updateCard(event.meetingID, title: "")
        calendars.updateCardTitles(try db.meetingSnapshot())
        XCTAssertEqual(calendars.days.first?.events.first?.title, "Calendar title")
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "upcoming-recording", name: "Plaud", start: now, duration: 60), transcript: "Text"))
        try await db.link(noteID: note.id, to: event)
        try db.updateCard(note.id, title: "Recording title")
        calendars.updateCardTitles(try db.meetingSnapshot())
        XCTAssertEqual(calendars.days.first?.events.first?.title, "Recording title")
        await calendars.refresh()
        XCTAssertEqual(calendars.days.first?.events.first?.title, "Recording title")
    }
    func testComingUpUsesFirstAttachmentAndReattachmentJoinsTheEnd() async throws {
        let now = calendarDate("2026-11-14T08:00:00Z")
        let event = meetingEvent("multiple", now.addingTimeInterval(3600), title: "Calendar")
        let otherEvent = meetingEvent("other-meeting", now.addingTimeInterval(7200))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "test-note-icon-multiple-" + UUID().uuidString))
        let calendars = CalendarModel(source: FakeCalendarSource(events: [event]), preferences: CalendarPreferences(defaults: defaults), clock: FakeCalendarClock(now))
        await calendars.refresh()
        let db = try MeetDatabase(url: nil)
        let a = try XCTUnwrap(db.save(recording: PlaudRecording(id: "first-attached", name: "A", start: now, duration: 60), transcript: "A"))
        let b = try XCTUnwrap(db.save(recording: PlaudRecording(id: "second-attached", name: "B", start: now, duration: 60), transcript: "B"))
        // Attach in reverse UUID order so sorting cards cannot accidentally pass.
        let first = a.id.uuidString > b.id.uuidString ? a : b
        let second = first.id == a.id ? b : a
        try db.updateCard(first.id, title: "First attached")
        try db.updateCard(second.id, title: "Second attached")
        try await db.link(noteID: first.id, to: event)
        try await db.link(noteID: second.id, to: event)
        calendars.updateCardTitles(try db.meetingSnapshot())
        XCTAssertEqual(calendars.days.first?.events.first?.title, "First attached")
        // Refreshing the same relationship must keep the original position.
        try await db.link(noteID: first.id, to: event)
        calendars.updateCardTitles(try db.meetingSnapshot())
        XCTAssertEqual(calendars.days.first?.events.first?.title, "First attached")
        try await db.link(noteID: first.id, to: otherEvent)
        try await db.link(noteID: first.id, to: event)
        calendars.updateCardTitles(try db.meetingSnapshot())
        XCTAssertEqual(calendars.days.first?.events.first?.title, "Second attached")
    }
    func testLiveHeaderDraftFollowsLinkBeforeEventEntersPastFeed() async throws {
        let now = calendarDate("2026-11-14T08:00:00Z")
        let event = meetingEvent("future-draft-link", now.addingTimeInterval(3600), title: "Live future")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "test-note-icon-future-draft-" + UUID().uuidString))
        let calendars = CalendarModel(source: FakeCalendarSource(events: [event]), preferences: CalendarPreferences(defaults: defaults), clock: FakeCalendarClock(now))
        await calendars.refresh()
        let db = try MeetDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "future-draft-recording", name: "Plaud", start: now, duration: 60), transcript: "Text"))
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now), now: { now })
        model.configureMeetings(calendars); model.selectedID = event.meetingID
        model.beginDescriptionEditing(); model.descriptionDraft = "Before live link"
        try await db.link(noteID: note.id, to: event)
        for _ in 0..<100 where model.selectedID != note.id { await Task.yield() }
        XCTAssertEqual(model.selectedID, note.id)
        XCTAssertEqual(model.editingDescriptionID, note.id)
        model.descriptionDraft = "After live link"; model.finishDescriptionEditing()
        XCTAssertEqual(try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(note.id.uuidString).description, "After live link")
    }
    func testLiveCalendarTitleEditMaterializesOriginalEventAndCanClearIt() async throws {
        let now = calendarDate("2026-11-14T08:00:00Z")
        let event = meetingEvent("live-header", now.addingTimeInterval(3600), title: "Original calendar")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "test-note-icon-live-" + UUID().uuidString))
        let calendars = CalendarModel(source: FakeCalendarSource(events: [event]), preferences: CalendarPreferences(defaults: defaults), clock: FakeCalendarClock(now))
        await calendars.refresh()
        let db = try MeetDatabase(url: nil)
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now), now: { now })
        model.configureMeetings(calendars); model.selectedID = event.meetingID
        model.beginRenaming(); XCTAssertEqual(model.renamingNoteID, event.meetingID)
        model.titleDraft = "Owner live"; model.saveTitle()
        XCTAssertEqual(try db.meetingSnapshot().meetings.first?.title, "Original calendar")
        let saved = try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(event.meetingID.uuidString)
        XCTAssertEqual(saved.title, "Owner live")
        for _ in 0..<100 where model.selectedNote?.title != "Owner live" { await Task.yield() }
        model.beginRenaming(); model.titleDraft = ""; model.saveTitle()
        XCTAssertEqual(try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(event.meetingID.uuidString).title, "Original calendar")
    }
}
