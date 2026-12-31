import AppKit
import PDFKit
import SwiftUI
import XCTest
@testable import MeetKit

/// One meeting row everywhere, one top bar for every section, no grip dot on the sidebar edge.
@MainActor final class PageEdges336Tests: XCTestCase {
    private let title90 = String(String(repeating: "Quarterly roadmap review with the platform team ", count: 2).prefix(90))

    // 1. The title takes the free width and truncates only before the time.
    func testLongTitleShowsWholeWhenThereIsRoomAndTruncatesOnlyBeforeTheTime() throws {
        XCTAssertEqual(title90.count, 90)
        let natural = try frames(Text(title90).meetText(.bodyStrong).fixedSize().meetShellMeasurement("natural"))["natural"]!.width
        let wide = try frames(MeetNoteRow(title: title90, time: "09:00").frame(width: 900))
        XCTAssertEqual(try XCTUnwrap(wide["note-row-title"]).width, natural, accuracy: 0.5, "900: the whole title")
        XCTAssertEqual(try pdfText(MeetNoteRow(title: title90, time: "09:00").frame(width: 900)).contains(title90), true)
        let narrow = try frames(MeetNoteRow(title: title90, time: "09:00").frame(width: 668))
        let title = try XCTUnwrap(narrow["note-row-title"]), time = try XCTUnwrap(narrow["note-row-time"])
        XCTAssertLessThan(title.width, natural, "668: the title is shortened")
        XCTAssertEqual(time.width, MeetSize.noteTime)
        XCTAssertGreaterThanOrEqual(time.minX - title.maxX, MeetHomeMetrics.rowGap - 0.5, "nothing overlaps the time")
        let time09 = try pdfText(Text("09:00").meetText(.body).monospacedDigit().fixedSize()).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(try pdfText(MeetNoteRow(title: title90, time: "09:00").frame(width: 668)).contains(time09), "the time stays whole")
    }

    // 2. Home, person, company and space draw one row: same icon, title and time places, 44 high.
    func testMeetingRowIsTheHomeRowOnEveryPage() throws {
        let meeting = PersonMeeting(id: UUID(), title: "Partner sync", start: PeoplePreview.now, end: PeoplePreview.now,
                                    summary: "Agreed on the pilot scope and the next call.")
        let bare = PersonMeeting(id: meeting.id, title: meeting.title, start: meeting.start, end: meeting.end)
        let home = try frames(MeetNoteRow(title: "Partner sync", time: "14:00").frame(width: 700))
        let page = try frames(MeetNoteRow(meeting: bare, time: "14:00", action: {}).frame(width: 700))
        let withSummary = try frames(MeetNoteRow(meeting: meeting, time: "14:00", action: {}).frame(width: 700))
        for id in ["note-row-icon", "note-row-title", "note-row-time"] {
            XCTAssertEqual(page[id], home[id], id)
            XCTAssertEqual(withSummary[id], home[id], "the summary goes under, the first line stays: \(id)")
        }
        XCTAssertEqual(try bitmap(MeetNoteRow(meeting: bare, time: "14:00", action: {}).frame(width: 700)).size.height, 44)
        let summary = try XCTUnwrap(withSummary["note-row-summary"])
        XCTAssertEqual(summary.minX, try XCTUnwrap(home["note-row-title"]).minX, "the summary starts under the title")
        XCTAssertGreaterThan(try bitmap(MeetNoteRow(meeting: meeting, time: "14:00", action: {}).frame(width: 700)).size.height, 44)
        XCTAssertEqual(MeetNoteRow.spokenLabel(title: "Partner sync", time: "14:00"), "Partner sync, 14:00")
    }

    // 3 and 4. Every section bar: 42 high, content at 16 / 152 (window), the card toggle 12 from the edge.
    func testEverySectionBarHasOneHeightAndTheSameEdges() throws {
        let model = MeetModel(source: ImportSource([[]]), database: try MeetDatabase(url: nil), preferences: MemoryFeedPreferences(Date()))
        let person = try XCTUnwrap(PeoplePreview.people.first)
        let company = try XCTUnwrap(CompaniesPreview.companies.first)
        let spaces = SpacesPreview.model()
        let space = try XCTUnwrap(spaces.space(SpacesPreview.platform))
        let empty = SpacesPreview.model(store: SpacesPreview.emptyInboxStore()); empty.showInbox()
        func bars(_ collapsed: Bool, _ fullScreen: Bool) -> [(String, Bool, AnyView)] {
            [("meetings-toolbar", false, AnyView(MeetMeetingsToolbar(model: model, collapsed: collapsed, fullScreen: fullScreen))),
             ("section-toolbar", false, AnyView(MeetSectionToolbar(title: "People", collapsed: collapsed, fullScreen: fullScreen))),
             ("promises-toolbar", false, AnyView(MeetPromisesToolbar(collapsed: collapsed, fullScreen: fullScreen))),
             ("inbox-list-bar", false, AnyView(InboxScreen(spaces: empty, collapsed: collapsed, fullScreen: fullScreen).frame(height: 400))),
             ("person-top-bar", true, AnyView(MeetPersonTopBar(person: person, collapsed: collapsed, fullScreen: fullScreen))),
             ("company-top-bar", true, AnyView(MeetCompanyTopBar(company: company, collapsed: collapsed, fullScreen: fullScreen))),
             ("space-top-bar", true, AnyView(MeetSpaceTopBar(space: space, collapsed: collapsed, fullScreen: fullScreen))),
             ("promise-top-bar", true, AnyView(MeetPromiseTopBar(title: "Send the deck", collapsed: collapsed, fullScreen: fullScreen)))]
        }
        for (collapsed, fullScreen) in [(false, false), (true, false), (true, true)] {
            for (id, card, bar) in bars(collapsed, fullScreen) {
                let shot = try frames(MeetMainPanel(insetLeading: collapsed) {
                    VStack(spacing: 0) { bar; Spacer(minLength: 0) }
                }.frame(width: 960, height: 400))
                let panel = try XCTUnwrap(shot["main-panel"]), frame = try XCTUnwrap(shot[id], id)
                XCTAssertEqual(frame.height, MeetSize.topBar, id)
                if card {
                    XCTAssertEqual(panel.maxX - (try XCTUnwrap(shot["note-sidebar-toggle"], id)).maxX, 12, "\(id) card toggle")
                }
                guard let content = shot[id + "-leading"] else { XCTFail("\(id): no shared bar"); continue }
                let start = collapsed ? (fullScreen ? 84 : 152) : 16 as CGFloat
                XCTAssertEqual(content.minX - (collapsed ? 0 : panel.minX), start, "\(id) collapsed \(collapsed) full screen \(fullScreen)")
            }
        }
    }

    func testRightCardStartsAtOneHeightOnEveryPage() throws {
        let key = MeetNoteSidebarMetrics.storageKey
        let stored = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer { UserDefaults.standard.set(stored, forKey: key) }
        let person = try XCTUnwrap(PeoplePreview.people.first)
        let company = try XCTUnwrap(CompaniesPreview.companies.first)
        let space = try XCTUnwrap(SpacesPreview.model().space(SpacesPreview.platform))
        let bars: [AnyView] = [AnyView(MeetPersonTopBar(person: person)), AnyView(MeetCompanyTopBar(company: company)),
                               AnyView(MeetSpaceTopBar(space: space)), AnyView(MeetPromiseTopBar(title: "Send the deck"))]
        let tops = try bars.map { bar in
            try XCTUnwrap(frames(MeetNotePage(back: {}, sidebar: AnyView(Color.red.frame(height: 60)), topBar: bar) { Color.clear }
                .frame(width: 1280, height: 500))["note-sidebar-panel"]).minY
        }
        XCTAssertEqual(Set(tops).count, 1, "card tops \(tops)")
    }

    // 5. The sidebar edge has no grip dot in either theme.
    func testSidebarEdgeHasNoDotInEitherTheme() throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let controller = MeetSplitViewController(sidebar: AnyView(MeetColor.bgSidebar.color), content: AnyView(MeetColor.bgMain.color),
                                                     colorScheme: appearance == .aqua ? .light : .dark)
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 640),
                                  styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.contentViewController = controller
            window.setContentSize(CGSize(width: 960, height: 640))
            defer { window.close() }
            let split = controller.splitView
            split.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(split.bitmapImageRepForCachingDisplay(in: split.bounds))
            split.cacheDisplay(in: split.bounds, to: rep)
            let scale = CGFloat(rep.pixelsWide) / split.bounds.width
            let edge = Int(MeetLayout.sidebar * scale)
            var odd: [Int] = []
            for y in stride(from: 0, to: rep.pixelsHigh, by: 1) {
                let left = try XCTUnwrap(rep.colorAt(x: edge - Int(8 * scale), y: y)?.usingColorSpace(.deviceRGB))
                let right = try XCTUnwrap(rep.colorAt(x: edge + Int(8 * scale), y: y)?.usingColorSpace(.deviceRGB))
                for x in (edge - Int(3 * scale))...(edge + Int(3 * scale)) {
                    let color = try XCTUnwrap(rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
                    if !same(color, left), !same(color, right) { odd.append(y); break }
                }
            }
            XCTAssertTrue(odd.isEmpty, "\(appearance.rawValue): odd pixels on the edge at rows \(odd.prefix(8))")
        }
    }

    // 6. Person, company and space icons stand at one height and one inset.
    func testPageIconsOfPersonCompanyAndSpaceLineUp() throws {
        let people = PeoplePreview.model()
        let person = try XCTUnwrap(PeoplePreview.people.first)
        let companies = CompaniesPreview.model()
        let company = try XCTUnwrap(CompaniesPreview.companies.first)
        let spaces = SpacesPreview.model()
        let space = try XCTUnwrap(spaces.space(SpacesPreview.platform))
        let icons = [
            try XCTUnwrap(frames(PersonColumn(people: people, person: person, openMeeting: { _ in }).frame(width: 700))["person-avatar"]),
            try XCTUnwrap(frames(CompanyColumn(companies: companies, company: company, openMeeting: { _ in }).frame(width: 700))["company-logo"]),
            try XCTUnwrap(frames(SpaceColumn(spaces: spaces, space: space, openMeeting: { _ in }).frame(width: 700))["space-icon"])
        ]
        XCTAssertEqual(Set(icons.map(\.minY)).count, 1, "icon tops \(icons.map(\.minY))")
        XCTAssertEqual(Set(icons.map(\.minX)).count, 1, "icon insets \(icons.map(\.minX))")
    }

    // 7. The sort chevron does not move the word; group titles start over the row text.
    func testSortChevronDoesNotMoveTheWord() throws {
        for column in PeopleListSort.allCases {
            let places = try PeopleListSort.allCases.map { sort in
                try XCTUnwrap(frames(MeetPeopleTableHeader(sort: .constant(sort)).frame(width: 800))["people-sort-\(column.rawValue)-title"])
            }
            XCTAssertEqual(Set(places.map(\.minX)).count, 1, "People \(column): \(places.map(\.minX))")
        }
        for column in CompaniesListSort.allCases {
            let places = try CompaniesListSort.allCases.map { sort in
                try XCTUnwrap(frames(MeetCompaniesTableHeader(sort: .constant(sort)).frame(width: 800))["companies-sort-\(column.rawValue)-title"])
            }
            XCTAssertEqual(Set(places.map(\.minX)).count, 1, "Companies \(column): \(places.map(\.minX))")
        }
    }

    func testPromiseGroupTitleStartsOverTheRowText() throws {
        let promise = Promise(title: "Send the deck", direction: .owe, personName: "Avery Chen", createdAt: PeoplePreview.now)
        let list = try frames(VStack(alignment: .leading, spacing: 0) {
            MeetPromiseGroupHeader(direction: .owe, count: 1)
            MeetPromiseRow(promise: promise, counterpart: PromiseCounterpart(person: nil, name: "Avery Chen"))
        }.frame(width: 700))
        XCTAssertEqual(try XCTUnwrap(list["promise-group-title"]).minX, try XCTUnwrap(list["promise-row-title"]).minX)
    }

    /// On the meeting tab the plain group title starts over the rows' status glyphs.
    func testMeetingTabGroupTitleStartsOverTheStatusGlyph() throws {
        let promise = Promise(title: "Send the deck", direction: .owe, personName: "Avery Chen", createdAt: PeoplePreview.now)
        let tab = try frames(VStack(alignment: .leading, spacing: 0) {
            MeetPromiseGroupHeader(direction: .owe, count: 1, showsChevron: false)
            MeetPromiseRow(promise: promise, counterpart: PromiseCounterpart(person: nil, name: "Avery Chen"), showsMeeting: false, compact: true)
        }.frame(width: 700))
        // The glyph is centred on its button.
        let glyph = try XCTUnwrap(tab["promise-status-button"]).midX - MeetSize.iconSm / 2
        XCTAssertEqual(try XCTUnwrap(tab["promise-group-title"]).minX, glyph)
    }

    func testSpacePromiseHighlightReachesAsFarAsTheMeetingRows() throws {
        let spaces = SpacesPreview.model()
        spaces.open(SpacesPreview.product)
        let space = try XCTUnwrap(spaces.selectedSpace)
        XCTAssertFalse(spaces.openPromises(space.id).isEmpty); XCTAssertFalse(spaces.days(for: space.id).isEmpty)
        let shot = try frames(SpaceColumn(spaces: spaces, space: space, openMeeting: { _ in }).frame(width: 700))
        // Meeting rows start at the group label and their highlight reaches 12 beyond it.
        let promise = try XCTUnwrap(shot["promise-row"]), label = try XCTUnwrap(shot["feed-group-label"])
        XCTAssertEqual(promise.minX, label.minX - MeetSpace.s150)
        XCTAssertEqual(try XCTUnwrap(shot["note-row-icon"]).minX, label.minX)
    }

    // 8. Company page: a participant opens the person, the rest of the row the meeting; extra people fold into «+N».
    func testCompanyRowParticipantOpensPersonAndRowOpensMeeting() async throws {
        let people = Array(CompaniesPreview.quarryPeople)
        let meeting = PersonMeeting(id: UUID(), title: "Venue walkthrough", start: CompaniesPreview.now, end: CompaniesPreview.now,
                                    summary: "Picked the hall and the dates.")
        let link = MeetParticipantLink(participants: { _ in [] }) { _ in }
        let shot = try frames(MeetNoteRow(meeting: meeting, time: "14:00", people: people, action: {})
            .environment(\.meetParticipantLink, link).frame(width: 700))
        XCTAssertNotNil(shot["avatar-overflow"], "five people show three and «+2», as on Meetings")
        XCTAssertNotNil(shot["slot-avatar-0"], "the people are live buttons over the row")

        var opened: [UUID] = [], meetingOpened = 0
        let live = MeetParticipantLink(participants: { _ in [] }) { opened.append($0.id) }
        let (window, host) = MeetUITestHelpers.mount(MeetNoteRow(meeting: meeting, time: "14:00", people: [people[0]]) { meetingOpened += 1 }
            .environment(\.meetParticipantLink, live).frame(width: 700))
        defer { window.close() }
        await MeetUITestHelpers.settle(host)
        let meetingRow: (any NSAccessibilityProtocol) -> Bool = { $0.accessibilityRole() == .button && ($0.accessibilityLabel() ?? "").contains("Venue walkthrough") }
        // Only a missing tree skips; a row without its participant button fails.
        guard MeetUITestHelpers.accessible(host, meetingRow) != nil else {
            throw XCTSkip("SwiftUI accessibility tree is unavailable in headless test runs; opt in with MEET_HOST_UI_TESTS=1")
        }
        let avatar = try XCTUnwrap(MeetUITestHelpers.accessible(host) { $0.accessibilityLabel() == people[0].displayName },
                                   "The meeting row is there, its participant button is not")
        XCTAssertTrue(avatar.accessibilityPerformPress())
        await MeetUITestHelpers.settle(host)
        XCTAssertEqual(opened, [people[0].id]); XCTAssertEqual(meetingOpened, 0)
        let row = try XCTUnwrap(MeetUITestHelpers.accessible(host, meetingRow))
        XCTAssertTrue(row.accessibilityPerformPress())
        await MeetUITestHelpers.settle(host)
        XCTAssertEqual(meetingOpened, 1); XCTAssertEqual(opened, [people[0].id])
    }

    // Helpers

    private func same(_ a: NSColor, _ b: NSColor) -> Bool {
        abs(a.redComponent - b.redComponent) < 0.02 && abs(a.greenComponent - b.greenComponent) < 0.02
            && abs(a.blueComponent - b.blueComponent) < 0.02
    }
    private func bitmap<V: View>(_ view: V) throws -> NSImage {
        try XCTUnwrap(ImageRenderer(content: view).nsImage)
    }
    private func frames<V: View>(_ view: V) throws -> [String: CGRect] {
        var result: [String: CGRect] = [:]
        _ = try XCTUnwrap(ImageRenderer(content: view.environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { result = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }).cgImage)
        return result
    }
    private func pdfText<V: View>(_ view: V) throws -> String {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view).render { size, draw in
            var bounds = CGRect(origin: .zero, size: size)
            let context = CGContext(consumer: consumer, mediaBox: &bounds, nil)!
            context.beginPDFPage(nil); draw(context); context.endPDFPage(); context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data)?.string)
    }
}
