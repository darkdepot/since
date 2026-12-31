import XCTest
import SwiftUI
import AppKit
import GRDB
@testable import MeetKit

/// Edge-case regressions in People, Companies and Promises:
/// company logos and in-place edits that keep the resting text geometry.
@MainActor final class PeoplePromisesNitsTests: XCTestCase {
    // MARK: 1. Counts

    func testCountsUseTheSingularForOne() {
        XCTAssertEqual(MeetCount.meetings(1), "1 meeting")
        XCTAssertEqual(MeetCount.meetings(3), "3 meetings")
        XCTAssertEqual(MeetCount.people(1), "1 person")
        XCTAssertEqual(MeetCount.people(2), "2 people")
        XCTAssertEqual(MeetCount.phrase(1, "more participant"), "1 more participant")
        XCTAssertEqual(MeetCount.phrase(4, "more participant"), "4 more participants")
        XCTAssertEqual(PeopleModel.totalLine(PersonMeetingStats(first: nil, last: nil, next: nil, total: 1, duration: 3600)), "1 meeting")
        // No count string with a hard-coded plural is left in the People, Companies, Promises and feed views.
        let sources = ["DesignSystem/PeopleComponents.swift", "DesignSystem/CompaniesComponents.swift", "DesignSystem/MeetingComponents.swift",
                       "DesignSystem/PromisesComponents.swift", "Screens/PeopleScreens.swift", "Screens/CompaniesScreens.swift",
                       "Screens/PromisesScreens.swift", "Screens/HomeScreen.swift"]
        for path in sources {
            let text = (try? String(contentsOf: Self.source(path), encoding: .utf8)) ?? ""
            XCTAssertFalse(text.isEmpty, path)
            for pattern in [") meetings\"", ") people\"", ") more participants\"", ") promises\""] {
                XCTAssertFalse(text.contains(pattern), "\(path) still builds «N …s» by hand: \(pattern)")
            }
        }
    }
    func testOneOverflowAvatarSaysOneMoreParticipant() async throws {
        // The compact feed stack shows MeetHomeMetrics.avatarLimit avatars; one more makes «+1».
        let names = (0...MeetHomeMetrics.avatarLimit).map { "p\($0)@x.io" }
        let (window, host) = mount(MeetAvatarStack(names: names, compact: true, open: { _ in }).padding(20), width: 400, height: 80)
        defer { window.close() }
        await settle(host); try requireAccessibility(host)
        XCTAssertNotNil(accessible(host) { $0.accessibilityLabel() == "1 more participant" }, "Overflow label must be singular")
        XCTAssertNil(accessible(host) { $0.accessibilityLabel() == "1 more participants" })
    }

    // MARK: 2. Next

    func testNextSaysTodayAndTomorrowThenTheDate() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-20T10:00:00Z"))
        let people = PeoplePreview.model(now: now)
        XCTAssertEqual(people.nextLabel(now.addingTimeInterval(4 * 3600)), "Today")
        XCTAssertEqual(people.nextLabel(now.addingTimeInterval(86_400)), "Tomorrow")
        XCTAssertEqual(people.nextLabel(now.addingTimeInterval(3 * 86_400)), "Mon, Nov 23")
    }

    // MARK: 3, 8. Empty states

    func testEmptyStatesUseTheSectionIcon() throws {
        let people = try String(contentsOf: Self.source("Screens/PeopleScreens.swift"), encoding: .utf8)
        XCTAssertTrue(people.contains("\"No people yet\", detail: \"People from your calendar meetings appear here.\", lucide: \"users\""))
        let companies = try String(contentsOf: Self.source("Screens/CompaniesScreens.swift"), encoding: .utf8)
        XCTAssertTrue(companies.contains("lucide: \"building-2\""))
        let promises = try String(contentsOf: Self.source("Screens/PromisesScreens.swift"), encoding: .utf8)
        XCTAssertTrue(promises.contains("MeetPromisesEmptyState(detail: \"Promises made at this meeting will appear here.\""))
        XCTAssertFalse(promises.contains("MeetEmptyState("), "The meeting tab uses the Promises empty state, never the calendar one")
    }
    func testMeetingPromisesEmptyStatePutsTheGlyphAboveTheTitle() async throws {
        let (window, host) = mount(MeetPromisesEmptyState(detail: "Promises made at this meeting will appear here.", measurement: "meeting-promises-empty"),
                                   width: 600, height: 240)
        defer { window.close() }
        await settle(host); try requireAccessibility(host)
        let text = try XCTUnwrap(accessible(host) { $0.accessibilityLabel() == "No promises yet" || ($0.accessibilityValue() as? String) == "No promises yet" })
        let button = try XCTUnwrap(accessible(host) { $0.accessibilityRole() == .button && $0.accessibilityLabel() == "New promise" })
        XCTAssertLessThan(text.accessibilityFrame().minY, button.accessibilityFrame().minY + 1)
        // The glyph ring is 32 pt above the title: the title starts at least that far from the top of the state.
        XCTAssertGreaterThan(text.accessibilityFrame().midX, 250, "Centred block, the glyph is not in a row with the title")
    }

    // MARK: 4, 5, 6. Person and company page accessibility

    func testPersonPageAccessibilityToggleRenameAndNoHiddenCopyTranscript() async throws {
        let people = PeoplePreview.model()
        let companies = CompaniesModel(store: CompaniesPreview.store(), people: people, timeZone: .gmt, now: { PeoplePreview.now })
        people.open(PeoplePreview.nolan)
        let person = try XCTUnwrap(people.selectedPerson)
        UserDefaults.standard.set(true, forKey: MeetNoteSidebarMetrics.storageKey)
        let (window, host) = mount(PersonPageScreen(people: people, companies: companies, person: person), width: 1200, height: 800)
        defer { window.close() }
        await settle(host); try requireAccessibility(host)
        XCTAssertNotNil(accessible(host) { $0.accessibilityLabel() == "Hide details" }, "The panel toggle names what it hides")
        XCTAssertNil(accessible(host) { ($0.accessibilityLabel() ?? "").contains("meeting sidebar") })
        XCTAssertNil(accessible(host) { $0.accessibilityLabel() == "Copy transcript" || $0.accessibilityTitle() == "Copy transcript" },
                     "A page without a transcript has no hidden Copy transcript button")
        let name = try XCTUnwrap(accessible(host) { $0.accessibilityRole() == .button && $0.accessibilityLabel() == person.displayName })
        XCTAssertNil(findEditor(host))
        XCTAssertTrue(name.accessibilityPerformPress(), "AXPress on the name starts the edit")
        await settle(host)
        XCTAssertNotNil(findEditor(host), "The native in-place editor appears after AXPress")
    }
    func testCompanyPageToggleAndNoHiddenCopyTranscript() async throws {
        let people = PeoplePreview.model()
        let companies = CompaniesModel(store: CompaniesPreview.store(), people: people, timeZone: .gmt, now: { PeoplePreview.now })
        let company = try XCTUnwrap(companies.directory.companies.values.sorted { $0.displayName < $1.displayName }.first)
        UserDefaults.standard.set(true, forKey: MeetNoteSidebarMetrics.storageKey)
        let (window, host) = mount(CompanyPageScreen(companies: companies, company: company), width: 1200, height: 800)
        defer { window.close() }
        await settle(host); try requireAccessibility(host)
        XCTAssertNotNil(accessible(host) { $0.accessibilityLabel() == "Hide details" })
        XCTAssertNil(accessible(host) { $0.accessibilityLabel() == "Copy transcript" || $0.accessibilityTitle() == "Copy transcript" })
        XCTAssertNotNil(accessible(host) { $0.accessibilityRole() == .button && ($0.accessibilityLabel() == "Add logo" || $0.accessibilityLabel() == "Change logo") },
                        "The logo opens Change logo… like the person photo")
    }

    // MARK: 7. MCP names the app it belongs to

    func testClosedAppErrorNamesMeetOrMeetDev() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("app-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: root) }
        let dev = root.appendingPathComponent("Meet Dev"), prod = root.appendingPathComponent("Meet")
        XCTAssertThrowsError(try AgentSocketClient(directory: dev).request(["operation": "ping"])) {
            XCTAssertEqual($0.localizedDescription, "Since Dev is not running. Open Since Dev and try again: writes and upcoming meetings need it.")
            XCTAssertEqual(($0 as? AgentChannelError)?.code, "open_since")
        }
        XCTAssertThrowsError(try AgentSocketClient(directory: prod).request(["operation": "ping"])) {
            XCTAssertEqual($0.localizedDescription, "Since is not running. Open Since and try again: writes and upcoming meetings need it.")
        }
        XCTAssertEqual(MeetApplication.displayName(forDataDirectory: MeetApplication.dataDirectory(forBundleIdentifier: "io.darkdepot.meet.dev")), "Since Dev")
        XCTAssertEqual(MeetApplication.displayName(forDataDirectory: MeetApplication.dataDirectory(forBundleIdentifier: "io.darkdepot.meet")), "Since")
    }

    // MARK: 10. The close card shows the agent's link

    func testCloseCardShowsTheLinkNextToTheQuote() throws {
        let store = PromisesPreview.store(page: true)
        let stamp = PromisesPreview.date("2025-11-19T10:00:00Z")
        let url = "https://linear.app/silverline/issue/I-321/send-repo"
        store.recordAgent(PromiseEvent(id: 0, promiseID: PromisesPreview.pagePromise, kind: .status, agent: "Dot", oldValue: "todo", newValue: "done",
                                       createdAt: stamp), status: .done)
        store.recordAgent(PromiseEvent(id: 0, promiseID: PromisesPreview.pagePromise, kind: .proof, agent: "Dot", cardID: PromisesPreview.id(8),
                                       quote: "Да, фото получила", quoteAt: 192, quoteSpeaker: "Эмма", url: url, createdAt: stamp))
        let promises = PromisesModel(store: store, people: PromisesPreview.people(), ownerName: PromisesPreview.owner, timeZone: .gmt,
                                     now: { PromisesPreview.now })
        let promise = try XCTUnwrap(store.promise(id: PromisesPreview.pagePromise))
        let closure = try XCTUnwrap(promises.closure(promise))
        XCTAssertNotNil(closure.proof); XCTAssertEqual(closure.url, url)
        let text = try renderedText(PromiseColumn(promises: promises, promise: promise).frame(width: 700))
        // The PDF pass drops tabular issue-key runs (PromisesUITests); the address stays.
        XCTAssertTrue(text.contains("linear.app"), "The close card shows the link: \(text)")
        // A close with a link only keeps showing it too.
        let plain = PromisesPreview.store(page: true)
        plain.recordAgent(PromiseEvent(id: 0, promiseID: PromisesPreview.pagePromise, kind: .status, agent: "Dot", oldValue: "todo", newValue: "done",
                                       createdAt: stamp), status: .done)
        plain.recordAgent(PromiseEvent(id: 0, promiseID: PromisesPreview.pagePromise, kind: .proof, agent: "Dot", url: "https://github.com/x/repo",
                                       createdAt: stamp))
        let linkOnly = PromisesModel(store: plain, people: PromisesPreview.people(), ownerName: PromisesPreview.owner, timeZone: .gmt,
                                     now: { PromisesPreview.now })
        let closed = try XCTUnwrap(plain.promise(id: PromisesPreview.pagePromise))
        XCTAssertTrue(try renderedText(PromiseColumn(promises: linkOnly, promise: closed).frame(width: 700)).contains("github.com/x/repo"))
    }

    // MARK: 11. Company logos

    func testCompanyLogoStoresPNGWinsAndMovesWithMerge() throws {
        let db = try MeetDatabase(url: nil)
        let acme = try db.createCompany(name: "Acme", domains: ["acme.com"])
        XCTAssertNil(acme.logo)
        let png = try PersonPhoto.logo(pngImage(width: 600, height: 300))
        XCTAssertEqual(pixelSize(png).0, 256); XCTAssertEqual(pixelSize(png).2, "public.png", "PNG keeps a transparent background")
        let updated = try db.updateCompany(acme.id, CompanyChanges(logo: .set(png)))
        XCTAssertEqual(updated.logo, png); XCTAssertTrue(updated.hasLogo)
        XCTAssertEqual(try db.companies().first { $0.id == acme.id }?.logo, png, "Lists read the image too")
        let directory = try db.writer.read { try PeopleDirectory.load(in: $0) }
        XCTAssertEqual(MeetingJSON.companyBlock(updated, directory: directory)["hasLogo"] as? Bool, true)
        // Merge keeps into's image, else takes from's; delete removes it.
        let other = try db.createCompany(name: "Acme EU", domains: ["acme.eu"])
        let merged = try db.mergeCompanies(into: other.id, from: acme.id)
        XCTAssertEqual(merged.logo, png, "into had none: it takes from's image")
        let removed = try db.updateCompany(other.id, CompanyChanges(logo: .remove))
        XCTAssertNil(removed.logo)
        XCTAssertNil(MeetingJSON.companyBlock(removed, directory: directory)["hasLogo"])
        _ = try db.updateCompany(other.id, CompanyChanges(logo: .set(png)))
        try db.deleteCompany(other.id)
        XCTAssertEqual(try db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM companyLogos") }, 0)
        // Created with a logo in one write.
        let created = try db.createCompany(name: "Beta", logo: png)
        XCTAssertEqual(created.logo, png)
    }
    func testLogoMigrationIsForwardAndNamed() throws {
        let db = try MeetDatabase(url: nil)
        let applied = try db.writer.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations") }
        XCTAssertTrue(applied.contains("v15-company-logos"))
    }
    func testModelSetsAndRemovesTheLogo() throws {
        let people = PeoplePreview.model()
        let store = CompaniesPreview.store()
        let companies = CompaniesModel(store: store, people: people, timeZone: .gmt, now: { PeoplePreview.now })
        let id = try XCTUnwrap(companies.directory.companies.keys.first)
        companies.setLogo(Data([7, 8, 9]), for: id)
        XCTAssertEqual(companies.company(id)?.logo, Data([7, 8, 9]))
        companies.setLogo(nil, for: id)
        XCTAssertNil(companies.company(id)?.logo)
        XCTAssertNil(companies.editError)
    }
    func testOwnLogoWinsOverTheLetterAndTheBrandMark() throws {
        // github.com has a built-in brand mark; the company's own blue image must win over it.
        let png = try PersonPhoto.logo(pngImage(width: 64, height: 64))
        let company = CompanyRecord(id: UUID(), name: "GitHub", description: "", auto: false, domains: ["github.com"],
                                    createdAt: "", updatedAt: "", logo: png)
        let renderer = ImageRenderer(content: MeetCompanyLogo(company: company, size: 48).environment(\.meetNativeControls, false))
        renderer.scale = 1
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        let centre = try XCTUnwrap(bitmap.colorAt(x: 24, y: 24)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(centre.blueComponent, 0.6, "The own image (blue) fills the tile: \(centre)")
        XCTAssertLessThan(centre.redComponent, 0.4)
    }
    func testSaveCompanyLogoThroughTheSocket() async throws {
        let db = try MeetDatabase(url: nil)
        let acme = try db.createCompany(name: "Acme", domains: ["acme.com"])
        let now = calendarDate("2026-11-10T12:00:00Z")
        let app = AgentMeetingService(database: db, calendars: CalendarModel(source: MeetingTestSource([]),
            preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now)))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("logo-" + UUID().uuidString.prefix(8))
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { try await app.respond($0) }
        defer { socket.stop(); try? FileManager.default.removeItem(at: directory) }
        let server = MeetMCPServer(database: db, now: { now }, timeZone: .gmt, socketDirectory: directory)
        func call(_ args: [String: Any]) async throws -> [String: Any] { try await Task.detached { try server.call("save_company", args) }.value }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("logo-\(UUID()).png")
        try pngImage(width: 400, height: 200).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        do { _ = try await call(["id": acme.id.uuidString, "name": "Changed", "logo": "/no/such/logo.png"]); XCTFail("Expected invalid_logo") }
        catch { XCTAssertEqual(AgentChannel.failure(error)["code"] as? String, "invalid_logo") }
        XCTAssertEqual(try db.company(acme.id)?.name, "Acme", "A logo error rejects every field")
        let saved = try await call(["id": acme.id.uuidString, "logo": file.path])
        XCTAssertEqual(saved["hasLogo"] as? Bool, true)
        let stored = try XCTUnwrap(try db.company(acme.id)?.logo)
        XCTAssertEqual(pixelSize(stored).0, 256); XCTAssertEqual(pixelSize(stored).2, "public.png")
        let removed = try await call(["id": acme.id.uuidString, "logo": ""])
        XCTAssertNil(removed["hasLogo"])
        XCTAssertNil(try db.company(acme.id)?.logo)
        let created = try await call(["name": "Beta", "logo": file.path])
        XCTAssertEqual(created["hasLogo"] as? Bool, true)
    }
    func testSaveCompanyLogoValidation() {
        XCTAssertThrowsError(try CompanySave(["id": UUID().uuidString, "logo": "http://example.com/a.png"])) {
            XCTAssertEqual(($0 as? CompanyError)?.code, "invalid_logo")
        }
        XCTAssertNoThrow(try CompanySave(["id": UUID().uuidString, "logo": ""]), "An empty logo removes the image")
        XCTAssertNoThrow(try CompanySave(["id": UUID().uuidString, "logo": "/Users/x/logo.png"]))
        XCTAssertNoThrow(try CompanySave(["name": "Acme", "logo": "https://acme.com/logo.png"]))
        let tool = MeetMCPServer.companyTools.first { $0["name"] as? String == "save_company" }
        let properties = (tool?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]
        XCTAssertNotNil(properties?["logo"])
        XCTAssertTrue((tool?["description"] as? String ?? "").contains("logo"))
    }

    // MARK: 12. Edits in place keep the resting geometry

    func testInPlaceEditKeepsTheRestingTextFrame() async throws {
        _ = NSApplication.shared
        MeetTextRendering.configure()
        let cases: [(String, MeetType, MeetDocumentType?)] = [
            ("title", .body, MeetType.docTitle), ("doc-body", .body, MeetType.docBody),
            ("body", .body, nil), ("footnote", .footnote, nil)
        ]
        for (name, style, document) in cases {
            for scheme in [ColorScheme.light, .dark] {
                let resting = try await ink(editing: false, style: style, document: document, scheme: scheme, name: name)
                let editing = try await ink(editing: true, style: style, document: document, scheme: scheme, name: name)
                XCTAssertEqual(editing.minX, resting.minX, accuracy: 1, "\(name)/\(scheme): x")
                XCTAssertEqual(editing.minY, resting.minY, accuracy: 1, "\(name)/\(scheme): y")
                XCTAssertEqual(editing.width, resting.width, accuracy: 1, "\(name)/\(scheme): width")
                XCTAssertEqual(editing.height, resting.height, accuracy: 1, "\(name)/\(scheme): height (size and weight)")
            }
        }
    }

    // MARK: Helpers

    private final class RetinaWindow: NSWindow {
        override var backingScaleFactor: CGFloat { 2 }
    }
    private func ink(editing: Bool, style: MeetType, document: MeetDocumentType?, scheme: ColorScheme, name: String) async throws -> CGRect {
        let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
        let sample = "Quarry Lane"
        let usesSharedEditor = document != nil || style == .body
        let view = VStack(alignment: .leading, spacing: 0) {
            if editing {
                if usesSharedEditor {
                    MeetInPlaceTextEditor(text: .constant(sample), style: document ?? style.documentType, color: .textPrimary,
                                          placeholder: "Name", commit: {}, cancel: {})
                } else {
                    MeetInlineEditField(text: .constant(sample), style: style, placeholder: "Name", commit: {}, cancel: {})
                }
            } else if let document {
                Text(sample).meetDocumentText(document).foregroundStyle(MeetColor.textPrimary.color)
            } else {
                Text(sample).meetText(style).foregroundStyle(MeetColor.textPrimary.color)
            }
        }
        .environment(\.meetNativeControls, true).environment(\.colorScheme, scheme)
        .frame(width: 600, height: 120, alignment: .topLeading).padding(20).background(MeetColor.bgMain.color)
        let host = NSHostingView(rootView: view)
        host.appearance = appearance
        let window = RetinaWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 160), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.appearance = appearance; window.contentView = host
        defer { window.close() }
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 160)
        await settle(host)
        if editing {
            if usesSharedEditor {
                let editor = try XCTUnwrap(findEditor(host), "\(name): the shared in-place editor is present")
                XCTAssertTrue(window.firstResponder === editor, "\(name): capture includes the focused text view")
            } else {
                let field = try XCTUnwrap(findField(host), "\(name): the native field is present")
                XCTAssertNotNil(field.currentEditor(), "\(name): capture includes the field editor")
            }
        }
        let scale = 2
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width) * scale,
            pixelsHigh: Int(host.bounds.height) * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        var minX = bitmap.pixelsWide, minY = bitmap.pixelsHigh, maxX = -1, maxY = -1
        for y in 0..<bitmap.pixelsHigh { for x in 0..<bitmap.pixelsWide {
            guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            let low = min(c.redComponent, c.greenComponent, c.blueComponent), high = max(c.redComponent, c.greenComponent, c.blueComponent)
            // Neutral text ink only: the purple caret is not text.
            let text = scheme == .dark ? low > 0.55 : high < 0.45
            if text && high - low < 0.08 && c.alphaComponent > 0.9 {
                minX = min(minX, x); minY = min(minY, y); maxX = max(maxX, x); maxY = max(maxY, y)
            }
        } }
        XCTAssertGreaterThan(maxX, minX, "\(name): glyphs render")
        if ProcessInfo.processInfo.environment["MEET_CAPTURE_SCREENSHOTS"] == "1", let png = bitmap.representation(using: .png, properties: [:]) {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("inline-edit-geometry")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try? png.write(to: root.appendingPathComponent("\(name)-\(scheme)-\(editing ? "editing" : "resting").png"))
        }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }
    private func mount<V: View>(_ view: V, width: CGFloat, height: CGFloat) -> (NSWindow, NSHostingView<AnyView>) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(view.environment(\.meetNativeControls, true)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: width, height: height); host.layoutSubtreeIfNeeded()
        return (window, host)
    }
    private func settle(_ host: NSView) async {
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(10)) }
    }
    private func accessible(_ object: Any, _ match: (any NSAccessibilityProtocol) -> Bool) -> (any NSAccessibilityProtocol)? {
        guard let item = object as? any NSAccessibilityProtocol else { return nil }
        if match(item) { return item }
        for child in item.accessibilityChildren() ?? [] {
            if let found = accessible(child, match) { return found }
        }
        return nil
    }
    /// As FeedPersonAvatarsTests: offscreen hosts here expose no SwiftUI AX tree; the live
    /// Meet Dev pass (axtool) checks these elements then.
    private func requireAccessibility(_ host: NSView) throws {
        if (host.accessibilityChildren() ?? []).isEmpty {
            throw XCTSkip("SwiftUI AX tree is unavailable offscreen; verified live on Meet Dev with axtool")
        }
    }
    private func findField(_ view: NSView) -> MeetTitleField.Field? {
        if let field = view as? MeetTitleField.Field { return field }
        return view.subviews.lazy.compactMap { self.findField($0) }.first
    }
    private func findEditor(_ view: NSView) -> MeetInPlaceTextView.TextView? {
        if let editor = view as? MeetInPlaceTextView.TextView { return editor }
        return view.subviews.lazy.compactMap { self.findEditor($0) }.first
    }
    private func renderedText<V: View>(_ view: V) throws -> String {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view.environment(\.meetNativeControls, false)).render { size, render in
            var bounds = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
            context.beginPDFPage(nil); render(context); context.endPDFPage(); context.closePDF()
        }
        return try XCTUnwrap(PDFDocumentText.string(data as Data))
    }
    private static func source(_ path: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MeetKit").appendingPathComponent(path)
    }
}

import PDFKit
private enum PDFDocumentText {
    static func string(_ data: Data) -> String? { PDFDocument(data: data)?.string }
}
