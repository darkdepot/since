import AppKit
import SwiftUI
import XCTest
import GRDB
import MarkdownEngine
@testable import MeetKit

/// Linear-style undo, Inbox keyboard shortcuts, and spoken row labels.
/// Neutral fixtures only.
@MainActor final class UndoTests: XCTestCase {
    private func undoManager() -> UndoManager { let manager = UndoManager(); manager.groupsByEvent = false; return manager }

    private func spacesWithPromises() -> (SpacesModel, PromisesModel, MeetUndo) {
        let spaces = SpacesPreview.model()
        let store = InMemoryPromisesStore(promises: SpacesPreview.promises.map { Promise(record: $0.promise) })
        let promises = PromisesModel(store: store, timeZone: .gmt, now: { SpacesPreview.now })
        let undo = MeetUndo(manager: undoManager())
        undo.lifetime = nil
        spaces.promises = promises; spaces.undo = undo; promises.undo = undo
        return (spaces, promises, undo)
    }

    // MARK: Inbox

    func testMoveToSpaceUndoesBackToTheInboxWithTheSuggestionAndRedoes() throws {
        let (spaces, _, undo) = spacesWithPromises()
        spaces.showInbox()
        let card = SpacesPreview.onCall
        let proposal = try XCTUnwrap(spaces.proposals[card])
        spaces.inboxSelection = card
        spaces.acceptProposal(card: card)
        XCTAssertEqual(spaces.space(forCard: card)?.id, SpacesPreview.platform)
        XCTAssertEqual(undo.toast?.message, "Moved to Platform")
        XCTAssertEqual(undo.undoManager.undoActionName, "Move to Space")
        XCTAssertNotEqual(spaces.inboxSelection, card)

        undo.undoToast()
        XCTAssertNil(spaces.space(forCard: card), "back in the Inbox")
        XCTAssertEqual(spaces.proposals[card], proposal, "the agent's suggestion comes back")
        XCTAssertEqual(spaces.inboxSelection, card, "the row is selected again")
        XCTAssertNil(undo.toast)

        undo.undoManager.redo()
        XCTAssertEqual(spaces.space(forCard: card)?.id, SpacesPreview.platform)
        XCTAssertNil(spaces.proposals[card])
        XCTAssertNil(undo.toast, "⌘⇧Z shows no new toast")
        undo.undoManager.undo()
        XCTAssertNil(spaces.space(forCard: card))
    }

    func testMoveBetweenSpacesRestoresTheOldRowAndKeepInInboxRestoresTheSuggestion() throws {
        let (spaces, _, undo) = spacesWithPromises()
        let sprint = SpacesPreview.sprint
        let before = try XCTUnwrap(spaces.cardSpaces[sprint])
        spaces.move(card: sprint, to: SpacesPreview.cabin)
        XCTAssertEqual(spaces.source(forCard: sprint), .owner)
        undo.undoManager.undo()
        XCTAssertEqual(spaces.cardSpaces[sprint], before, "the rule's row, not an owner row")

        spaces.keepInInbox(card: SpacesPreview.onCall)
        XCTAssertNil(spaces.proposal(forCard: SpacesPreview.onCall))
        XCTAssertEqual(undo.toast?.message, "Kept in Inbox")
        undo.undoToast()
        XCTAssertNotNil(spaces.proposal(forCard: SpacesPreview.onCall))
    }

    func testAcceptAndDeclineUndoToTriageAndSelectThePromise() throws {
        let (spaces, promises, undo) = spacesWithPromises()
        spaces.showInbox()
        let id = SpacesPreview.domainPromise
        spaces.inboxSelection = id
        spaces.accept(promise: id)
        XCTAssertEqual(promises.store.promise(id: id)?.status.id, PromiseStatus.todo.id)
        XCTAssertEqual(undo.toast?.message, "Promise accepted")
        XCTAssertEqual(undo.undoManager.undoActionName, "Accept")
        spaces.inboxSelection = nil
        undo.undoManager.undo()
        XCTAssertEqual(promises.store.promise(id: id)?.status.stage, .triage, "back to New")
        XCTAssertEqual(spaces.inboxSelection, id)

        spaces.decline(promise: id)
        XCTAssertEqual(promises.store.promise(id: id)?.status.id, PromiseStatus.canceled.id)
        XCTAssertEqual(undo.toast?.message, "Promise declined")
        undo.undoToast()
        XCTAssertEqual(promises.store.promise(id: id)?.status.stage, .triage)
        undo.undoManager.redo()
        XCTAssertEqual(promises.store.promise(id: id)?.status.id, PromiseStatus.canceled.id)
    }

    func testInboxKeysMoveTheSelectionAndActOnTheSelectedRow() throws {
        let (spaces, promises, _) = spacesWithPromises()
        spaces.showInbox()
        spaces.inboxNewestFirst = false
        let ids = spaces.inboxItems.map(\.id)
        XCTAssertGreaterThanOrEqual(ids.count, 3)
        spaces.inboxSelection = nil
        spaces.moveInboxSelection(by: 1)
        XCTAssertEqual(spaces.inboxSelection, ids[1], "nil means the first row is selected")
        spaces.moveInboxSelection(by: -1)
        spaces.moveInboxSelection(by: -1)
        XCTAssertEqual(spaces.inboxSelection, ids[0], "stays at the top")
        for _ in ids { spaces.moveInboxSelection(by: 1) }
        XCTAssertEqual(spaces.inboxSelection, ids.last, "stays at the bottom")

        spaces.inboxSelection = SpacesPreview.domainPromise
        spaces.acceptSelectedInboxItem()
        XCTAssertEqual(promises.store.promise(id: SpacesPreview.domainPromise)?.status.id, PromiseStatus.todo.id, "A accepts")
        spaces.inboxSelection = SpacesPreview.onCall
        spaces.declineSelectedInboxItem()
        XCTAssertNil(spaces.proposal(forCard: SpacesPreview.onCall), "D keeps a meeting in the Inbox")
        XCTAssertNil(spaces.space(forCard: SpacesPreview.onCall))
    }

    // MARK: Person space, label, status, links

    func testPersonSpaceAndLabelChangesUndo() throws {
        let (spaces, _, undo) = spacesWithPromises()
        let person = SpacesPreview.robin
        spaces.setSpace(SpacesPreview.cabin, forPerson: person)
        XCTAssertEqual(undo.toast?.message, "Robin Montgomery moved to Cabin Build")
        undo.undoToast()
        XCTAssertEqual(spaces.personSpaces[person], SpacesPreview.product)
        spaces.removePerson(person, from: SpacesPreview.product)
        XCTAssertEqual(undo.toast?.message, "Robin Montgomery removed from Mobile App")
        undo.undoManager.undo()
        XCTAssertEqual(spaces.personSpaces[person], SpacesPreview.product)

        let people = SpacesPreview.peopleModel()
        people.undo = undo
        let label = UUID()
        people.setLabel(label, for: person)
        XCTAssertEqual(people.store.person(id: person)?.labelID, label)
        XCTAssertEqual(undo.toast?.message, "Label changed")
        undo.undoToast()
        XCTAssertNil(people.store.person(id: person)?.labelID)
    }

    func testPromiseStatusAndLinkRemovalUndo() throws {
        let id = UUID()
        let store = InMemoryPromisesStore(promises: [Promise(id: id, title: "T", direction: .owe, personName: "Alex", createdAt: PromisesPreview.now)])
        let promises = PromisesModel(store: store, timeZone: .gmt, now: { PromisesPreview.now })
        let undo = MeetUndo(manager: undoManager()); undo.lifetime = nil
        promises.undo = undo
        let before = try XCTUnwrap(store.promise(id: id)?.status)
        promises.setStatus(.done, for: id)
        XCTAssertEqual(undo.toast?.message, "Status set to " + PromiseStatus.done.name)
        undo.undoToast()
        XCTAssertEqual(store.promise(id: id)?.status, before)

        try promises.addLink(url: "https://example.test/doc", title: "Doc", to: id)
        let link = try XCTUnwrap(store.links(promiseID: id).first)
        promises.removeLink(link)
        XCTAssertTrue(store.links(promiseID: id).isEmpty)
        undo.undoToast()
        XCTAssertEqual(store.links(promiseID: id).map(\.url), [link.url])
        XCTAssertEqual(store.links(promiseID: id).first?.title, "Doc")
    }

    func testMeetingLinkDeleteUndoesRedoesAcrossPagesAndHandlesDuplicatesAndErrors() async throws {
        let db = try MeetDatabase(url: nil), now = Date(timeIntervalSince1970: 1_800_000_000)
        let noteA = try XCTUnwrap(db.save(recording: PlaudRecording(id: "link-a", name: "A", start: now, duration: 60), transcript: "A"))
        let noteB = try XCTUnwrap(db.save(recording: PlaudRecording(id: "link-b", name: "B", start: now.addingTimeInterval(60), duration: 60), transcript: "B"))
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now.addingTimeInterval(-86400)), timeZone: .gmt, now: { now })
        model.undo.manager = undoManager(); model.undo.lifetime = nil; model.selectedID = noteA.id
        let first = try await db.addLink(meeting: noteA.id.uuidString, url: "https://example.test/1", title: "One").link
        let middle = try await db.addLink(meeting: noteA.id.uuidString, url: "https://example.test/2", title: "Two").link
        let last = try await db.addLink(meeting: noteA.id.uuidString, url: "https://example.test/3", title: "Three").link

        try await model.deleteLink(id: middle.id)
        XCTAssertEqual(try db.links(for: noteA.id), [first, last])
        XCTAssertEqual(model.undo.toast?.message, "Link removed")
        XCTAssertEqual(model.undo.undoManager.undoActionName, "Remove Link")
        // Undo restores the exact row and order even while another meeting is open; Redo deletes again.
        model.selectedID = noteB.id
        model.undo.undoToast()
        XCTAssertEqual(try db.links(for: noteA.id), [first, middle, last])
        XCTAssertNil(model.undo.toast)
        model.undo.undoManager.redo()
        XCTAssertEqual(try db.links(for: noteA.id), [first, last])
        XCTAssertNil(model.undo.toast)
        model.undo.undoManager.undo()
        XCTAssertEqual(try db.links(for: noteA.id), [first, middle, last])
        // Re-adding the same URL prevents Undo from creating a duplicate; MCP delete and DB error show no toast.
        try await model.deleteLink(id: middle.id)
        try await model.saveLink(cardID: noteA.id, id: nil, url: middle.url, title: "Replacement")
        model.undo.undoManager.undo()
        XCTAssertEqual(try db.links(for: noteA.id).map(\.title), ["One", "Three", "Replacement"])
        model.undo.dismiss()
        try await db.deleteLink(id: first.id)
        XCTAssertNil(model.undo.toast)
        do { try await model.deleteLink(id: UUID()); XCTFail("Missing link must throw") } catch {}
        XCTAssertNil(model.undo.toast)
    }

    func testMeetingLinkDeleteUndoFollowsRecordingAndContractCases() async throws {
        enum Target { case meeting, firstRecording, duplicateOnFirst }
        let cases: [(String, Int, Bool, Bool, Target)] = [
            ("noRecording", 0, false, false, .meeting), ("singleRecording", 1, false, false, .firstRecording),
            ("meetingKeptNotesPage", 1, true, false, .meeting), ("multipleRecordings", 2, false, false, .firstRecording),
            ("duplicateOnTarget", 1, false, true, .duplicateOnFirst),
        ]
        for (name, recordings, keepNotes, duplicateURL, target) in cases {
            let db = try MeetDatabase(url: nil), now = Date(timeIntervalSince1970: 1_800_000_000)
            let meeting = MeetMeeting(event: meetingEvent("link-undo-\(name)", now)), meetingID = try db.openMeeting(meeting)
            let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now.addingTimeInterval(-86400)), timeZone: .gmt, now: { now })
            model.undo.manager = undoManager(); model.undo.lifetime = nil; model.selectedID = meetingID
            let first = try await db.addLink(meeting: meetingID.uuidString, url: "https://example.test/1", title: "One").link
            let second = try await db.addLink(meeting: meetingID.uuidString, url: "https://example.test/2", title: "Two").link
            try await model.deleteLink(id: first.id)
            var notes: [UUID] = []
            for i in 0..<recordings {
                let rec = UUID()
                try await db.beginRecording(rec, for: meeting, at: now.addingTimeInterval(Double(i * 60)))
                try await db.attachRecording(rec); notes.append(RecordingNote.id(rec))
            }
            if keepNotes { try db.notesModel.setBody("Calendar notes", for: meetingID) }
            let replacement = duplicateURL ? try await db.addLink(meeting: try XCTUnwrap(notes.first).uuidString, url: first.url, title: "Current").link : nil
            func moved(_ link: NoteLink, to card: UUID) -> NoteLink {
                NoteLink(id: link.id, cardID: card, url: link.url, urlKey: link.urlKey, title: link.title, createdAt: link.createdAt)
            }
            model.undo.undoManager.undo()
            switch target {
            case .meeting:
                let expected = recordings == 0 ? [first, second] : [first]
                XCTAssertEqual(try db.links(for: meetingID), expected, name)
                model.undo.undoManager.redo(); XCTAssertEqual(try db.links(for: meetingID), recordings == 0 ? [second] : [], name)
                model.undo.undoManager.undo(); XCTAssertEqual(try db.links(for: meetingID), expected, name)
            case .firstRecording:
                let firstNote = try XCTUnwrap(notes.first), m1 = moved(first, to: firstNote), m2 = moved(second, to: firstNote)
                XCTAssertEqual(try db.links(for: firstNote), [m1, m2], name); XCTAssertTrue(try db.links(for: meetingID).isEmpty, name)
                for extra in notes.dropFirst() { XCTAssertTrue(try db.links(for: extra).isEmpty, name) }
                model.undo.undoManager.redo(); XCTAssertEqual(try db.links(for: firstNote), [m2], name)
                model.undo.undoManager.undo(); XCTAssertEqual(try db.links(for: firstNote), [m1, m2], name)
            case .duplicateOnFirst:
                let firstNote = try XCTUnwrap(notes.first)
                XCTAssertEqual(try db.links(for: firstNote), [moved(second, to: firstNote), try XCTUnwrap(replacement)], name)
                XCTAssertTrue(try db.links(for: meetingID).isEmpty, name)
            }
        }
    }

    // MARK: Deletes

    func testDeletingASpaceUndoesWithItsCardsPeopleCalendarsAndSuggestions() throws {
        let (spaces, _, undo) = spacesWithPromises()
        let before = (cards: spaces.cardSpaces, people: spaces.personSpaces, calendars: spaces.calendarSpaces, proposals: spaces.proposals,
                      order: spaces.spaces.map(\.id))
        spaces.open(SpacesPreview.platform)
        spaces.delete(SpacesPreview.platform)
        XCTAssertNil(spaces.space(SpacesPreview.platform))
        XCTAssertTrue(spaces.showsInbox)
        XCTAssertEqual(undo.toast?.message, "Deleted “Platform”")
        undo.undoToast()
        XCTAssertEqual(spaces.spaces.map(\.id), before.order)
        XCTAssertEqual(spaces.cardSpaces, before.cards)
        XCTAssertEqual(spaces.personSpaces, before.people)
        XCTAssertEqual(spaces.calendarSpaces, before.calendars)
        XCTAssertEqual(spaces.proposals, before.proposals)
        XCTAssertEqual(spaces.selectedSpaceID, SpacesPreview.platform, "the page it was deleted from opens again")
        undo.undoManager.redo()
        XCTAssertNil(spaces.space(SpacesPreview.platform))
    }

    func testDatabaseRestoresASpaceWithTheSameRows() async throws {
        let db = try MeetDatabase(url: nil)
        let space = try db.createSpace(name: "Temp", context: "notes", resources: [SpaceResourceInput(url: "example.test/team", title: "Team")])
        try db.setCalendarSpace(space.id, calendarID: "a")
        let person = try db.savePerson(email: "member@example.test").person
        try db.setPersonSpace(space.id, person: person.id)
        let tables = ["spaces", "spaceResources", "calendarSpaces", "personSpaces"]
        func snapshot() throws -> [String: [Row]] {
            try db.writer.read { (db: Database) in
                try Dictionary(uniqueKeysWithValues: tables.map { table in
                    (table, try Row.fetchAll(db, sql: "SELECT * FROM \(table) WHERE \(table == "spaces" ? "id" : "spaceID") = ?", arguments: [space.id.uuidString]))
                })
            }
        }
        let before = try snapshot()
        let restore = try db.deleteSpaceRestorably(space.id)
        XCTAssertNil(try db.space(space.id))
        try restore()
        XCTAssertEqual(try snapshot(), before, "same ids, same values")
        XCTAssertThrowsError(try restore(), "a second restore finds the space taken")
    }

    func testDeletingACommentWithRepliesUndoesWithTheSameIds() throws {
        let clock = PromisesPreview.now
        let id = UUID()
        let store = InMemoryPromisesStore(promises: [Promise(id: id, title: "T", direction: .owe, personName: "Alex", createdAt: clock)])
        let promises = PromisesModel(store: store, timeZone: .gmt, now: { clock })
        let undo = MeetUndo(manager: undoManager()); undo.lifetime = nil
        promises.undo = undo
        let promise = try XCTUnwrap(store.promise(id: id))
        XCTAssertTrue(promises.addComment("First", to: id))
        let first = try XCTUnwrap(promises.threads(promise).first?.comment)
        XCTAssertTrue(promises.addComment("Reply", to: id, replyTo: first.id))
        let threads = promises.threads(promise)
        promises.deleteComment(first)
        XCTAssertTrue(promises.threads(promise).isEmpty, "deleted at once, Undo is in the toast")
        XCTAssertEqual(undo.toast?.message, "Comment deleted")
        undo.undoToast()
        XCTAssertEqual(promises.threads(promise), threads)
    }

    func testDatabaseRestoresACommentAndItsReplies() throws {
        let db = try MeetDatabase(url: nil)
        let promise = try db.createPromise(PromiseDraft(title: "Send deck", direction: .owe, personName: "Member")).promise
        let first = try db.addPromiseComment(promise.id, body: "First")
        let reply = try db.addPromiseComment(promise.id, body: "Reply", replyTo: first.id)
        let restore = try db.deletePromiseCommentRestorably(first.id)
        XCTAssertTrue(try db.promiseComments(promise.id).isEmpty)
        try restore()
        XCTAssertEqual(try db.promiseComments(promise.id).map(\.id), [first.id, reply.id])
    }

    func testDatabaseRestoresACardRowAndProposal() async throws {
        let db = try MeetDatabase(url: nil)
        let card = try XCTUnwrap(db.save(recording: PlaudRecording(id: "rec", name: "rec", start: Date(timeIntervalSince1970: 1_800_000_000), duration: 600),
                                         transcript: "text")).id
        let space = try db.createSpace(name: "Temp")
        let proposal = try db.proposeSpace(space.id, forCard: card, reason: "Looks like Temp", agent: "Agent")
        try db.assignSpace(space.id, toCard: card, by: .owner)
        XCTAssertNotNil(try db.cardSpace(card))
        try db.restoreCardSpace(card, row: nil, proposal: proposal)
        XCTAssertNil(try db.cardSpace(card))
        let proposals = try await db.writer.read { try Row.fetchAll($0, sql: "SELECT cardID, reason FROM cardSpaceProposals") }
        XCTAssertEqual(proposals.map { $0["reason"] as String }, ["Looks like Temp"])
    }

    // MARK: Toast

    func testToastStaysWhileThePointerIsOnItAndLeavesAfterwards() async throws {
        let undo = MeetUndo(manager: undoManager())
        undo.lifetime = .milliseconds(40)
        undo.record("Moved to Personal", name: "Move to Space") {}
        undo.hold(true)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertNotNil(undo.toast, "a held toast does not expire")
        undo.hold(false)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(undo.toast, "released, it leaves after a fresh lifetime")
    }

    func testToastUndoesOnlyItsOwnActionAndExpires() async throws {
        let manager = undoManager()
        let undo = MeetUndo(manager: manager)
        undo.lifetime = .milliseconds(30)
        var undone = 0
        var foreignUndone = 0
        undo.record("Done", name: "Do") { undone += 1 }
        XCTAssertEqual(undo.toast?.message, "Done")
        // Something else is now on top: the toast hides immediately and does not revert it.
        manager.beginUndoGrouping(); manager.registerUndo(withTarget: self) { _ in foreignUndone += 1 }; manager.setActionName("Typing"); manager.endUndoGrouping()
        XCTAssertNil(undo.toast)
        undo.undoToast()
        XCTAssertEqual(undone, 0)
        XCTAssertEqual(foreignUndone, 0)
        XCTAssertNil(undo.toast)
        undo.record("Again", name: "Do") { undone += 1 }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(undo.toast, "the toast leaves after its lifetime")
        manager.undo()
        XCTAssertEqual(undone, 1, "⌘Z still works after the toast left")
    }

    func testToastStaysHeldWhenReplacedUnderPointerAndLeavesAfterRelease() async throws {
        let undo = MeetUndo(manager: undoManager())
        undo.lifetime = .milliseconds(40)
        undo.record("First", name: "First") {}
        undo.hold(true)
        undo.record("Second", name: "Second") {}
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(undo.toast?.message, "Second", "a replacement under the pointer stays held")
        undo.hold(false)
        for _ in 0..<1000 where undo.toast != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(undo.toast, "leaving the pointer expires the replacement")
    }

    private final class KeyWindow: NSWindow { override var isKeyWindow: Bool { true } }

    private func snapshot(_ window: NSWindow, _ host: NSView, after duration: TimeInterval) throws -> (bitmap: NSBitmapImageRep, minX: Int, maxX: Int, count: Int) {
        let end = Date().addingTimeInterval(duration)
        repeat {
            window.layoutIfNeeded(); host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        } while Date() < end
        let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let bg = try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
        var count = 0, minX = Int.max, maxX = Int.min
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if abs(c.redComponent - bg.redComponent) + abs(c.greenComponent - bg.greenComponent) + abs(c.blueComponent - bg.blueComponent) > 0.06 {
                    count += 1; minX = min(minX, x); maxX = max(maxX, x)
                }
            }
        }
        return (bitmap, minX, maxX, count)
    }

    func testToastSwapsInPlaceReplacesLeavingAndFitsWidthInBothThemes() throws {
        MeetTextRendering.configure(); _ = NSApplication.shared
        let long = "Moved “Quarterly Architecture Review and Planning Notes” to Platform"
        for scheme in [ColorScheme.light, .dark] {
            let undo = MeetUndo(manager: undoManager()); undo.lifetime = nil
            let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            let root = AnyView(MeetUndoToast(undo: undo).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .background(MeetColor.bgWindow.color).environment(\.colorScheme, scheme))
            let host = NSHostingView(rootView: root)
            host.appearance = appearance; host.frame = NSRect(x: 0, y: 0, width: 640, height: 140)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.appearance = appearance; window.contentView = host; window.orderFront(nil)
            defer { MeetUITestHelpers.tearDownWindow(window) }

            // 1. Replace while shown: mid-swap matches the single settled card (no second card).
            undo.record("Very wide first toast message here", name: "First") {}
            XCTAssertGreaterThan(try snapshot(window, host, after: 0.45).count, 100)
            undo.record("Link removed", name: "Remove Link") {}
            let midSwap = try snapshot(window, host, after: 0.06)
            let short = try snapshot(window, host, after: 0.45)
            XCTAssertEqual(midSwap.bitmap.tiffRepresentation, short.bitmap.tiffRepresentation, "replacing toast swaps in place (\(scheme))")
            let shortWidth = CGFloat(short.maxX - short.minX + 1)
            XCTAssertTrue(shortWidth > 120 && shortWidth < 320, "short toast fits content (\(scheme)): \(shortWidth)")
            XCTAssertEqual(CGFloat(short.minX + short.maxX) / 2, host.bounds.midX, accuracy: 3)

            // 2. Arriving while a wider toast is mid-exit replaces it without two cards on screen.
            undo.record("Very wide leaving toast message here", name: "Leave") {}
            _ = try snapshot(window, host, after: 0.45)
            undo.dismiss(); _ = try snapshot(window, host, after: 0.05)
            undo.record("Link removed", name: "Arrive") {}
            let midExit = try snapshot(window, host, after: 0.05)
            XCTAssertGreaterThan(midExit.count, 50)
            XCTAssertLessThanOrEqual(midExit.maxX - midExit.minX, (short.maxX - short.minX) + 8, "no departing wide card (\(scheme))")

            // 3. Long message caps at 420 pt, truncates in the middle, and keeps buttons visible.
            undo.record(long, name: "Move to Space") {}
            let capped = try snapshot(window, host, after: 0.45)
            let cappedWidth = CGFloat(capped.maxX - capped.minX + 1)
            XCTAssertTrue(cappedWidth > shortWidth + 60 && cappedWidth <= MeetUndoToastMetrics.maxWidth + 4, "\(scheme): \(cappedWidth)")
            let rendered = try renderedScreenText(MeetUndoToastCard(message: long).frame(width: 640).environment(\.colorScheme, scheme))
            for expected in ["Moved", "Platform", "Undo", "⌘Z"] { XCTAssertTrue(rendered.contains(expected), rendered) }
            XCTAssertFalse(rendered.contains("Architecture"), "long text truncates in the middle: \(rendered)")
        }
    }

    func testToastSurvivesEventGroupedCloseAndNotesTypingButHidesOnWindowUndo() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil), notes = db.notesModel, id = UUID(), owner = UUID()
        try notes.setBody("", for: id); try notes.mountPage(owner: owner, id: id)
        let page = try XCTUnwrap(notes.page)
        let host = NSHostingView(rootView: NotesEditor(model: notes, owner: owner, id: page.id, document: page.document, text: try XCTUnwrap(page.editorText)))
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { try? notes.closeEditor(); window.close() }
        var editor: NSTextView?
        for _ in 0..<15 {
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10))
            if notes.cardID == id, let found = MeetUITestHelpers.findSubview(of: NSTextView.self, in: host),
               found.delegate is NativeTextViewCoordinator { editor = found; break }
        }
        let textView = try XCTUnwrap(editor), windowUndo = try XCTUnwrap(window.undoManager)
        XCTAssertTrue(windowUndo.groupsByEvent)
        let undo = MeetUndo(manager: windowUndo); undo.lifetime = nil
        var undone = 0, foreignUndone = 0
        undo.record("Link removed", name: "Remove Link") { undone += 1 }
        MeetUITestHelpers.drain(0.05)
        XCTAssertEqual(windowUndo.groupingLevel, 0); XCTAssertEqual(undo.toast?.message, "Link removed")
        XCTAssertTrue(window.makeFirstResponder(textView))
        textView.insertText("Meeting note", replacementRange: NSRange(location: 0, length: 0))
        textView.breakUndoCoalescing(); MeetUITestHelpers.drain(0.05)
        XCTAssertTrue(textView.undoManager !== windowUndo); XCTAssertEqual(undo.toast?.message, "Link removed")
        undo.undoToast()
        XCTAssertEqual(undone, 1); XCTAssertNil(undo.toast); XCTAssertEqual(textView.string, "Meeting note")
        undo.record("Status set to Done", name: "Change Status") { undone += 1 }
        MeetUITestHelpers.drain(0.05)
        windowUndo.registerUndo(withTarget: self) { _ in foreignUndone += 1 }; windowUndo.setActionName("Typing")
        XCTAssertNil(undo.toast); undo.undoToast()
        XCTAssertEqual(undone, 1); XCTAssertEqual(foreignUndone, 0)
    }

    // MARK: Edit menu

    func testRenameAndCopyTranscriptAreMenuCommandsOfTheMeetingPageOnly() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let db = try MeetDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "menu", name: "menu", start: now.addingTimeInterval(-3600), duration: 600),
                                         transcript: "text")).id
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now.addingTimeInterval(-30 * 86400)),
                              timeZone: .gmt, now: { now })
        model.refreshFeed(now: now, timeZone: .gmt)
        XCTAssertFalse(model.meetingPageCommandsEnabled, "no meeting page, no Rename Meeting")
        model.selectedID = note
        XCTAssertTrue(model.meetingPageCommandsEnabled)
        model.openSearch()
        XCTAssertFalse(model.meetingPageCommandsEnabled, "Search covers the page")
    }

    // MARK: Spoken labels

    func testFeedRowSpokenLabelHasNoStraySpaces() {
        XCTAssertEqual(MeetNoteRow.spokenLabel(title: "Weekly sync / Platform ", space: "Platform", time: "15:00 – 16:00"),
                       "Weekly sync / Platform, Platform, 15:00 – 16:00")
        XCTAssertEqual(MeetNoteRow.spokenLabel(title: "Call", detail: " ", space: nil, time: "10:00"), "Call, 10:00")
    }
}
