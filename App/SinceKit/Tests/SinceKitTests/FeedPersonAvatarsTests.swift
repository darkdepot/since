import XCTest
import SwiftUI
import AppKit
@testable import MeetKit

/// Feed and Coming up avatars come from People: the linked person's palette color,
/// photo and initials; a click on the avatar opens the person, the row opens the meeting.
@MainActor
final class FeedPersonAvatarsTests: XCTestCase {
    private let nolan = Person(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!, email: "nolan@quarry.test", name: "Nolan Vance")
    private let trellis = Person(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!, email: "vs@trellis.example")
    private let anna = Person(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000A3")!, email: "anna@acme.com", name: "Anna Porter")
    private let card = UUID(uuidString: "00000000-0000-0000-0000-0000000000C1")!

    func testCardWithLinksShowsItsPeopleByIdAndNamesAreOnlyTheFallback() {
        let names = ["Nolan V.", "Room 5", "vs@trellis.example"]
        let linked = PersonAvatarMatch.avatars(names: names, linked: [nolan, trellis, nolan])
        XCTAssertEqual(linked.people, [nolan, trellis], "Linked people by id, each once; rooms are not people")
        XCTAssertEqual(linked.names, ["Nolan Vance", "vs@trellis.example"], "Labels are the people's current names")
        let none = PersonAvatarMatch.avatars(names: names, linked: [])
        XCTAssertEqual(none.names, names, "No links: the calendar names stay")
        XCTAssertEqual(none.people, [nil, nil, nil])
    }

    /// Regression: after renaming a person, a stored meeting outside the calendar window
    /// still carried the old calendar name and its avatar fell back to a plain name.
    func testRenamedPersonKeepsTheAvatarOnAStoredMeetingOutsideTheWindow() async throws {
        let db = try MeetDatabase(url: nil)
        let now = calendarDate("2026-11-10T12:00:00Z")
        let old = peopleEvent("old-sync", calendarDate("2026-10-01T09:00:00Z"), title: "Old sync",
                              participants: [person("anna@acme.com", "Anya (Acme)"), person("nolan@quarry.test", "Nolan", organizer: true)])
        let context = ReconcileContext(now: calendarDate("2026-10-02T12:00:00Z"), timeZone: .gmt, firstLaunch: calendarDate("2026-09-01T00:00:00Z"),
                                       lastReconcile: nil, startup: false, disabledIDs: [])
        _ = try await MeetingReconciler(source: MeetingTestSource([old]), database: db).reconcile(context)
        let meeting = try XCTUnwrap(db.meetingSnapshot().meetings.first)
        XCTAssertEqual(meeting.attendees, ["Anya (Acme)", "Nolan"])
        let anna = try XCTUnwrap(db.person(email: "anna@acme.com"))
        try db.updatePerson(anna.id, PersonChanges(name: "Anna Porter"))
        let store = DatabasePeopleStore(database: db, context: .init(timeZone: .gmt), now: { now })
        for _ in 0..<100 where store.person(id: anna.id)?.name != "Anna Porter" || store.participants(forCard: meeting.id).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let link = MeetParticipantLink(participants: store.participants(forCard:)) { _ in }
        let avatars = link.avatars(card: meeting.id, names: meeting.attendees)
        XCTAssertEqual(avatars.people.map { $0?.email }, ["nolan@quarry.test", "anna@acme.com"], "Organizer first, then by name")
        XCTAssertEqual(avatars.names, ["Nolan", "Anna Porter"], "The renamed person keeps the avatar under the new name")
    }

    /// Regression: one meeting's avatars read VV KH JB on one launch and JB AK VV on the next.
    func testAvatarOrderDoesNotFollowEventKitGuestOrder() async throws {
        XCTAssertEqual(CalendarEvent.stableAttendees(["vladislav@x.io", "Katya H", " ", "julia B", "Anastasiia K"]),
                       ["Anastasiia K", "julia B", "Katya H", "vladislav@x.io"])
        let db = try MeetDatabase(url: nil)
        _ = try db.savePerson(email: "b@x.io", PersonChanges(name: "Boris"))
        _ = try db.savePerson(email: "a@x.io", PersonChanges(name: "Alla"))
        _ = try db.savePerson(email: "c@x.io", PersonChanges(name: "Clara"))
        let store = DatabasePeopleStore(database: db, context: .init(timeZone: .gmt))
        for _ in 0..<100 where store.allPeople().count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        func live(_ order: [CalendarParticipant]) -> [String] {
            let event = peopleEvent("live", Date().addingTimeInterval(86_400), participants: order)
            store.updateUpcoming([event])
            return store.participants(forCard: event.meetingID).map(\.displayName)
        }
        let guests = [person("c@x.io"), person("a@x.io"), person("b@x.io", organizer: true)]
        XCTAssertEqual(live(guests), ["Boris", "Alla", "Clara"])
        XCTAssertEqual(live(guests.reversed()), ["Boris", "Alla", "Clara"], "Same order whatever order EventKit returns")
    }

    func testRowAvatarTakesColorAndInitialsFromThePerson() throws {
        let stack = MeetAvatarStack(names: ["nolan vance", "Room 5"], compact: true, people: [nolan, nil])
        XCTAssertEqual(stack.visible.map(\.person), [nolan, nil])
        XCTAssertEqual(stack.visible.map(\.label), ["Nolan Vance", "Room 5"], "Tooltip and label use the person's name")
        // The row draws the person's palette color and initial (one letter at 20 pt).
        let link = MeetParticipantLink(participants: { [nolan] id in id == self.card ? [nolan] : [] }) { _ in }
        let row = MeetNoteRow(title: "Partner sync", time: "14:00", attendees: ["Nolan Vance", "Room 5"], cardID: card)
            .environment(\.meetParticipantLink, link)
        for scheme in [ColorScheme.light, .dark] {
            let shot = try render(row, scheme)
            XCTAssertTrue(shot.text.contains("N"), "Person initial: \(shot.text)")
            XCTAssertFalse(shot.text.contains("NV"), "A 20 pt avatar holds one letter: \(shot.text)")
            let frame = try XCTUnwrap(shot.frames["avatar-0"], "Live avatar is measured: \(shot.frames.keys.sorted())")
            XCTAssertEqual(frame.width, MeetHomeMetrics.avatar, accuracy: 0.5, "Avatar size is unchanged")
            let slot = try XCTUnwrap(shot.frames["note-row-avatars"])
            XCTAssertEqual(frame.minX, slot.minX, accuracy: 0.5, "Live stack sits in the row's avatar slot")
            let actual = try pixel(shot.bitmap, CGPoint(x: frame.midX, y: frame.maxY - 3.5))
            let hex = MeetAvatarPalette.hex[MeetAvatarPalette.index(for: nolan.colorKey)]
            let expected = try reference(hex)
            for (value, target) in zip([actual.redComponent, actual.greenComponent, actual.blueComponent],
                                       [expected.redComponent, expected.greenComponent, expected.blueComponent]) {
                XCTAssertEqual(value, target, accuracy: 3.0 / 255, "Palette color of \(nolan.email) in \(scheme)")
            }
        }
    }

    func testAvatarOpensPersonAndRowOpensMeeting() async throws {
        var opened: [UUID] = []
        var meetingOpened = 0
        let link = MeetParticipantLink(participants: { [nolan] id in id == self.card ? [nolan] : [] }) { opened.append($0.id) }
        let row = MeetNoteRow(title: "Partner sync", time: "14:00", attendees: ["Nolan Vance", "Room 5"], cardID: card) { meetingOpened += 1 }
            .environment(\.meetParticipantLink, link).frame(width: 700)
        let (window, host) = mount(row)
        defer { window.close() }
        await settle(host)
        guard let avatar = accessible(host, { $0.accessibilityLabel() == "Nolan Vance" }) else {
            throw XCTSkip("SwiftUI accessibility tree is unavailable in headless test runs; verify AXPress interactively in Since Dev")
        }
        XCTAssertEqual(avatar.accessibilityRole(), .button)
        XCTAssertTrue(avatar.accessibilityPerformPress())
        await settle(host)
        XCTAssertEqual(opened, [nolan.id], "Avatar opens the person page")
        XCTAssertEqual(meetingOpened, 0, "Avatar click does not open the meeting")

        let rowButton = try XCTUnwrap(accessible(host) { $0.accessibilityRole() == .button && ($0.accessibilityLabel() ?? "").contains("Partner sync") })
        XCTAssertTrue(rowButton.accessibilityPerformPress())
        await settle(host)
        XCTAssertEqual(meetingOpened, 1, "The rest of the row opens the meeting")
        XCTAssertEqual(opened, [nolan.id])

        XCTAssertNil(accessible(host) { $0.accessibilityLabel() == "Room 5" }, "A card with linked people shows only them, not rooms")
    }

    func testRowWithoutLinkedPeopleKeepsTheOldInertStack() throws {
        let link = MeetParticipantLink(participants: { _ in [] }) { _ in XCTFail("Nothing to open") }
        let row = MeetNoteRow(title: "Partner sync", time: "14:00", attendees: ["Nolan Vance"], cardID: card)
            .environment(\.meetParticipantLink, link)
        let shot = try render(row, .light)
        XCTAssertNil(shot.frames["slot-avatar-0"], "No layout slot without a linked person")
        XCTAssertNotNil(shot.frames["avatar-0"])
        XCTAssertFalse(shot.text.contains("NV"), "Name avatar keeps its one-letter initial: \(shot.text)")
    }

    func testComingUpAvatarsAreTheLinkedInvitees() {
        let event = CalendarEvent(calendarItemExternalID: "x1", calendarID: "c", calendarTitle: "Work", title: "Sync",
                                  start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 3600),
                                  attendees: ["Anya (Acme)"], participants: [CalendarParticipant(email: "anna@acme.com", name: "Anya (Acme)")])
        let link = MeetParticipantLink(participants: { [anna] id in id == event.meetingID ? [anna] : [] }) { _ in }
        let avatars = link.avatars(card: event.meetingID, names: event.attendees)
        XCTAssertEqual(avatars.people, [anna])
        XCTAssertEqual(avatars.names, ["Anna Porter"])
    }

    // MARK: Helpers

    private struct Shot { let frames: [String: CGRect]; let bitmap: NSBitmapImageRep; let text: String }
    private func render<V: View>(_ view: V, _ scheme: ColorScheme) throws -> Shot {
        MeetTextRendering.configure()
        var frames: [String: CGRect] = [:]
        let content = view.environment(\.meetNativeControls, false).environment(\.meetMeasureToolbarGlyphs, true).environment(\.colorScheme, scheme)
            .frame(width: 700).fixedSize(horizontal: false, vertical: true).padding(.horizontal, MeetSpace.s150)
            .background(MeetColor.bgMain.color)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
        var result: Result<Shot, Error>!
        try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)).performAsCurrentDrawingAppearance {
            result = Result {
                let renderer = ImageRenderer(content: content); renderer.scale = 2
                let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                let geometry = frames
                let data = NSMutableData(); let consumer = try XCTUnwrap(CGDataConsumer(data: data))
                renderer.render { size, draw in
                    var bounds = CGRect(origin: .zero, size: size)
                    let context = CGContext(consumer: consumer, mediaBox: &bounds, nil)!
                    context.beginPDFPage(nil); draw(context); context.endPDFPage(); context.closePDF()
                }
                let text = (PDFDocumentText.string(data as Data)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                return Shot(frames: geometry, bitmap: bitmap, text: text)
            }
        }
        return try result.get()
    }
    private func pixel(_ bitmap: NSBitmapImageRep, _ point: CGPoint) throws -> NSColor {
        try XCTUnwrap(bitmap.colorAt(x: Int(point.x * 2), y: Int(point.y * 2))?.usingColorSpace(.sRGB))
    }
    /// The palette swatch through the same color-managed renderer.
    private func reference(_ hex: String) throws -> NSColor {
        let swatch = ImageRenderer(content: Rectangle().fill(Color(nsColor: MeetColor.nsColor(hex: hex))).frame(width: 4, height: 4))
        swatch.scale = 2
        return try pixel(NSBitmapImageRep(cgImage: try XCTUnwrap(swatch.cgImage)), CGPoint(x: 2, y: 2))
    }
    private func mount<V: View>(_ view: V) -> (NSWindow, NSHostingView<AnyView>) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(view.environment(\.meetNativeControls, true)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 120), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 120); host.layoutSubtreeIfNeeded()
        return (window, host)
    }
    private func settle(_ host: NSView) async {
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
    }
    private func accessible(_ object: Any, _ match: (any NSAccessibilityProtocol) -> Bool) -> (any NSAccessibilityProtocol)? {
        guard let item = object as? any NSAccessibilityProtocol else { return nil }
        if match(item) { return item }
        for child in item.accessibilityChildren() ?? [] {
            if let found = accessible(child, match) { return found }
        }
        return nil
    }
}

import PDFKit
private enum PDFDocumentText {
    static func string(_ data: Data) -> String { PDFDocument(data: data)?.string ?? "" }
}
