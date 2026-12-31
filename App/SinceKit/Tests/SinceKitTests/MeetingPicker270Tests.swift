import XCTest
import AppKit
import SwiftUI
import GRDB
@testable import MeetKit

@MainActor final class MeetingPicker270Tests: XCTestCase {
    private func fixture(count: Int = 13) async throws -> (MeetDatabase, MeetModel, CalendarModel, [CalendarEvent], MeetNote) {
        let now = calendarDate("2026-11-12T20:00:00Z")
        let db = try MeetDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "picker-270", name: "Recording", start: now.addingTimeInterval(-7200), duration: 120), transcript: "Body"))
        let events = (0..<count).reversed().map { index in
            meetingEvent("event-\(index)", now.addingTimeInterval(Double(index - 15) * 3600), title: "Kate \(index)")
        }
        let source = MeetingTestSource(events)
        let helper = MeetingModelTests()
        let (model, calendars) = helper.setup(db, source)
        model.selectedID = note.id; model.openMeetingPicker()
        await model.refreshMeetingPicker()
        await helper.eventually { !model.pickerLoading && model.filteredMeetingOptions.count == count }
        return (db, model, calendars, events, note)
    }
    private func mount<V: View>(_ view: V, width: CGFloat = 400, height: CGFloat = 500) -> (NSWindow, NSHostingView<AnyView>) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(view.environment(\.meetNativeControls, true)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: width, height: height); host.layoutSubtreeIfNeeded()
        return (window, host)
    }
    private func settle(_ host: NSView) async {
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
    }
    private func descendants<T: NSView>(_ view: NSView, _ type: T.Type) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants($0, type) }
    }

    func testPickerChronologicalOrderPreservesTheAroundNoteSetAcrossDays() async throws {
        let db = try MeetDatabase(url: nil)
        let date = calendarDate("2026-11-12T16:00:00Z")
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "days-270", name: "Recording", start: date, duration: 60), transcript: "Body"))
        let events = [meetingEvent("Late", date.addingTimeInterval(7200)), meetingEvent("Early", date.addingTimeInterval(-3600)),
                      meetingEvent("Yesterday", date.addingTimeInterval(-86400)), meetingEvent("Tomorrow", date.addingTimeInterval(86400))]
        let helper = MeetingModelTests()
        let (model, calendars) = helper.setup(db, MeetingTestSource(events))
        model.selectedID = note.id; model.openMeetingPicker(); await model.refreshMeetingPicker()
        await helper.eventually { !model.pickerLoading && model.filteredMeetingOptions.count == events.count }
        XCTAssertEqual(Set(model.filteredMeetingOptions.map(\.id)), Set(events.map(\.id)))
        XCTAssertEqual(model.filteredMeetingOptions.map(\.title), ["Yesterday", "Early", "Late", "Tomorrow"])
        XCTAssertEqual(model.highlightedMeetingID, events[2].id)
        withExtendedLifetime(calendars) {}
    }

    func testReopeningLinkedMeetingPickerHighlightsFirstWhileHeaderKeepsCurrentLink() async throws {
        let (_, model, calendars, _, _) = try await fixture()
        defer { withExtendedLifetime(calendars) {} }
        let linked = try XCTUnwrap(model.filteredMeetingOptions.last)
        await model.chooseMeeting(linked)
        await MeetingModelTests().eventually { model.selectedNote?.meeting?.id == MeetMeeting(event: linked).id }
        model.openMeetingPicker(); await model.refreshMeetingPicker()
        await MeetingModelTests().eventually { !model.pickerLoading && !model.filteredMeetingOptions.isEmpty }
        XCTAssertEqual(model.highlightedMeetingID, model.filteredMeetingOptions.first?.id, "N2a always opens with the first row highlighted")
        XCTAssertNotEqual(model.highlightedMeetingID, linked.id)
        let current = try XCTUnwrap(model.selectedNote?.meeting)
        XCTAssertEqual(current.id, MeetMeeting(event: linked).id, "Highlighting must not alter the saved link")
        let text = try NoteLinksUITests().renderedText(MeetNoteSidebar(date: "Nov 10", meeting: current).environment(\.meetNativeControls, false))
        XCTAssertTrue(text.contains(linked.title), "The header still names the currently linked meeting")
    }

    func testActualPickerKeyboardClampsScrollsFiltersAndEnterLinksSelectedMeeting() async throws {
        let (db, model, calendars, _, note) = try await fixture()
        defer { withExtendedLifetime(calendars) {} }
        let (window, host) = mount(NotePickerScreen(model: model))
        defer { window.close() }
        await settle(host)
        let field = try XCTUnwrap(descendants(host, MeetSearchField.FocusField.self).first)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertEqual(model.highlightedMeetingID, model.filteredMeetingOptions.first?.id)
        editor.doCommand(by: #selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(model.highlightedMeetingID, model.filteredMeetingOptions.first?.id)
        for _ in 0..<20 { editor.doCommand(by: #selector(NSResponder.moveDown(_:))) }
        XCTAssertEqual(model.highlightedMeetingID, model.filteredMeetingOptions.last?.id)
        await settle(host)
        let scroll = try XCTUnwrap(descendants(host, NSScrollView.self).first { !($0.documentView is NSTextView) })
        XCTAssertGreaterThanOrEqual(scroll.contentView.bounds.height, 3 * 54 + 2 * 2)
        XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, 0, "Keyboard selection must scroll to the last result")
        XCTAssertTrue(try db.meetingSnapshot().links.isEmpty)
        editor.insertText("Kate", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertEqual(model.pickerQuery, "Kate")
        XCTAssertEqual(model.highlightedMeetingID, model.filteredMeetingOptions.first?.id, "Every filter edit resets selection")
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        let chosen = try XCTUnwrap(model.filteredMeetingOptions.first { $0.id == model.highlightedMeetingID })
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await settle(host)
        XCTAssertNil(model.picker)
        let link = try XCTUnwrap(db.meetingSnapshot().links.first)
        XCTAssertEqual(link.noteID, note.id)
        XCTAssertEqual(link.meetingID, MeetMeeting(event: chosen).id)
    }

    func testPickerEmptyFilterAndEscapeNeverChangeTheLink() async throws {
        let (db, model, calendars, _, _) = try await fixture()
        defer { withExtendedLifetime(calendars) {} }
        let (window, host) = mount(NotePickerScreen(model: model))
        defer { window.close() }
        await settle(host)
        let field = try XCTUnwrap(descendants(host, MeetSearchField.FocusField.self).first)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("No matching meeting", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertNil(model.highlightedMeetingID)
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await settle(host)
        XCTAssertNotNil(model.picker); XCTAssertTrue(try db.meetingSnapshot().links.isEmpty)
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertNil(model.picker); XCTAssertTrue(try db.meetingSnapshot().links.isEmpty)
    }

    func testBothProductionSearchSurfacesAcceptFirstInputOnTheirInitialLayout() async throws {
        let (_, model, calendars, _, _) = try await fixture()
        defer { withExtendedLifetime(calendars) {} }
        let (pickerWindow, pickerHost) = mount(NotePickerScreen(model: model))
        defer { pickerWindow.close() }
        // No run-loop yield between the initial layout and the first key.
        let pickerField = try XCTUnwrap(descendants(pickerHost, MeetSearchField.FocusField.self).first)
        let pickerEditor = try XCTUnwrap(pickerField.currentEditor() as? NSTextView)
        pickerEditor.insertText("K", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(model.pickerQuery, "K")
        model.closeNotePicker(); model.openSearch()
        let (searchWindow, searchHost) = mount(SearchScreen(model: model), width: 1280, height: 900)
        defer { searchWindow.close() }
        let searchField = try XCTUnwrap(descendants(searchHost, MeetSearchField.FocusField.self).first)
        let searchEditor = try XCTUnwrap(searchField.currentEditor() as? NSTextView)
        searchEditor.insertText("K", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(model.searchQuery, "K")
    }

    func testOpeningSearchSurfacesFinishesHeaderDraftBeforeInstallingTheirFieldEditor() async throws {
        for description in [false, true] {
            for search in [false, true] {
                let (db, model, calendars, _, note) = try await fixture()
                defer { withExtendedLifetime(calendars) {} }
                model.closeNotePicker()
                if description { model.beginDescriptionEditing(); model.descriptionDraft = "Accepted description" }
                else { model.beginRenaming(); model.titleDraft = "Accepted title" }
                if search { model.openSearch() } else { model.openMeetingPicker() }
                XCTAssertNil(model.renamingNoteID, "A search field must not cause a reentrant header commit during installation")
                XCTAssertNil(model.editingDescriptionID)
                let saved = try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(note.id.uuidString)
                XCTAssertEqual(description ? saved.description : saved.title, description ? "Accepted description" : "Accepted title")
                XCTAssertTrue(search ? model.searchPresented : model.picker != nil)
            }
        }
    }

    func testSearchFieldDoesNotReclaimFocusWhenReattachedToTheSameWindow() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let search = MeetSearchField.FocusField(frame: NSRect(x: 0, y: 100, width: 300, height: 36))
        search.isEditable = true
        window.contentView!.addSubview(search)
        XCTAssertNotNil(search.currentEditor())
        let other = NSTextField(frame: NSRect(x: 0, y: 40, width: 300, height: 36))
        other.isEditable = true
        window.contentView!.addSubview(other)
        XCTAssertTrue(window.makeFirstResponder(other))
        let editor = try XCTUnwrap(other.currentEditor())
        search.removeFromSuperview(); window.contentView!.addSubview(search)
        XCTAssertTrue(window.firstResponder === editor, "Reparenting must retain the user's newer focus")
        XCTAssertNotNil(other.currentEditor(), "The shared field editor must still belong to the newer control")
        XCTAssertNil(search.currentEditor())
    }

    func testFailedHeaderSaveKeepsItsDraftAndDoesNotOpenASearchSurface() async throws {
        for description in [false, true] {
            for search in [false, true] {
                let (db, model, calendars, _, note) = try await fixture()
                defer { withExtendedLifetime(calendars) {} }
                model.closeNotePicker()
                let draft = "Retain this draft"
                if description {
                    model.beginDescriptionEditing(); model.descriptionDraft = draft
                    try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse_270_header BEFORE UPDATE OF description ON noteProfiles BEGIN SELECT RAISE(ABORT, 'refused'); END") }
                } else {
                    model.beginRenaming(); model.titleDraft = draft
                    try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse_270_header BEFORE INSERT ON noteTitles BEGIN SELECT RAISE(ABORT, 'refused'); END") }
                }
                if search { model.openSearch() } else { model.openMeetingPicker() }
                XCTAssertFalse(model.searchPresented); XCTAssertNil(model.picker)
                XCTAssertEqual(description ? model.editingDescriptionID : model.renamingNoteID, note.id)
                XCTAssertEqual(description ? model.descriptionDraft : model.titleDraft, draft)
                XCTAssertNotNil(description ? model.descriptionError : model.renameError)
                let saved = try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(note.id.uuidString)
                XCTAssertNotEqual(description ? saved.description : saved.title, draft)
            }
        }
    }

    func testPickerRowsAndThreeRowMinimumRenderAtFourHundredInBothThemes() throws {
        let event = meetingEvent("tile-270", calendarDate("2026-11-12T12:00:00Z"), title: "🔥 Bayview × Silverline Studio")
        let helper = NoteLinksUITests()
        for scheme in [ColorScheme.dark, .light] {
            let row = MeetMeetingOption(event: event, detail: "12:00 – 13:00 · Work", selected: true).frame(width: 388)
            let frames = try helper.measure(row.meetShellMeasurement("row"), scheme: scheme)
            XCTAssertEqual(try XCTUnwrap(frames["row"]).height, 54)
            XCTAssertEqual(try XCTUnwrap(frames["meeting-option-tile"]).size, CGSize(width: 24, height: 24))
            XCTAssertEqual(try XCTUnwrap(frames["meeting-option-tile"]).minX, 10)
            XCTAssertEqual(try XCTUnwrap(frames["meeting-option-title"]).minX, 44)
            let text = try helper.renderedText(row.environment(\.colorScheme, scheme))
            XCTAssertTrue(text.contains("B"), text.debugDescription)
            // PDF extraction maps Inter's alternate punctuation glyphs to private-use scalars.
            let expectedDetail = try helper.renderedText(Text("12:00 – 13:00 · Work").meetText(.caption))
            XCTAssertTrue(text.contains(expectedDetail), text.debugDescription)
            XCTAssertTrue(text.contains("Work"), text.debugDescription)
            for count in [3, 13] {
                let picker = MeetMeetingPicker(query: .constant(""), rowCount: count) {
                    ForEach(0..<count, id: \.self) { _ in row }
                }.meetShellMeasurement("picker")
                let measured = try helper.measure(picker, scheme: scheme)
                XCTAssertEqual(try XCTUnwrap(measured["picker"]).width, 400)
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(measured["meeting-picker-list"]).height, 166)
            }
        }
    }

    func testParticipantsNeverRenderEmailBesideTheAvatarAndUseLocalPartInitials() throws {
        let helper = NoteLinksUITests()
        XCTAssertEqual(MeetAvatarStack.initials("kate@silverline.test"), "K")
        XCTAssertEqual(MeetAvatarStack.initials("kate.smith@silverline.test"), "K")
        XCTAssertEqual(MeetAvatarStack.initials("Kate Smith"), "K")
        XCTAssertEqual(MeetAvatarStack.initials("123"), "1")
        XCTAssertEqual(MeetAvatarStack.initials("42@x.io"), "4")
        XCTAssertEqual(MeetAvatarStack.initials("--"), "")
        XCTAssertEqual(MeetAvatarStack.displayName("kate.smith@silverline.test"), "kate.smith@silverline.test")
        for names in [["kate@silverline.test"], ["kate.smith@silverline.test"], ["42@x.io", "--"], ["Kate Smith", "Robin Montgomery"]] {
            let view = MeetAvatarStack(names: names)
            let text = try helper.renderedText(view)
            XCTAssertFalse(text.contains("@")); XCTAssertFalse(text.contains("Kate Smith"))
            let frames = try helper.measure(view)
            XCTAssertNil(frames["participants-name"])
            // Details retains the existing MeetAvatarStack's 22 pt avatars and 6 pt overlap.
            XCTAssertEqual(try XCTUnwrap(frames["avatar-0"]).width, 22)
            if names.count > 1 {
                XCTAssertEqual(try XCTUnwrap(frames["avatar-1"]).minX - XCTUnwrap(frames["avatar-0"]).minX, 16)
            }
        }
    }

    func testDescriptionDefaultAccessibilityPressStartsFocusedEditing() async throws {
        let (db, model, calendars, _, _) = try await fixture()
        _ = db
        defer { withExtendedLifetime(calendars) {} }
        model.closeNotePicker()
        let (window, host) = mount(NoteScreen(model: model, note: try XCTUnwrap(model.selectedNote)), width: 1000, height: 800)
        defer { window.close() }
        await settle(host)
        guard let button = NoteLinksUITests().accessible(host, label: "Add a short description…") else {
            throw XCTSkip("SwiftUI accessibility tree is unavailable in headless test runs; verify AXPress interactively in Since Dev")
        }
        XCTAssertTrue(button.accessibilityPerformPress())
        await settle(host)
        XCTAssertNotNil(model.editingDescriptionID)
        let editor = try XCTUnwrap(descendants(host, MeetInPlaceTextView.TextView.self).first)
        XCTAssertEqual(editor.accessibilityLabel(), "Meeting description")
        XCTAssertTrue(window.firstResponder === editor)
    }

    func testSharedMCPAndDatabaseLimitCountsEmojiAsOneAndValidatesFieldsSeparately() throws {
        let db = try MeetDatabase(url: nil)
        let date = calendarDate("2026-11-12T12:00:00Z")
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "limit-270", name: "Recording", start: date, duration: 60), transcript: "Body"))
        let maximum = String(repeating: "👩🏽‍💻", count: 200)
        let update = try MeetingCardUpdate(["meeting": note.id.uuidString, "title": maximum, "description": maximum])
        let saved = try db.updateCard(note.id, title: update.title, description: update.description)
        XCTAssertEqual(saved.title, maximum); XCTAssertEqual(saved.description, maximum)
        for field in ["title", "description"] {
            XCTAssertThrowsError(try MeetingCardUpdate(["meeting": note.id.uuidString, field: maximum + "x"])) {
                XCTAssertEqual(($0 as? CardUpdateError), .invalidField(field))
                XCTAssertEqual($0.localizedDescription, "\(field) must be one line of at most 200 characters.")
            }
        }
        XCTAssertThrowsError(try db.updateCard(note.id, title: maximum + "x"))
        XCTAssertThrowsError(try db.updateCard(note.id, description: maximum + "x"))
    }

    func testNativeTitleAndDescriptionKeepAcceptedTextAndShowLimitCaptionUntilReduced() async throws {
        for description in [false, true] {
            let (db, model, calendars, _, note) = try await fixture()
            defer { withExtendedLifetime(calendars) {} }
            model.closeNotePicker()
            if description { model.beginDescriptionEditing() } else { model.beginRenaming() }
            var frames: [String: CGRect] = [:]
            let view = NoteScreen(model: model, note: try XCTUnwrap(model.selectedNote))
                .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { frames = anchors.mapValues { proxy[$0] } }()
                        Color.clear
                    }
                }.environment(\.meetMeasureToolbarGlyphs, true)
            let (window, host) = mount(view, width: 1000, height: 800)
            defer { window.close() }
            await settle(host)
            let editor = try XCTUnwrap(descendants(host, MeetInPlaceTextView.TextView.self).first)
            let almost = String(repeating: "👩🏽‍💻", count: 199)
            editor.insertText(almost, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            await settle(host)
            XCTAssertNil(frames["card-text-limit-caption"])
            editor.insertText("ab", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
            await settle(host)
            XCTAssertEqual(editor.string, almost, "The entire two-character paste must be rejected")
            XCTAssertNotNil(frames["card-text-limit-caption"], "A rejected paste shows the limit even when the previous text is shorter")
            editor.insertText("x", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
            await settle(host)
            XCTAssertEqual(editor.string.count, 200)
            XCTAssertNotNil(frames["card-text-limit-caption"])
            editor.insertText("y", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
            XCTAssertEqual(editor.string, almost + "x", "The 201st character must be rejected")
            editor.insertText("", replacementRange: NSRange(location: editor.string.utf16.count - 1, length: 1))
            await settle(host)
            XCTAssertEqual(editor.string, almost)
            XCTAssertNil(frames["card-text-limit-caption"])
            XCTAssertEqual(description ? model.descriptionDraft : model.titleDraft, editor.string)
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            await settle(host)
            let saved = try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(note.id.uuidString)
            XCTAssertEqual(description ? saved.description : saved.title, almost)
        }
    }
    func testSearchFieldOwnsFirstResponderBeforeTheFirstKeyInBothSearchSurfaces() throws {
        for placeholder in ["Find a meeting", "Search meetings and transcripts"] {
            var query = ""
            let input = MeetSearchField(query: Binding(get: { query }, set: { query = $0 }), move: { _ in }, open: {}, close: {}, placeholder: placeholder)
            let coordinator = input.makeCoordinator()
            let field = MeetSearchField.FocusField()
            field.isEditable = true; field.delegate = coordinator
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 250), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            field.frame = NSRect(x: 0, y: 200, width: 380, height: 36)
            window.contentView!.addSubview(field)
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView, "Search must focus synchronously: \(placeholder)")
            XCTAssertTrue(window.firstResponder === editor)
            editor.insertText("K", replacementRange: NSRange(location: 0, length: 0))
            XCTAssertEqual(query, "K")
        }
    }

    func testPasteThatWouldExceedTwoHundredIsRejectedWithoutChangingTheDraft() async throws {
        var draft = "Keep this text"
        let input = MeetInPlaceTextView(text: Binding(get: { draft }, set: { draft = $0 }), style: MeetType.docTitle,
                                        color: .textPrimary, multiline: false, limit: CardTextLimit.maximum,
                                        limitMode: .reject, accessibilityName: "Note title", commit: {}, cancel: {})
        let coordinator = input.makeCoordinator()
        let editor = MeetInPlaceTextView.TextView(usingTextLayoutManager: false)
        editor.delegate = coordinator; editor.coordinator = coordinator
        editor.string = draft
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { editor.stopMonitoring(); window.close() }
        editor.frame = NSRect(x: 0, y: 100, width: 600, height: 32)
        window.contentView!.addSubview(editor)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        editor.insertText(String(repeating: "x", count: 201), replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertEqual(editor.string, "Keep this text")
        XCTAssertEqual(draft, "Keep this text")
    }

    func testAttachRecordingPickerSupportsArrowsReturnClampAndFilter() async throws {
        let helper = MeetingModelTests()
        let db = try MeetDatabase(url: nil)
        let event = meetingEvent("empty-meeting", helper.now.addingTimeInterval(-7200), title: "Design Sync")
        let (model, calendars) = helper.setup(db, MeetingTestSource([event]))
        defer { withExtendedLifetime(calendars) {} }
        await model.reconcileMeetings()
        let meetingID = MeetMeeting(event: event).id
        await helper.eventually { model.feedItems.contains { $0.id == meetingID } }
        let r0 = try XCTUnwrap(db.save(recording: PlaudRecording(id: "rec-0", name: "First call", start: event.start.addingTimeInterval(60), duration: 60), transcript: "A"))
        let r1 = try XCTUnwrap(db.save(recording: PlaudRecording(id: "rec-1", name: "Second call", start: event.start.addingTimeInterval(600), duration: 60), transcript: "B"))
        let r2 = try XCTUnwrap(db.save(recording: PlaudRecording(id: "rec-2", name: "Third call", start: event.start.addingTimeInterval(1200), duration: 60), transcript: "C"))
        await helper.eventually { model.notes.count == 3 }
        model.selectedID = meetingID
        model.openRecordingPicker()
        XCTAssertEqual(model.recordingOptions.map(\.id), [r0.id, r1.id, r2.id])
        XCTAssertEqual(model.highlightedRecordingID, r0.id)

        let (window, host) = mount(NotePickerScreen(model: model))
        defer { window.close() }
        await settle(host)
        let field = try XCTUnwrap(descendants(host, MeetSearchField.FocusField.self).first)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.doCommand(by: #selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(model.highlightedRecordingID, r0.id)
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(model.highlightedRecordingID, r2.id)
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(model.highlightedRecordingID, r2.id)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await settle(host)
        XCTAssertNil(model.picker)
        let link = try XCTUnwrap(db.meetingSnapshot().links.first)
        XCTAssertEqual(link.noteID, r2.id)
        XCTAssertEqual(link.meetingID, meetingID)
    }
}
