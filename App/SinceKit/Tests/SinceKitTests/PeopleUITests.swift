import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

/// People UI: data layer, palette and screen renders.
@MainActor final class PeopleUITests: XCTestCase {
    // MARK: Palette

    func testAvatarPaletteHasLinearSeventyTwoColorsMatchingWonderTokens() {
        XCTAssertEqual(MeetAvatarPalette.hex.count, 72)
        XCTAssertEqual(Set(MeetAvatarPalette.hex).count, 72)
        // The 13 palette tokens; light hues use L45 instead of L55 for AA contrast.
        let wonder = ["l45-h090": "#7b6900", "l45-h270": "#006ed0", "l45-h170": "#008057", "l45-h050": "#ad4c1d",
                      "l40-h020": "#b02441", "l40-h250": "#006bbb", "l40-h200": "#00747e", "l45-h230": "#007db7",
                      "l40-h330": "#9b3291", "l45-h130": "#2e7a0a", "l40-h140": "#006f13", "l45-h310": "#8a52b9",
                      "l45-h000": "#bf2f6d"]
        for (token, hex) in wonder {
            let index = (0..<72).first { MeetAvatarPalette.token($0) == "avatar/" + token }
            XCTAssertEqual(index.map { MeetAvatarPalette.hex[$0] }, hex, token)
        }
    }

    func testAvatarColorIsStablePerEmailAndSpreadsAcrossPeople() {
        XCTAssertEqual(MeetAvatarPalette.index(for: "nolan@quarry-lane.test"), MeetAvatarPalette.index(for: "Nolan@QUARRY-lane.test"))
        let indexes = Set(PeoplePreview.people.map { MeetAvatarPalette.index(for: $0.colorKey) })
        XCTAssertGreaterThanOrEqual(indexes.count, 10, "13 preview people should mostly get different colors")
    }

    // MARK: Model

    func testPersonDisplayNameInitialsAndUnnamedFallback() {
        let named = Person(email: " Nolan@QUARRY-lane.test ", name: "Nolan Vance")
        XCTAssertEqual(named.email, "nolan@quarry-lane.test")
        XCTAssertEqual(named.initials, "NV")
        XCTAssertEqual(Person(email: "a@b.co", name: "Anna Maria Brooks").initials, "AB")
        let unnamed = Person(email: "vs@trellis.example", name: "  ")
        XCTAssertNil(unnamed.name)
        XCTAssertEqual(unnamed.displayName, "vs@trellis.example")
        XCTAssertEqual(unnamed.initials, "V")
    }

    func testListOrdersByLastMetAndShowsCountsWithoutDashes() {
        let people = PeoplePreview.model()
        let rows = people.rows
        XCTAssertEqual(rows.first?.person.displayName, "Nolan Vance")
        XCTAssertEqual(rows.first?.meetingCount, 12)
        XCTAssertEqual(rows.first?.lastMet.map(people.shortDate), "Today")
        let unnamed = rows.first { $0.person.id == PeoplePreview.unnamed }
        XCTAssertEqual(unnamed?.person.displayName, "j.smith@legalfirm.test")
        XCTAssertFalse(unnamed?.person.hasName ?? true)
        // vs@trellis.example meets only on Nov 5 (after «now»): no count, no date, listed last.
        XCTAssertEqual(rows.last?.person.id, PeoplePreview.trellis)
        XCTAssertEqual(rows.last?.meetingCount, 0)
        XCTAssertNil(rows.last?.lastMet)
        XCTAssertEqual(rows.map(\.person.displayName).prefix(5), ["Nolan Vance", "Anna Brooks", "Kate Murphy", "Ian Parker", "Maria Chen"])
    }

    func testPersonPageFeedAndMeetingsCardMatchMockupA() throws {
        let people = PeoplePreview.model()
        let days = people.days(for: PeoplePreview.nolan)
        XCTAssertEqual(days.prefix(4).map { people.dayLabel($0.date) }, ["Today", "Wed, Oct 21", "Wed, Oct 14", "Wed, Sep 30"])
        XCTAssertEqual(days.first?.meetings.first?.title, "Встреча Quarry")
        XCTAssertNotNil(days.first?.meetings.first?.summary)
        let stats = people.stats(for: PeoplePreview.nolan)
        XCTAssertEqual(stats.first.map(people.shortDate), "May 14")
        XCTAssertEqual(stats.last.map(people.shortDate), "Today")
        XCTAssertEqual(stats.next.map { people.format($0, "EEE, MMM d") }, "Fri, Oct 30")
        XCTAssertEqual(PeopleModel.totalLine(stats), "12 meetings · 9 h")
        let empty = people.stats(for: PeoplePreview.trellis)
        XCTAssertEqual(empty.total, 0)
        XCTAssertNotNil(empty.next)
        let after = PeoplePreview.model(now: try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-20T10:00:00Z")))
        XCTAssertEqual(PeopleModel.totalLine(after.stats(for: PeoplePreview.trellis)), "1 meeting")
    }

    func testInlineEditsReachTheStore() throws {
        let store = PeoplePreview.store()
        let people = PeopleModel(store: store, timeZone: .gmt, now: { PeoplePreview.now })
        let subscription = ObservedValues { _ = people.store; return people.editError }
        people.setRole("  Руководитель всех проектов ", for: PeoplePreview.nolan)
        people.setCompany(.none, for: PeoplePreview.nolan)
        people.setLabel(CompaniesPreview.partner, for: PeoplePreview.trellis)
        people.setName("Victor S.", for: PeoplePreview.trellis)
        people.setAbout("Партнёр Brightmark", for: PeoplePreview.trellis)
        people.setPhoto(Data([1, 2, 3]), for: PeoplePreview.trellis)
        XCTAssertGreaterThan(subscription.changeCount, 5)
        let nolan = try XCTUnwrap(store.person(id: PeoplePreview.nolan))
        XCTAssertEqual(nolan.role, "Руководитель всех проектов")
        XCTAssertNil(nolan.companyID, "A removed company becomes empty again, not a dash")
        let trellis = try XCTUnwrap(store.person(id: PeoplePreview.trellis))
        XCTAssertEqual(trellis.labelID, CompaniesPreview.partner)
        XCTAssertEqual(trellis.displayName, "Victor S."); XCTAssertEqual(trellis.email, "vs@trellis.example")
        XCTAssertEqual(trellis.photo, Data([1, 2, 3]))
        people.setLabel(nil, for: PeoplePreview.trellis)
        XCTAssertNil(store.person(id: PeoplePreview.trellis)?.labelID)
        people.setRole("x", for: UUID())
        XCTAssertEqual(people.editError, PeopleStoreError.personNotFound.errorDescription)
    }

    func testParticipantsComeFromLinksAndOpenThePersonPage() {
        let people = PeoplePreview.model()
        let brightmark = UUID(uuidString: "00000000-0000-0000-0000-000000000006")!
        XCTAssertEqual(people.participants(forCard: brightmark).map(\.id), [PeoplePreview.trellis], "toby@ is not a person in the store")
        XCTAssertEqual(people.participants(forCard: UUID()), [])
        XCTAssertFalse(people.isActive)
        people.open(PeoplePreview.trellis)
        XCTAssertTrue(people.isActive); XCTAssertEqual(people.selectedPerson?.id, PeoplePreview.trellis)
        people.showList()
        XCTAssertTrue(people.isActive); XCTAssertNil(people.selectedPerson)
        people.leave()
        XCTAssertFalse(people.isActive)
    }

    func testSidebarCoordinatorKeepsTheSidebarOnPeoplePages() {
        let navigation = SidebarCoordinator(route: .home) { true }
        navigation.navigate(to: .people)
        XCTAssertFalse(navigation.isCollapsed)
        navigation.toggleOnHome()
        XCTAssertTrue(navigation.isCollapsed)
        navigation.navigate(to: .person("x"))
        XCTAssertTrue(navigation.isCollapsed, "People and Meetings share the collapse state")
        navigation.navigate(to: .note("n"))
        navigation.navigate(to: .person("x"))
        XCTAssertTrue(navigation.isCollapsed)
        navigation.toggleOnHome()
        XCTAssertFalse(navigation.isCollapsed)
    }

    // MARK: Renders (light and dark)

    func testPeopleScreensRenderInBothThemes() async throws {
        let model = try await signedInModel()
        let people = PeoplePreview.model()
        let companies = CompaniesModel(store: CompaniesPreview.store(), people: people, timeZone: .gmt, now: { PeoplePreview.now })
        people.showList()
        try capture(MeetView(model: model, people: people, companies: companies), name: "people-01-list-s5", height: 1060)
        // ImageRenderer skips LazyVStack rows; render the same header and rows eagerly.
        let list = try renderedText(VStack(spacing: 0) {
            MeetPeopleTableHeader()
            ForEach(people.rows) { MeetPersonListRow(row: $0, lastMet: $0.lastMet.map(people.relative) ?? "") }
        }.frame(width: 805))
        for text in ["Name", "Email", "Meetings", "Last met", "j.smith@legalfirm.test", "nolan@quarry-lane.test", "Yesterday", "4d ago", "4w ago", "Tom Baker"] {
            XCTAssertTrue(list.contains(text), "Missing \(text): \(list)")
        }
        XCTAssertTrue(list.contains("—"), "Empty values show an em dash")
        people.open(PeoplePreview.nolan)
        try capture(MeetView(model: model, people: people, companies: companies), name: "people-02-person-a", height: 900)
        let nolan = try XCTUnwrap(people.selectedPerson)
        let page = try renderedText(HStack(alignment: .top) {
            PersonColumn(people: people, companies: companies, person: nolan, openMeeting: { _ in }).frame(width: 700)
            PersonSidebar(people: people, companies: companies, person: nolan)
        })
        for text in ["Nolan Vance", "Client", "Руководитель проектов", "Quarry Lane", "May 14", "Fri, Oct 30", "12 meetings · 9 h", "Wed, Oct 21"] {
            XCTAssertTrue(page.contains(text), "Missing \(text): \(page)")
        }
        let later = PeoplePreview.model(now: try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-20T10:00:00Z")))
        later.open(PeoplePreview.trellis)
        try capture(MeetView(model: model, people: later), name: "people-03-new-person-s3", height: 900)
        let trellis = try XCTUnwrap(later.selectedPerson)
        let empty = try renderedText(HStack(alignment: .top) {
            PersonColumn(people: later, person: trellis, openMeeting: { _ in }).frame(width: 700)
            PersonSidebar(people: later, person: trellis)
        })
        for text in ["vs@trellis.example", "Add label", "Add role", "Add company", "Add a description…", "No upcoming", "1 meeting"] {
            XCTAssertTrue(empty.contains(text), "Missing \(text): \(empty)")
        }
    }

    func testPersonMeetingsCardHidesEmptyStatRowsByMeetingState() throws {
        let now = PeoplePreview.now
        let ghost = Person(email: "ghost@example.test", name: "Ghost Member")
        let emptyModel = PeopleModel(store: InMemoryPeopleStore(people: [ghost]), timeZone: .gmt, now: { now })
        let previewNow = PeoplePreview.model(now: now)
        let previewLater = PeoplePreview.model(now: try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-20T10:00:00Z")))
        let cases: [(name: String, model: PeopleModel, person: Person, shown: [String], hidden: [String])] = [
            ("no meetings", emptyModel, ghost,
             ["Meetings", "Next", "No upcoming"], ["First met", "Last met", "Total"]),
            ("upcoming only", previewNow, try XCTUnwrap(previewNow.store.person(id: PeoplePreview.trellis)),
             ["Meetings", "Next", "Thu, Nov 5"], ["First met", "Last met", "Total", "No upcoming"]),
            ("past and upcoming", previewNow, try XCTUnwrap(previewNow.store.person(id: PeoplePreview.nolan)),
             ["Meetings", "First met", "Last met", "Next", "Total", "May 14", "Fri, Oct 30", "12 meetings"], []),
            ("past only", previewLater, try XCTUnwrap(previewLater.store.person(id: PeoplePreview.trellis)),
             ["Meetings", "First met", "Last met", "Next", "Total", "No upcoming", "1 meeting"], [])
        ]
        for row in cases {
            let text = try renderedText(PersonSidebar(people: row.model, person: row.person))
            for expected in row.shown { XCTAssertTrue(text.contains(expected), "\(row.name): missing \(expected) in \(text)") }
            for absent in row.hidden { XCTAssertFalse(text.contains(absent), "\(row.name): unexpected \(absent) in \(text)") }
        }
    }

    func testMenusAndParticipantLinkRenderInBothThemes() throws {
        try capture(MeetLabelMenu(labels: CompaniesPreview.labels, selected: CompaniesPreview.client) { _ in }.padding(40), name: "people-04-label-menu-s2", width: 300, height: 360, checkContent: false)
        let items = [MeetGlassMenuItem(id: "c", title: "Change photo…", icon: .objectImage) {},
                     MeetGlassMenuItem(id: "r", title: "Remove photo", icon: .trash2) {}]
        try capture(MeetGlassMenu(width: MeetPeopleMetrics.photoMenuWidth, items: items, dismiss: {}).padding(40),
                        name: "people-05-photo-menu-s4", width: 300, height: 180, checkContent: false)
        let people = PeoplePreview.model()
        let link = MeetParticipantLink(participants: people.participants(forCard:)) { people.open($0.id) }
        let nolanMeeting = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let sidebar = MeetNoteSidebar(date: "Oct 28 · 14:00 – 15:00", participants: ["Nolan Vance", "Toby"], cardID: nolanMeeting)
            .environment(\.meetParticipantLink, link).padding(20)
        try capture(sidebar, name: "people-06-participants-link", width: 440, height: 360, checkContent: false)
        let text = try renderedText(sidebar)
        XCTAssertTrue(text.contains("Nolan Vance"), "Participant shows the person's name: \(text)")
    }

    func testEmptyPeopleRowShowsThreeDashesAndPopulatedRowShowsNone() throws {
        let noEmail = PeopleListRow(person: Person(email: "", name: "Nora Quill"), meetingCount: 0, lastMet: nil)
        let noEmailText = try renderedText(MeetPersonListRow(row: noEmail, lastMet: "").frame(width: 805))
        XCTAssertTrue(noEmailText.contains("Nora Quill"), noEmailText)
        XCTAssertEqual(noEmailText.filter { $0 == "—" }.count, 3, "Empty email, 0 meetings, and empty last met each show —: \(noEmailText)")

        let unnamed = PeopleListRow(person: Person(email: "vs@trellis.example"), meetingCount: 0, lastMet: nil)
        let unnamedText = try renderedText(MeetPersonListRow(row: unnamed, lastMet: "").frame(width: 805))
        XCTAssertTrue(unnamedText.contains("vs@trellis.example"), unnamedText)
        XCTAssertEqual(unnamedText.filter { $0 == "—" }.count, 3, "Unnamed person shows email in Name and — in Email, Meetings, Last met: \(unnamedText)")

        let filled = PeopleListRow(person: Person(email: "nolan@quarry-lane.test", name: "Nolan Vance"), meetingCount: 12, lastMet: PeoplePreview.now)
        let filledText = try renderedText(MeetPersonListRow(row: filled, lastMet: "Today").frame(width: 805))
        for expected in ["Nolan Vance", "nolan@quarry-lane.test", "Today"] {
            XCTAssertTrue(filledText.contains(expected), "Missing \(expected): \(filledText)")
        }
        XCTAssertFalse(filledText.contains("—"), "Populated row shows no em dash: \(filledText)")
        XCTAssertEqual(filledText.split(whereSeparator: \.isWhitespace).count, 6,
                       "Populated row renders initials, name, email, tabular count, and last met: \(filledText)")
    }

    func testEmptyTableCellSpeaksNoneForVoiceOver() async throws {
        // Inspect the stateless SwiftUI view value directly so the check runs even without a GUI AX server.
        let cellDump = viewTreeDump(MeetTableEmptyCell().body)
        XCTAssertTrue(cellDump.contains("\"—\""), "Empty cell must render em dash: \(cellDump)")
        XCTAssertTrue(cellDump.contains("\"None\""), "Empty cell must attach VoiceOver label None: \(cellDump)")
        XCTAssertTrue(cellDump.contains("AccessibilityAttachmentModifier"), "Empty cell must apply an accessibility modifier: \(cellDump)")
        // Confirm visual rendering uses secondary caption styling in both themes.
        for scheme in [ColorScheme.light, .dark] {
            let actual = try XCTUnwrap(ImageRenderer(content: MeetTableEmptyCell().frame(width: 24, height: 20).background(MeetColor.bgMain.color).environment(\.colorScheme, scheme)).cgImage)
            let expected = try XCTUnwrap(ImageRenderer(content: Text("—").meetText(.caption).foregroundStyle(MeetColor.textSecondary.color).lineLimit(1).frame(width: 24, height: 20).background(MeetColor.bgMain.color).environment(\.colorScheme, scheme)).cgImage)
            XCTAssertEqual(NSBitmapImageRep(cgImage: actual).tiffRepresentation, NSBitmapImageRep(cgImage: expected).tiffRepresentation,
                           "Empty cell dash must match secondary caption color in \(scheme)")
        }

        // When hosted in a GUI session (xcodebuild), also verify live NSAccessibility.
        let (window, host) = mount(MeetTableEmptyCell().frame(width: 80, height: 24))
        defer { window.close() }
        await settle(host)
        if !(host.accessibilityChildren() ?? []).isEmpty {
            let labels = accessibleLabels(host)
            XCTAssertTrue(labels.contains("None"), "Empty dash cell must expose VoiceOver label None, got: \(labels)")
            XCTAssertFalse(labels.contains("—"), "VoiceOver must not read the em dash character, got: \(labels)")
        }

        let emptyRow = PeopleListRow(person: Person(email: "", name: "Nora Quill"), meetingCount: 0, lastMet: nil)
        XCTAssertEqual(MeetPersonListRow.spokenLabel(row: emptyRow, lastMet: ""), "Nora Quill, None, None, None")
        let unnamedRow = PeopleListRow(person: Person(email: "vs@trellis.example"), meetingCount: 0, lastMet: nil)
        XCTAssertEqual(MeetPersonListRow.spokenLabel(row: unnamedRow, lastMet: ""), "vs@trellis.example, None, None, None")
        let partialRow = PeopleListRow(person: Person(email: "ann@example.com", name: "Ann Lee"), meetingCount: 0, lastMet: nil)
        XCTAssertEqual(MeetPersonListRow.spokenLabel(row: partialRow, lastMet: ""), "Ann Lee, ann@example.com, None, None")
        let noLastMetRow = PeopleListRow(person: Person(email: "ann@example.com", name: "Ann Lee"), meetingCount: 3, lastMet: nil)
        XCTAssertEqual(MeetPersonListRow.spokenLabel(row: noLastMetRow, lastMet: ""), "Ann Lee, ann@example.com, 3 meetings, None")
        let filledRow = PeopleListRow(person: Person(email: "nolan@quarry-lane.test", name: "Nolan Vance"), meetingCount: 12, lastMet: PeoplePreview.now)
        XCTAssertEqual(MeetPersonListRow.spokenLabel(row: filledRow, lastMet: "Today"),
                       "Nolan Vance, nolan@quarry-lane.test, 12 meetings, last met Today")

        var opened = false
        let (rowWindow, rowHost) = mount(MeetPersonListRow(row: emptyRow, lastMet: "") { opened = true }.frame(width: 805, height: 48))
        defer { rowWindow.close() }
        await settle(rowHost)
        if let rowButton = accessible(rowHost, { $0.accessibilityRole() == .button }) {
            XCTAssertEqual(rowButton.accessibilityLabel(), "Nora Quill, None, None, None")
            XCTAssertFalse((rowButton.accessibilityLabel() ?? "").contains("—"), "Row button label must not contain em dash")
            XCTAssertTrue(rowButton.accessibilityPerformPress())
            XCTAssertTrue(opened, "People row click still opens the person card")
        }
    }

    // MARK: Helpers

    private func signedInModel() async throws -> MeetModel { try await MeetUITestHelpers.signedInModel() }
    private func capture<V: View>(_ view: V, name: String, width: CGFloat = 1440, height: CGFloat, checkContent: Bool = true) throws {
        try MeetUITestHelpers.capture(view, name: name, width: width, height: height, checkContent: checkContent,
                                      renderDirEnv: "MEET_PEOPLE_RENDER_DIR", defaultDirName: "people-renders")
    }
    private func renderedText<V: View>(_ view: V) throws -> String { try MeetUITestHelpers.renderedText(view) }
    private func mount<V: View>(_ view: V) -> (NSWindow, NSHostingView<AnyView>) { MeetUITestHelpers.mount(view, height: 80) }
    private func settle(_ host: NSView) async { await MeetUITestHelpers.settle(host) }
    private func accessible(_ object: Any, _ match: (any NSAccessibilityProtocol) -> Bool) -> (any NSAccessibilityProtocol)? {
        MeetUITestHelpers.accessible(object, match)
    }
    private func accessibleLabels(_ object: Any) -> [String] { MeetUITestHelpers.accessibleLabels(object) }
    private func viewTreeDump(_ root: Any) -> String { MeetUITestHelpers.viewTreeDump(root) }
}
