import AppKit
import SwiftUI
import XCTest
@testable import MeetKit

/// Clickable things in the main window answer hover the same way and click over their whole visible
/// area; the shared shapes hold while a picker is open, stay alike across rows and leave plain things alone.
@MainActor final class HoverAffordanceTests: XCTestCase {
    private var windows: [NSWindow] = []
    override func tearDown() {
        windows.forEach { MeetUITestHelpers.tearDownWindow($0) }
        windows.removeAll()
        super.tearDown()
    }

    // MARK: 1. Whole-area click

    func testThemeVariantsAndIconTabsClickTwoPointsFromEveryEdge() async throws {
        let theme = Box(MeetAppearance.system)
        var frames: [String: CGRect] = [:]
        let (window, host) = mount(MeetAppearanceControl(selection: Binding(get: { theme.value }, set: { theme.value = $0 })).padding(20)) { frames = $0 }
        await MeetUITestHelpers.settle(host)
        for value in MeetAppearance.allCases {
            let frame = try XCTUnwrap(frames["appearance-" + value.rawValue.lowercased()])
            for point in edgePoints(frame) {
                theme.value = value == .dark ? .light : .dark
                try await click(point, window, host)
                XCTAssertEqual(theme.value, value, "\(value) at \(point) in \(frame)")
            }
        }
        var picker: [String: CGRect] = [:]
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "test-hover-\(UUID().uuidString)"))
        let (pWindow, pHost) = mount(MeetNoteIconPicker(recents: RecentIcons(defaults: defaults)), height: 700) { picker = $0 }
        await MeetUITestHelpers.settle(pHost)
        for (tab, other) in [("emojis", "icons"), ("icons", "emojis")] {
            for point in edgePoints(try XCTUnwrap(picker["icon-tab-" + tab])) {
                try await click(center(try XCTUnwrap(picker["icon-tab-" + other])), pWindow, pHost)
                try await click(point, pWindow, pHost)
                XCTAssertEqual(try XCTUnwrap(picker["icon-tab-underline"]).midX, try XCTUnwrap(picker["icon-tab-" + tab]).midX, accuracy: 0.5, "\(tab) at \(point)")
            }
        }
    }

    // MARK: 2 + 4. Hover fills the background and moves nothing

    func testPageIconsPropertiesGroupHeaderAndSortHeadersFillOnHover() async throws {
        let people = PeoplePreview.model(), companies = CompaniesPreview.model(people: people), spaces = SpacesPreview.model()
        people.open(PeoplePreview.nolan)
        let nolan = try XCTUnwrap(people.selectedPerson), company = try XCTUnwrap(companies.company(nolan.companyID))
        let model = try await MeetUITestHelpers.signedInModel()
        let value: (CGRect) -> CGPoint = { CGPoint(x: $0.minX + MeetSpace.s150 + MeetNoteSidebarMetrics.labelWidth + MeetSpace.s100 - 3, y: $0.midY) }
        let outside: (CGRect) -> CGPoint = { CGPoint(x: $0.minX - 3, y: $0.midY) }
        let cases: [(String, AnyView, [(String, (CGRect) -> CGPoint)])] = [
            ("meeting", AnyView(MeetNoteHeader(title: "Quarry sync", date: "")), [("note-icon", outside)]),
            ("document", AnyView(DocumentScreen(model: model, id: UUID())), [("document-icon", outside)]),
            ("person", AnyView(PersonColumn(people: people, companies: companies, person: nolan, openMeeting: { _ in })), [("person-avatar", outside)]),
            ("company", AnyView(CompanyColumn(companies: companies, company: company, openMeeting: { _ in })), [("company-logo", outside)]),
            ("person sidebar", AnyView(PersonSidebar(people: people, companies: companies, person: nolan).environment(\.meetSpaces, spaces)),
             [("person-label", value), ("person-company", value), ("person-role", value), ("person-space", value)]),
            ("company sidebar", AnyView(CompanySidebar(companies: companies, company: company, openPerson: { _ in })), [("company-domain", value)]),
            ("meeting sidebar", AnyView(MeetNoteSidebar(date: "Nov 10", cardID: SpacesPreview.sprint).environment(\.meetSpaces, spaces)),
             [("sidebar-space", value), ("sidebar-event", value)]),
            ("group", AnyView(MeetPromiseGroupHeader(direction: .owe, count: 2)), [("promise-group-header", { CGPoint(x: $0.midX, y: $0.midY) })]),
            ("tables", AnyView(VStack { MeetPeopleTableHeader(sort: .constant(.lastMet)); MeetCompaniesTableHeader(sort: .constant(.lastMet)) }),
             [("people-sort-name", outside), ("companies-sort-name", outside)])
        ]
        for scheme in [ColorScheme.light, .dark] {
            for (name, view, points) in cases {
                let rest = try shot(view, scheme), hover = try shot(view, scheme, hover: true)
                for (id, at) in points {
                    let point = at(try XCTUnwrap(rest.frames[id], "\(name): \(id)"))
                    XCTAssertFalse(same(try rest.pixel(point), try hover.pixel(point)), "\(name) \(id) fills on hover (\(scheme))")
                }
                XCTAssertEqual(rest.frames.keys.sorted(), hover.frames.keys.sorted(), "\(name) (\(scheme))")
                for (id, frame) in rest.frames { assertEqual(frame, try XCTUnwrap(hover.frames[id]), "\(name) \(id) moved on hover (\(scheme))") }
            }
        }
    }

    // MARK: 3. Icon buttons step up on a highlighted row and the gray group header

    func testIconButtonsShowOnHighlightedRowsAndGroupHeader() throws {
        let promise = Promise(title: "Send the deck", direction: .owe, personName: "Robin", createdAt: PeoplePreview.now)
        let cases: [(String, AnyView, String, String)] = [
            ("resource", AnyView(MeetResourceRow(resource: SpacesPreview.resources[0]).frame(width: 388)), "space-resource-remove", "space-resource-row"),
            ("status", AnyView(MeetPromiseRow(promise: promise, counterpart: .init(person: nil, name: "Robin")).frame(width: 700)), "promise-status-button", "promise-row"),
            ("group add", AnyView(MeetPromiseGroupHeader(direction: .owe, count: 2, showsChevron: false).frame(width: 700)), "promise-group-add", "promise-group-header")
        ]
        for scheme in [ColorScheme.light, .dark] {
            for (name, view, button, row) in cases {
                let hover = try shot(view, scheme, hover: true)
                let b = try XCTUnwrap(hover.frames[button], name), r = try XCTUnwrap(hover.frames[row], name)
                let fill = try hover.pixel(CGPoint(x: b.midX, y: b.minY + 1)), around = try hover.pixel(CGPoint(x: r.midX, y: r.minY + 3))
                XCTAssertFalse(same(fill, around), "\(name): the button differs from the row under it (\(scheme))")
            }
        }
    }

    // 4. The comment header stays 20 and card rows 32 with the 24 buttons, before and during hover.
    func testCommentHeaderAndCardRowsKeepTheirHeights() throws {
        let menu = [MeetGlassMenuItem(id: "edit", title: "Edit", icon: .pencil, action: {})]
        let header = MeetPromiseCommentHeader(author: "You", isAgent: false, ownerInitials: "NQ", time: "now", exactTime: "",
                                              edited: false, menu: menu, reply: {}).meetShellMeasurement("comment-header")
        for scheme in [ColorScheme.light, .dark] {
            for hover in [false, true] {
                XCTAssertEqual(try shot(header, scheme, hover: hover).frames["comment-header"]?.height, 20)
                for (id, row) in try cardRows() {
                    let height = id == "company-person-row" ? MeetCompaniesMetrics.personRow : MeetNoteSidebarMetrics.row
                    XCTAssertEqual(try shot(row, scheme, hover: hover).frames[id]?.height, height, id)
                }
            }
        }
    }

    // 5. The fill holds while the picker or menu is open and goes when it closes.
    func testIconAndValueFillHoldWhileOpen() throws {
        for scheme in [ColorScheme.light, .dark] {
            for open in [true, false] {
                let views: [(AnyView, CGPoint)] = [
                    (AnyView(MeetPageIconButton(label: "Change icon", open: open, action: {}) { Color.red.frame(width: 32, height: 32) }.padding(8)), CGPoint(x: 20, y: 40)),
                    (AnyView(MeetInlineButton(open: open, action: {}) { Text("Client") }.padding(8)), CGPoint(x: 20, y: 36))
                ]
                for (view, point) in views {
                    let filled = !same(try shot(view, scheme).pixel(point), try shot(Color.clear.frame(width: 1, height: 1), scheme).pixel(CGPoint(x: 0.25, y: 0.25)))
                    XCTAssertEqual(filled, open, "open \(open) (\(scheme))")
                }
            }
        }
    }

    // 6. Every clickable card row fills 4 pt in from the card edges with radius 7.
    func testCardRowsShareOneHighlightShape() throws {
        let width = MeetNoteSidebarMetrics.width - MeetNoteSidebarMetrics.trailing
        for scheme in [ColorScheme.light, .dark] {
            for (id, row) in try cardRows() {
                let shot = try shot(row, scheme, hover: true), frame = try XCTUnwrap(shot.frames[id], id)
                let fill = try shot.pixel(CGPoint(x: frame.minX + 5, y: frame.midY))
                let probe: (CGFloat, CGFloat) throws -> Bool = { x, y in self.same(try shot.pixel(CGPoint(x: frame.minX + x, y: y)), fill) }
                XCTAssertFalse(try probe(3, frame.midY), "\(id): starts 4 in (\(scheme))")
                XCTAssertTrue(try probe(width - 5, frame.midY), "\(id): ends 4 in (\(scheme))")
                XCTAssertFalse(try probe(width - 3, frame.midY), "\(id): ends 4 in (\(scheme))")
                XCTAssertFalse(try probe(5, frame.minY + 0.5), "\(id): rounded corner (\(scheme))")
                XCTAssertTrue(try probe(12, frame.minY + 0.5), "\(id): radius 7 (\(scheme))")
            }
        }
    }

    // 7. A header that does not collapse and a property that does not change stay as they are.
    func testPlainGroupHeaderAndPropertyDoNotAnswerHover() throws {
        let views: [AnyView] = [
            AnyView(MeetPromiseGroupHeader(direction: .owe, count: 2, showsChevron: false).frame(width: 600)),
            AnyView(MeetProperty(label: "Meeting", editable: false, spokenValue: "Weekly", open: .constant(false)) { Text("Weekly") } picker: { EmptyView() }.frame(width: 388))
        ]
        for scheme in [ColorScheme.light, .dark] {
            for view in views {
                let rest = try shot(view, scheme), hover = try shot(view, scheme, hover: true)
                XCTAssertTrue(same(try rest.pixel(CGPoint(x: 300, y: 32)), try hover.pixel(CGPoint(x: 300, y: 32))), "\(scheme)")
                XCTAssertTrue(same(try rest.pixel(CGPoint(x: 16 + 92, y: 32)), try hover.pixel(CGPoint(x: 16 + 92, y: 32))), "\(scheme)")
            }
        }
    }

    // 8. «✕» on a resource only removes it; «+» on a group only adds.
    func testRowButtonsDoOnlyTheirOwnAction() async throws {
        var opened = 0, removed = 0, toggled = 0, added = 0
        var frames: [String: CGRect] = [:]
        let (window, host) = mount(VStack(spacing: 0) {
            MeetResourceRow(resource: SpacesPreview.resources[0], remove: { removed += 1 }, open: { _ in opened += 1 }).frame(width: 388)
            MeetPromiseGroupHeader(direction: .owe, count: 2, toggle: { toggled += 1 }, add: { added += 1 }).frame(width: 600)
        }.padding(20), width: 700, hover: true) { frames = $0 }
        await MeetUITestHelpers.settle(host)
        try await click(center(try XCTUnwrap(frames["space-resource-remove"])), window, host)
        XCTAssertEqual([opened, removed], [0, 1])
        try await click(center(try XCTUnwrap(frames["promise-group-add"])), window, host)
        XCTAssertEqual([toggled, added], [0, 1])
        let header = try XCTUnwrap(frames["promise-group-header"])
        try await click(CGPoint(x: header.minX + 60, y: header.midY), window, host)
        XCTAssertEqual([toggled, added], [1, 1])
    }

    private func cardRows() throws -> [(String, AnyView)] {
        let people = PeoplePreview.model(), companies = CompaniesPreview.model(people: people)
        let row = try XCTUnwrap(companies.peopleRows(CompaniesPreview.quarry).first)
        let link = MeetParticipantLink(participants: { _ in [] }, open: { _ in })
        let promiseLink = PromiseLink(id: UUID(), promiseID: UUID(), url: "https://linear.app/example/issue/I-203", urlKey: "", title: "I-203 Deck", createdAt: "")
        let width = MeetNoteSidebarMetrics.width - MeetNoteSidebarMetrics.trailing
        return [
            ("participant-link", AnyView(MeetParticipantRow(person: row.person).environment(\.meetParticipantLink, link))),
            ("company-person-row", AnyView(MeetCompanyPersonRow(row: row))),
            ("space-resource-row", AnyView(MeetResourceRow(resource: SpacesPreview.resources[0]))),
            ("promise-link-row", AnyView(MeetPromiseLinkRow(link: promiseLink).meetShellMeasurement("promise-link-row"))),
            ("sidebar-add-row", AnyView(MeetSidebarAddRow(title: "Add person") {}))
        ].map { ($0.0, AnyView($0.1.frame(width: width))) }
    }
    // MARK: - Helpers

    private final class Box<Value> { var value: Value; init(_ value: Value) { self.value = value } }
    private struct Shot {
        let frames: [String: CGRect]
        let bitmap: NSBitmapImageRep
        func pixel(_ point: CGPoint) throws -> NSColor {
            try XCTUnwrap(bitmap.colorAt(x: Int(point.x * 2), y: Int(point.y * 2))?.usingColorSpace(.sRGB), "\(point)")
        }
    }
    private func shot<V: View>(_ view: V, _ scheme: ColorScheme, hover: Bool = false) throws -> Shot {
        var frames: [String: CGRect] = [:]
        // A fixed top-aligned frame: a long page column would otherwise lose its top in the image.
        let content = view.padding(16).frame(width: 760, height: 640, alignment: .topLeading).clipped()
            .background(MeetColor.bgMain.color)
            .environment(\.meetPreviewState, hover ? .hover : nil)
            .environment(\.meetNativeControls, false).environment(\.meetMeasureToolbarGlyphs, true).environment(\.colorScheme, scheme)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in let _ = { frames = anchors.mapValues { proxy[$0] } }(); Color.clear }
            }
        var image: CGImage?
        try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)).performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: content); renderer.scale = 2; image = renderer.cgImage
        }
        return Shot(frames: frames, bitmap: NSBitmapImageRep(cgImage: try XCTUnwrap(image)))
    }
    private func same(_ a: NSColor, _ b: NSColor) -> Bool {
        zip([a.redComponent, a.greenComponent, a.blueComponent], [b.redComponent, b.greenComponent, b.blueComponent]).allSatisfy { abs($0 - $1) < 1.5 / 255 }
    }
    private func assertEqual(_ a: CGRect, _ b: CGRect, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        for (x, y) in [(a.minX, b.minX), (a.minY, b.minY), (a.width, b.width), (a.height, b.height)] {
            XCTAssertEqual(x, y, accuracy: 0.5, message, file: file, line: line)
        }
    }
    private func edgePoints(_ frame: CGRect) -> [CGPoint] {
        [CGPoint(x: frame.minX + 2, y: frame.midY), CGPoint(x: frame.maxX - 2, y: frame.midY),
         CGPoint(x: frame.midX, y: frame.minY + 2), CGPoint(x: frame.midX, y: frame.maxY - 2)]
    }
    private func center(_ frame: CGRect) -> CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
    /// `hover` forces the hover look (the resource «✕») without a real pointer.
    private func mount<V: View>(_ view: V, width: CGFloat = 600, height: CGFloat = 200, hover: Bool = false,
                                frames: @escaping ([String: CGRect]) -> Void) -> (NSWindow, NSView) {
        MeetTextRendering.configure()
        let root = view.frame(width: width, height: height, alignment: .topLeading).background(MeetColor.bgMain.color)
            .environment(\.meetPreviewState, hover ? .hover : nil).environment(\.meetNativeControls, true).environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { a in GeometryReader { p in let _ = { frames(a.mapValues { p[$0] }) }(); Color.clear } }
        let (window, host) = MeetUITestHelpers.makeWindow(rootView: root, width: width, height: height)
        window.makeKeyAndOrderFront(nil); windows.append(window)
        return (window, host)
    }
    /// SwiftUI frames are top-left; window points are bottom-left.
    private func click(_ point: CGPoint, _ window: NSWindow, _ host: NSView) async throws {
        await MeetUITestHelpers.settle(host)
        let location = NSPoint(x: point.x, y: host.bounds.height - point.y)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
        }
        await MeetUITestHelpers.settle(host)
    }
}
