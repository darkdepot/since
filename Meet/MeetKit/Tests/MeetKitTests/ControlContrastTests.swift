import AppKit
import SwiftUI
import XCTest
@testable import MeetKit

/// Avatar initials, the yellow status, the off toggle and the empty checkbox read against
/// their usual backgrounds in both themes. Ratios are measured from the roles and the palette itself.
@MainActor final class ControlContrastTests: XCTestCase {
    private let schemes: [ColorScheme] = [.light, .dark]
    private let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/MeetKit")

    // MARK: Avatars

    func testWhiteInitialsReadAtAAOnEveryPaletteColor() throws {
        let white = MeetColor.nsColor(hex: "#ffffff")
        for (index, hex) in MeetAvatarPalette.hex.enumerated() {
            XCTAssertGreaterThanOrEqual(contrast(white, MeetColor.nsColor(hex: hex)), 4.5, "\(MeetAvatarPalette.token(index)) \(hex)")
        }
        // Initials draw in avatar/sand-fg, white in both themes; the palette has no dark variant.
        XCTAssertEqual(MeetColor.avatarSandFg.hex(dark: false), "#ffffff")
        XCTAssertEqual(MeetColor.avatarSandFg.hex(dark: true), "#ffffff")
    }

    func testPaletteKeepsSeventyTwoDistinctColorsItsDarkHalfAndEveryIndex() {
        XCTAssertEqual(MeetAvatarPalette.hex.count, 72)
        XCTAssertEqual(Set(MeetAvatarPalette.hex).count, 72)
        let l40 = ["#b01d61", "#b11e51", "#b02441", "#ac2d31", "#a63622", "#9e3f10", "#944800", "#895000", "#7c5700",
                   "#6e5d00", "#5f6200", "#4e6700", "#3a6a00", "#1e6d00", "#006f13", "#007127", "#007239", "#00734b",
                   "#00745c", "#00746e", "#00747e", "#00738e", "#00729d", "#0070a9", "#006eb4", "#006bbb", "#0067c0",
                   "#0062c2", "#1e5cc0", "#4b56bc", "#674eb5", "#7c45ab", "#8d3c9f", "#9b3291", "#a52982", "#ac2172"]
        XCTAssertEqual(Array(MeetAvatarPalette.hex.prefix(36)), l40)
        XCTAssertEqual(MeetAvatarPalette.token(36), "avatar/l45-h000")
        XCTAssertEqual(MeetAvatarPalette.hex[36], "#bf2f6d")
        XCTAssertEqual(MeetAvatarPalette.hex[71], "#ba327e")
        // Stable palette indexes: everyone keeps their colour slot.
        for (key, index) in [("nolan@quarry-lane.test", 49), ("robin@quarry-lane.test", 27), ("dot@harbor-mill.test", 68),
                             ("Alex Third", 58), ("00000000-0000-0000-0000-000000000001", 14)] {
            XCTAssertEqual(MeetAvatarPalette.index(for: key), index, key)
        }
    }

    // MARK: Yellow status

    func testYellowStatusReadsOnWhitePageAndHoveredRowWhileTheStoredValueStays() throws {
        for scheme in schemes {
            try withAppearance(scheme) {
                let yellow = try resolved(MeetPromiseStatus.yellow)
                XCTAssertEqual(hex(yellow), scheme == .dark ? "#f0bf00" : "#ab8800")
                for back in [MeetColor.bgSurface, .bgMain, .bgHover] {
                    XCTAssertGreaterThanOrEqual(contrast(yellow, try resolved(back.color)), 3, "yellow on \(back.rawValue) in \(scheme)")
                }
                XCTAssertEqual(hex(try resolved(PromiseStage.started.color)), hex(yellow), "stage colour shares the rule")
                XCTAssertEqual(hex(try resolved(MeetPromiseColor.color(hex: "#F0BF00"))), hex(yellow), "stored hex is drawn by the rule")
                XCTAssertEqual(hex(try resolved(MeetPromiseColor.color(hex: "#4cb782"))), "#4cb782", "other colours draw as stored")
            }
        }
        XCTAssertTrue(PromiseStatusLimit.palette.contains(MeetPromiseColor.storedYellow))
        let db = try MeetDatabase(url: nil)
        let picked = try db.updatePromiseStatus(PromiseStatus.inProgress.id, color: MeetPromiseColor.storedYellow)
        XCTAssertEqual(picked.hex, "#f0bf00")
        XCTAssertEqual(try db.promiseStatuses().ordered.first { $0.id == PromiseStatus.inProgress.id }?.hex, "#f0bf00")
    }

    // MARK: Toggle and checkbox

    func testOffToggleTrackKnobAndCheckboxBorderReadOnCardAndPageInBothThemes() throws {
        for scheme in schemes {
            try withAppearance(scheme) {
                let track = try resolved(MeetColor.toggleOff.color), knob = try resolved(MeetColor.toggleKnob.color)
                XCTAssertEqual(hex(track), scheme == .dark ? "#707172" : "#909091")
                XCTAssertEqual(hex(knob), scheme == .dark ? "#ffffff" : "#fffeff")
                for back in [MeetColor.bgSurface, .bgMain] {
                    XCTAssertGreaterThanOrEqual(contrast(track, try resolved(back.color)), 3, "toggle/off on \(back.rawValue) in \(scheme)")
                }
                XCTAssertGreaterThanOrEqual(contrast(knob, track), 3, "knob on toggle/off in \(scheme)")
                let border = try XCTUnwrap(MeetMarkdownTheme.configuration().taskCheckbox.borderColor?.usingColorSpace(.sRGB))
                XCTAssertEqual(hex(border), hex(track), "checkbox border is toggle/off in \(scheme)")
            }
        }
    }

    func testOffToggleDrawsWhiteKnobOnTheNewTrackAtBothSizes() throws {
        for scheme in schemes {
            for (size, width, height) in [(MeetToggle.Size.regular, 34, 20), (.small, 28, 16)] {
                let bitmap = try render(MeetToggle(label: "Create more", isOn: .constant(false), size: size), scheme: scheme)
                XCTAssertEqual([bitmap.pixelsWide, bitmap.pixelsHigh], [width, height], "\(size) in \(scheme)")
                let knob = try XCTUnwrap(bitmap.colorAt(x: height / 2, y: height / 2))
                let track = try XCTUnwrap(bitmap.colorAt(x: width - height / 2 - 1, y: height / 2))
                try assertSame(knob, try swatch(MeetColor.toggleKnob, scheme: scheme), "\(size) knob in \(scheme)")
                try assertSame(track, try swatch(MeetColor.toggleOff, scheme: scheme), "\(size) track in \(scheme)")
            }
        }
    }

    // MARK: Create more

    func testCreateMoreUsesTheSmallAppToggleAndTheOldOneIsGone() throws {
        let screens = try String(contentsOf: sources.appendingPathComponent("Screens/PromisesScreens.swift"), encoding: .utf8)
        XCTAssertTrue(screens.contains(#"MeetToggle(label: "Create more", isOn: $promises.createMore, size: .small)"#))
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("MeetPromiseSmallToggle"), url.lastPathComponent)
        }
    }

    func testSmallToggleSwitchesOnEachClick() throws {
        let state = ToggleState()
        let (window, host) = MeetUITestHelpers.makeWindow(rootView: ToggleHarness(state: state), width: 120, height: 60)
        defer { MeetUITestHelpers.tearDownWindow(window) }
        let center = host.convert(NSPoint(x: 60, y: 30), to: nil)
        for expected in [true, false] {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: center, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
            }
            MeetUITestHelpers.drain()
            XCTAssertEqual(state.isOn, expected, "click turns it \(expected ? "on" : "off")")
        }
    }

    // MARK: Helpers

    private func withAppearance(_ scheme: ColorScheme, _ body: () throws -> Void) throws {
        var failure: Error?
        try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)).performAsCurrentDrawingAppearance {
            do { try body() } catch { failure = error }
        }
        if let failure { throw failure }
    }
    private func resolved(_ color: Color) throws -> NSColor { try XCTUnwrap(NSColor(color).usingColorSpace(.sRGB)) }
    private func hex(_ color: NSColor) -> String {
        let c = color.usingColorSpace(.sRGB)!
        return String(format: "#%02x%02x%02x", Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
    }
    private func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        func luminance(_ value: NSColor) -> Double {
            let rgb = value.usingColorSpace(.sRGB)!
            let channels = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map { channel -> Double in
                let c = Double(channel); return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return channels[0] * 0.2126 + channels[1] * 0.7152 + channels[2] * 0.0722
        }
        let x = luminance(a), y = luminance(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
    /// A role rendered through the same pipeline, so colour-space conversion cancels out.
    private func swatch(_ role: MeetColor, scheme: ColorScheme) throws -> NSColor {
        try XCTUnwrap(try render(Rectangle().fill(role.color).frame(width: 4, height: 4), scheme: scheme).colorAt(x: 2, y: 2))
    }
    private func assertSame(_ actual: NSColor, _ expected: NSColor, _ message: String) throws {
        let a = try XCTUnwrap(actual.usingColorSpace(.sRGB)), e = try XCTUnwrap(expected.usingColorSpace(.sRGB))
        for (x, y) in zip([a.redComponent, a.greenComponent, a.blueComponent], [e.redComponent, e.greenComponent, e.blueComponent]) {
            XCTAssertEqual(x, y, accuracy: 2.0 / 255, message)
        }
    }
    private func render<V: View>(_ view: V, scheme: ColorScheme) throws -> NSBitmapImageRep {
        var image: CGImage?
        try withAppearance(scheme) {
            let renderer = ImageRenderer(content: view.environment(\.colorScheme, scheme)); renderer.scale = 1
            image = renderer.cgImage
        }
        return NSBitmapImageRep(cgImage: try XCTUnwrap(image))
    }
}

private enum MeetPromiseStatus {
    /// The yellow as a promise in progress draws it.
    static var yellow: Color { MeetPromiseColor.started.color }
}

@MainActor @Observable private final class ToggleState { var isOn = false }

private struct ToggleHarness: View {
    @Bindable var state: ToggleState
    var body: some View {
        MeetToggle(label: "Create more", isOn: $state.isOn, size: .small).frame(width: 120, height: 60)
    }
}
