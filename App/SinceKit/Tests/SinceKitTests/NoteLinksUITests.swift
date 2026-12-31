import XCTest
import SwiftUI
import AppKit
import Combine
import GRDB
import PDFKit
@testable import MeetKit

@MainActor final class NoteLinksUITests: XCTestCase {
    func link(_ url: String = "https://github.com/org/repo", title: String = "", id: UUID = UUID(), cardID: UUID = UUID()) throws -> NoteLink {
        let normalized = try NormalizedNoteLink.normalize(url, title: title)
        return NoteLink(id: id, cardID: cardID, url: normalized.url, urlKey: normalized.urlKey, title: title, createdAt: "2026-11-14T00:00:00.000Z")
    }
    func testHeaderIncludesEmptyLinksRowWithLabelAndAddControl() throws {
        let frames = try measure(MeetNoteHeader(title: "Planning", date: "Nov 14").frame(width: 700))
        XCTAssertNotNil(frames["note-links"], "The actual note header must contain Links")
        XCTAssertNil(frames["note-links-label"], "Wonder N1 resources row has no label")
        XCTAssertEqual(try XCTUnwrap(frames["note-links"]).minX - XCTUnwrap(frames["note-title"]).minX, -10)
        XCTAssertEqual(try XCTUnwrap(frames["note-links-add"]).height, 32)
        XCTAssertFalse(frames.keys.contains { $0.hasPrefix("note-link-title-") })
    }

    func testRealRowWrapsInInputOrderCapsLongTitleAndLeavesAddAtEnd() throws {
        let links = try [link(title: "First"), link("https://example.com:5173"), link(title: String(repeating: "Long title ", count: 18)),
                         link("https://notion.so/page", title: "Last")]
        XCTAssertEqual(links[1].displayTitle, "example.com:5173")
        for scheme in [ColorScheme.dark, .light] {
            let frames = try measure(MeetNoteLinksRow(links: links).frame(width: 496), scheme: scheme, name: "row")
            let long = try XCTUnwrap(frames["note-link-title-\(links[2].id)"])
            XCTAssertEqual(long.width, 240, accuracy: 0.1)
            let boxes = try links.map { try XCTUnwrap(frames["note-link-\($0.id)"]) }
            XCTAssertLessThan(boxes[0].minX, boxes[1].minX)
            XCTAssertLessThan(boxes[0].minY, boxes[2].minY)
            for (a, b) in zip(boxes, boxes.dropFirst()) {
                XCTAssertTrue(b.minY > a.minY || b.minX > a.minX, "Input order must survive wrapping")
            }
            let add = try XCTUnwrap(frames["note-links-add"])
            XCTAssertTrue(add.minY > boxes.last!.minY || add.minX >= boxes.last!.maxX)
            XCTAssertTrue(boxes.allSatisfy { $0.maxX <= 496.1 })
            _ = try measure(MeetNoteLinksRow(links: links).frame(width: 700).environment(\.meetPreviewState, .hover), scheme: scheme, name: "hover")
        }
    }

    func testEditorRejectsBadInputsWithExactMessagesAndAcceptsSchemelessURL() async throws {
        let editor = NoteLinkEditor()
        XCTAssertFalse(editor.canSubmit); XCTAssertNil(editor.error)
        for input in ["file:///Users/robin/a.csv", "javascript:alert(1)", "mailto:user@example.com"] {
            editor.url = input
            XCTAssertFalse(editor.canSubmit)
            XCTAssertEqual(editor.error, "Only http and https links can be added")
        }
        for input in ["https://", "https://a b.com", "https://a.com/%ZZ"] {
            editor.url = input
            XCTAssertFalse(editor.canSubmit); XCTAssertEqual(editor.error, "Enter a valid link")
        }
        var writes = 0
        let invalid = await editor.submit { _, _, _ in writes += 1 }
        XCTAssertFalse(invalid); XCTAssertEqual(writes, 0)
        editor.url = "github.com/org/repo"
        XCTAssertTrue(editor.canSubmit); XCTAssertNil(editor.error)
        XCTAssertEqual(try NormalizedNoteLink.normalize(editor.url).url, "https://github.com/org/repo")
        for scheme in [ColorScheme.dark, .light] {
            editor.url = "file:///Users/robin/Desktop/quarry-export.csv"
            let frames = try measure(MeetLinkEditor(editor: editor, cancel: {}, save: {}), scheme: scheme, name: "invalid")
            XCTAssertEqual(try XCTUnwrap(frames["link-editor-submit"]).height, 36)
            XCTAssertNotNil(frames["link-editor-error"])
            editor.url = "github.com/org/repo"
            let valid = try measure(MeetLinkEditor(editor: editor, cancel: {}, save: {}), scheme: scheme, name: "valid")
            XCTAssertNil(valid["link-editor-error"])
        }
    }

    func testEditorAndModelAddDuplicateEditDuplicateRejectionAndDeleteThroughRealMenu() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil), note = try AgentSummaryTests().note(db, "UI-operations")
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(note.date))
        model.selectedID = note.id
        func save(_ id: UUID?, _ url: String, _ title: String) async throws { try await model.saveLink(cardID: note.id, id: id, url: url, title: title) }
        let editor = NoteLinkEditor(); editor.url = "github.com/org/repo/pull/7"; editor.title = "Original"
        let added = await editor.submit(save: save); XCTAssertTrue(added)
        let original = try XCTUnwrap(db.links(for: note.id).first)
        await waitForLinks(model, [original.id])
        let duplicate = NoteLinkEditor(); duplicate.url = "HTTPS://GitHub.com/org/repo/pull/7/"; duplicate.title = "Must not replace"
        let closed = await duplicate.submit(save: save); XCTAssertTrue(closed, "Duplicate Add closes successfully")
        XCTAssertEqual(try db.links(for: note.id), [original])
        try await model.saveLink(cardID: note.id, id: nil, url: "https://figma.com/file/other", title: "Second")
        let second = try XCTUnwrap(db.links(for: note.id).last)
        let edit = NoteLinkEditor(link: original)
        XCTAssertEqual(edit.url, original.url); XCTAssertEqual(edit.title, "Original")
        edit.url = second.url
        let rejected = await edit.submit(save: save)
        XCTAssertFalse(rejected, "An unsuccessful edit keeps the form open")
        XCTAssertEqual(edit.error, "This link is already in this meeting")
        XCTAssertEqual(try db.links(for: note.id).first, original)
        edit.url = "HTTPS://GitHub.com/org/repo/pull/8/"; edit.title = "Edited"
        let edited = await edit.submit(save: save); XCTAssertTrue(edited)
        let changed = try XCTUnwrap(db.links(for: note.id).first)
        XCTAssertEqual(changed.id, original.id); XCTAssertEqual(changed.title, "Edited")
        XCTAssertEqual(changed.url, "HTTPS://GitHub.com/org/repo/pull/8/")
        var copied: [String] = []
        var edits = 0
        let deleted = expectation(description: "Delete action completes")
        let menu = MeetLinkMenu(link: changed, write: { copied.append($0) },
            edit: { edits += 1 }, delete: { Task {
                do { try await model.deleteLink(id: changed.id); deleted.fulfill() }
                catch { XCTFail("Delete failed: \(error)"); deleted.fulfill() }
            } })
        XCTAssertEqual(menu.items.map(\.title), ["Copy link", "Edit", "Delete"])
        menu.items[0].perform()
        XCTAssertEqual(copied, [changed.url])
        menu.items[1].perform(); XCTAssertEqual(edits, 1)
        menu.items[2].perform()
        await fulfillment(of: [deleted], timeout: 3)
        await waitForLinks(model, [second.id])
        XCTAssertEqual(try db.links(for: note.id).map(\.id), [second.id])
        var opened: URL?
        XCTAssertTrue(NoteLinkOpening.open(changed, using: { opened = $0; return true }))
        XCTAssertEqual(opened?.absoluteString, changed.url)
    }

    func testCopyWritesRawURLToNamedPasteboardWhenAvailable() throws {
        _ = NSApplication.shared
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        guard pasteboard.setString("probe", forType: .string), pasteboard.string(forType: .string) == "probe" else {
            throw XCTSkip("Pasteboard service is unavailable in headless test runs; verify Copy link interactively")
        }
        let source = try link("HTTPS://GitHub.com/org/repo/pull/7/")
        let menu = MeetLinkMenu(link: source, write: { pasteboard.clearContents(); pasteboard.setString($0, forType: .string) }, edit: {}, delete: {})
        menu.items[0].perform()
        XCTAssertEqual(pasteboard.string(forType: .string), source.url)
    }

    func testLinkMenuUsesSharedGlassRowsWithVisibleIcons() throws {
        let actions = MeetLinkMenu(link: try link(), edit: {}, delete: {})
        XCTAssertEqual(actions.items.map(\.title), ["Copy link", "Edit", "Delete"])
        XCTAssertEqual(actions.items.map(\.icon), [.link, .pencil, .trash2])
        for scheme in [ColorScheme.dark, .light] {
            let menu = MeetGlassMenu(width: 200, items: actions.items, dismiss: {}).environment(\.colorScheme, scheme)
            let image = try XCTUnwrap(ImageRenderer(content: menu).cgImage)
            XCTAssertEqual(image.width, 200)
            XCTAssertEqual(image.height, 120) // Three 36pt rows, 6pt top/bottom padding.
            for item in actions.items {
                XCTAssertNotNil(MeetIcon.bundle.image(forResource: item.icon.rawValue))
            }
        }
    }

    func testDeleteRaceHasExactReasonAndNewWorkClearsStaleError() async throws {
        let db = try MeetDatabase(url: nil), note = try AgentSummaryTests().note(db, "delete-race")
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(note.date))
        let source = try await db.addLink(meeting: note.id.uuidString, url: "https://github.com/org/repo").link
        let presentation = NoteLinksPresentation()
        // The agent deletes the same UUID after the menu captured its row.
        try await db.deleteLink(id: source.id)
        await presentation.delete(id: source.id, using: model.deleteLink)
        XCTAssertEqual(presentation.deleteError, "This link no longer exists")
        presentation.open()
        XCTAssertNil(presentation.deleteError)
        await presentation.delete(id: source.id, using: model.deleteLink)
        XCTAssertNotNil(presentation.deleteError)
        presentation.linksChanged()
        XCTAssertNil(presentation.deleteError)
        await presentation.delete(id: source.id, using: { _ in throw CocoaError(.fileWriteUnknown) })
        XCTAssertEqual(presentation.deleteError, "Could not delete link. Try again.")
        presentation.open(source)
        XCTAssertNil(presentation.deleteError)
    }

    func testPresentationClosesDuplicateAddButKeepsRejectedEditOpen() async throws {
        let db = try MeetDatabase(url: nil), note = try AgentSummaryTests().note(db, "presentation")
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(note.date))
        let first = try await db.addLink(meeting: note.id.uuidString, url: "https://github.com/org/repo").link
        let other = try await db.addLink(meeting: note.id.uuidString, url: "https://figma.com/file/other").link
        let presentation = NoteLinksPresentation()
        func save(_ id: UUID?, _ url: String, _ title: String) async throws { try await model.saveLink(cardID: note.id, id: id, url: url, title: title) }
        presentation.open()
        let add = try XCTUnwrap(presentation.editor)
        add.url = "HTTPS://GitHub.com/org/repo/"
        await presentation.save(add, using: save)
        XCTAssertNil(presentation.editor)
        XCTAssertEqual(try db.links(for: note.id).count, 2)
        presentation.open(first)
        let edit = try XCTUnwrap(presentation.editor)
        edit.url = other.url
        await presentation.save(edit, using: save)
        XCTAssertTrue(presentation.editor === edit)
        XCTAssertEqual(edit.error, "This link is already in this meeting")
    }

    func testLinkDraftsSurviveCloseAndRecreationClearOnSaveCancelEraseAndIsolateOwners() async throws {
        let drafts = LinkDraftStore()
        let meetingA = UUID(), meetingB = UUID(), promiseA = UUID(), spaceA = UUID()
        let link1 = try link("https://example.com/one", title: "One", cardID: meetingA)
        let link2 = try link("https://example.com/two", title: "Two", cardID: meetingA)

        // Meeting A add draft survives closing and recreating NoteLinksPresentation.
        let screen1 = NoteLinksPresentation()
        screen1.open(cardID: meetingA, drafts: drafts)
        let editorA = try XCTUnwrap(screen1.editor)
        editorA.url = "https://linear.app/example/issue/EX-1"
        editorA.title = "EX-1"
        screen1.close(editorA)
        XCTAssertNil(screen1.editor)
        XCTAssertTrue(drafts.hasDraft(for: .meeting(meetingA)))

        let screen2 = NoteLinksPresentation()
        screen2.open(cardID: meetingB, drafts: drafts)
        XCTAssertEqual(screen2.editor?.url, "", "meeting B has its own empty draft")
        screen2.close(try XCTUnwrap(screen2.editor))

        screen2.open(cardID: meetingA, drafts: drafts)
        XCTAssertEqual(screen2.editor?.url, "https://linear.app/example/issue/EX-1")
        XCTAssertEqual(screen2.editor?.title, "EX-1")

        // Failed save keeps the draft intact.
        let failing = try XCTUnwrap(screen2.editor)
        await screen2.save(failing, drafts: drafts) { _, _, _ in throw NoteLinkError.duplicate }
        XCTAssertTrue(screen2.editor === failing)
        XCTAssertTrue(drafts.hasDraft(for: .meeting(meetingA)))

        // Successful save clears the draft.
        await screen2.save(failing, drafts: drafts) { _, _, _ in }
        XCTAssertNil(screen2.editor)
        XCTAssertFalse(drafts.hasDraft(for: .meeting(meetingA)))
        screen2.open(cardID: meetingA, drafts: drafts)
        XCTAssertEqual(screen2.editor?.url, "")
        XCTAssertEqual(screen2.editor?.title, "")

        // Erasing text removes the draft.
        let erased = try XCTUnwrap(screen2.editor)
        erased.url = "https://example.com/temp"
        XCTAssertTrue(drafts.hasDraft(for: .meeting(meetingA)))
        erased.url = ""
        XCTAssertFalse(drafts.hasDraft(for: .meeting(meetingA)))
        screen2.close(erased)

        // Two link edit drafts stay separate; Cancel discards only its own.
        screen2.open(link1, cardID: meetingA, drafts: drafts)
        let edit1 = try XCTUnwrap(screen2.editor)
        edit1.url = "https://example.com/one-edited"
        screen2.close(edit1)

        screen2.open(link2, cardID: meetingA, drafts: drafts)
        let edit2 = try XCTUnwrap(screen2.editor)
        XCTAssertEqual(edit2.url, "https://example.com/two")
        edit2.title = "Two edited"
        screen2.close(edit2)

        screen2.open(link1, cardID: meetingA, drafts: drafts)
        XCTAssertEqual(screen2.editor?.url, "https://example.com/one-edited")
        screen2.cancel(try XCTUnwrap(screen2.editor), drafts: drafts)
        XCTAssertFalse(drafts.hasDraft(for: .noteLink(link1.id)))
        XCTAssertTrue(drafts.hasDraft(for: .noteLink(link2.id)))
        screen2.open(link1, cardID: meetingA, drafts: drafts)
        XCTAssertEqual(screen2.editor?.url, "https://example.com/one")

        // Promise and Space link drafts share the same store with isolated keys.
        let promiseEditor = drafts.editor(for: .promise(promiseA))
        promiseEditor.url = "https://linear.app/team/issue/W-1"
        let spaceEditor = drafts.editor(for: .space(spaceA))
        spaceEditor.url = "https://notion.so/spec"
        XCTAssertEqual(drafts.editor(for: .promise(promiseA)).url, "https://linear.app/team/issue/W-1")
        XCTAssertEqual(drafts.editor(for: .space(spaceA)).url, "https://notion.so/spec")
        drafts.discard(for: .promise(promiseA))
        XCTAssertEqual(drafts.editor(for: .promise(promiseA)).url, "")
        XCTAssertEqual(drafts.editor(for: .space(spaceA)).url, "https://notion.so/spec")
    }

    func testActionsRevealOnHoverFocusAndTrackingAndRenderVerticalEllipsis() throws {
        for mask in 0..<16 {
            let state = MeetLinkRevealState(hover: mask & 1 != 0, linkFocus: mask & 2 != 0,
                                           menuFocus: mask & 4 != 0, menuOpen: mask & 8 != 0)
            XCTAssertEqual(state.revealed, mask != 0, "Interaction combination \(mask)")
        }
        let link = try link(title: "Open resource")
        for scheme in [ColorScheme.dark, .light] {
            var restingFrame: CGRect?
            for state in [MeetControlState.normal, .hover, .focus] {
                let name = "reveal-\(state.rawValue)"
                let frames = try measure(MeetLinkChip(link: link).environment(\.meetPreviewState, state).frame(width: 340), scheme: scheme, name: name)
                let frame = try XCTUnwrap(frames["note-link-actions-\(link.id)"])
                XCTAssertEqual(frame.width, 20); XCTAssertEqual(frame.height, 20)
                if let restingFrame { XCTAssertEqual(frame, restingFrame) } else { restingFrame = frame }
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("note-links-renders/\(name)-\(scheme).png")
                let bitmap = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: file)))
                let background = try XCTUnwrap(bitmap.colorAt(x: Int(frame.minX), y: Int(frame.midY))?.usingColorSpace(.sRGB))
                var ink: [CGPoint] = []
                for y in Int(ceil(frame.minY))..<Int(floor(frame.maxY)) {
                    for x in Int(ceil(frame.minX))..<Int(floor(frame.maxX)) {
                        let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                        let delta = abs(color.redComponent-background.redComponent) + abs(color.greenComponent-background.greenComponent) + abs(color.blueComponent-background.blueComponent)
                        if delta > 0.1 { ink.append(CGPoint(x: x, y: y)) }
                    }
                }
                if state == .normal { XCTAssertTrue(ink.isEmpty, "Actions must be invisible at rest") }
                else {
                    XCTAssertGreaterThan(ink.count, 0, "Hover/focus must reveal the action glyph")
                    let width = (ink.map(\.x).max() ?? 0) - (ink.map(\.x).min() ?? 0)
                    let height = (ink.map(\.y).max() ?? 0) - (ink.map(\.y).min() ?? 0)
                    XCTAssertGreaterThan(height, width, "The row uses vertical ellipsis, not the horizontal toolbar glyph")
                }
            }
        }
    }

    func testObservationFollowsExternalWritesSelectionAndTransferredCardAndEditsByLinkID() async throws {
        let db = try MeetDatabase(url: nil)
        let now = AgentSummaryTests().now
        let event = meetingEvent("UI-transfer", now.addingTimeInterval(-7200))
        try AgentSummaryTests().seed(db, event: event)
        let recording = try AgentSummaryTests().note(db, "UI-transfer", at: event.start)
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now.addingTimeInterval(-86400)), now: { now })
        model.selectedID = event.meetingID
        XCTAssertNotNil(model.selectedNote)
        let first = try await db.addLink(meeting: event.meetingID.uuidString, url: "https://example.org/first").link
        await waitForLinks(model, [first.id])
        try await db.attach(noteID: recording.id, to: event.meetingID)
        // Feed snapshot follows the same meeting onto its new recording identity.
        for _ in 0..<40 where model.selectedID != recording.id { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.selectedID, recording.id)
        await waitForLinks(model, [first.id])
        // Even with the old card id, update/delete use the link UUID in its current card.
        try await model.saveLink(cardID: event.meetingID, id: first.id, url: "https://example.org/changed", title: "Moved")
        XCTAssertEqual(try db.links(for: recording.id).first?.title, "Moved")
        try await db.deleteLink(id: first.id)
        await waitForLinks(model, [])
        model.selectedID = nil; XCTAssertTrue(model.selectedLinks.isEmpty)
    }

    func testLinksObservationErrorShowsBannerAndRetryRepopulatesChangedLinks() async throws {
        let db = try MeetDatabase(url: nil), note = try AgentSummaryTests().note(db, "links-retry")
        let first = try await db.addLink(meeting: note.id.uuidString, url: "https://github.com/org/repo", title: "Before failure").link
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(note.date))
        model.selectedID = note.id
        model.selectedTab = .transcript
        XCTAssertEqual(model.selectedLinks, [first])
        let failed = expectation(description: "Real links observation reports a read error") { model.linksError != nil }
        // Invalidate the real observed query while leaving feed, summary and transcript healthy.
        try await db.writer.write { database in
            // Queue a fetch under the original table name before fullDatabase enumerates the renamed schema.
            try database.execute(sql: "UPDATE noteLinks SET title = title")
            try database.execute(sql: "ALTER TABLE noteLinks RENAME TO unavailableNoteLinks")
            try database.notifyChanges(in: DatabaseRegion.fullDatabase)
        }
        await fulfillment(of: [failed], timeout: 3)
        XCTAssertEqual(model.linksError, "Could not load links. Try again.")
        XCTAssertTrue(model.canRetryDatabaseObservation)
        XCTAssertNil(model.databaseError)
        XCTAssertNil(model.transcriptError)
        XCTAssertNil(model.summaryError)
        for scheme in [ColorScheme.dark, .light] {
            let screen = NoteScreen(model: model, note: try XCTUnwrap(model.selectedNote))
            let text = try renderedText(screen.frame(width: 700).environment(\.meetNativeControls, false).environment(\.colorScheme, scheme))
            XCTAssertTrue(text.contains("Cannot load links"), text)
            XCTAssertTrue(text.contains("Try again"), text)
        }
        try await db.writer.write { try $0.execute(sql: "ALTER TABLE unavailableNoteLinks RENAME TO noteLinks") }
        _ = try await db.updateLink(id: first.id, title: "Recovered link")
        XCTAssertEqual(model.selectedLinks.first?.title, "Before failure", "A stopped observation must not masquerade as a recovered one")
        let recovered = expectation(description: "Retry re-subscribes and reads the changed row") { model.selectedLinks.first?.title == "Recovered link" }
        model.retryDatabaseObservation()
        await fulfillment(of: [recovered], timeout: 3)
        XCTAssertNil(model.linksError)
        XCTAssertFalse(model.canRetryDatabaseObservation)
        XCTAssertEqual(model.selectedLinks, try db.links(for: note.id))
        let healthyText = try renderedText(NoteScreen(model: model, note: try XCTUnwrap(model.selectedNote))
            .frame(width: 700).environment(\.meetNativeControls, false))
        XCTAssertFalse(healthyText.contains("Cannot load links") || healthyText.contains("Try again"))
        let live = expectation(description: "Recovered observation keeps receiving changes") { model.selectedLinks.first?.title == "Still live" }
        _ = try await db.updateLink(id: first.id, title: "Still live")
        await fulfillment(of: [live], timeout: 3)
        XCTAssertNil(model.linksError)
    }

    func waitForLinks(_ model: MeetModel, _ ids: [UUID]) async {
        let ready = expectation(description: "Links observation \(ids)") { model.selectedLinks.map(\.id) == ids }
        await fulfillment(of: [ready], timeout: 3)
    }

    func testMountedRowStartsFaviconAsynchronouslyAndAddDoesNotWaitForNetwork() async throws {
        _ = NSApplication.shared
        let entered = expectation(description: "Row appearance starts its own favicon request")
        let transport = SuspendedLinkFavicon(entered: entered)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = FaviconStore(transport: transport, directory: directory)
        let custom = try link("https://example.org/private/path?q=secret")
        let host = NSHostingView(rootView: MeetNoteLinksRow(links: [custom], store: store)
            .environment(\.meetNativeControls, false).frame(width: 700))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        await fulfillment(of: [entered], timeout: 3)
        let requests = await transport.requests
        XCTAssertEqual(requests.first?.absoluteString, "https://example.org/")
        let db = try MeetDatabase(url: nil), note = try AgentSummaryTests().note(db, "nonblocking-add")
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(note.date))
        let editor = NoteLinkEditor(); editor.url = "https://example.org/new"
        let saved = await editor.submit { id, url, title in try await model.saveLink(cardID: note.id, id: id, url: url, title: title) }
        XCTAssertTrue(saved); XCTAssertEqual(try db.links(for: note.id).count, 1)
        let completed = await transport.released
        XCTAssertFalse(completed, "Add must complete while the favicon transport is still suspended")
        await transport.release()
    }

    func testMountedBundledIconNeverCallsTransport() async throws {
        _ = NSApplication.shared
        let transport = FaviconStub([])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = FaviconStore(transport: transport, directory: directory)
        let host = NSHostingView(rootView: MeetLinkChip(link: try link("https://notion.so/work"), store: store)
            .environment(\.meetNativeControls, false))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
        _ = try measure(MeetLinkChip(link: try link("https://notion.so/work"), store: store), name: "bundled-offline")
    }

    func testActualNotePageRecreatesOpenLinkPopoverWhenCardIdentityChanges() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil), a = try AgentSummaryTests().note(db, "page-A"), b = try AgentSummaryTests().note(db, "page-B")
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(a.date))
        model.selectedID = a.id
        let host = NSHostingView(rootView: NotePageScreen(model: model, note: try XCTUnwrap(model.selectedNote)))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        guard let add = accessible(host, label: "Add resource") else { throw XCTSkip("SwiftUI accessibility tree is unavailable in headless test runs; verify page identity interactively") }
        XCTAssertTrue(add.accessibilityPerformPress())
        for _ in 0..<15 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(window.childWindows?.contains { $0 is MeetPopoverPanel } == true)
        model.selectedID = b.id
        host.rootView = NotePageScreen(model: model, note: try XCTUnwrap(model.selectedNote))
        for _ in 0..<15 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(window.childWindows?.contains { $0 is MeetPopoverPanel } == true)
    }

    func testLinkEditorReturnAndEnterInBothFieldsSaveOnce() throws {
        _ = NSApplication.shared
        for (index, fieldName) in [(0, "url"), (1, "title")] {
            for (code, chars, keyName) in [(UInt16(36), "\r", "Return"), (UInt16(76), "\u{3}", "Enter")] {
                let editor = NoteLinkEditor(url: "https://example.com/one", title: "Spec")
                var open = true, saves = 0
                let (win, presenter, panel) = try Self.presentLinkPopover(open: Binding(get: { open }, set: { open = $0 })) {
                    MeetLinkEditor(editor: editor, cancel: { open = false }, save: { saves += 1 })
                }
                defer { presenter.close(); win.close() }
                let fields = Self.editableFields(in: try XCTUnwrap(panel.contentView))
                XCTAssertEqual(fields.count, 2, "\(fieldName)/\(keyName)")
                XCTAssertTrue(panel.makeFirstResponder(fields[index])); MeetUITestHelpers.drain(0.03)
                try Self.sendPanelKey(code, chars, to: panel)
                XCTAssertEqual(saves, 1, "\(fieldName)/\(keyName): expected one save")
            }
        }
    }

    func testLinkEditorEmptyInvalidAndIMEReturnDoNotSave() throws {
        _ = NSApplication.shared
        for (url, expectedError) in [("", nil as String?), ("javascript:alert(1)", "Only http and https links can be added")] {
            for index in [0, 1] {
                let editor = NoteLinkEditor(url: url, title: "Draft")
                var open = true, saves = 0
                let (win, presenter, panel) = try Self.presentLinkPopover(open: Binding(get: { open }, set: { open = $0 })) {
                    MeetLinkEditor(editor: editor, cancel: { open = false }, save: { saves += 1; open = false })
                }
                defer { presenter.close(); win.close() }
                XCTAssertTrue(panel.makeFirstResponder(Self.editableFields(in: try XCTUnwrap(panel.contentView))[index]))
                MeetUITestHelpers.drain(0.03); try Self.sendPanelKey(36, "\r", to: panel)
                XCTAssertEqual(saves, 0); XCTAssertTrue(open); XCTAssertEqual(editor.error, expectedError); XCTAssertEqual(editor.url, url)
            }
        }
        // Active IME composition: first Return does not save; after unmarking, Return saves once.
        let imeEditor = NoteLinkEditor(url: "https://example.com/ime", title: "")
        var open = true, saves = 0
        let (win, presenter, panel) = try Self.presentLinkPopover(open: Binding(get: { open }, set: { open = $0 })) {
            MeetLinkEditor(editor: imeEditor, cancel: { open = false }, save: { saves += 1; open = false })
        }
        defer { presenter.close(); win.close() }
        XCTAssertTrue(panel.makeFirstResponder(Self.editableFields(in: try XCTUnwrap(panel.contentView))[0]))
        MeetUITestHelpers.drain(0.03)
        let fieldEditor = try XCTUnwrap(panel.firstResponder as? NSTextView)
        fieldEditor.setSelectedRange(NSRange(location: (fieldEditor.string as NSString).length, length: 0))
        fieldEditor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(fieldEditor.hasMarkedText() && imeEditor.canSubmit)
        try Self.sendPanelKey(36, "\r", to: panel)
        XCTAssertEqual(saves, 0, "Return during IME must not save"); XCTAssertTrue(open)
        fieldEditor.unmarkText()
        try Self.sendPanelKey(36, "\r", to: panel)
        XCTAssertEqual(saves, 1, "Return after IME finishes must save once"); XCTAssertFalse(open)
        // Esc still cancels without saving.
        let escEditor = NoteLinkEditor(url: "https://example.com/esc", title: "Keep")
        var escOpen = true, escSaves = 0, cancels = 0
        let (escWin, escPres, escPanel) = try Self.presentLinkPopover(open: Binding(get: { escOpen }, set: { escOpen = $0 }), onCancel: { cancels += 1 }) {
            MeetLinkEditor(editor: escEditor, cancel: { cancels += 1; escOpen = false }, save: { escSaves += 1; escOpen = false })
        }
        defer { escPres.close(); escWin.close() }
        XCTAssertTrue(escPanel.makeFirstResponder(Self.editableFields(in: try XCTUnwrap(escPanel.contentView))[0]))
        MeetUITestHelpers.drain(0.03); try Self.sendPanelKey(53, "\u{1b}", to: escPanel); MeetUITestHelpers.drain(0.1)
        XCTAssertEqual(escSaves, 0); XCTAssertEqual(cancels, 1); XCTAssertFalse(escOpen)
    }

    static func presentLinkPopover<Content: View>(open: Binding<Bool>, onCancel: (() -> Void)? = nil,
                                                  @ViewBuilder content: () -> Content) throws -> (NSWindow, MeetPopoverPresenter, MeetPopoverPanel) {
        let hostWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
        hostWin.isReleasedWhenClosed = false
        let anchor = NSView(frame: NSRect(x: 40, y: 300, width: 24, height: 24))
        let container = NSView(frame: hostWin.contentLayoutRect); container.addSubview(anchor); hostWin.contentView = container
        let presenter = MeetPopoverPresenter()
        presenter.update(anchor: anchor, isPresented: open, content: AnyView(content().environment(\.meetNativeControls, true)),
                         constrainToWindow: true, onCancel: onCancel)
        MeetUITestHelpers.drain(0.05)
        return (hostWin, presenter, try XCTUnwrap(presenter.panel))
    }

    static func sendPanelKey(_ keyCode: UInt16, _ chars: String, to panel: MeetPopoverPanel) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
            context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: keyCode))
        NSApp.sendEvent(event); MeetUITestHelpers.drain(0.05)
    }

    static func editableFields(in view: NSView) -> [NSTextField] {
        var result: [NSTextField] = []
        if let field = view as? NSTextField, field.isEditable { result.append(field) }
        for subview in view.subviews { result.append(contentsOf: editableFields(in: subview)) }
        return result
    }

    func accessible(_ object: Any, label: String) -> (any NSAccessibilityProtocol)? {
        guard let item = object as? any NSAccessibilityProtocol else { return nil }
        if item.accessibilityLabel() == label { return item }
        for child in item.accessibilityChildren() ?? [] {
            if let result = accessible(child, label: label) { return result }
        }
        return nil
    }

    func renderedText<V: View>(_ view: V) throws -> String {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view).render { size, draw in
            var bounds = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
            context.beginPDFPage(nil); draw(context); context.endPDFPage(); context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data)?.string)
    }

    func measure<V: View>(_ view: V, scheme: ColorScheme = .dark, name: String? = nil) throws -> [String: CGRect] {
        var frames: [String: CGRect] = [:]
        let content = view.fixedSize(horizontal: false, vertical: true)
            .background(MeetColor.bgMain.color)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
            .environment(\.meetNativeControls, false).environment(\.meetMeasureToolbarGlyphs, true).environment(\.colorScheme, scheme)
        var cg: CGImage?
        try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)).performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: content); renderer.scale = 1; cg = renderer.cgImage
        }
        let image = try XCTUnwrap(cg)
        if let name {
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("note-links-renders")
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                .write(to: output.appendingPathComponent("\(name)-\(scheme).png"))
        }
        return frames
    }
}

private actor SuspendedLinkFavicon: FaviconTransport {
    let entered: XCTestExpectation
    var requests: [URL] = []
    var released = false
    private var pending: [CheckedContinuation<Void, Never>] = []
    init(entered: XCTestExpectation) { self.entered = entered }
    func get(_ url: URL, body: FaviconBody, timeout: TimeInterval) async throws -> FaviconResponse {
        requests.append(url)
        if requests.count == 1 { entered.fulfill() }
        if !released { await withCheckedContinuation { pending.append($0) } }
        throw URLError(.notConnectedToInternet)
    }
    func release() {
        released = true
        let continuations = pending; pending.removeAll()
        continuations.forEach { $0.resume() }
    }
}
