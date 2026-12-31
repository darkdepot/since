import XCTest
import SwiftUI
import AppKit
@testable import MeetKit

@MainActor final class RecordButtonStyleTests: XCTestCase {
    func testRecordVariantColorsMatchSpecificationInBothThemes() throws {
        let style = MeetButtonStyle(variant: .record, size: .sm, horizontalPadding: MeetSpace.s150)

        let normal = style.colors(.normal)
        let hover = style.colors(.hover)
        let pressed = style.colors(.pressed)
        let disabled = style.colors(.disabled)
        let primaryDisabled = MeetButtonStyle(variant: .primary, size: .sm).colors(.disabled)

        XCTAssertEqual(normal.bg, .buttonRecordBg)
        XCTAssertEqual(normal.fg, .buttonRecordFg)
        XCTAssertEqual(normal.border, .buttonRecordBg)

        XCTAssertEqual(hover.bg, .buttonRecordHover)
        XCTAssertEqual(hover.fg, .buttonRecordFg)
        XCTAssertEqual(hover.border, .buttonRecordHover)

        XCTAssertEqual(pressed.bg, .buttonRecordHover)
        XCTAssertEqual(pressed.fg, .buttonRecordFg)
        XCTAssertEqual(pressed.border, .buttonRecordHover)

        XCTAssertEqual(disabled.bg, primaryDisabled.bg)
        XCTAssertEqual(disabled.fg, primaryDisabled.fg)
        XCTAssertEqual(disabled.border, primaryDisabled.border)

        for dark in [false, true] {
            let expectedNormalBg = dark ? "#ffffff" : "#212122"
            let expectedHoverBg = dark ? "#e3e4e6" : "#2f2f31"
            let expectedFg = dark ? "#121213" : "#ffffff"

            let normalBgHex = try XCTUnwrap(normal.bg?.hex(dark: dark))
            let hoverBgHex = try XCTUnwrap(hover.bg?.hex(dark: dark))
            let pressedBgHex = try XCTUnwrap(pressed.bg?.hex(dark: dark))
            let fgHex = try XCTUnwrap(normal.fg.hex(dark: dark))

            XCTAssertEqual(normalBgHex, expectedNormalBg, "normal bg dark=\(dark)")
            XCTAssertEqual(hoverBgHex, expectedHoverBg, "hover bg dark=\(dark)")
            XCTAssertEqual(pressedBgHex, expectedHoverBg, "pressed bg dark=\(dark)")
            XCTAssertEqual(fgHex, expectedFg, "fg dark=\(dark)")
            XCTAssertNotEqual(hoverBgHex, normalBgHex, "hover bg must differ from normal dark=\(dark)")
            XCTAssertNotEqual(pressedBgHex, normalBgHex, "pressed bg must differ from normal dark=\(dark)")

            var appearanceResult: Result<Void, Error>!
            try appearance(dark).performAsCurrentDrawingAppearance {
                appearanceResult = Result {
                    try assertColor(NSColor(try XCTUnwrap(normal.bg).color), hex: expectedNormalBg)
                    try assertColor(NSColor(try XCTUnwrap(hover.bg).color), hex: expectedHoverBg)
                    try assertColor(NSColor(try XCTUnwrap(pressed.bg).color), hex: expectedHoverBg)
                    try assertColor(NSColor(normal.fg.color), hex: expectedFg)
                }
            }
            try appearanceResult.get()
        }
    }

    func testRecordVariantDarkThemeContrastAgainstBgMainIsAtLeastThreeToOne() throws {
        let style = MeetButtonStyle(variant: .record, size: .sm)
        let bgMainDark = MeetColor.nsColor(hex: try XCTUnwrap(MeetColor.bgMain.hex(dark: true)))

        for state in [MeetControlState.normal, .hover, .pressed] {
            let palette = style.colors(state)
            let buttonBgHex = try XCTUnwrap(palette.bg?.hex(dark: true))
            let buttonFgHex = try XCTUnwrap(palette.fg.hex(dark: true))
            let buttonBg = MeetColor.nsColor(hex: buttonBgHex)
            let buttonFg = MeetColor.nsColor(hex: buttonFgHex)
            XCTAssertGreaterThanOrEqual(contrast(buttonBg, bgMainDark), 3.0, "Dark \(state.rawValue) bg must contrast >= 3:1 with bg/main")
            XCTAssertGreaterThanOrEqual(contrast(buttonFg, buttonBg), 4.5, "Dark \(state.rawValue) ink must contrast >= 4.5:1 with button bg")
        }
    }

    func testRecordButtonLightNormalMatchesPreviousAppearanceAndDarkNormalInvertsWithHighContrast() throws {
        for title in ["New recording", "Record"] {
            let lightActual = try render(RecordButton(title: title) {}, dark: false)
            let legacyLight = try render(
                HStack(spacing: MeetSpace.s100) {
                    Circle().frame(width: MeetSpace.s100, height: MeetSpace.s100)
                    Text(title).meetText(.footnoteStrong)
                }
                .padding(.horizontal, MeetSpace.s150)
                .frame(height: MeetSize.controlSm)
                .foregroundStyle(MeetColor.textPrimary.color)
                .background(MeetColor.glassSheet.color, in: Capsule())
                .environment(\.colorScheme, .dark),
                dark: false
            )
            XCTAssertEqual(lightActual.pixelsHigh, Int(MeetSize.controlSm))
            XCTAssertEqual(lightActual.pixelsWide, legacyLight.pixelsWide, "Light \(title) width must match previous button")
            XCTAssertEqual(lightActual.pixelsHigh, legacyLight.pixelsHigh, "Light \(title) height must match previous button")
            XCTAssertEqual(try color(lightActual, x: lightActual.pixelsWide / 2, y: 3), try rgba("#212122", dark: false))
            // Center of the 8pt dot sits at x = 12 (horizontalPadding) + 4 = 16, y = 16 (controlSm / 2).
            XCTAssertEqual(try color(lightActual, x: 16, y: 16), try rgba("#ffffff", dark: false))
            XCTAssertEqual(try color(lightActual, x: 16, y: 16), try color(legacyLight, x: 16, y: 16))
            XCTAssertEqual(try color(lightActual, x: lightActual.pixelsWide / 2, y: 3), try color(legacyLight, x: legacyLight.pixelsWide / 2, y: 3))

            let darkActual = try render(RecordButton(title: title) {}, dark: true)
            XCTAssertEqual(darkActual.pixelsWide, lightActual.pixelsWide)
            XCTAssertEqual(darkActual.pixelsHigh, Int(MeetSize.controlSm))
            XCTAssertEqual(try color(darkActual, x: darkActual.pixelsWide / 2, y: 3), try rgba("#ffffff", dark: true))
            XCTAssertEqual(try color(darkActual, x: 16, y: 16), try rgba("#121213", dark: true))
            let bgMainDark = MeetColor.nsColor(hex: try XCTUnwrap(MeetColor.bgMain.hex(dark: true)))
            let renderedFill = try XCTUnwrap(darkActual.colorAt(x: darkActual.pixelsWide / 2, y: 3)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThanOrEqual(contrast(renderedFill, bgMainDark), 3.0)
        }
    }

    func testRecordButtonRendersDistinctHoverPressedFocusAndDisabledStatesInBothThemes() throws {
        let pad = 8
        for dark in [false, true] {
            var bitmaps: [MeetControlState: NSBitmapImageRep] = [:]
            for state in [MeetControlState.normal, .hover, .pressed, .focus, .disabled] {
                let view = RecordButton(title: "New recording") {}
                    .environment(\.meetPreviewState, state)
                    .padding(CGFloat(pad))
                bitmaps[state] = try render(view, dark: dark)
            }
            let normal = try XCTUnwrap(bitmaps[.normal])
            let hover = try XCTUnwrap(bitmaps[.hover])
            let pressed = try XCTUnwrap(bitmaps[.pressed])
            let focus = try XCTUnwrap(bitmaps[.focus])
            let disabled = try XCTUnwrap(bitmaps[.disabled])

            let normalFill = try color(normal, x: normal.pixelsWide / 2, y: pad + 3)
            let hoverFill = try color(hover, x: hover.pixelsWide / 2, y: pad + 3)
            let pressedFill = try color(pressed, x: pressed.pixelsWide / 2, y: pad + 3)
            let disabledFill = try color(disabled, x: disabled.pixelsWide / 2, y: pad + 3)

            XCTAssertEqual(normalFill, try rgba(dark ? "#ffffff" : "#212122", dark: dark))
            XCTAssertEqual(hoverFill, try rgba(dark ? "#e3e4e6" : "#2f2f31", dark: dark))
            XCTAssertEqual(pressedFill, hoverFill)
            XCTAssertNotEqual(hoverFill, normalFill)
            XCTAssertEqual(disabledFill, try rgba(try XCTUnwrap(MeetColor.bgActive.hex(dark: dark)), dark: dark))

            // Dot ink stays normal on hover/pressed and switches to textDisabled when disabled.
            XCTAssertEqual(try color(hover, x: pad + 16, y: pad + 16), try rgba(dark ? "#121213" : "#ffffff", dark: dark))
            XCTAssertEqual(try color(pressed, x: pad + 16, y: pad + 16), try rgba(dark ? "#121213" : "#ffffff", dark: dark))
            XCTAssertEqual(try color(disabled, x: pad + 16, y: pad + 16), try rgba(try XCTUnwrap(MeetColor.textDisabled.hex(dark: dark)), dark: dark))

            // Focus ring draws outside the capsule bounds only when focused.
            XCTAssertEqual(opaquePixelsOutside(normal, pad: pad), 0, "Normal button must not draw focus ring dark=\(dark)")
            XCTAssertGreaterThan(opaquePixelsOutside(focus, pad: pad), 20, "Focused button must draw MeetFocusRing outside bounds dark=\(dark)")
        }
    }

    func testRecordButtonUsesMeetButtonStyleWithoutForcedDarkSchemeOrCustomStateLogic() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let controls = try String(contentsOf: root.appendingPathComponent("Sources/MeetKit/Screens/RecordingControls.swift"), encoding: .utf8)
        let section = try XCTUnwrap(controls.components(separatedBy: "struct RecordButton: View {").dropFirst().first?
            .components(separatedBy: "struct RecordingControls: View {").first)
        XCTAssertTrue(section.contains("MeetButtonStyle(variant: .record, size: .sm, focused: focused, horizontalPadding: MeetSpace.s150)"))
        XCTAssertTrue(section.contains(".focused($focused).focusEffectDisabled()"))
        XCTAssertTrue(section.contains(".meetShellMeasurement(\"meeting-record\")"))
        XCTAssertFalse(section.contains(".environment(\\.colorScheme, .dark)"))
        XCTAssertFalse(section.contains(".onHover"))
        XCTAssertFalse(section.contains(".scaleEffect"))
    }

    func testNoteTopBarAndMeetingsRecordButtonKeepMeasurementIdentifier() throws {
        var frames: [String: CGRect] = [:]
        let topBar = MeetWindowTopBar(back: {}, record: {})
            .frame(width: 960)
            .environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
        _ = try render(topBar, dark: true)
        let measured = try XCTUnwrap(frames["meeting-record"])
        XCTAssertEqual(measured.height, MeetSize.controlSm, accuracy: 0.5)
    }

    func testOtherMeetButtonVariantsKeepExistingNormalHoverPressedDisabledColors() {
        let primary = MeetButtonStyle(variant: .primary, size: .md)
        XCTAssertEqual(primary.colors(.normal).bg, .buttonPrimaryBg)
        XCTAssertEqual(primary.colors(.normal).fg, .buttonPrimaryFg)
        XCTAssertEqual(primary.colors(.hover).bg, .buttonPrimaryHover)
        XCTAssertEqual(primary.colors(.pressed).bg, .buttonPrimaryHover)
        XCTAssertEqual(primary.colors(.disabled).bg, .bgActive)
        XCTAssertEqual(primary.colors(.disabled).fg, .textDisabled)

        let secondary = MeetButtonStyle(variant: .secondary, size: .md)
        XCTAssertEqual(secondary.colors(.normal).bg, .bgHover)
        XCTAssertEqual(secondary.colors(.hover).bg, .bgActive)
        XCTAssertEqual(secondary.colors(.pressed).bg, .bgNavActive)

        let outline = MeetButtonStyle(variant: .outline, size: .md)
        XCTAssertNil(outline.colors(.normal).bg)
        XCTAssertEqual(outline.colors(.hover).bg, .bgHover)
        XCTAssertEqual(outline.colors(.pressed).bg, .bgActive)

        let ghost = MeetButtonStyle(variant: .ghost, size: .md)
        XCTAssertNil(ghost.colors(.normal).bg)
        XCTAssertEqual(ghost.colors(.hover).bg, .bgHover)
        XCTAssertEqual(ghost.colors(.pressed).bg, .bgActive)

        let destructive = MeetButtonStyle(variant: .destructive, size: .md)
        XCTAssertEqual(destructive.colors(.normal).bg, .buttonDestructiveBg)
        XCTAssertEqual(destructive.colors(.normal).fg, .buttonPrimaryFg)
    }

    private func appearance(_ dark: Bool) throws -> NSAppearance {
        try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
    }

    private func render<V: View>(_ view: V, dark: Bool, scale: CGFloat = 1) throws -> NSBitmapImageRep {
        var image: CGImage?
        try appearance(dark).performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: view
                .environment(\.meetNativeControls, false)
                .environment(\.colorScheme, dark ? .dark : .light))
            renderer.scale = scale
            image = renderer.cgImage
        }
        return NSBitmapImageRep(cgImage: try XCTUnwrap(image))
    }

    private func color(_ image: NSBitmapImageRep, x: Int, y: Int) throws -> [Int] {
        let value = try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        return [value.redComponent, value.greenComponent, value.blueComponent, value.alphaComponent]
            .map { Int(($0 * 255).rounded()) }
    }

    private func rgba(_ hex: String, dark: Bool) throws -> [Int] {
        let swatch = try render(Rectangle().fill(Color(nsColor: MeetColor.nsColor(hex: hex))).frame(width: 8, height: 8), dark: dark)
        return try color(swatch, x: 4, y: 4)
    }

    private func assertColor(_ color: NSColor, hex: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let actual = try XCTUnwrap(color.usingColorSpace(.sRGB), file: file, line: line)
        let expected = try XCTUnwrap(MeetColor.nsColor(hex: hex).usingColorSpace(.sRGB), file: file, line: line)
        for (a, e) in zip([actual.redComponent, actual.greenComponent, actual.blueComponent, actual.alphaComponent],
                          [expected.redComponent, expected.greenComponent, expected.blueComponent, expected.alphaComponent]) {
            XCTAssertEqual(a, e, accuracy: 2.0 / 255, hex, file: file, line: line)
        }
    }

    private func opaquePixelsOutside(_ bitmap: NSBitmapImageRep, pad: Int) -> Int {
        var count = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide where x < pad || x >= bitmap.pixelsWide - pad || y < pad || y >= bitmap.pixelsHigh - pad {
                if (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 { count += 1 }
            }
        }
        return count
    }

    private func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        func luminance(_ value: NSColor) -> Double {
            let rgb = value.usingColorSpace(.sRGB)!
            let channels = [Double(rgb.redComponent), Double(rgb.greenComponent), Double(rgb.blueComponent)].map { channel -> Double in
                channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
            }
            return channels[0] * 0.2126 + channels[1] * 0.7152 + channels[2] * 0.0722
        }
        let x = luminance(a), y = luminance(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
}
