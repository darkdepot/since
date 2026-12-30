import XCTest
import SwiftUI
import AppKit
import PDFKit
import UniformTypeIdentifiers
@testable import MeetKit

/// Spaces drag-to-reorder (sidebar and Settings › Spaces): the index maths the drop uses,
/// the model moves over the stores, and the Settings page and a drag in progress rendered
/// in both themes.
@MainActor final class SpacesReorderTests: XCTestCase {

    // MARK: Index maths

    func testSlotFollowsThePointerAndClampsToTheList() {
        // Sidebar rows: 32 tall, 1 apart. Settings rows: 48, no gap.
        XCTAssertEqual(MeetReorder.slot(y: 0, pitch: 33, count: 4), 0)
        XCTAssertEqual(MeetReorder.slot(y: 32.9, pitch: 33, count: 4), 0)
        XCTAssertEqual(MeetReorder.slot(y: 33, pitch: 33, count: 4), 1)
        XCTAssertEqual(MeetReorder.slot(y: 131, pitch: 33, count: 4), 3, "the last row")
        XCTAssertEqual(MeetReorder.slot(y: 500, pitch: 33, count: 4), 3, "below the list is the last place")
        XCTAssertEqual(MeetReorder.slot(y: -20, pitch: 33, count: 4), 0, "above the list is the first place")
        XCTAssertEqual(MeetReorder.slot(y: 100, pitch: 48, count: 4), 2)
        XCTAssertEqual(MeetReorder.slot(y: 10, pitch: 48, count: 0), 0, "an empty list")
        XCTAssertEqual(MeetReorder.slot(y: .nan, pitch: 48, count: 3), 0)
        XCTAssertEqual(MeetReorder.slot(y: 10, pitch: 0, count: 3), 0)
    }

    func testJitterUnderTheSlopIsAClick() {
        // A click with 1-2 pt jitter must still open the space.
        XCTAssertTrue(MeetReorder.isClick(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 11.5, y: 11), slop: MeetReorderMetrics.clickSlop))
        XCTAssertTrue(MeetReorder.isClick(from: .zero, to: CGPoint(x: 2, y: 2), slop: MeetReorderMetrics.clickSlop))
        XCTAssertFalse(MeetReorder.isClick(from: .zero, to: CGPoint(x: 0, y: 4), slop: MeetReorderMetrics.clickSlop))
        XCTAssertFalse(MeetReorder.isClick(from: .zero, to: CGPoint(x: 0, y: 32), slop: MeetReorderMetrics.clickSlop))
    }

    func testDropBelowTheLastRowPutsItLast() {
        // The sidebar keeps taking the drop below the list (dropTail), where y is past the rows.
        let pitch = MeetSize.controlSm + MeetLayout.sidebarItemGap
        XCTAssertEqual(MeetReorder.slot(y: pitch * 4 + MeetReorderMetrics.sidebarDropTail - 1, pitch: pitch, count: 4), 3)
        XCTAssertGreaterThan(MeetReorderMetrics.sidebarDropTail, 0)
    }

    func testMovedTakesOutAndPutsBack() {
        let ids = ["A", "B", "C", "Personal"]
        XCTAssertEqual(MeetReorder.moved(ids, "A", to: 3), ["B", "C", "Personal", "A"], "first to last")
        XCTAssertEqual(MeetReorder.moved(ids, "Personal", to: 0), ["Personal", "A", "B", "C"], "last (Personal) to first")
        XCTAssertEqual(MeetReorder.moved(ids, "B", to: 2), ["A", "C", "B", "Personal"])
        XCTAssertEqual(MeetReorder.moved(ids, "C", to: 1), ["A", "C", "B", "Personal"])
        XCTAssertEqual(MeetReorder.moved(ids, "B", to: 1), ids, "the same place")
        XCTAssertEqual(MeetReorder.moved(ids, "B", to: 99), ["A", "C", "Personal", "B"], "clamped to the end")
        XCTAssertEqual(MeetReorder.moved(ids, "B", to: -5), ["B", "A", "C", "Personal"], "clamped to the start")
        XCTAssertEqual(MeetReorder.moved(ids, "Z", to: 0), ids, "an unknown row leaves the order")
        XCTAssertEqual(MeetReorder.moved(["A"], "A", to: 0), ["A"])
    }

    func testMoveByOneStopsAtTheEdges() {
        let ids = ["A", "B", "Personal"]
        XCTAssertEqual(MeetReorder.moved(ids, "B", by: -1), ["B", "A", "Personal"])
        XCTAssertEqual(MeetReorder.moved(ids, "B", by: 1), ["A", "Personal", "B"])
        XCTAssertEqual(MeetReorder.moved(ids, "Personal", by: -1), ["A", "Personal", "B"])
        XCTAssertNil(MeetReorder.moved(ids, "A", by: -1), "the first has no Move up")
        XCTAssertNil(MeetReorder.moved(ids, "Personal", by: 1), "the last has no Move down")
        XCTAssertNil(MeetReorder.moved(ids, "B", by: 0))
        XCTAssertNil(MeetReorder.moved(ids, "Z", by: 1))
    }

    func testDrawnOrderDuringADrag() {
        let a = UUID(), b = UUID(), c = UUID()
        typealias List = MeetReorderList<SpaceRecord, EmptyView>
        XCTAssertEqual(List.order([a, b, c], dragging: nil, target: nil), [a, b, c])
        XCTAssertEqual(List.order([a, b, c], dragging: a, target: nil), [a, b, c], "outside the list the order stays")
        XCTAssertEqual(List.order([a, b, c], dragging: a, target: 2), [b, c, a], "the others slide up to open the slot")
        XCTAssertEqual(List.order([a, b, c], dragging: c, target: 0), [c, a, b])
        // Over the dragged row's own drawn place the order does not change: no flicker.
        let drawn = List.order([a, b, c], dragging: a, target: 1)
        let pointer = MeetReorder.slot(y: 1.5 * 33, pitch: 33, count: 3)
        XCTAssertEqual(drawn[pointer], a)
        XCTAssertEqual(List.order([a, b, c], dragging: a, target: pointer), drawn)
    }

    func testDragPayloadIsPrivateToMeet() throws {
        let id = UUID()
        let provider = MeetReorderList<SpaceRecord, EmptyView>.provider(id)
        XCTAssertEqual(provider.registeredTypeIdentifiers, [UTType.meetReorderRow.identifier], "no text: editors and Finder refuse it")
        let loaded = expectation(description: "payload")
        _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.meetReorderRow.identifier) { data, _ in
            XCTAssertEqual(data.flatMap { String(data: $0, encoding: .utf8) }, id.uuidString)
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 2)
    }

    // MARK: Model

    func testModelMovesPersonalFirstToLastAndSkipsTheSamePlace() {
        let spaces = SpacesPreview.model()
        XCTAssertEqual(spaces.spaces.map(\.name), ["Mobile App", "Platform", "Cabin Build", "Personal"])
        XCTAssertTrue(spaces.move(SpacesPreview.personal, to: 0))
        XCTAssertEqual(spaces.spaces.map(\.name), ["Personal", "Mobile App", "Platform", "Cabin Build"], "Personal moves like any space")
        XCTAssertTrue(spaces.move(SpacesPreview.personal, to: 3))
        XCTAssertEqual(spaces.spaces.map(\.name), ["Mobile App", "Platform", "Cabin Build", "Personal"])
        XCTAssertTrue(spaces.move(SpacesPreview.product, to: 3), "first to last")
        XCTAssertEqual(spaces.spaces.map(\.name), ["Platform", "Cabin Build", "Personal", "Mobile App"])
        XCTAssertFalse(spaces.move(SpacesPreview.cabin, to: 1), "the same place writes nothing")
        XCTAssertFalse(spaces.move(UUID(), to: 0))
        XCTAssertTrue(spaces.move(SpacesPreview.cabin, by: -1))
        XCTAssertEqual(spaces.spaces.map(\.name), ["Cabin Build", "Platform", "Personal", "Mobile App"])
        XCTAssertFalse(spaces.canMove(SpacesPreview.cabin, by: -1))
        XCTAssertFalse(spaces.move(SpacesPreview.cabin, by: -1), "nothing above the first")
        XCTAssertFalse(spaces.canMove(SpacesPreview.product, by: 1))
        XCTAssertTrue(spaces.canMove(SpacesPreview.product, by: -1))
        XCTAssertNil(spaces.editError)
    }

    func testMovePersistsInTheDatabaseInSidebarOrder() throws {
        let db = try MeetDatabase(url: nil)
        let work = try db.createSpace(name: "Work").id
        let garden = try db.createSpace(name: "Garden").id
        let store = DatabaseSpacesStore(database: db, context: .init(timeZone: .gmt))
        let spaces = SpacesModel(store: store, timeZone: .gmt)
        XCTAssertEqual(spaces.spaces.map(\.name), ["Personal", "Work", "Garden"])
        XCTAssertTrue(spaces.move(garden, to: 0))
        XCTAssertEqual(try db.spaces().map(\.name), ["Garden", "Personal", "Work"], "stored positions")
        XCTAssertEqual(try db.spaces().map(\.position), [0, 1, 2])
        // The window's list follows the database observation.
        let deadline = Date().addingTimeInterval(3)
        while spaces.spaces.map(\.id) != [garden, MeetDatabase.personalSpaceID, work], Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(spaces.spaces.map(\.name), ["Garden", "Personal", "Work"])
        XCTAssertTrue(spaces.move(MeetDatabase.personalSpaceID, by: 1))
        XCTAssertEqual(try db.spaces().map(\.id), [garden, work, MeetDatabase.personalSpaceID])
        // A new space goes last.
        _ = try db.createSpace(name: "Friends")
        XCTAssertEqual(try db.spaces().map(\.name), ["Garden", "Work", "Personal", "Friends"])
    }

    func testCreateFromSettingsStaysInSettings() {
        let spaces = SpacesPreview.model()
        spaces.startNewSpaceInSettings()
        spaces.draft?.name = "Friends"
        let id = spaces.createSpace()
        XCTAssertNotNil(id)
        XCTAssertFalse(spaces.isActive, "the space page does not open behind Settings")
        XCTAssertEqual(spaces.spaces.last?.name, "Friends", "joins the end of the list")
        spaces.startNewSpace()
        spaces.draft?.name = "Garden"
        let opened = spaces.createSpace()
        XCTAssertEqual(spaces.selectedSpaceID, opened, "the sidebar «+» still opens the new space")
    }

    // MARK: Settings › Spaces

    func testSettingsSectionSitsBeforeLabels() throws {
        let sections = MeetSettingsSection.allCases
        let spacesIndex = try XCTUnwrap(sections.firstIndex(of: .spaces))
        let labelsIndex = try XCTUnwrap(sections.firstIndex(of: .labels))
        XCTAssertLessThan(spacesIndex, labelsIndex)
        XCTAssertEqual(MeetSettingsSection.spaces.lucide, "box")
    }

    func testSettingsSpacesRendersInBothThemes() throws {
        let spaces = SpacesPreview.model()
        let counts = spaces.meetingCounts
        XCTAssertEqual(counts[SpacesPreview.product], 1)
        XCTAssertEqual(counts[SpacesPreview.platform], 1)
        let page = MeetPage(kind: .settings) { SpacesSettingsScreen(spaces: spaces) }.frame(width: 1222)
        try capture(HStack(spacing: 0) {
            MeetAppSidebar(settings: .constant(true), section: .constant(.spaces))
            page
        }, name: "spaces-settings")
        let text = try renderedText(SpacesSettingsScreen(spaces: spaces).frame(width: 700))
        for value in ["Spaces", "Drag to reorder", "Sidebar order", "Meetings", "Mobile App", "Platform", "Cabin Build", "Personal", "New space"] {
            XCTAssertTrue(text.contains(value), "Missing \(value): \(text)")
        }
        // The list follows the model live: a move redraws in the new order.
        spaces.move(SpacesPreview.personal, to: 0)
        let moved = try renderedText(SpacesSettingsScreen(spaces: spaces).frame(width: 700))
        let personal = try XCTUnwrap(moved.range(of: "Personal")), mobile = try XCTUnwrap(moved.range(of: "Mobile"))
        XCTAssertLessThan(personal.lowerBound, mobile.lowerBound, moved)
    }

    func testDragInProgressRendersInBothThemes() throws {
        let spaces = SpacesPreview.model()
        let list = spaces.spaces
        // The sidebar mid-drag: Mobile App lifted to the third place, the others slid up.
        let sidebar = MeetReorderList(items: list, rowHeight: MeetSize.controlSm, spacing: MeetLayout.sidebarItemGap,
                                      drag: (SpacesPreview.product, 2), move: { _, _ in false }) { space, _, _ in
            MeetSidebarItem(title: space.name, icon: .objectCalendar, glyph: AnyView(MeetSpaceGlyph(space: space)))
        }.padding(.horizontal, MeetSpace.s100).frame(width: MeetLayout.sidebar).background(MeetColor.bgSidebar.color)
        let settings = MeetSettingsCard {
            MeetReorderList(items: list, rowHeight: MeetPromiseStatusMetrics.row, slotInset: MeetSpace.s075, drag: (SpacesPreview.personal, 0), move: { _, _ in false }) { space, _, _ in
                HStack { MeetSpaceGlyph(space: space); Text(space.name).meetText(.footnoteStrong); Spacer() }
                    .padding(.horizontal, MeetSpace.s200).frame(height: MeetPromiseStatusMetrics.row)
            }
        }.frame(width: 480)
        try capture(HStack(alignment: .top, spacing: 32) { sidebar; settings }.padding(32), name: "spaces-drag-in-progress",
                    width: 800, height: 260, checkContent: false)
        let text = try renderedText(sidebar)
        let order = ["Platform", "Cabin", "Mobile", "Personal"].map { text.range(of: $0)?.lowerBound }
        XCTAssertFalse(order.contains(nil), text)
        XCTAssertEqual(order.compactMap { $0 }, order.compactMap { $0 }.sorted(), "drawn in the dragged order: \(text)")
    }

    func testSidebarRowKeepsItsNameAndAddsReorderActions() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/MeetKit/DesignSystem/SpacesComponents.swift"))
        for snippet in ["MeetReorderList(items: list", "Button(\"Move up\")", "Button(\"Move down\")",
                        ".meetMoveActions(up: spaces.canMove(space.id, by: -1), down: spaces.canMove(space.id, by: 1))"] {
            XCTAssertTrue(source.contains(snippet), snippet)
        }
        // The row is still the sidebar item: VoiceOver reads the space name only.
        let text = try renderedText(MeetSpacesSidebarSection(spaces: SpacesPreview.model(), selected: nil, open: { _ in }).frame(width: 216))
        for name in ["Spaces", "Mobile App", "Platform", "Cabin Build", "Personal"] { XCTAssertTrue(text.contains(name), name) }
    }

    // MARK: Helpers (as SpacesUITests)

    private func capture<V: View>(_ view: V, name: String, width: CGFloat = 1440, height: CGFloat = 900, checkContent: Bool = true) throws {
        MeetTextRendering.configure()
        for scheme in [ColorScheme.light, .dark] {
            let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
            let root = view.environment(\.meetNativeControls, false).environment(\.colorScheme, scheme)
                .frame(width: width, height: height).background(MeetColor.bgSidebar.color)
            let host = NSHostingView(rootView: root)
            host.appearance = appearance
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds), name)
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertEqual(bitmap.pixelsWide, Int(width)); XCTAssertEqual(bitmap.pixelsHigh, Int(height))
            if checkContent {
                let background = MeetColor.nsColor(hex: scheme == .dark ? "#121213" : "#f9f9fa")
                var content = 0
                for y in stride(from: 60, to: bitmap.pixelsHigh - 40, by: 3) {
                    for x in stride(from: 400, to: bitmap.pixelsWide - 40, by: 3) {
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        if abs(color.redComponent - background.redComponent) + abs(color.greenComponent - background.greenComponent)
                            + abs(color.blueComponent - background.blueComponent) > 0.1 { content += 1 }
                    }
                }
                XCTAssertGreaterThan(content, 200, "Blank main content: \(name) \(scheme)")
            }
            if ProcessInfo.processInfo.environment["MEET_CAPTURE_SCREENSHOTS"] == "1" {
                let directory = ProcessInfo.processInfo.environment["MEET_SPACES_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
                    ?? FileManager.default.temporaryDirectory.appendingPathComponent("spaces-renders")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: directory.appendingPathComponent(name + (scheme == .dark ? "-dark.png" : "-light.png")))
            }
        }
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

private extension String {
    /// PDF text drops or swaps spaces inside runs: compare letters and digits only.
    func contains(_ other: String) -> Bool {
        let keep: (Character) -> Bool = { $0.isLetter || $0.isNumber }
        return String(filter(keep)).range(of: String(other.filter(keep))) != nil
    }
}
