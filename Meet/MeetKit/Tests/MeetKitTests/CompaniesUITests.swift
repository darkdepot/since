import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

/// Companies UI: model behaviour and screen renders.
@MainActor final class CompaniesUITests: XCTestCase {
    func testRelativeLastMet() {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .gmt
        let now = calendarDate("2026-11-21T12:00:00Z")
        func ago(_ days: Double) -> String { MeetRelativeDate.short(now.addingTimeInterval(-days * 86_400), now: now, calendar: calendar) }
        XCTAssertEqual(ago(0), "Today"); XCTAssertEqual(ago(1), "Yesterday"); XCTAssertEqual(ago(2), "2d ago")
        XCTAssertEqual(ago(13), "13d ago"); XCTAssertEqual(ago(14), "2w ago"); XCTAssertEqual(ago(28), "4w ago")
        XCTAssertEqual(ago(60), "2mo ago"); XCTAssertEqual(ago(400), "1y ago")
    }

    func testListOrderPeopleStackAndPageProjection() throws {
        let companies = CompaniesPreview.model()
        companies.showList()
        let rows = companies.rows
        XCTAssertEqual(rows.map(\.company.displayName), ["Quarry Lane", "trellis.example", "Silverline Studio", "Ridgeway", "Papermill", "legalfirm.test", "Willow", "Larkspur", "Bayside Ventures"],
                       "the latest meeting first; an unnamed company shows its domain")
        let quarry = try XCTUnwrap(rows.first)
        XCTAssertEqual(quarry.people.count, 6)
        XCTAssertEqual(quarry.people.first?.displayName, "Nolan Vance", "most meetings first")
        XCTAssertEqual(companies.relative(try XCTUnwrap(rows.last?.lastMet)), "4w ago")
        companies.open(CompaniesPreview.quarry)
        XCTAssertEqual(companies.peopleRows(CompaniesPreview.quarry).map(\.meetingCount), [12, 8, 5, 3, 2, 1])
        let days = companies.days(for: CompaniesPreview.quarry)
        XCTAssertEqual(days.map { companies.dayLabel($0.date) }, ["Today", "Tue, Oct 27", "Wed, Oct 21"])
        let weekly = try XCTUnwrap(days.last?.meetings.first { $0.title == "Еженедельный синк" })
        XCTAssertEqual(companies.avatars(card: weekly.id, company: CompaniesPreview.quarry).count, 3, "only the company's people, not the owner")
    }

    func testEditsDomainRulesDeleteAndLabels() throws {
        let companies = CompaniesPreview.model()
        companies.open(CompaniesPreview.trellis)
        companies.setName("Trellis", for: CompaniesPreview.trellis)
        XCTAssertEqual(companies.company(CompaniesPreview.trellis)?.displayName, "Trellis")
        companies.setDescription("Ad network, pays per lead", for: CompaniesPreview.trellis)
        XCTAssertEqual(companies.company(CompaniesPreview.trellis)?.description, "Ad network, pays per lead")
        companies.setDomain("ridgeway.test", for: CompaniesPreview.trellis)
        XCTAssertEqual(companies.editError, "ridgeway.test already belongs to another company.")
        companies.setDomain("not a domain", for: CompaniesPreview.trellis)
        XCTAssertEqual(companies.editError, "Enter an email domain, like acme.com.")
        companies.setDomain("https://www.Trellis.test/", for: CompaniesPreview.trellis)
        XCTAssertNil(companies.editError)
        XCTAssertEqual(companies.company(CompaniesPreview.trellis)?.domains, ["trellis.test"], "the page edits the first domain")
        companies.delete(CompaniesPreview.quarry)
        XCTAssertEqual(companies.editError, "Move this company's people first: only an empty company can be deleted.")
        XCTAssertNotNil(companies.company(CompaniesPreview.quarry))

        let id = try XCTUnwrap(companies.addLabel())
        XCTAssertEqual(companies.label(id)?.name, "New label")
        XCTAssertEqual(companies.label(try XCTUnwrap(companies.addLabel()))?.name, "New label 2")
        XCTAssertFalse(companies.renameLabel(id, to: "Client"))
        XCTAssertEqual(companies.label(id)?.name, "New label", "refused rename leaves the label unchanged")
        XCTAssertEqual(companies.editError, "A label named “Client” already exists.")
        XCTAssertEqual(companies.labelRenameErrorID, id)
        XCTAssertTrue(companies.renameLabel(id, to: "   "), "empty label name reverts without error")
        XCTAssertNil(companies.editError)
        XCTAssertNil(companies.labelRenameErrorID)
        XCTAssertEqual(companies.label(id)?.name, "New label")
        XCTAssertFalse(companies.renameLabel(id, to: "Client"))
        XCTAssertTrue(companies.renameLabel(id, to: "Investor"))
        XCTAssertNil(companies.editError)
        XCTAssertNil(companies.labelRenameErrorID)
        companies.setLabelLook(id, icon: "star", color: "yellow")
        XCTAssertEqual(companies.label(id).map { [$0.name, $0.icon, $0.color] }, ["Investor", "star", "yellow"])
        companies.deleteLabel(id)
        XCTAssertNil(companies.label(id))
        XCTAssertEqual(companies.labelCounts[CompaniesPreview.team], 4)
    }

    func testPersonCompanyPickerCreatesAndLinks() throws {
        let people = CompaniesPreview.people()
        let companies = CompaniesPreview.model(people: people)
        companies.setCompany(.create("Trellis Labs"), for: PeoplePreview.trellis)
        let created = try XCTUnwrap(people.store.person(id: PeoplePreview.trellis)?.companyID)
        XCTAssertEqual(companies.company(created)?.name, "Trellis Labs")
        companies.setCompany(.none, for: PeoplePreview.trellis)
        XCTAssertNil(people.store.person(id: PeoplePreview.trellis)?.companyID)
        companies.setCompany(.id(CompaniesPreview.quarry), for: PeoplePreview.trellis)
        XCTAssertEqual(people.store.person(id: PeoplePreview.trellis)?.companyID, CompaniesPreview.quarry)
    }

    // MARK: Renders (light and dark)

    func testCompaniesScreensRenderInBothThemes() async throws {
        let model = try await signedInModel()
        let people = CompaniesPreview.people()
        let companies = CompaniesPreview.model(people: people)
        companies.showList()
        try capture(MeetView(model: model, people: people, companies: companies), name: "companies-f1-list", height: 1060)
        let list = try renderedText(VStack(spacing: 0) {
            MeetCompaniesTableHeader()
            ForEach(companies.rows) { MeetCompanyListRow(row: $0, lastMet: $0.lastMet.map(companies.relative) ?? "") }
        }.frame(width: 805))
        for text in ["Name", "People", "Meetings", "Last met", "Silverline Studio", "Quarry Lane", "trellis.example", "Bayside Ventures", "Yesterday", "2d ago", "4w ago"] {
            XCTAssertTrue(list.contains(text), "Missing \(text): \(list)")
        }
        XCTAssertFalse(list.contains("You"), "the own company has no You label")

        companies.open(CompaniesPreview.quarry)
        try capture(MeetView(model: model, people: people, companies: companies), name: "companies-f2-page", height: 1174)
        let quarry = try XCTUnwrap(companies.selectedCompany)
        let page = try renderedText(HStack(alignment: .top) {
            CompanyColumn(companies: companies, company: quarry, openMeeting: { _ in }).frame(width: 700)
            CompanySidebar(companies: companies, company: quarry, openPerson: { _ in })
        })
        for text in ["Quarry Lane", "Агентство, которое организует наши выезды", "Today", "Tue, Oct 27", "Меню и питание",
                     "Properties", "Domain", "quarry-lane.test", "People", "Meetings", "Iris Bennett", "Менеджер по поездкам"] {
            XCTAssertTrue(page.contains(text), "Missing \(text): \(page)")
        }

        companies.open(CompaniesPreview.trellis)
        try capture(MeetView(model: model, people: people, companies: companies), name: "companies-f4-new-from-invite", height: 900)
        let trellis = try renderedText(CompanyColumn(companies: companies, company: try XCTUnwrap(companies.selectedCompany), openMeeting: { _ in }).frame(width: 700))
        for text in ["trellis.example", "Add a description…", "Созвон: Brightmark <> SL"] { XCTAssertTrue(trellis.contains(text), "Missing \(text): \(trellis)") }

        companies.leave()
        people.open(PeoplePreview.nolan)
        try capture(MeetView(model: model, people: people, companies: companies), name: "companies-f5-person-page", height: 900)
        let nolan = try renderedText(PersonSidebar(people: people, companies: companies, person: try XCTUnwrap(people.selectedPerson)))
        for text in ["Label", "Client", "Company", "Quarry Lane", "Role", "Email"] { XCTAssertTrue(nolan.contains(text), "Missing \(text): \(nolan)") }
        let picker = companies.pickerCompanies
        try capture(MeetCompanyMenu(companies: picker, selected: CompaniesPreview.quarry) { _ in }.padding(40),
                    name: "companies-f5-company-menu", width: 380, height: 440, checkContent: false)
        try capture(MeetCompanyMenu(companies: picker, selected: nil, query: "traf") { _ in }.padding(40),
                    name: "companies-f6-company-menu-search", width: 380, height: 220, checkContent: false)
        let search = try renderedText(MeetCompanyMenu(companies: picker, selected: nil, query: "traf") { _ in })
        // ImageRenderer skips ScrollView content (the matches); the capture above shows them.
        XCTAssertTrue(search.contains("Create company"), search)
        XCTAssertFalse(search.contains("No company"), search)
        try capture(MeetLabelMenu(labels: companies.labels, selected: CompaniesPreview.client) { _ in }.padding(40),
                    name: "companies-label-menu", width: 300, height: 360, checkContent: false)

        let labels = MeetPage(kind: .settings) { LabelsSettingsScreen(companies: companies) }.frame(width: 1222)
        try capture(HStack(spacing: 0) { Color.clear.frame(width: 218); labels }, name: "companies-f7-settings-labels", height: 900)
        let settings = try renderedText(LabelsSettingsScreen(companies: companies).frame(width: 700))
        for text in ["Labels", "Since never adds", "Team", "Client", "Partner", "Friend", "Add label", "People"] {
            XCTAssertTrue(settings.contains(text), "Missing \(text): \(settings)")
        }
        try capture(MeetLucideMenu(items: [.init(id: "r", title: "Rename", icon: "pencil") {}, .init(id: "l", title: "Icon and color", icon: "smile") {},
                                           .init(id: "d", title: "Delete label…", icon: "trash-2", separated: true) {}]) {}.padding(40),
                    name: "companies-f7-label-row-menu", width: 300, height: 220, checkContent: false)
        try capture(MeetLabelLookPicker(label: companies.labels[2]) { _, _ in }.padding(40), name: "companies-f7-icon-color", width: 360, height: 260, checkContent: false)
        try capture(ZStack { labels; MeetLabelDeleteOverlay(name: "Partner", people: 4) }.frame(width: 1222), name: "companies-f8-delete-label", width: 1222, height: 900)
        XCTAssertEqual(Set(MeetLabelLookPicker.icons).count, MeetLabelLookPicker.icons.count, "no duplicate (empty) grid slot")
        XCTAssertTrue(MeetLabelLookPicker.icons.allSatisfy(IconCatalog.shared.containsIcon))
        XCTAssertEqual(MeetCompanyDeleteOverlay.message(domains: 0), "It has no people. This can’t be undone.")
        XCTAssertEqual(MeetLabelDeleteOverlay.message(4), "4 people will lose this label. Their companies, roles and meetings stay as they are.")
    }

    func testEmptyCompanyRowShowsThreeDashesAndSpeaksNone() async throws {
        let emptyCompany = CompanyRecord(id: UUID(), name: "Hollow Corp", description: "", auto: false, domains: ["hollow.test"], createdAt: "", updatedAt: "")
        let emptyRow = CompanyListRow(company: emptyCompany, own: false, people: [], meetingCount: 0, lastMet: nil)
        let emptyText = try renderedText(MeetCompanyListRow(row: emptyRow, lastMet: "").frame(width: 805))
        XCTAssertTrue(emptyText.contains("Hollow Corp"), emptyText)
        XCTAssertEqual(emptyText.filter { $0 == "—" }.count, 3, "Empty people, 0 meetings, and empty last met each show —: \(emptyText)")

        let member = Person(email: "nora@hollow.test", name: "Nora Quill")
        let partialRow = CompanyListRow(company: emptyCompany, own: false, people: [member], meetingCount: 0, lastMet: nil)
        let filledRow = CompanyListRow(company: emptyCompany, own: false, people: [member], meetingCount: 4, lastMet: CompaniesPreview.now)
        XCTAssertEqual(MeetCompanyListRow.spokenLabel(row: emptyRow, lastMet: ""), "Hollow Corp, None, None, None")
        XCTAssertEqual(MeetCompanyListRow.spokenLabel(row: partialRow, lastMet: ""), "Hollow Corp, 1 person, None, None")
        XCTAssertEqual(MeetCompanyListRow.spokenLabel(row: filledRow, lastMet: "Today"), "Hollow Corp, 1 person, 4 meetings, last met Today")

        let filledText = try renderedText(MeetCompanyListRow(row: filledRow, lastMet: "Today").frame(width: 805))
        for expected in ["Hollow Corp", "Today"] {
            XCTAssertTrue(filledText.contains(expected), "Missing \(expected): \(filledText)")
        }
        XCTAssertFalse(filledText.contains("—"), "Populated company row shows no em dash: \(filledText)")
        XCTAssertEqual(filledText.split(whereSeparator: \.isWhitespace).count, 6,
                       "Populated company row renders logo letter, name, avatar initial, tabular count, and last met: \(filledText)")

        // Verify MeetCompanyPeopleStack uses MeetTableEmptyCell with VoiceOver label None when empty.
        let emptyStackDump = viewTreeDump(MeetCompanyPeopleStack(people: []).body)
        XCTAssertTrue(emptyStackDump.contains("MeetTableEmptyCell"), emptyStackDump)
        let emptyCellDump = viewTreeDump(MeetTableEmptyCell().body)
        XCTAssertTrue(emptyCellDump.contains("\"None\""), emptyCellDump)
        XCTAssertTrue(emptyCellDump.contains("AccessibilityAttachmentModifier"), emptyCellDump)
        XCTAssertEqual(descendants(of: MeetCompanyPeopleStack(people: []).body, as: MeetTableEmptyCell.self).count, 1)
        XCTAssertEqual(descendants(of: MeetCompanyPeopleStack(people: [member]).body, as: MeetTableEmptyCell.self).count, 0)

        // When hosted in a GUI session (xcodebuild), also verify live NSAccessibility
        // using an offline stub favicon store (any network call fails the test).
        let faviconStore = try await offlineFaviconStore(caching: ["hollow.test"])
        let (stackWindow, stackHost) = mount(MeetCompanyPeopleStack(people: []).frame(width: 96, height: 24), faviconStore: faviconStore)
        defer { stackWindow.close() }
        await settle(stackHost)
        if !(stackHost.accessibilityChildren() ?? []).isEmpty {
            let labels = accessibleLabels(stackHost)
            XCTAssertTrue(labels.contains("None"), "Empty People cell must expose VoiceOver label None, got: \(labels)")
            XCTAssertFalse(labels.contains("—"), "VoiceOver must not read the em dash character, got: \(labels)")
        }

        var opened = false
        let (rowWindow, rowHost) = mount(MeetCompanyListRow(row: emptyRow, lastMet: "") { opened = true }.frame(width: 805, height: 48),
                                         faviconStore: faviconStore)
        defer { rowWindow.close() }
        await settle(rowHost)
        if let rowButton = accessible(rowHost, { $0.accessibilityRole() == .button }) {
            XCTAssertEqual(rowButton.accessibilityLabel(), "Hollow Corp, None, None, None")
            XCTAssertFalse((rowButton.accessibilityLabel() ?? "").contains("—"))
            XCTAssertTrue(rowButton.accessibilityPerformPress())
            XCTAssertTrue(opened, "Companies row click still opens the company card")
        }
    }

    func testCompanyLogoUsesInjectedFaviconStoreAndNetworkAttemptFailsTestTransport() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("companies-favicon-probe-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let attempted = expectation(description: "Injected failing transport intercepts uncached domain lookup")
        attempted.assertForOverFulfill = false
        let store = FaviconStore(transport: FailingFaviconTransport { _ in attempted.fulfill() }, directory: dir)
        let company = CompanyRecord(id: UUID(), name: "Probe Corp", description: "", auto: false, domains: ["probe.test"], createdAt: "", updatedAt: "")
        let (window, host) = mount(MeetCompanyLogo(company: company).frame(width: 28, height: 28), faviconStore: store)
        defer { window.close() }
        await settle(host)
        await fulfillment(of: [attempted], timeout: 2)
    }

    func testCompaniesListSortsByEveryColumnWithEmptiesLastAndNameTieBreak() {
        let preview = CompaniesPreview.model()
        XCTAssertEqual(preview.sort, .lastMet)
        XCTAssertEqual(preview.rows.map(\.company.displayName),
                       ["Quarry Lane", "trellis.example", "Silverline Studio", "Ridgeway", "Papermill", "legalfirm.test", "Willow", "Larkspur", "Bayside Ventures"])

        func makeCompany(_ name: String, domain: String = "") -> CompanyRecord {
            CompanyRecord(id: UUID(), name: name, description: "", auto: false, domains: domain.isEmpty ? [] : [domain], createdAt: "", updatedAt: "")
        }
        func makePerson(_ name: String, company: UUID) -> PersonSummary {
            let record = PersonRecord(id: UUID(), email: "\(name.lowercased())@example.test", name: name, role: "", companyID: company,
                                      companyManual: false, labelID: nil, about: "", hasPhoto: false, createdAt: "", updatedAt: "")
            return PersonSummary(person: record, meetingsCount: 1, firstMeetingAt: nil, lastMeetingAt: nil)
        }

        let alpha = makeCompany("Alpha", domain: "alpha.test")
        let beta = makeCompany("Beta", domain: "beta.test")
        let gamma = makeCompany("Gamma", domain: "gamma.test")
        let delta = makeCompany("Delta", domain: "delta.test")
        let epsilon = makeCompany("Epsilon", domain: "epsilon.test")
        let unnamed = makeCompany("")

        var directory = PeopleDirectory()
        for company in [alpha, beta, gamma, delta, epsilon, unnamed] { directory.companies[company.id] = company }
        let summaries: [CompanySummary] = [
            CompanySummary(company: epsilon, own: false, people: [], meetingsCount: 0, lastMeetingAt: nil),
            CompanySummary(company: delta, own: false, people: [], meetingsCount: 0, lastMeetingAt: nil),
            CompanySummary(company: gamma, own: false, people: [makePerson("G1", company: gamma.id), makePerson("G2", company: gamma.id), makePerson("G3", company: gamma.id)],
                           meetingsCount: 2, lastMeetingAt: "2026-10-27T12:00:00Z"),
            CompanySummary(company: alpha, own: false, people: [makePerson("A1", company: alpha.id)],
                           meetingsCount: 5, lastMeetingAt: "2026-10-25T12:00:00Z"),
            CompanySummary(company: unnamed, own: false, people: [makePerson("U1", company: unnamed.id)],
                           meetingsCount: 1, lastMeetingAt: "2026-10-20T12:00:00Z"),
            CompanySummary(company: beta, own: false, people: [makePerson("B1", company: beta.id), makePerson("B2", company: beta.id), makePerson("B3", company: beta.id)],
                           meetingsCount: 5, lastMeetingAt: "2026-10-27T12:00:00Z")
        ]

        let people = PeopleModel(store: InMemoryPeopleStore(), timeZone: .gmt, now: { CompaniesPreview.now })
        let store = InMemoryCompaniesStore(directory: directory, summaries: summaries)
        let model = CompaniesModel(store: store, people: people, timeZone: .gmt, now: { CompaniesPreview.now })

        XCTAssertEqual(model.sort, .lastMet)
        XCTAssertEqual(model.rows.map(\.company.displayName), ["Beta", "Gamma", "Alpha", "", "Delta", "Epsilon"],
                       "Last met: most recent first, ties by name, nil dates last by name")
        let pickerOrderByLastMet = model.pickerCompanies.map(\.id)

        model.sort = .name
        XCTAssertEqual(model.rows.map(\.company.displayName), ["Alpha", "Beta", "Delta", "Epsilon", "Gamma", ""],
                       "Name: alphabetical, empty name last")
        XCTAssertEqual(model.pickerCompanies.map(\.id), pickerOrderByLastMet,
                       "Changing list sort must not disturb picker recency order")

        model.sort = .people
        XCTAssertEqual(model.rows.map(\.company.displayName), ["Beta", "Gamma", "Alpha", "", "Delta", "Epsilon"],
                       "People: descending count, ties by name, 0 people last by name")

        model.sort = .meetings
        XCTAssertEqual(model.rows.map(\.company.displayName), ["Alpha", "Beta", "Gamma", "", "Delta", "Epsilon"],
                       "Meetings: descending count, ties by name, 0 meetings last by name")
    }

    func testCompaniesHeaderRendersSortButtonsTooltipsAndSelectedChevron() async throws {
        for selected in CompaniesListSort.allCases {
            var frames: [String: CGRect] = [:]
            let header = MeetCompaniesTableHeader(sort: .constant(selected))
                .frame(width: 805)
                .environment(\.meetNativeControls, false)
                .environment(\.meetMeasureToolbarGlyphs, true)
                .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { frames = anchors.mapValues { proxy[$0] } }()
                        Color.clear
                    }
                }
            let text = try renderedText(header)
            for title in ["Name", "People", "Meetings", "Last met"] {
                XCTAssertTrue(text.contains(title), "Missing header \(title): \(text)")
            }
            for column in CompaniesListSort.allCases {
                let key = "companies-sort-\(column.rawValue)-chevron"
                if column == selected {
                    let rect = try XCTUnwrap(frames[key], "Selected column \(selected) must render a chevron")
                    XCTAssertGreaterThan(rect.width, 0)
                    XCTAssertGreaterThan(rect.height, 0)
                } else {
                    XCTAssertNil(frames[key], "Unselected column \(column) must not render a chevron when \(selected) is selected")
                }
            }
        }

        let companies = CompaniesPreview.model()
        let headerBody = MeetCompaniesTableHeader(sort: Binding(get: { companies.sort }, set: { companies.sort = $0 })).body
        // Each column is the shared MeetSortColumnTitle (People uses it too).
        let titles = descendants(of: headerBody, as: MeetSortColumnTitle.self)
        XCTAssertEqual(titles.map(\.title), ["Name", "People", "Meetings", "Last met"])
        let headerDump = titles.map { viewTreeDump($0.body) }.joined(separator: "\n")
        let expectedColumns: [(title: String, help: String, sort: CompaniesListSort)] = [
            ("Name", "Sort by name", .name),
            ("People", "Sort by people", .people),
            ("Meetings", "Sort by meetings", .meetings),
            ("Last met", "Sort by last met", .lastMet)
        ]
        for column in expectedColumns {
            XCTAssertTrue(headerDump.contains(column.help), "Header must set tooltip \(column.help): \(headerDump)")
        }
        // Each column is the shared MeetInlineButton (a Button with the hover fill).
        let buttonTypes = headerDump.components(separatedBy: "\n").filter { $0.hasPrefix("Button<") || $0.hasPrefix("MeetInlineButton<") }
        XCTAssertEqual(buttonTypes.count, 4, "All 4 Companies header columns must be Button controls")
        // Verify CompaniesListScreen wires $companies.sort into MeetCompaniesTableHeader.
        let screenHeader = try XCTUnwrap(descendants(of: CompaniesListScreen(companies: companies).body, as: MeetCompaniesTableHeader.self).first)
        XCTAssertNotNil(screenHeader.sort, "CompaniesListScreen must pass a sort binding to MeetCompaniesTableHeader")
        XCTAssertEqual(screenHeader.sort?.wrappedValue, .lastMet)
        for column in expectedColumns {
            screenHeader.sort?.wrappedValue = column.sort
            XCTAssertEqual(companies.sort, column.sort)
        }

        // When hosted in a GUI session (xcodebuild), also verify live AX buttons and press actions.
        let faviconStore = try await offlineFaviconStore(caching: companies.rows.compactMap { $0.company.domains.first })
        let (window, host) = mount(CompaniesListScreen(companies: companies).frame(width: 805, height: 300), faviconStore: faviconStore)
        defer { window.close() }
        await settle(host)
        if !(host.accessibilityChildren() ?? []).isEmpty {
            for column in expectedColumns {
                let button = try XCTUnwrap(accessible(host) { $0.accessibilityRole() == .button && $0.accessibilityLabel() == column.title },
                                           "Header column \(column.title) must be an accessible button")
                XCTAssertEqual(button.accessibilityHelp(), column.help, "Header tooltip must be \(column.help)")
                XCTAssertTrue(button.accessibilityPerformPress())
                await settle(host)
                XCTAssertEqual(companies.sort, column.sort, "Pressing \(column.title) must sort Companies by \(column.sort)")
            }
        }
    }

    // MARK: Helpers

    private func signedInModel() async throws -> MeetModel { try await MeetUITestHelpers.signedInModel() }
    private func capture<V: View>(_ view: V, name: String, width: CGFloat = 1440, height: CGFloat, checkContent: Bool = true) throws {
        try MeetUITestHelpers.capture(view, name: name, width: width, height: height, checkContent: checkContent,
                                      renderDirEnv: "MEET_COMPANIES_RENDER_DIR", defaultDirName: "companies-renders")
    }
    private func renderedText<V: View>(_ view: V) throws -> String { try MeetUITestHelpers.renderedText(view) }
    private func offlineFaviconStore(caching hosts: [String]) async throws -> FaviconStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("companies-favicon-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return try await MeetUITestHelpers.makeOfflineFaviconStore(caching: hosts, directory: dir)
    }
    private func mount<V: View>(_ view: V, faviconStore: FaviconStore) -> (NSWindow, NSHostingView<AnyView>) {
        MeetUITestHelpers.mount(view.environment(\.meetFaviconStore, faviconStore), height: 320)
    }
    private func settle(_ host: NSView) async { await MeetUITestHelpers.settle(host) }
    private func accessible(_ object: Any, _ match: (any NSAccessibilityProtocol) -> Bool) -> (any NSAccessibilityProtocol)? {
        MeetUITestHelpers.accessible(object, match)
    }
    private func accessibleLabels(_ object: Any) -> [String] { MeetUITestHelpers.accessibleLabels(object) }
    private func viewTreeDump(_ root: Any) -> String { MeetUITestHelpers.viewTreeDump(root) }
    private func descendants<T>(of value: Any, as type: T.Type) -> [T] { MeetUITestHelpers.descendants(of: value, as: type) }
}
