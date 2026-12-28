import XCTest
import SwiftUI
import AppKit
@testable import MeetKit

@MainActor final class SidebarCoordinatorTests: XCTestCase {
    func testOpeningNoteAndReturningHomePreservesManuallyHiddenSidebar() {
        let sidebar = RecordingSidebar()
        let navigation = SidebarCoordinator { false }
        navigation.attach(sidebar)
        navigation.toggleOnHome()
        navigation.navigate(to: .note("first"))
        navigation.navigate(to: .home)
        XCTAssertTrue(navigation.isCollapsed)
        XCTAssertEqual(sidebar.calls, [.init(false, false), .init(true, true)])
    }

    func testOpeningNoteCollapsesAndNoteToNoteDoesNotRepeatMotion() {
        let sidebar = RecordingSidebar()
        let navigation = SidebarCoordinator { false }
        navigation.attach(sidebar)
        navigation.navigate(to: .note("first"))
        navigation.navigate(to: .note("second"))
        navigation.toggleOnHome()
        XCTAssertTrue(navigation.isCollapsed)
        XCTAssertEqual(sidebar.calls, [.init(false, false), .init(true, false)])
        navigation.navigate(to: .home)
        XCTAssertEqual(sidebar.calls.last, .init(false, false))
    }

    func testManualToggleOnHomeWorksInBothDirections() {
        let sidebar = RecordingSidebar()
        let navigation = SidebarCoordinator { false }
        navigation.attach(sidebar)
        navigation.toggleOnHome(); navigation.toggleOnHome()
        XCTAssertEqual(sidebar.calls, [.init(false, false), .init(true, true), .init(false, true)])
    }

    func testSettingsRestoreBothHomeStatesWithoutMotion() {
        for collapsed in [false, true] {
            let sidebar = RecordingSidebar()
            let navigation = SidebarCoordinator { false }
            navigation.attach(sidebar)
            if collapsed { navigation.toggleOnHome() }
            let before = sidebar.calls.count
            navigation.navigate(to: .settings)
            XCTAssertFalse(navigation.isCollapsed)
            navigation.toggleOnHome()
            XCTAssertFalse(navigation.isCollapsed)
            navigation.navigate(to: .home)
            XCTAssertEqual(navigation.isCollapsed, collapsed)
            XCTAssertEqual(Array(sidebar.calls.dropFirst(before)), collapsed ? [.init(false, false), .init(true, false)] : [])
        }
    }

    func testReduceMotionIsReadForEachChangeIncludingReturnHome() {
        var reduceMotion = true
        let sidebar = RecordingSidebar()
        let navigation = SidebarCoordinator { reduceMotion }
        navigation.attach(sidebar)
        navigation.navigate(to: .note("first"))
        navigation.navigate(to: .home)
        reduceMotion = false
        navigation.navigate(to: .note("second"))
        navigation.navigate(to: .home)
        XCTAssertEqual(sidebar.calls, [.init(false, false), .init(true, false), .init(false, false), .init(true, false), .init(false, false)])
    }

    func testEveryRoutePreservesHomeChoiceAndOnlyManualToggleRequestsMotion() {
        for collapsed in [false, true] {
            for destination in [MeetRoute.note("first"), .settings] {
                let sidebar = RecordingSidebar()
                let navigation = SidebarCoordinator { false }
                navigation.attach(sidebar)
                if collapsed { navigation.toggleOnHome() }
                let before = sidebar.calls.count
                navigation.navigate(to: destination)
                XCTAssertEqual(navigation.homeCollapsed, collapsed)
                XCTAssertEqual(navigation.isCollapsed, destination.isNote)
                navigation.navigate(to: .home)
                XCTAssertEqual(navigation.isCollapsed, collapsed)
                XCTAssertEqual(navigation.homeCollapsed, collapsed)
                XCTAssertTrue(sidebar.calls.dropFirst(before).allSatisfy { !$0.animated })
                let restored = sidebar.calls.count
                navigation.navigate(to: .home)
                XCTAssertEqual(sidebar.calls.count, restored, "Repeated routes do not call the adapter")
                navigation.toggleOnHome()
                XCTAssertEqual(navigation.isCollapsed, !collapsed)
                XCTAssertEqual(navigation.homeCollapsed, !collapsed)
                XCTAssertEqual(sidebar.calls.last, .init(!collapsed, true))
            }
        }
    }

    func testNoteToSettingsDoesNotOverwriteHiddenHomeChoice() {
        let sidebar = RecordingSidebar()
        let navigation = SidebarCoordinator { false }
        navigation.attach(sidebar)
        navigation.toggleOnHome()
        navigation.navigate(to: .note("note"))
        navigation.navigate(to: .settings)
        navigation.navigate(to: .home)
        XCTAssertTrue(navigation.homeCollapsed)
        XCTAssertTrue(navigation.isCollapsed)
        XCTAssertEqual(sidebar.calls, [.init(false, false), .init(true, true), .init(false, false), .init(true, false)])
    }

    func testManualToggleReadsReduceMotionOnEveryClick() {
        var reduceMotion = true
        let sidebar = RecordingSidebar()
        let navigation = SidebarCoordinator { reduceMotion }
        navigation.attach(sidebar)
        navigation.toggleOnHome()
        reduceMotion = false
        navigation.toggleOnHome()
        XCTAssertEqual(sidebar.calls, [.init(false, false), .init(true, false), .init(false, true)])
    }

    func testSplitViewMetricsAndHostingConfiguration() {
        XCTAssertEqual(MeetLayout.sidebar, 216)
        XCTAssertEqual(MeetWindowDimensions.minimumWidth, 960)
        XCTAssertEqual(MeetWindowDimensions.minimumHeight, 640)
        XCTAssertEqual(MeetWindowDimensions.width, 1280)
        XCTAssertEqual(MeetWindowDimensions.height, 820)
        let controller = MeetSplitViewController(sidebar: AnyView(EmptyView()), content: AnyView(EmptyView()))
        let item = controller.sidebarAdapter.item
        XCTAssertEqual(item.minimumThickness, 216)
        XCTAssertEqual(item.maximumThickness, 216)
        XCTAssertTrue(item.canCollapse)
        XCTAssertFalse(item.canCollapseFromWindowResize)
        XCTAssertEqual(controller.sidebarHost.safeAreaRegions, [])
        XCTAssertEqual(controller.contentHost.safeAreaRegions, [])
        XCTAssertEqual(controller.splitView.dividerThickness, 0)
        XCTAssertEqual(controller.splitViewItems.count, 2)
        controller.sidebarAdapter.setCollapsed(true, animated: false)
        XCTAssertTrue(item.isCollapsed)
        controller.sidebarAdapter.setCollapsed(false, animated: false)
        XCTAssertFalse(item.isCollapsed)
    }

    func testDerivedScrollEdgeRoleMatchesMainBackgroundInBothThemes() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            appearance.performAsCurrentDrawingAppearance {
                let actual = NSColor(MeetColor.noteScrollEdge).usingColorSpace(.sRGB)
                let expected = MeetColor.nsColor(hex: name == .darkAqua ? "#121213" : "#f9f9fa")
                XCTAssertEqual(actual?.redComponent ?? -1, expected.redComponent, accuracy: 0.001)
                XCTAssertEqual(actual?.greenComponent ?? -1, expected.greenComponent, accuracy: 0.001)
                XCTAssertEqual(actual?.blueComponent ?? -1, expected.blueComponent, accuracy: 0.001)
            }
        }
    }

    func testScreensAndShellsHaveNoCustomMotionOrCursor() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/MeetKit")
        var files = [sources.appendingPathComponent("MeetView.swift")]
        for folder in ["Screens"] {
            files += try FileManager.default.contentsOfDirectory(at: sources.appendingPathComponent(folder), includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "Status.swift" }
        }
        files += ["Shells.swift", "Navigation.swift", "MeetWindowChrome.swift", "MeetSplitView.swift"].map { sources.appendingPathComponent("DesignSystem/" + $0) }
        for file in files {
            let source = try String(contentsOf: file)
            for forbidden in ["withAnimation", ".transition(", ".animation(", "NSCursor"] {
                XCTAssertFalse(source.contains(forbidden), "\(file.lastPathComponent): \(forbidden)")
            }
        }
        // The meeting panel slides like Linear's project details; nothing else moves.
        // Under Reduce Motion it fades instead (UI smoothness audit, 2026-11-21) and the note column snaps immediately.
        let page = try String(contentsOf: sources.appendingPathComponent("DesignSystem/MeetNotePage.swift"))
        XCTAssertEqual(page.components(separatedBy: ".transition(").count - 1, 1)
        XCTAssertTrue(page.contains(".transition(reduceMotion ? .opacity : .move(edge: .trailing))"))
        XCTAssertEqual(page.components(separatedBy: ".animation(").count - 1, 2)
        XCTAssertTrue(page.contains(".animation(reduceMotion ? nil : MeetMotion.panel, value: sidebarVisible)"))
        XCTAssertTrue(page.contains(".animation(MeetMotion.panel, value: sidebarVisible)"))
        let pageBody = try XCTUnwrap(page.components(separatedBy: "private var page: some View").last?
            .components(separatedBy: "private func panel(").first)
        let noteAnimRange = try XCTUnwrap(pageBody.range(of: ".animation(reduceMotion ? nil : MeetMotion.panel, value: sidebarVisible)"))
        let panelRange = try XCTUnwrap(pageBody.range(of: "if inline, let sidebar, sidebarVisible { panel(sidebar) }"))
        let panelAnimRange = try XCTUnwrap(pageBody.range(of: ".animation(MeetMotion.panel, value: sidebarVisible)"))
        XCTAssertLessThan(noteAnimRange.upperBound, panelRange.lowerBound, "Reduce Motion must disable note column width animation without disabling panel fade")
        XCTAssertLessThan(panelRange.upperBound, panelAnimRange.lowerBound, "Panel container must keep MeetMotion.panel so slide and Reduce Motion fade both animate")
        for forbidden in ["withAnimation", "NSCursor"] { XCTAssertFalse(page.contains(forbidden), forbidden) }
        let shell = try String(contentsOf: sources.appendingPathComponent("DesignSystem/Shells.swift"))
        XCTAssertFalse(shell.contains(".frame(minWidth:"))
    }
}

@MainActor private final class RecordingSidebar: SidebarCollapsing {
    struct Call: Equatable {
        let collapsed: Bool
        let animated: Bool
        init(_ collapsed: Bool, _ animated: Bool) { self.collapsed = collapsed; self.animated = animated }
    }
    var calls: [Call] = []
    func setCollapsed(_ collapsed: Bool, animated: Bool) { calls.append(.init(collapsed, animated)) }
}

extension SidebarCoordinatorTests {
    /// List changes animate only through the shared
    /// DesignSystem modifiers, never with screen-local animation calls.
    func testListsAnimateOnlyThroughTheSharedModifiers() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/MeetKit")
        let inbox = try String(contentsOf: sources.appendingPathComponent("Screens/SpacesScreens.swift"))
        XCTAssertTrue(inbox.contains(".meetListChanges(items.map(\\.id), instant:"))
        XCTAssertTrue(inbox.contains(".meetCaughtUp(caughtUp && arrive)"))
        let promises = try String(contentsOf: sources.appendingPathComponent("Screens/PromisesScreens.swift"))
        XCTAssertTrue(promises.contains(".meetListChanges(promises.groups"))
        let shared = try String(contentsOf: sources.appendingPathComponent("DesignSystem/Interaction.swift"))
        XCTAssertTrue(shared.contains("reduceMotion ? nil : MeetMotion.listChange"), "Reduce Motion makes list changes instant")
    }

    /// One clock, slow-fast-slow over 0.25 s from the first frame; a second click turns
    /// back from where the slide is, and the column gets every frame.
    func testSidebarSlideEasesInFromTheFirstFrameAndTurnsBackFromWhereItIs() {
        var time = 0.0
        let motion = MeetSidebarMotion(collapsed: false) { time }
        var frames: [CGFloat] = []
        motion.onFrame = { frames.append($0) }
        motion.move(collapsed: true, animated: true)
        // The click's own update is slow: the clock starts at the first frame, not at the click.
        time = 0.08; motion.tick()
        XCTAssertEqual(motion.progress, 0, "Nothing moves before the first frame")
        time += 1.0 / 60; motion.tick()
        XCTAssertGreaterThan(motion.progress, 0)
        XCTAssertLessThan(motion.progress * MeetLayout.sidebar, 4, "One 60 Hz frame moves a few points, not a jump")
        time = 0.08 + 0.125; motion.tick()
        XCTAssertEqual(motion.progress, 0.5, accuracy: 0.001, "Half way at half time: ease in-out")
        let turn = motion.progress
        motion.move(collapsed: false, animated: true)
        motion.tick()
        XCTAssertEqual(motion.progress, turn, accuracy: 0.0001, "The second click starts from the current place, no jump")
        time += 0.05; motion.tick()
        XCTAssertLessThan(motion.progress, turn)
        time += 0.3; motion.tick()
        XCTAssertEqual(motion.progress, 0)
        XCTAssertEqual(frames.last, 0)
        time += 0.1; motion.tick()
        XCTAssertEqual(frames.filter { $0 == 0 }.count, 1, "Lands once")
        XCTAssertEqual(MeetMotion.sidebarDuration, 0.25)
    }

    func testNavigationAndReduceMotionLandTheSlideWithoutMiddleFrames() {
        var reduceMotion = false
        let navigation = SidebarCoordinator { reduceMotion }
        var frames: [CGFloat] = []
        navigation.motion.onFrame = { frames.append($0) }
        navigation.toggleOnHome()
        XCTAssertEqual(navigation.motion.progress, 0, "The click starts a slide")
        navigation.navigate(to: .note("note"))
        XCTAssertEqual(navigation.motion.progress, 1, "Opening a meeting mid-slide lands it at once")
        XCTAssertEqual(frames, [1])
        navigation.navigate(to: .settings)
        navigation.navigate(to: .home)
        XCTAssertEqual(frames, [1, 0, 1], "Settings and back: no middle positions")
        reduceMotion = true
        navigation.toggleOnHome()
        XCTAssertEqual(frames, [1, 0, 1, 0], "Reduce Motion: at once")
        XCTAssertFalse(navigation.isCollapsed)
    }

    func testSplitColumnFollowsTheSlideAndRestsAtItsWidth() {
        let controller = MeetSplitViewController(sidebar: AnyView(EmptyView()), content: AnyView(EmptyView()))
        let sidebar = controller.sidebarAdapter
        sidebar.setCollapsed(true, animated: true)
        XCTAssertFalse(sidebar.item.isCollapsed, "An animated change waits for the slide's frames")
        sidebar.follow(0.25)
        XCTAssertFalse(sidebar.item.isCollapsed)
        XCTAssertEqual(sidebar.item.minimumThickness, 162)
        XCTAssertEqual(sidebar.item.maximumThickness, 162)
        sidebar.follow(1)
        XCTAssertTrue(sidebar.item.isCollapsed)
        XCTAssertEqual(sidebar.item.minimumThickness, MeetLayout.sidebar)
        XCTAssertEqual(sidebar.item.maximumThickness, MeetLayout.sidebar)
        sidebar.follow(0.5)
        XCTAssertFalse(sidebar.item.isCollapsed, "Showing starts from the hidden end")
        sidebar.follow(0)
        XCTAssertFalse(sidebar.item.isCollapsed)
        XCTAssertEqual(sidebar.item.minimumThickness, MeetLayout.sidebar)
    }

    /// The buttons' travel ends at the places WonderAlignmentTests pins, in a window and full screen.
    func testToolbarGlyphTravelEndsAtThePinnedPlaces() {
        XCTAssertEqual(MeetToolbarControls.glyphX(.search, collapsed: false, fullScreen: false), 168)
        XCTAssertEqual(MeetToolbarControls.glyphX(.sidebar, collapsed: false, fullScreen: false), 188)
        XCTAssertEqual(MeetToolbarControls.glyphX(.sidebar, collapsed: true, fullScreen: false), 90)
        XCTAssertEqual(MeetToolbarControls.glyphX(.search, collapsed: true, fullScreen: false), 120)
        XCTAssertEqual(MeetToolbarControls.glyphX(.sidebar, collapsed: true, fullScreen: true), MeetSpace.s200 + 4)
        XCTAssertEqual(MeetToolbarControls.glyphX(.search, collapsed: true, fullScreen: true), MeetSpace.s200 + 34)
    }

    /// Inbox's right pane bar sits away from the sidebar: it keeps 16 pt while the sidebar is
    /// hidden; a bar beside it follows. Every page bar says which one it is.
    func testOnlyBarsBesideTheSidebarFollowItsSlide() throws {
        let hidden = MeetSidebarMotion(collapsed: true)
        func leadingX(besideSidebar: Bool) throws -> CGFloat {
            var x: CGFloat?
            let bar = MeetPageBar(id: "probe-bar", besideSidebar: besideSidebar) { Text("Card") } trailing: { EmptyView() }
                .frame(width: 600)
                .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { x = anchors["probe-bar-leading"].map { proxy[$0].minX } }()
                        Color.clear
                    }
                }
                .environment(\.meetSidebarMotion, hidden).environment(\.meetMeasureToolbarGlyphs, true)
            let renderer = ImageRenderer(content: bar); renderer.scale = 1
            _ = try XCTUnwrap(renderer.cgImage)
            return try XCTUnwrap(x)
        }
        XCTAssertEqual(try leadingX(besideSidebar: false), MeetSpace.s200)
        XCTAssertEqual(try leadingX(besideSidebar: true), MeetPageBar<Text, EmptyView>.leadingInset(collapsed: true, fullScreen: false))

        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/MeetKit")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        var bars = 0
        for file in files {
            for line in try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines) where line.contains("MeetPageBar(id:") {
                bars += 1
                XCTAssertTrue(line.contains("collapsed: collapsed") || line.contains("besideSidebar: false"),
                              "\(file.lastPathComponent): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        XCTAssertGreaterThanOrEqual(bars, 10)
    }

    func testPromiseRowSpokenLabelHasNoStraySpaces() {
        XCTAssertEqual(MeetPromiseRow.spokenLabel(title: "Send the deck ", status: "Todo", due: nil, meeting: "  ", counterpart: "Ann Lee"),
                       "Send the deck, Todo, Ann Lee")
        XCTAssertEqual(MeetPromiseRow.spokenLabel(title: "Call", status: "Backlog", due: "Fri", meeting: "Sync", counterpart: ""),
                       "Call, Backlog, due Fri, Sync")
    }
}
