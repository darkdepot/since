import XCTest
import GRDB
import PDFKit
import SwiftUI
@testable import MeetKit

/// Owner profile (Settings › Profile): run-time default name,
/// storage, the owner's name in promises and «You» avatars, get_profile, renders.
/// Every name and address here is made up: the app carries no personal data.
@MainActor final class OwnerProfileTests: XCTestCase {
    private func event(_ id: String, ownerName: String, owner: String = "owner@example.com") -> CalendarEvent {
        CalendarEvent(calendarItemExternalID: id, calendarID: "work", title: "Sync", start: calendarDate("2026-11-20T10:00:00Z"),
                      end: calendarDate("2026-11-20T11:00:00Z"), ownerEmails: [owner], ownerName: ownerName)
    }

    // MARK: Default name

    func testDefaultNamePrefersContactsThenCalendarThenAccount() {
        XCTAssertTrue(OwnerNameDefault.resolve(contacts: "Nora Quill", calendar: "N. Quill", account: "Office") == ("Nora Quill", .contacts))
        XCTAssertTrue(OwnerNameDefault.resolve(contacts: nil, calendar: "Nora Quill", account: "Office") == ("Nora Quill", .calendar))
        XCTAssertTrue(OwnerNameDefault.resolve(contacts: "  ", calendar: "nora@example.com", account: "Office") == ("Office", .account))
        XCTAssertEqual(OwnerNameDefault.calendarName([]), nil)
        // EventKit repeats the address when there is no name: addresses never count.
        XCTAssertEqual(OwnerNameDefault.calendarName([event("1", ownerName: "nora@example.com"), event("2", ownerName: "")]), nil)
        XCTAssertEqual(OwnerNameDefault.calendarName([event("1", ownerName: "Nora Quill"), event("2", ownerName: "Nora Q."),
                                                      event("3", ownerName: "Nora Quill")]), "Nora Quill")
        XCTAssertTrue(OwnerNameSource.account < .calendar && OwnerNameSource.calendar < .contacts && OwnerNameSource.contacts < .owner)
    }

    func testAccountNameIsReplacedByTheCalendarNameAndOwnerEditsStay() throws {
        let db = try MeetDatabase(url: nil)
        let profile = OwnerProfileModel(contactsName: { nil }, accountName: { "Office" })
        profile.attachDatabase(db)
        XCTAssertEqual(profile.profile.name, "Office")
        let promises = PromisesModel(store: InMemoryPromisesStore(), timeZone: .gmt)
        promises.profile = profile
        XCTAssertEqual(promises.ownerName, "Office")

        profile.offerCalendar([event("1", ownerName: "Nora Quill")])
        XCTAssertEqual(profile.profile.name, "Nora Quill")
        XCTAssertEqual(promises.ownerName, "Nora Quill", "promises no longer show the Mac account name")
        XCTAssertEqual(promises.ownerInitials, "NQ")
        XCTAssertEqual(MeetAvatarTone.speaker("Nora Quill"), .self, "own transcript lines use the profile name")
        XCTAssertNotEqual(MeetAvatarTone.speaker("Office"), .self)

        profile.setName("  Nora Q.  ")
        XCTAssertEqual(profile.profile.name, "Nora Q.")
        profile.setName("   ")
        XCTAssertEqual(profile.profile.name, "Nora Q.", "an empty edit keeps the name")
        profile.offerCalendar([event("2", ownerName: "Someone Else")])
        XCTAssertEqual(profile.profile.name, "Nora Q.", "the owner's edit is never replaced")

        // A second launch keeps the stored name and does not ask again.
        let next = OwnerProfileModel(contactsName: { "Contact Card" }, accountName: { "Office" })
        next.attachDatabase(db)
        XCTAssertEqual(next.profile.name, "Nora Q.")
        MeetOwner.setName("")
    }

    func testContactsNameWinsOverTheCalendarAtFirstLaunch() async throws {
        let db = try MeetDatabase(url: nil)
        let profile = OwnerProfileModel(contactsName: { "Nora Quill" }, accountName: { "Office" })
        profile.attachDatabase(db)
        await profile.contactsLookup?.value
        XCTAssertEqual(profile.profile.name, "Nora Quill")
        profile.offerCalendar([event("1", ownerName: "N. Quill")])
        XCTAssertEqual(profile.profile.name, "Nora Quill")
        MeetOwner.setName("")
    }

    func testPhotoAndEmailsComeFromTheDatabase() async throws {
        let db = try MeetDatabase(url: nil)
        try await db.writer.write { db in
            for email in ["b@example.com", "a@example.org"] { try db.execute(sql: "INSERT INTO ownerEmails(email) VALUES (?)", arguments: [email]) }
        }
        let profile = OwnerProfileModel(contactsName: { nil }, accountName: { "Nora Quill" })
        profile.attachDatabase(db)
        XCTAssertEqual(profile.profile.emails, ["a@example.org", "b@example.com"])
        XCTAssertFalse(profile.hasPhoto); XCTAssertNil(profile.image)
        profile.setPhoto(try Self.png())
        for _ in 0..<100 where !profile.hasPhoto { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(profile.hasPhoto); XCTAssertNotNil(profile.image)
        XCTAssertEqual(try db.ownerProfile().photo.map { Array($0.prefix(2)) }, [0xFF, 0xD8], "stored as a shrunk JPEG")
        profile.setPhoto(nil)
        XCTAssertFalse(profile.hasPhoto); XCTAssertNil(profile.image)
        MeetOwner.setName("")
    }

    func testMigrationIsForwardAndHoldsOneRow() throws {
        XCTAssertTrue(MeetDatabase.migrator.migrations.contains("v18-owner-profile"))
        let db = try MeetDatabase(url: nil)
        XCTAssertEqual(try db.ownerProfile(), OwnerProfile())
        try db.setOwnerName("Nora Quill")
        try db.setOwnerPhoto(nil)
        XCTAssertThrowsError(try db.writer.write { try $0.execute(sql: "INSERT INTO ownerProfile (id, updatedAt) VALUES (2, '')") })
        XCTAssertEqual(try db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM ownerProfile") }, 1)
    }

    // MARK: MCP

    func testGetProfileIsReadOnlyAndNamesTheOwner() throws {
        let db = try MeetDatabase(url: nil)
        let server = MeetMCPServer(database: db, now: Date.init, timeZone: .gmt,
                                   socketDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("gp-" + UUID().uuidString.prefix(8)))
        var result = try server.call("get_profile", [:])
        XCTAssertNil(result["name"]); XCTAssertEqual(result["emails"] as? [String], []); XCTAssertEqual(result["hasPhoto"] as? Bool, false)
        try db.setOwnerName("Nora Quill")
        try db.writer.write { try $0.execute(sql: "INSERT INTO ownerEmails(email) VALUES ('nora@example.com')") }
        result = try server.call("get_profile", [:])
        XCTAssertEqual(result["name"] as? String, "Nora Quill")
        XCTAssertEqual(result["emails"] as? [String], ["nora@example.com"])
        XCTAssertThrowsError(try server.call("get_profile", ["name": "Other"]))
        let tool = try XCTUnwrap(MeetMCPServer.tools.first { $0["name"] as? String == "get_profile" })
        XCTAssertEqual((tool["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, true)
        XCTAssertFalse(MeetMCPServer.tools.contains { ($0["name"] as? String)?.contains("save_profile") == true })
        XCTAssertTrue(MeetMCPServer.instructions.contains("get_profile"))
        XCTAssertLessThanOrEqual(MeetMCPServer.instructions.unicodeScalars.count, 4096 - 300)
    }

    // MARK: Screen

    func testSettingsProfileRendersInBothThemes() throws {
        let profile = OwnerProfileModel(profile: OwnerProfile(name: "Nora Quill", emails: ["nora@example.com", "nora@example.org"]),
                                        contactsName: { nil }, accountName: { "" })
        XCTAssertEqual(MeetSettingsSection.allCases.first, .profile)
        XCTAssertEqual(MeetSettingsSection.profile.lucide, "user")
        let text = try renderedText(ProfileScreen(profile: profile).frame(width: 700))
        for expected in ["Profile", "Photo", "Shown next to your promises, comments and meetings", "Change photo", "Name",
                         "How Since and your agent call you", "Nora Quill", "Emails",
                         "From your calendar accounts. Since uses them to recognise you", "nora@example.com", "nora@example.org"] {
            XCTAssertTrue(text.contains(expected), "Missing \(expected): \(text)")
        }
        let empty = try renderedText(ProfileScreen(profile: OwnerProfileModel(contactsName: { nil }, accountName: { "" })).frame(width: 700))
        XCTAssertTrue(empty.contains("Add your name") && empty.contains("None yet"), empty)

        // Wonder 6p: 700 pt pane, card rows 20 pt in, avatar 48, button 36 at the right edge.
        MeetTextRendering.configure()
        for scheme in [ColorScheme.light, .dark] {
            let root = ProfileScreen(profile: profile).frame(width: 700, alignment: .topLeading)
                .environment(\.meetNativeControls, false).environment(\.meetMeasureToolbarGlyphs, true).environment(\.colorScheme, scheme)
            var frames: [String: CGRect] = [:]
            let probe = root.overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    Color.clear.onAppear { for (key, anchor) in anchors { frames[key] = proxy[anchor] } }
                }
            }.frame(width: 700, height: 420, alignment: .topLeading).background(MeetColor.bgMain.color)
            let host = NSHostingView(rootView: probe)
            host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            host.frame = NSRect(x: 0, y: 0, width: 700, height: 420)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let avatar = try XCTUnwrap(frames["profile-avatar"]), button = try XCTUnwrap(frames["profile-change-photo"])
            XCTAssertEqual(avatar.size, CGSize(width: 48, height: 48))
            XCTAssertEqual(avatar.minX, 20, accuracy: 0.5)
            XCTAssertEqual(button.height, 36, accuracy: 0.5)
            XCTAssertEqual(button.maxX, 680, accuracy: 0.5)
            XCTAssertEqual(try XCTUnwrap(frames["profile-name"]).maxX, 680, accuracy: 0.5)
            XCTAssertEqual(try XCTUnwrap(frames["profile-emails"]).maxX, 680, accuracy: 0.5)
            // avatar/self: dark circle with a light initial in light, inverted in dark.
            let centre = try XCTUnwrap(bitmap.colorAt(x: Int(avatar.minX + 6), y: Int(avatar.midY))?.usingColorSpace(.sRGB))
            XCTAssertEqual(centre.brightnessComponent, scheme == .dark ? 1 : 0.1, accuracy: 0.12, "\(scheme)")
            if ProcessInfo.processInfo.environment["MEET_CAPTURE_SCREENSHOTS"] == "1", let directory = ProcessInfo.processInfo.environment["MEET_PROFILE_RENDER_DIR"] {
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: directory).appendingPathComponent("settings-profile-\(scheme == .dark ? "dark" : "light").png"))
            }
        }
    }

    func testSelfAvatarsShowTheProfilePhoto() throws {
        let profile = OwnerProfileModel(profile: OwnerProfile(name: "Nora Quill", photo: try PersonPhoto.jpeg(Self.png(color: .systemRed))),
                                        contactsName: { nil }, accountName: { "" })
        XCTAssertNotNil(profile.image)
        for view in [AnyView(MeetPromiseSelfAvatar(initials: "NQ", size: 40)), AnyView(MeetAvatar(initials: "NQ", tone: .self, size: 40))] {
            let host = NSHostingView(rootView: view.environment(\.meetOwner, profile).frame(width: 40, height: 40))
            host.frame = NSRect(x: 0, y: 0, width: 40, height: 40); host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let centre = try XCTUnwrap(bitmap.colorAt(x: 20, y: 20)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(centre.redComponent, 0.7); XCTAssertLessThan(centre.greenComponent, 0.4)
        }
        // A promise comment by the owner: the 20 pt «You» avatar at the header's start.
        let header = MeetPromiseCommentHeader(author: "You", isAgent: false, ownerInitials: "NQ", time: "now", exactTime: "", edited: false, menu: [])
        let host = NSHostingView(rootView: header.environment(\.meetOwner, profile).environment(\.meetNativeControls, false)
            .frame(width: 300, height: 20, alignment: .leading))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 20); host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let avatar = try XCTUnwrap(bitmap.colorAt(x: 10, y: 10)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(avatar.redComponent, 0.7); XCTAssertLessThan(avatar.greenComponent, 0.4)
    }

    private static func png(color: NSColor = .systemBlue) throws -> Data {
        let image = NSImage(size: NSSize(width: 600, height: 400), flipped: false) { rect in color.setFill(); rect.fill(); return true }
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        return try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
    }
    private func renderedText<V: View>(_ view: V) throws -> String {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view.environment(\.meetNativeControls, false)).render { size, render in
            var bounds = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
            context.beginPDFPage(nil); render(context); context.endPDFPage(); context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data)?.string)
    }
}
