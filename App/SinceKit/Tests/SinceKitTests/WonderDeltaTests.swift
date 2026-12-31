import XCTest
import SwiftUI
import AppKit
@testable import MeetKit

@MainActor final class WonderDeltaTests: XCTestCase {
    private let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/MeetKit")

    func testSidebarRowsAre32AndDisabledLabelUsesRegularFootnote() throws {
        for state in [MeetControlState.normal, .hover, .active, .focus, .disabled] {
            XCTAssertEqual(try render(MeetSidebarItem(title: "Home", icon: .navHome)
                .environment(\.meetPreviewState, state).frame(width: 200)).pixelsHigh, 32)
            XCTAssertEqual(try render(MeetSettingsNavItem(title: "Integrations", icon: .objectWaveform)
                .environment(\.meetPreviewState, state).frame(width: 200)).pixelsHigh, 32)
        }
        XCTAssertEqual(try render(MeetSettingsNavItem(title: "Back to app", icon: .navBack, back: true).frame(width: 200)).pixelsHigh, 32)
        let actual = try render(MeetSidebarItem(title: "My notes", icon: .objectLock).disabled(true).frame(width: 200))
        let expected = try render(Button {} label: {
            HStack(spacing: 10) {
                MeetIconView(icon: .objectLock).foregroundStyle(MeetColor.textDisabled.color)
                Text("My notes").meetText(.footnote).foregroundStyle(MeetColor.textFaint.color)
                Spacer(minLength: 0)
            }.padding(.horizontal, 10).frame(height: 32)
        }.buttonStyle(.plain).disabled(true).frame(width: 200))
        XCTAssertEqual(pixels(actual), pixels(expected))
        XCTAssertEqual(MeetType.footnote.weight, 450)
        XCTAssertEqual(MeetRadius.item, 9)
        XCTAssertFalse(try source("DesignSystem/MeetMetrics.swift").contains("settingsNav"))
    }

    func testSettingsSidebarMeasuresEveryChildAtExplicitFinalY() throws {
        let frames = try shellFrames(MeetAppSidebar(settings: .constant(true), section: .constant(.integrations), showsRecording: true), width: 216, height: 640)
        let expected: [String: CGRect] = [
            "window-buttons": CGRect(x: 8, y: 14, width: 200, height: 24),
            "back": CGRect(x: 8, y: 58, width: 200, height: 32),
            "heading-app": CGRect(x: 8, y: 112, width: 200, height: 18),
            "Profile": CGRect(x: 8, y: 134, width: 200, height: 32),
            "General": CGRect(x: 8, y: 167, width: 200, height: 32),
            "Storage": CGRect(x: 8, y: 200, width: 200, height: 32),
            "heading-meetings": CGRect(x: 8, y: 254, width: 200, height: 18),
            "Calendars": CGRect(x: 8, y: 276, width: 200, height: 32),
            "Integrations": CGRect(x: 8, y: 309, width: 200, height: 32),
            "Recording": CGRect(x: 8, y: 342, width: 200, height: 32),
            "Summary": CGRect(x: 8, y: 375, width: 200, height: 32),
            "heading-organize": CGRect(x: 8, y: 429, width: 200, height: 18),
            "Spaces": CGRect(x: 8, y: 451, width: 200, height: 32),
            "Labels": CGRect(x: 8, y: 484, width: 200, height: 32),
            "Promise statuses": CGRect(x: 8, y: 517, width: 200, height: 32)
        ]
        XCTAssertEqual(frames, expected)
        let ordinary = try shellFrames(MeetAppSidebar(settings: .constant(true), section: .constant(.integrations)),
                                       width: 216, height: 640)
        XCTAssertNil(ordinary["Recording"])
        XCTAssertEqual(ordinary["Summary"]?.minY, 342)
        XCTAssertEqual(ordinary["heading-organize"]?.minY, 396)
        XCTAssertEqual(ordinary["Spaces"]?.minY, 418)
        XCTAssertEqual(Set(MeetSettingsSection.allCases.map(\.rawValue)), ["Profile", "General", "Calendars", "Labels", "Spaces", "Integrations", "Recording", "Summary", "Storage", "Promise statuses"])
    }

    func testDetailsUsesFourPointOutset() throws {
        XCTAssertTrue(try source("DesignSystem/IdentityRows.swift").contains(".padding(.leading, -MeetSpace.s125)"))
        XCTAssertEqual(MeetSpace.s125, 10)
    }

    func testOffToggleUsesToggleOffWhileDisabledTrackAndKnobStayUnchanged() throws {
        try dark {
            for state in [MeetControlState.normal, .focus, .disabled] {
                let image = try render(MeetToggle(label: "Off", isOn: .constant(false)).environment(\.meetPreviewState, state))
                XCTAssertEqual(try color(image, x: 28, y: 10), try rgba(state == .disabled ? "#232325" : "#707172"))
                XCTAssertEqual(try color(image, x: 10, y: 10), try rgba(state == .disabled ? "#3e3e44" : "#ffffff"))
            }
        }
    }

    func testDateFieldStateFillsBordersAndDisabledGlyphMatchUpdatedWonder() throws {
        try dark {
            for state in [MeetControlState.normal, .hover, .open, .focus, .disabled] {
                let image = try render(MeetDateField(value: "Sep 1 – Oct 19, 2026")
                    .environment(\.meetPreviewState, state).padding(8))
                let active = state == .hover || state == .open
                let background = active ? "#2c2d2f" : "#232325"
                let border = state == .disabled ? "#ffffff15" : active ? "#3c3d40" : "#2c2d2f"
                let expected = try render(Capsule().fill(Color(nsColor: MeetColor.nsColor(hex: background)))
                    .overlay(Capsule().strokeBorder(Color(nsColor: MeetColor.nsColor(hex: border)), lineWidth: 0.5))
                    .frame(width: CGFloat(image.pixelsWide - 16), height: 36).padding(8))
                for (x, y) in [(image.pixelsWide / 2, 8), (image.pixelsWide / 2, 9), (image.pixelsWide - 14, 26)] {
                    XCTAssertEqual(try color(image, x: x, y: y), try color(expected, x: x, y: y), state.rawValue)
                }
                if state == .disabled {
                    let glyph = try render(MeetIconView(icon: .objectCalendar, size: 14)
                        .foregroundStyle(MeetColor.textDisabled.color).background(MeetColor.bgHover.color))
                    for y in 0..<14 { for x in 0..<14 {
                        XCTAssertEqual(try color(image, x: x + 20, y: y + 19), try color(glyph, x: x, y: y))
                    } }
                    let label = try render(Text("Sep 1 – Oct 19, 2026").meetText(.footnote)
                        .foregroundStyle(MeetColor.textDisabled.color).background(MeetColor.bgHover.color))
                    // Exclude the fractional trailing edge of the standalone text's background.
                    for y in 0..<20 { for x in 0..<(label.pixelsWide - 2) {
                        XCTAssertEqual(try color(image, x: x + 42, y: y + 16), try color(label, x: x, y: y))
                    } }
                }
            }
        }
    }

    func testScreenTextButtonCallSitesAreExplicitlySecondaryAndIconPairKeepsBodyGlyphs() throws {
        let plaud = try source("Screens/PlaudScreen.swift")
        for call in [
            "MeetButton(title: \"Sign in\", variant: .secondary)",
            "MeetButton(title: model.syncError == nil ? \"Sync now\" : \"Try again\", variant: .secondary)",
            "MeetButton(title: \"Cancel\", variant: .secondary)"
        ] { XCTAssertTrue(plaud.contains(call), call) }
        XCTAssertTrue(try source("DesignSystem/Cards.swift").contains("MeetButton(title: \"Try again\", variant: .secondary, action:"))
        XCTAssertTrue(try source("DesignSystem/DateRangePicker.swift").contains("MeetButton(title: \"Cancel\", variant: .secondary, action:"))
        XCTAssertTrue(try source("DesignSystem/Navigation.swift").contains("MeetButton(variant: .secondary, size: .sm, icon: .navBack, secondIcon: .navHome, iconColor: .textBody, horizontalPadding: MeetSpace.s150, action: back)"))
        let palette = MeetButtonStyle(variant: .secondary, size: .md).colors(.normal)
        XCTAssertEqual(palette.bg, .bgHover); XCTAssertEqual(palette.fg, .textPrimary); XCTAssertEqual(palette.border, .borderStrong)
        let text = try render(Text("Sync now").meetText(.footnoteStrong))
        let button = try render(MeetButton(title: "Sync now", variant: .secondary) {})
        XCTAssertEqual(button.pixelsHigh, 36)
        XCTAssertEqual(Double(button.pixelsWide), Double(text.pixelsWide + 24), accuracy: 1)
        XCTAssertEqual(MeetBorder.hairline, 0.5)
        try dark {
            let actual = try render(MeetButton(variant: .secondary, size: .md, icon: .navBack, secondIcon: .navHome, iconColor: .textBody) {})
            let expected = try render(HStack(spacing: 6) {
                MeetIconView(icon: .navBack, size: 16)
                MeetIconView(icon: .navHome, size: 16)
            }.foregroundStyle(MeetColor.textBody.color).padding(.horizontal, 12).frame(height: 36)
                .background(MeetColor.bgHover.color, in: Capsule()))
            XCTAssertEqual(actual.pixelsWide, 62); XCTAssertEqual(actual.pixelsHigh, 36)
            for y in 10..<26 { for x in 12..<50 {
                XCTAssertEqual(try color(actual, x: x, y: y), try color(expected, x: x, y: y))
            } }
        }
    }

    func testEmptyStateGlyphMatchesPrimaryTitleIncludingProcessing() throws {
        try dark {
            for spinning in [false, true] {
                let icon: MeetIcon = spinning ? .statusLoader : .objectMic
                let actual = try render(MeetEmptyState(title: "Empty", detail: "Details", icon: icon, spinning: spinning).frame(width: 400))
                let expected = try render(HStack(spacing: 8) {
                    MeetIconView(icon: icon).foregroundStyle(MeetColor.textPrimary.color)
                    Text("Empty").meetText(.bodyStrong).foregroundStyle(MeetColor.textPrimary.color)
                }.frame(width: 400, height: 24))
                for y in 0..<24 { for x in 0..<400 {
                    XCTAssertEqual(try color(actual, x: x, y: y), try color(expected, x: x, y: y))
                } }
            }
        }
    }

    func testWindowLayerDrawsLightsInBothHomeStatesAndUsesNotePanelCenters() async throws {
        let now = Date()
        let database = try MeetDatabase(url: nil)
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(now))
        await model.start()
        let navigation = SidebarCoordinator { false }
        for collapsed in [false, true] {
            if navigation.isCollapsed != collapsed { navigation.toggleOnHome() }
            let frames = try shellFrames(MeetView(model: model, navigation: navigation), width: 960, height: 640)
            XCTAssertEqual(frames["traffic-lights"], CGRect(x: 16, y: 20, width: 52, height: 12))
        }
        let note = try XCTUnwrap(database.save(recording: syntheticRecord("delta-lights", "2026-11-04T09:00:00"), transcript: "Test"))
        await model.waitForNotes { !$0.isEmpty }; model.selectedID = note.id
        XCTAssertEqual(try shellFrames(MeetView(model: model), width: 960, height: 640)["traffic-lights"], CGRect(x: 19, y: 23, width: 52, height: 12))
        let view = try source("MeetView.swift")
        XCTAssertEqual(view.components(separatedBy: "MeetTrafficLights()").count - 1, 1)
        let nav = try source("DesignSystem/Navigation.swift")
        XCTAssertFalse(try XCTUnwrap(nav.components(separatedBy: "struct MeetWindowTopBar:").last).contains("MeetTrafficLights("))
    }

    func testSearchHandlerIsOneReplaceableActionWithoutPopoverCoupling() throws {
        var calls = 0
        let toolbar = MeetToolbarControls(toggleSidebar: {}, searchAction: { calls += 1 })
        toolbar.searchAction?()
        XCTAssertEqual(calls, 1)
        let view = try source("MeetView.swift")
        XCTAssertTrue(view.contains("searchAction: searchAction ?? model.openSearch"), "Production default must open Search through the pinned toolbar")
        XCTAssertTrue(view.contains("SearchScreen(model: model)"))
        XCTAssertFalse(try source("DesignSystem/Shells.swift").contains("MeetSearchSoonButton"))
    }

    private func shellFrames<V: View>(_ view: V, width: CGFloat, height: CGFloat) throws -> [String: CGRect] {
        var frames: [String: CGRect] = [:]
        let measured = view.environment(\.meetNativeControls, false)
            .environment(\.meetMeasureToolbarGlyphs, true).frame(width: width, height: height)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
        _ = try render(measured)
        return frames
    }
    private func source(_ file: String) throws -> String { try String(contentsOf: sources.appendingPathComponent(file)) }
    private func dark(_ work: () throws -> Void) throws {
        var result: Result<Void, Error>!
        try XCTUnwrap(NSAppearance(named: .darkAqua)).performAsCurrentDrawingAppearance { result = Result { try work() } }
        try result.get()
    }
    private func render<V: View>(_ view: V) throws -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, .dark))
        renderer.scale = 1
        return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage, "SwiftUI rendering unavailable"))
    }
    private func color(_ image: NSBitmapImageRep, x: Int, y: Int) throws -> [Int] {
        let value = try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        return [value.redComponent, value.greenComponent, value.blueComponent, value.alphaComponent].map { Int(($0 * 255).rounded()) }
    }
    private func rgba(_ hex: String) throws -> [Int] {
        // Use an independent literal swatch through the same renderer/color-space pipeline.
        let swatch = try render(Rectangle().fill(Color(nsColor: MeetColor.nsColor(hex: hex))).frame(width: 8, height: 8))
        return try color(swatch, x: 4, y: 4)
    }
    private func pixels(_ image: NSBitmapImageRep) -> Data { image.tiffRepresentation! }
}
