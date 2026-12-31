import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

@MainActor final class MeetingTerminologyTests: XCTestCase {
    func testSearchUsesMeetingWordingForPlaceholderCountsAndEmptyResult() throws {
        let input = try visibleText(MeetSearchInput(query: .constant(""), clear: {})
            .environment(\.meetNativeControls, false).frame(width: 640))
        XCTAssertTrue(input.contains("Search meetings and transcripts"), input)
        XCTAssertFalse(input.contains("Search notes"))

        let one = try visibleText(MeetSearchCount(count: 1).frame(width: 640))
        XCTAssertTrue(one.contains("1 meeting") && !one.contains("note"), one)
        let three = try visibleText(MeetSearchCount(count: 3).frame(width: 640))
        XCTAssertTrue(three.contains("3 meetings") && !three.contains("note"), three)

        let empty = try visibleText(MeetSearchNoResults(query: "beacon").frame(width: 640))
        XCTAssertTrue(empty.contains("No meetings match “beacon”"), empty)
        XCTAssertFalse(empty.contains("No notes match"))
    }

    func testEmptySummaryAndStorageCountsUseNewWording() async throws {
        let expected = "Ask your agent to summarize this meeting through MCP."
        let meetingSummary = try visibleText(SummaryEmptyState(prompt: "prompt").frame(width: 640))
        XCTAssertTrue(meetingSummary.contains(expected) && !meetingSummary.contains("this note"), meetingSummary)

        let card = MeetingCard(recording: MeetNoteSummary(id: UUID(), plaudID: "p-1", title: "Weekly Sync", plaudTitle: "Weekly Sync",
            manualTitle: nil, start: "2026-11-20T10:00:00Z", durationSeconds: 900, transcriptStatus: .ready), meeting: nil)
        let inbox = try visibleText(InboxCardPane(spaces: SpacesPreview.model(people: SpacesPreview.peopleModel()),
            card: card, moveOpen: .constant(false), openMeeting: { _ in }, scrolls: false).frame(width: 700))
        XCTAssertTrue(inbox.contains(expected) && !inbox.contains("this note"), inbox)

        let db = try MeetDatabase(url: nil)
        let start = calendarDate("2026-11-20T10:00:00Z")
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(start), timeZone: .gmt)
        var saved = 0
        for (count, label) in [(0, "0 recordings"), (1, "1 recording"), (3, "3 recordings")] {
            while saved < count {
                saved += 1
                _ = try db.save(recording: PlaudRecording(id: "rec-\(saved)", name: "Call \(saved)", start: start.addingTimeInterval(Double(saved) * 60), duration: 60), transcript: "Hi")
            }
            await model.waitForNotes { $0.count == count }
            XCTAssertEqual(model.noteCount, count)
            let storage = try visibleText(StorageScreen(model: model).frame(width: 700))
            XCTAssertTrue(storage.contains("Recordings") && storage.contains(label), storage)
            XCTAssertFalse(storage.lowercased().contains("note"), storage)
        }
    }

    func testDuplicateMeetingLinkAndDeletedPromiseLinkMessages() async throws {
        let db = try MeetDatabase(url: nil)
        let start = calendarDate("2026-11-20T10:00:00Z")
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "link-rec", name: "Sync", start: start, duration: 60), transcript: "Hi"))
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(start), timeZone: .gmt)
        let first = try await db.addLink(meeting: note.id.uuidString, url: "https://example.com/one").link
        let second = try await db.addLink(meeting: note.id.uuidString, url: "https://example.com/two").link

        let editor = NoteLinkEditor(link: first)
        editor.url = second.url
        let saved = await editor.submit { id, url, title in try await model.saveLink(cardID: note.id, id: id, url: url, title: title) }
        XCTAssertFalse(saved)
        XCTAssertEqual(editor.error, "This link is already in this meeting")

        let store = DatabasePromisesStore(database: db, now: { start })
        let promise = try store.create(PromiseDraft(title: "Send deck", direction: .owe, personName: "Casey Morgan"))
        XCTAssertThrowsError(try store.removeLink(id: UUID(), from: promise.id)) { error in
            guard case PromisesStoreError.rejected(let message) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertEqual(message, "This link no longer exists")
            XCTAssertFalse(message.lowercased().contains("meeting"))
            XCTAssertFalse(message.lowercased().contains("note"))
        }
    }

    func testVoiceOverLabelsAndOtherVisibleStringsUseMeetingWording() throws {
        XCTAssertEqual(MeetSearchField(query: .constant(""), move: { _ in }, open: {}, close: {}).placeholder, "Search meetings and transcripts")
        XCTAssertEqual(MeetTitleField(text: .constant(""), commit: {}).accessibilityName, "Meeting title")
        XCTAssertEqual(MeetMenuButton(action: {}).label, "Meeting actions")

        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/MeetKit/DesignSystem")
        XCTAssertTrue(try String(contentsOf: sources.appendingPathComponent("Shells.swift"), encoding: .utf8).contains("\"Search meetings and transcripts\""))
        let rows = try String(contentsOf: sources.appendingPathComponent("IdentityRows.swift"), encoding: .utf8)
        XCTAssertTrue(rows.contains("accessibilityName: \"Meeting title\""))
        XCTAssertTrue(rows.contains("accessibilityName: \"Meeting description\""))
        XCTAssertTrue(try String(contentsOf: sources.appendingPathComponent("Navigation.swift"), encoding: .utf8).contains("\"Meeting actions\""))

        let calendarRow = try visibleText(MeetCalendarSetupRow(access: .notDetermined, allow: {}, openSettings: {}).frame(width: 700))
        XCTAssertTrue(calendarRow.contains("See upcoming meetings and match recordings to them."), calendarRow)
        XCTAssertEqual(PlaudError.incompleteRange.errorDescription,
            "Plaud could not finish loading this period. Saved meetings are kept. Try a smaller date range.")
        XCTAssertEqual(PlaudError.incompleteSync.errorDescription,
            "Plaud could not finish loading your recordings. Saved meetings are kept. Import a smaller date range to retrieve the rest.")
    }

    func testNotesTabTitlePlaceholderAndEditorErrorsStayNotes() throws {
        XCTAssertEqual(NoteTab.notes.rawValue, "Notes")
        XCTAssertEqual(NotesEditorStyle.placeholder.string, "Write your notes…")
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/MeetKit/Screens/NotesEditor.swift")
        let editorSource = try String(contentsOf: sources, encoding: .utf8)
        XCTAssertTrue(editorSource.contains("\"Cannot open notes\""))
        XCTAssertTrue(editorSource.contains("\"Cannot save notes\""))
    }

    private func visibleText<V: View>(_ view: V) throws -> String {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view).render { size, draw in
            var bounds = CGRect(origin: .zero, size: size)
            let context = CGContext(consumer: consumer, mediaBox: &bounds, nil)!
            context.beginPDFPage(nil); draw(context); context.endPDFPage(); context.closePDF()
        }
        let raw = try XCTUnwrap(PDFDocument(data: data as Data)?.string)
        return raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
