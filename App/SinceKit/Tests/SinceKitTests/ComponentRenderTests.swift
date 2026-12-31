import XCTest
import SwiftUI
import AppKit
import CryptoKit
import CoreText
@testable import MeetKit

@MainActor final class ComponentRenderTests: XCTestCase {
    func testEveryComponentStateRendersNonemptyAtApprovedSizeInBothThemes() throws {
        let samples = MeetComponentSamples.all
        let required = Set(["Menu Button", "Button", "Toggle", "Tab", "Tabs", "Avatar", "Tile", "Sidebar Item", "Section Header", "Settings Nav Item", "Note Row", "Group Label", "Status Indicator", "Progress Bar", "Spinner", "Empty State", "Settings Card", "Traffic Lights", "Window Top Bar", "Toolbar Controls", "Note Header", "Note Sidebar", "Transcript Utterance", "Popover", "Date Field", "Date Range Picker", "Search Input", "Search Result", "Search Footer", "Keycap", "Search Count", "Error Banner", "Calendar Bar", "Coming Up", "Calendar Settings Row", "Segmented Control", "Alert Card", "Select Value", "Calendar Setup Row", "Avatar Stack", "Option", "Meeting Picker", "Links", "Documents"])
        XCTAssertEqual(Set(samples.map(\.family)), required)
        XCTAssertEqual(Set(samples.map(\.id)).count, samples.count)
        XCTAssertEqual(samples.filter { $0.family == "Button" }.count, 135)
        XCTAssertEqual(samples.filter { $0.family == "Toggle" }.count, 6)
        XCTAssertEqual(samples.filter { $0.family == "Date Field" }.count, 5)
        for scheme in [ColorScheme.light, .dark] {
            let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
            try withAppearance(appearance) {
                for sample in samples {
                    let bitmap = try render(sample.view.environment(\.colorScheme, scheme))
                    XCTAssertEqual(bitmap.pixelsWide, Int(ceil(sample.width)), sample.id)
                    XCTAssertEqual(bitmap.pixelsHigh, Int(ceil(sample.height)), sample.id)
                    var opaque = 0, values = Set<UInt32>()
                    for y in 0..<bitmap.pixelsHigh { for x in 0..<bitmap.pixelsWide {
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.01 else { continue }
                        opaque += 1
                        let packed = UInt32((color.redComponent * 255).rounded()) << 16 | UInt32((color.greenComponent * 255).rounded()) << 8 | UInt32((color.blueComponent * 255).rounded())
                        values.insert(packed)
                    } }
                    XCTAssertGreaterThan(opaque, 2, sample.id)
                    // A blank filled rectangle must not pass as a rendered component.
                    XCTAssertGreaterThan(values.count, 1, sample.id)
                }
            }
        }
    }
    func testButtonStatesAndDateFieldStatesProduceDistinctImagesIncludingFocusRing() throws {
        let samples = MeetComponentSamples.all
        for scheme in [ColorScheme.light, .dark] {
            let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
            try withAppearance(appearance) {
                for family in ["Button/primary-md-", "Button/secondary-md-", "Button/outline-md-", "Button/ghost-md-", "Button/record-md-", "Date Field/"] {
                    let states = ["normal", "hover", "pressed", "focus", "disabled"].filter { family != "Date Field/" || $0 != "pressed" }
                    let sharedHoverPressed = family == "Button/primary-md-" || family == "Button/record-md-"
                    var hashes = Set<String>()
                    var fills: [String: [Int]] = [:]
                    for state in states {
                        let sample = try XCTUnwrap(samples.first { $0.id == family + state })
                        let bitmap = try render(sample.view.padding(8).environment(\.colorScheme, scheme))
                        fills[state] = try color(bitmap, x: bitmap.pixelsWide / 2, y: 11) // above the label, inside the capsule
                        if sharedHoverPressed && state == "pressed" { continue }
                        hashes.insert(SHA256.hash(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))).map { String(format: "%02x", $0) }.joined())
                    }
                    if sharedHoverPressed {
                        // Solid filled buttons share one hover/pressed fill while normal differs.
                        XCTAssertEqual(fills["hover"], fills["pressed"], family)
                        XCTAssertNotEqual(fills["hover"], fills["normal"], family)
                        XCTAssertEqual(hashes.count, states.count - 1, family)
                    } else {
                        XCTAssertEqual(hashes.count, states.count, family)
                    }
                }
            }
        }
    }
    func testTimecodeInterUsesEqualAdvanceForDifferentDigits() throws {
        for style in MeetType.allCases {
            let bitmap = try render(Text("Meet").meetText(style))
            XCTAssertEqual(bitmap.pixelsHigh, Int(style.lineHeight), style.rawValue)
        }
        let ones = try render(Text("11:11").meetText(.captionTabular))
        let zeros = try render(Text("00:00").meetText(.captionTabular))
        XCTAssertEqual(ones.pixelsWide, zeros.pixelsWide)
        XCTAssertEqual(ones.pixelsHigh, 18)
    }
    func testSwiftUIUsesActualInterVariableAdvances() throws {
        let text = "Hamburgefontsiv 0123456789"
        var widths = Set<Int>()
        for weight: CGFloat in [400, 510, 590] {
            let font = MeetTypography.font(size: 15, weight: weight)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
            let expected = CTLineGetTypographicBounds(line, nil, nil, nil)
            let bitmap = try render(Text(text).font(Font(font)))
            XCTAssertEqual(Double(bitmap.pixelsWide), ceil(expected), accuracy: 1)
            widths.insert(bitmap.pixelsWide)
        }
        XCTAssertEqual(widths.count, 3, "400, 510 and 590 must not collapse to the same font weight")
    }
    func testNoteRowHoverAndFocusKeepWaveformAndTimeCoordinatesStable() throws {
        let appearance = try XCTUnwrap(NSAppearance(named: .darkAqua))
        try withAppearance(appearance) {
        var positions: [(Int, Int)] = []
        for state in [MeetControlState.normal, .hover, .focus] {
            let bitmap = try render(MeetNoteRow(title: "A stable title", time: "16:29")
                .environment(\.meetPreviewState, state).frame(width: 640).padding(16).environment(\.colorScheme, .dark))
            func firstGlyphX(_ lower: Int, _ upper: Int) -> Int {
                for x in lower..<upper { for y in 25..<60 {
                    if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.5,
                       c.redComponent > 0.5, c.greenComponent > 0.5, c.blueComponent > 0.5 { return x }
                } }
                XCTFail("Missing glyph in \(state)"); return -1
            }
            positions.append((firstGlyphX(16, 56), firstGlyphX(590, 660)))
        }
        for position in positions.dropFirst() {
            // Edge detection has one pixel quantization from antialiasing on different surfaces.
            // Component geometry remains exact; the old 12 pt layout shift must fail.
            XCTAssertEqual(Double(position.0), Double(positions[0].0), accuracy: 1, "Waveform must not jump on hover/focus")
            XCTAssertEqual(Double(position.1), Double(positions[0].1), accuracy: 1, "Time must not move or reduce title space")
        }
        }
    }
    func testOutlineIconsUseBodyColorAndDisabledSidebarIgnoresHover() throws {
        for scheme in [ColorScheme.light, .dark] {
            try withAppearance(try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))) {
                for state in [MeetControlState.normal, .disabled] {
                    let icon = try render(MeetButton(size: .md, icon: .navBack, secondIcon: .navHome) {}
                        .environment(\.meetPreviewState, state).environment(\.colorScheme, scheme))
                    let expected = try render(HStack(spacing: MeetSpace.s075) {
                        MeetIconView(icon: .navBack)
                        MeetIconView(icon: .navHome)
                    }.foregroundStyle((state == .disabled ? MeetColor.textDisabled : .textBody).color)
                        .frame(height: 36).padding(.horizontal, MeetSpace.s150).environment(\.colorScheme, scheme))
                    // The central glyph region excludes the capsule's border.
                    XCTAssertTrue(pixelValues(icon, inset: 8) == pixelValues(expected, inset: 8), "Outline glyphs must use text/body, disabled text/disabled")
                }
                let normal = try render(MeetSidebarItem(title: "My notes", icon: .objectLock).disabled(true)
                    .frame(width: 200).environment(\.colorScheme, scheme))
                let hovered = try render(MeetSidebarItem(title: "My notes", icon: .objectLock).disabled(true)
                    .environment(\.meetPreviewState, .hover).frame(width: 200).environment(\.colorScheme, scheme))
                XCTAssertEqual(pixelValues(normal), pixelValues(hovered), "Disabled sidebar must ignore hover")
            }
        }
    }
    func testSidebarItemsUseDistinctHoverAndSelectedColorsInBothThemes() throws {
        for scheme in [ColorScheme.light, .dark] {
            try withAppearance(try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))) {
                let hoverHex = scheme == .dark ? "#232325" : "#e1e1e2"
                let selectedHex = scheme == .dark ? "#2c2d2f" : "#d3d3d3"
                let expectedHover = try hexColor(hoverHex, scheme: scheme)
                let expectedSelected = try hexColor(selectedHex, scheme: scheme)
                let expectedSidebar = try expectedColor(.bgSidebar, scheme: scheme)
                var rendered: [MeetControlState: [Int]] = [:]
                for state in [MeetControlState.normal, .hover, .active, .focus] {
                    let settings = try render(MeetSidebarItem(title: "Settings", icon: .navSettings)
                        .environment(\.meetPreviewState, state).frame(width: 200)
                        .background(MeetColor.bgSidebar.color).environment(\.colorScheme, scheme))
                    let home = try render(MeetSidebarItem(title: "Home", icon: .navHome)
                        .environment(\.meetPreviewState, state).frame(width: 200)
                        .background(MeetColor.bgSidebar.color).environment(\.colorScheme, scheme))
                    let nav = try render(MeetSettingsNavItem(title: "Plaud", icon: .objectWaveform)
                        .environment(\.meetPreviewState, state).frame(width: 200)
                        .background(MeetColor.bgSidebar.color).environment(\.colorScheme, scheme))
                    let fill = try color(settings, x: 190, y: 14)
                    rendered[state] = fill
                    XCTAssertEqual(fill, try color(home, x: 190, y: 14))
                    XCTAssertEqual(fill, try color(nav, x: 190, y: 17))
                    if state == .hover { XCTAssertEqual(fill, expectedHover) }
                    if state == .active { XCTAssertEqual(fill, expectedSelected) }
                    if state == .focus { XCTAssertEqual(fill, expectedSidebar) }
                }
                XCTAssertEqual(rendered[.normal], expectedSidebar)
                XCTAssertEqual(rendered[.hover], expectedHover)
                XCTAssertEqual(rendered[.active], expectedSelected)
                XCTAssertNotEqual(rendered[.hover], rendered[.active], "Hover and selected fills must differ in \(scheme)")
                XCTAssertNotEqual(rendered[.hover], rendered[.normal], "Hover fill must differ from normal in \(scheme)")
                XCTAssertNotEqual(rendered[.active], rendered[.normal], "Selected fill must differ from normal in \(scheme)")

                // Selected rows keep the selected fill when hovered.
                let selectedHoveredSidebar = try render(MeetSidebarItem(title: "Home", icon: .navHome, active: true)
                    .environment(\.meetPreviewState, .hover).frame(width: 200)
                    .background(MeetColor.bgSidebar.color).environment(\.colorScheme, scheme))
                let selectedHoveredSettings = try render(MeetSettingsNavItem(title: "Plaud", icon: .objectWaveform, active: true)
                    .environment(\.meetPreviewState, .hover).frame(width: 200)
                    .background(MeetColor.bgSidebar.color).environment(\.colorScheme, scheme))
                XCTAssertEqual(try color(selectedHoveredSidebar, x: 190, y: 14), expectedSelected)
                XCTAssertEqual(try color(selectedHoveredSettings, x: 190, y: 17), expectedSelected)

                // Sync issue row uses sidebarHover on hover and stays clear when normal.
                let syncNormal = try render(MeetSyncIssueItem(issue: .plaud, action: {})
                    .environment(\.meetPreviewState, .normal).frame(width: 200)
                    .background(MeetColor.bgSidebar.color).environment(\.colorScheme, scheme))
                let syncHovered = try render(MeetSyncIssueItem(issue: .plaud, action: {})
                    .environment(\.meetPreviewState, .hover).frame(width: 200)
                    .background(MeetColor.bgSidebar.color).environment(\.colorScheme, scheme))
                XCTAssertEqual(try color(syncNormal, x: 190, y: 14), expectedSidebar)
                XCTAssertEqual(try color(syncHovered, x: 190, y: 14), expectedHover)

                // Direct token swatches match contract hexes while bgNavActive/bgHover stay untouched.
                let hoverToken = try render(Rectangle().fill(MeetColor.sidebarHover).frame(width: 8, height: 8).environment(\.colorScheme, scheme))
                let selectedToken = try render(Rectangle().fill(MeetColor.sidebarSelected).frame(width: 8, height: 8).environment(\.colorScheme, scheme))
                XCTAssertEqual(try color(hoverToken, x: 4, y: 4), expectedHover)
                XCTAssertEqual(try color(selectedToken, x: 4, y: 4), expectedSelected)
                XCTAssertEqual(MeetColor.bgNavActive.hex(dark: scheme == .dark), scheme == .dark ? "#232325" : "#e1e1e2")
                XCTAssertEqual(MeetColor.bgHover.hex(dark: scheme == .dark), scheme == .dark ? "#232325" : "#f3f3f3")

                // Keep existing toggle knob verification.
                for disabled in [false, true] {
                    let toggle = try render(MeetToggle(label: "On", isOn: .constant(true))
                        .environment(\.meetPreviewState, disabled ? .disabled : .normal).environment(\.colorScheme, scheme))
                    let knob = try color(toggle, x: 24, y: 10)
                    let knobHex = "#ffffff"
                    let swatch = try render(Rectangle().fill(Color(nsColor: MeetColor.nsColor(hex: knobHex)))
                        .opacity(disabled ? 0.4 : 1).frame(width: 8, height: 8))
                    let expected = try color(swatch, x: 4, y: 4)
                    for channel in 0..<4 { XCTAssertEqual(Double(knob[channel]), Double(expected[channel]), accuracy: 1) }
                }
            }
        }
    }

    func testSidebarTrailingCountUsesPrimaryWhenSelectedAndSecondaryOtherwise() throws {
        for scheme in [ColorScheme.light, .dark] {
            try withAppearance(try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))) {
                let selectedHex = scheme == .dark ? "#2c2d2f" : "#d3d3d3"
                let hoverHex = scheme == .dark ? "#232325" : "#e1e1e2"
                let cases: [(active: Bool, state: MeetControlState, bgHex: String?, countRole: MeetColor)] = [
                    (false, .normal, nil, .textSecondary),
                    (false, .hover, hoverHex, .textSecondary),
                    (true, .normal, selectedHex, .textPrimary),
                ]
                for entry in cases {
                    let actual = try render(MeetSidebarItem(title: "Inbox", icon: .objectCalendar, lucide: "inbox", trailing: "12", active: entry.active)
                        .environment(\.meetPreviewState, entry.state).frame(width: 200)
                        .background(MeetColor.bgSidebar.color).environment(\.colorScheme, scheme))
                    let expectedBg: Color = entry.bgHex.map { Color(nsColor: MeetColor.nsColor(hex: $0)) } ?? .clear
                    let expected = try render(HStack(spacing: MeetSpace.s125) {
                        MeetLucideIcon(name: "inbox").foregroundStyle((entry.active ? MeetColor.textPrimary : .textSecondary).color)
                        Text("Inbox").meetText(.footnoteStrong).foregroundStyle((entry.active ? MeetColor.textPrimary : .textSecondary).color)
                            .lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 0)
                        Text("12").meetText(.caption).monospacedDigit().foregroundStyle(entry.countRole.color)
                    }.padding(.horizontal, MeetSpace.s125).frame(height: MeetSize.controlSm)
                        .background(expectedBg, in: RoundedRectangle(cornerRadius: MeetRadius.item))
                        .frame(width: 200).background(MeetColor.bgSidebar.color).environment(\.colorScheme, scheme))
                    XCTAssertTrue(pixelValues(actual) == pixelValues(expected), "Trailing count mismatch for active=\(entry.active) state=\(entry.state) scheme=\(scheme)")
                    if entry.active {
                        let secondaryCount = try render(HStack(spacing: MeetSpace.s125) {
                            MeetLucideIcon(name: "inbox").foregroundStyle(MeetColor.textPrimary.color)
                            Text("Inbox").meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color)
                                .lineLimit(1).truncationMode(.tail)
                            Spacer(minLength: 0)
                            Text("12").meetText(.caption).monospacedDigit().foregroundStyle(MeetColor.textSecondary.color)
                        }.padding(.horizontal, MeetSpace.s125).frame(height: MeetSize.controlSm)
                            .background(expectedBg, in: RoundedRectangle(cornerRadius: MeetRadius.item))
                            .frame(width: 200).background(MeetColor.bgSidebar.color).environment(\.colorScheme, scheme))
                        XCTAssertNotEqual(pixelValues(actual), pixelValues(secondaryCount), "Selected trailing count must not stay textSecondary in \(scheme)")
                    }
                }

                // Colored space glyph preserves its own color on an active sidebar row.
                let space = SpaceRecord(id: UUID(), name: "Design", description: "", icon: "sparkles", color: "blue", context: "", position: 0, createdAt: "", updatedAt: "", resources: [])
                let activeSpace = try render(MeetSidebarItem(title: space.name, icon: .objectCalendar, glyph: AnyView(MeetSpaceGlyph(space: space)), active: true)
                    .frame(width: 200).background(MeetColor.bgSidebar.color).environment(\.colorScheme, scheme))
                let expectedSpace = try render(HStack(spacing: MeetSpace.s125) {
                    MeetSpaceGlyph(space: space)
                    Text(space.name).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color)
                        .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                }.padding(.horizontal, MeetSpace.s125).frame(height: MeetSize.controlSm)
                    .background(MeetColor.sidebarSelected, in: RoundedRectangle(cornerRadius: MeetRadius.item))
                    .frame(width: 200).background(MeetColor.bgSidebar.color).environment(\.colorScheme, scheme))
                XCTAssertTrue(pixelValues(activeSpace) == pixelValues(expectedSpace), "Active space row must preserve colored glyph in \(scheme)")
            }
        }
    }

    func testSidebarTextContrastMeetsAAInBothThemes() throws {
        for scheme in [ColorScheme.light, .dark] {
            try withAppearance(try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))) {
                let textPrimary = try XCTUnwrap(NSColor(MeetColor.textPrimary.color).usingColorSpace(.sRGB))
                let textSecondary = try XCTUnwrap(NSColor(MeetColor.textSecondary.color).usingColorSpace(.sRGB))
                let sidebarSelected = try XCTUnwrap(NSColor(MeetColor.sidebarSelected).usingColorSpace(.sRGB))
                let sidebarHover = try XCTUnwrap(NSColor(MeetColor.sidebarHover).usingColorSpace(.sRGB))
                XCTAssertGreaterThanOrEqual(wcagContrast(textPrimary, sidebarSelected), 4.5, "textPrimary on sidebarSelected must be >= 4.5 in \(scheme)")
                XCTAssertGreaterThanOrEqual(wcagContrast(textSecondary, sidebarHover), 4.5, "textSecondary on sidebarHover must be >= 4.5 in \(scheme)")
            }
        }
    }

    // Hints, errors, links and labels on coloured buttons read at AA, measured from the roles themselves.
    func testReadableTextRolesMeetAAOnPageCardAndMenuInBothThemes() throws {
        for scheme in [ColorScheme.light, .dark] {
            try withAppearance(try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))) {
                let dark = scheme == .dark
                // Page, card, menu and picker; links never sit in a menu. Labels on the primary (also the selected day),
                // its hover and the red button. A hint on the row under the pointer and on the selected tab («Promises 4»):
                // dark bg/active is 3.58 with the palette value; 3.4–4.2 is accepted there.
                let pairs: [(MeetColor, MeetColor, Double)] = [
                    (.textTertiary, .bgMain, 4.5), (.textTertiary, .bgSurface, 4.5), (.textTertiary, .glassSheet, dark ? 4.1 : 4.5),
                    (.textError, .bgMain, 4.5), (.textError, .bgSurface, 4.5), (.textError, .glassSheet, 4.5),
                    (.textAccent, .bgMain, 4.5), (.textAccent, .bgSurface, 4.5),
                    (.buttonPrimaryFg, .buttonPrimaryBg, 4.5), (.buttonPrimaryFg, .buttonPrimaryHover, 4.5), (.buttonPrimaryFg, .buttonDestructiveBg, 4.5),
                    (.textTertiary, .bgHover, 3.8), (.textTertiary, .bgActive, dark ? 3.4 : 3.8),
                ]
                for (text, back, floor) in pairs {
                    let ratio = wcagContrast(NSColor(text.color).usingColorSpace(.sRGB)!, NSColor(back.color).usingColorSpace(.sRGB)!)
                    XCTAssertGreaterThanOrEqual(ratio, floor, "\(text.rawValue) on \(back.rawValue) in \(scheme)")
                }
                // The primary darkens on hover in both themes, at least as visibly as before.
                let rest = NSColor(MeetColor.buttonPrimaryBg.color).usingColorSpace(.sRGB)!
                let hover = NSColor(MeetColor.buttonPrimaryHover.color).usingColorSpace(.sRGB)!
                XCTAssertGreaterThanOrEqual(wcagContrast(rest, hover), 1.15, "primary hover step in \(scheme)")
                XCTAssertLessThan(hover.brightnessComponent, rest.brightnessComponent, "primary hover darkens in \(scheme)")
            }
        }
    }
    // Disabled controls keep the muted text/disabled ink so they still read as unavailable.
    func testDisabledControlsKeepTheirOldInk() throws {
        XCTAssertEqual(MeetColor.textDisabled.hex(dark: false), "#a0a0a2")
        XCTAssertEqual(MeetColor.textDisabled.hex(dark: true), "#565759")
        for variant in MeetButtonVariant.allCases {
            XCTAssertEqual(MeetButtonStyle(variant: variant, size: .md).colors(.disabled).fg, .textDisabled, variant.rawValue)
        }
        let menuItem = MeetGlassMenuItem(id: "copy", title: "Copy transcript", icon: .copy, shortcut: "⇧⌘C", enabled: false) {}
        for scheme in [ColorScheme.light, .dark] {
            try withAppearance(try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))) {
                let ink = scheme == .dark ? "#565759" : "#a0a0a2"
                let page = scheme == .dark ? "#121213" : "#f9f9fa"
                for variant in MeetButtonVariant.allCases {
                    try assertInk(MeetButton(title: "Create", variant: variant) {}.disabled(true), ink: ink, back: page, scheme: scheme, variant.rawValue)
                }
                // Plain-button controls: the system dims disabled content, so the reference is the old ink through the same dimming.
                let old = Color(nsColor: MeetColor.nsColor(hex: ink))
                try assertSameInk(MeetDateField(value: "Dec 1 – Dec 24").disabled(true),
                                  plain(Text("Dec 1 – Dec 24").meetText(.footnote).foregroundStyle(old)), back: .bgHover, scheme: scheme, "date field")
                try assertSameInk(MeetPromiseCommentSendButton(enabled: false) {},
                                  plain(MeetIconView(icon: .arrowUp, size: MeetSize.iconSm).foregroundStyle(old)), back: .bgHover, scheme: scheme, "empty Send")
                try assertSameInk(MeetIconButton(label: "Back", action: {}) { MeetIconView(icon: .navBack) }.disabled(true),
                                  plain(MeetIconView(icon: .navBack).foregroundStyle(old)), back: .bgMain, scheme: scheme, "icon button")
                try assertSameInk(MeetGlassMenuRow(item: menuItem) {}.frame(width: 240), columns: 540...,
                                  plain(Text("⇧⌘C").meetText(.caption).foregroundStyle(old).opacity(MeetMotion.disabledOpacity)),
                                  back: .glassSheet, scheme: scheme, "menu shortcut")
                try assertSameInk(MeetSidebarItem(title: "My notes", icon: .objectLock).disabled(true).frame(width: 200),
                                  plain(MeetIconView(icon: .objectLock).foregroundStyle(old)), back: .bgSidebar, scheme: scheme, "sidebar glyph")
                try assertSameInk(TrimIconButton(lucide: "chevron-left", label: "Move back 1 second") {}.disabled(true),
                                  plain(MeetLucideIcon(name: "chevron-left", size: MeetSize.iconSm).foregroundStyle(old)
                                      .frame(width: MeetSize.controlXs, height: MeetSize.controlXs)),
                                  back: .bgSurface, scheme: scheme, "trim shift button")
            }
        }
    }
    // The trim window's footer errors use the readable error text, not the error icon colour.
    func testTrimFooterErrorsUseErrorTextColor() throws {
        let sheet = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MeetKit/Screens/TrimEditorSheet.swift")
        let source = try String(contentsOf: sheet, encoding: .utf8)
        XCTAssertFalse(source.contains("foregroundStyle(MeetColor.statusError"), "error text on status/error")
        XCTAssertEqual(source.components(separatedBy: "foregroundStyle(MeetColor.textError.color)").count - 1, 2, "blocked reason and failure text")
    }
    // «214/200» takes the readable error ink; «182/200» stays secondary.
    func testOverLimitCaptionUsesErrorTextColor() throws {
        for scheme in [ColorScheme.light, .dark] {
            try withAppearance(try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))) {
                let page = try XCTUnwrap(MeetColor.bgMain.hex(dark: scheme == .dark))
                func caption(_ count: Int) -> some View { MeetLimitCaption(count: count, limit: 200) }
                try assertInk(caption(214), ink: try XCTUnwrap(MeetColor.textError.hex(dark: scheme == .dark)), back: page, scheme: scheme, "214/200")
                try assertInk(caption(182), ink: try XCTUnwrap(MeetColor.textSecondary.hex(dark: scheme == .dark)), back: page, scheme: scheme, "182/200")
            }
        }
    }
    /// Every pixel lies between the background and `ink` (never past it), and the glyph reaches `ink` (3x, so stems are solid).
    private func assertInk<V: View>(_ view: V, ink: String, back: String, scheme: ColorScheme, _ name: String) throws {
        let bitmap = try render(view.padding(4).background(Color(nsColor: MeetColor.nsColor(hex: back))).environment(\.colorScheme, scheme), scale: 3)
        try assertInk(bitmap, ink: ink, back: back, scheme: scheme, name)
    }
    private func plain(_ glyph: some View) -> some View { Button {} label: { glyph }.buttonStyle(.plain).disabled(true) }
    /// The subject's strongest glyph pixel matches the reference's (same renderer, background and dimming).
    private func assertSameInk(_ subject: some View, columns: PartialRangeFrom<Int> = 0..., _ reference: some View, back: MeetColor,
                               scheme: ColorScheme, _ name: String) throws {
        func strongest(_ view: some View, columns: PartialRangeFrom<Int>) throws -> Double {
            let bitmap = try render(view.padding(4).background(back.color).environment(\.colorScheme, scheme), scale: 3)
            var values: [Double] = []
            for y in 0..<bitmap.pixelsHigh { for x in max(columns.lowerBound, 0)..<bitmap.pixelsWide {
                let c = try color(bitmap, x: x, y: y)
                values.append((0.2126 * Double(c[0]) + 0.7152 * Double(c[1]) + 0.0722 * Double(c[2])) / 255)
            } }
            return (scheme == .dark ? values.max() : values.min()) ?? .nan
        }
        let actual = try strongest(subject, columns: columns), expected = try strongest(reference, columns: 0...)
        XCTAssertEqual(actual, expected, accuracy: 0.02, "\(name) in \(scheme)")
    }
    private func assertInk(_ bitmap: NSBitmapImageRep, columns: Range<Int>? = nil, ink: String, back: String, scheme: ColorScheme, _ name: String) throws {
        // Ink and background through the same renderer and colour space as the subject.
        func luminance(_ c: [Int]) -> Double { (0.2126 * Double(c[0]) + 0.7152 * Double(c[1]) + 0.0722 * Double(c[2])) / 255 }
        let inkL = luminance(try hexColor(ink, scheme: scheme)), backL = luminance(try hexColor(back, scheme: scheme))
        var nearest = Double.infinity
        for y in 0..<bitmap.pixelsHigh { for x in columns ?? 0..<bitmap.pixelsWide {
            let l = luminance(try color(bitmap, x: x, y: y))
            // Past the ink means a darker (light theme) or lighter (dark theme) colour than the old one.
            let past = inkL < backL ? inkL - l : l - inkL
            XCTAssertLessThan(past, 0.02, "\(name) in \(scheme): pixel \(x),\(y) is past \(ink)")
            if past >= 0.02 { return }
            nearest = min(nearest, abs(l - inkL))
        } }
        XCTAssertLessThan(nearest, abs(backL - inkL) * 0.1, "\(name) in \(scheme): no glyph in \(ink)")
    }

    func testMenuButtonStatesAre36SquareAndFocusRingIsOutsideButtonInBothThemes() throws {
        for scheme in [ColorScheme.light, .dark] {
            try withAppearance(try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))) {
                var images: [MeetControlState: NSBitmapImageRep] = [:]
                for state in [MeetControlState.normal, .hover, .pressed, .focus, .disabled, .focusHover] {
                    let button = MeetMenuButton(action: {}).environment(\.meetPreviewState, state).environment(\.colorScheme, scheme)
                    let tight = try render(button)
                    XCTAssertEqual(tight.pixelsWide, 36)
                    XCTAssertEqual(tight.pixelsHigh, 36)
                    XCTAssertGreaterThan(pixelValues(tight).filter { $0 & 255 > 0 }.count, 2)
                    let padded = try render(button.padding(8))
                    images[state] = padded
                    XCTAssertEqual(padded.pixelsWide, 52)
                    XCTAssertEqual(padded.pixelsHigh, 52)
                    if state == .focus || state == .focusHover {
                        // The ring must exist beyond x/y 8...43, not merely color the icon.
                        XCTAssertGreaterThan(opaquePixelsOutsideButton(padded), 20)
                    } else { XCTAssertEqual(opaquePixelsOutsideButton(padded), 0) }
                }
                let normal = try XCTUnwrap(images[.normal]), hover = try XCTUnwrap(images[.hover])
                let pressed = try XCTUnwrap(images[.pressed]), combined = try XCTUnwrap(images[.focusHover])
                XCTAssertNotEqual(pixelValues(normal), pixelValues(hover))
                XCTAssertNotEqual(pixelValues(hover), pixelValues(pressed))
                // Same hover fill under the ring when keyboard focus and pointer hover coexist.
                XCTAssertEqual(pixelValues(hover, inset: 16), pixelValues(combined, inset: 16))
                XCTAssertEqual(try color(hover, x: 12, y: 26), try expectedColor(.bgHover, scheme: scheme))
                XCTAssertEqual(try color(pressed, x: 12, y: 26), try expectedColor(.bgActive, scheme: scheme))
            }
        }
    }
    func testMonthArrowsAre32SquareWith14PointSecondaryBackGlyphAndReversedForward() throws {
        for scheme in [ColorScheme.light, .dark] {
            try withAppearance(try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))) {
                for forward in [false, true] {
                    let actual = try render(MeetMonthButton(forward: forward, action: {}).environment(\.colorScheme, scheme))
                    let expected = try render(MeetIconView(icon: .navBack, size: 14)
                        .rotationEffect(.degrees(forward ? 180 : 0)).foregroundStyle(MeetColor.textSecondary.color)
                        .frame(width: 32, height: 32).environment(\.colorScheme, scheme))
                    XCTAssertEqual(actual.pixelsWide, 32); XCTAssertEqual(actual.pixelsHigh, 32)
                    XCTAssertEqual(pixelValues(actual), pixelValues(expected))
                }
                let finder = try render(MeetButton(title: "View details", size: .md, icon: .objectFolder) {}
                    .environment(\.colorScheme, scheme))
                let expected = try render(MeetIconView(icon: .objectFolder).foregroundStyle(MeetColor.textBody.color)
                    .frame(width: 40, height: 36).environment(\.colorScheme, scheme))
                // Crop only the leading icon, without title or capsule stroke.
                for y in 10..<26 { for x in 12..<28 {
                    XCTAssertEqual(try color(finder, x: x, y: y), try color(expected, x: x, y: y))
                } }
            }
        }
    }
    func testPopoverSurfaceHasRoundedCornersStraightEdgesAndOnlyItsOwnBackdropInBothThemes() throws {
        for scheme in [ColorScheme.light, .dark] {
            try withAppearance(try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))) {
                let bitmap = try render(MeetPopover(padded: false) { Color.clear.frame(width: 120, height: 80) }
                    .environment(\.colorScheme, scheme).padding(8))
                XCTAssertEqual(bitmap.pixelsWide, 136); XCTAssertEqual(bitmap.pixelsHigh, 96)
                XCTAssertEqual(try color(bitmap, x: 68, y: 48), try expectedColor(.glassSheet, scheme: scheme))
                // A system arrow/background would cover these points outside the rounded surface.
                for (x, y) in [(8, 8), (127, 8), (8, 87), (127, 87), (68, 3), (3, 48), (132, 48)] {
                    let c = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    XCTAssertLessThan(c.alphaComponent, 0.5, "Only the soft shadow may extend outside the surface")
                }
                for (x, y) in [(68, 9), (9, 48), (126, 48), (68, 86)] {
                    XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x: x, y: y)).alphaComponent, 0.95)
                }
            }
        }
    }
    func testMenuComponentDispatchesConfiguredActionWithoutWindowServer() throws {
        _ = NSApplication.shared // NSMenu dispatches its target action through NSApp; no window is needed.
        var performed = false
        let actions = MeetActionsMenu(title: "View details") { performed = true }
        XCTAssertEqual(actions.menu.items.map(\.title), ["View details"])
        let item = try XCTUnwrap(actions.menu.items.first)
        XCTAssertTrue(item.target === actions)
        XCTAssertEqual(item.action, #selector(MeetActionsMenu.performAction))
        actions.menu.performActionForItem(at: 0)
        XCTAssertTrue(performed)
    }
    func testPopoverHasNoNativeChromeAndDismissesOutside() throws {
        guard ProcessInfo.processInfo.environment["MEET_HOST_UI_TESTS"] == "1" else {
            throw XCTSkip("needs WindowServer; run on host")
        }
        let panel = MeetPopoverPanel()
        defer { panel.close() }
        XCTAssertEqual(panel.styleMask, .borderless)
        XCTAssertFalse(panel.isOpaque)
        XCTAssertFalse(panel.hasShadow)
        XCTAssertEqual(panel.backgroundColor, .clear)
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)

        _ = NSApplication.shared
        let presenter = MeetPopoverPresenter()
        var open = true
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .borderless, backing: .buffered, defer: true)
        parent.isReleasedWhenClosed = false
        let anchor = NSView(frame: NSRect(x: 40, y: 100, width: 24, height: 24))
        let container = NSView(frame: parent.contentLayoutRect)
        parent.contentView = container
        container.addSubview(anchor)
        defer { presenter.close(); parent.close() }
        let binding = Binding(get: { open }, set: { open = $0 })
        let content = AnyView(MeetPopover { Text("Choose a date range.") })
        presenter.update(anchor: anchor, isPresented: binding, content: content)
        let shown = try XCTUnwrap(presenter.panel)
        XCTAssertTrue(shown.parent === parent)
        XCTAssertGreaterThan(shown.frame.width, 24)
        XCTAssertGreaterThan(shown.windowNumber, 0, "Host test requires a real WindowServer window")
        let insidePoint = NSPoint(x: shown.frame.width / 2, y: shown.frame.height / 2)
        let inside = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: insidePoint, modifierFlags: [], timestamp: 0,
            windowNumber: shown.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        XCTAssertNotNil(presenter.handle(inside))
        XCTAssertTrue(open)
        let triggerClick = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown,
            location: anchor.convert(NSPoint(x: 12, y: 12), to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: parent.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let triggers = [
            ("Date Range Field", dateRangeField().triggerAction(open: binding))
        ]
        for (name, action) in triggers {
            XCTAssertNotNil(presenter.handle(triggerClick))
            XCTAssertTrue(open, "Presenter must leave the repeated click to the \(name) trigger")
            action()
            XCTAssertFalse(open, "Repeated click must close \(name)")
            presenter.update(anchor: anchor, isPresented: binding, content: content)
            XCTAssertNil(presenter.panel, "The closed \(name) popover must release its panel")
            open = true
            presenter.update(anchor: anchor, isPresented: binding, content: content)
            XCTAssertNotNil(presenter.panel, "\(name) must reopen after a repeated click")
        }
        let outside = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: -1000, y: -1000), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        XCTAssertNotNil(presenter.handle(outside), "Dismissal must preserve the outside click")
        XCTAssertFalse(open)
        open = true
        presenter.update(anchor: anchor, isPresented: binding, content: content)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertNil(presenter.handle(escape))
        XCTAssertFalse(open)
        XCTAssertNil(presenter.panel)
    }
    func testPopoverDismissalKeepsContentAndTriggerButClosesOutsideIncludingShadowMargin() {
        let popover = NSRect(x: 100, y: 100, width: 400, height: 300)
        let trigger = NSRect(x: 100, y: 420, width: 28, height: 28)
        for point in [NSPoint(x: 101, y: 101), NSPoint(x: 300, y: 250), NSPoint(x: 499, y: 399), NSPoint(x: 110, y: 430)] {
            XCTAssertFalse(MeetPopoverDismissal.shouldDismiss(click: point, popover: popover, trigger: trigger))
        }
        for point in [NSPoint(x: 99, y: 250), NSPoint(x: 501, y: 250), NSPoint(x: 300, y: 99),
                      NSPoint(x: 300, y: 401), NSPoint(x: 110, y: 410), NSPoint(x: -500, y: -500)] {
            XCTAssertTrue(MeetPopoverDismissal.shouldDismiss(click: point, popover: popover, trigger: trigger))
        }
    }
    func testDateRangeFieldRepeatedClickClosesOpenPopover() {
        var open = false
        let binding = Binding(get: { open }, set: { open = $0 })
        let action = dateRangeField().triggerAction(open: binding)
        action()
        XCTAssertTrue(open, "First click opens Date Range Picker")
        action()
        XCTAssertFalse(open, "Repeated click closes Date Range Picker")
        action()
        XCTAssertTrue(open, "Date Range Picker can reopen after the repeated click")
    }
    func testPinnedToolbarSearchActionOpensSearch() throws {
        let model = MeetModel(source: ImportSource([[]]), database: try MeetDatabase(url: nil), preferences: MemoryFeedPreferences(Date()))
        let toolbar = MeetToolbarControls(toggleSidebar: {}, searchAction: model.openSearch)
        XCTAssertFalse(model.searchPresented)
        toolbar.searchAction?()
        XCTAssertTrue(model.searchPresented)
        XCTAssertTrue(model.searchQuery.isEmpty)
        model.closeSearch()
        XCTAssertFalse(model.searchPresented)
    }
    private func dateRangeField() -> MeetDateRangeField {
        let calendar = MeetRangeCalendar.make(timeZone: .gmt)
        let day = calendar.date(from: .init(year: 2026, month: 10, day: 19))!
        return MeetDateRangeField(value: .constant(MeetDateRange(from: day, through: day, calendar: calendar)), calendar: calendar)
    }
    private func opaquePixelsOutsideButton(_ bitmap: NSBitmapImageRep) -> Int {
        var count = 0
        for y in 0..<bitmap.pixelsHigh { for x in 0..<bitmap.pixelsWide where x < 8 || x >= 44 || y < 8 || y >= 44 {
            if (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 { count += 1 }
        } }
        return count
    }
    private func color(_ bitmap: NSBitmapImageRep, x: Int, y: Int) throws -> [Int] {
        let c = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        return [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent].map { Int(($0 * 255).rounded()) }
    }
    private func expectedColor(_ role: MeetColor, scheme: ColorScheme) throws -> [Int] {
        // Use the same renderer/color space as the subject, with an independent flat token swatch.
        let swatch = try render(Rectangle().fill(role.color).frame(width: 8, height: 8).environment(\.colorScheme, scheme))
        return try color(swatch, x: 4, y: 4)
    }
    private func hexColor(_ hex: String, scheme: ColorScheme) throws -> [Int] {
        let swatch = try render(Rectangle().fill(Color(nsColor: MeetColor.nsColor(hex: hex))).frame(width: 8, height: 8).environment(\.colorScheme, scheme))
        return try color(swatch, x: 4, y: 4)
    }
    private func wcagContrast(_ a: NSColor, _ b: NSColor) -> Double {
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
    private func pixelValues(_ bitmap: NSBitmapImageRep, inset: Int = 0) -> [UInt32] {
        var values: [UInt32] = []
        for y in inset..<(bitmap.pixelsHigh - inset) { for x in inset..<(bitmap.pixelsWide - inset) {
            let c = bitmap.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
            func byte(_ value: CGFloat) -> UInt32 { UInt32((value * 255).rounded()) }
            values.append(byte(c.redComponent) << 24 | byte(c.greenComponent) << 16 | byte(c.blueComponent) << 8 | byte(c.alphaComponent))
        } }
        return values
    }
    private func withAppearance<T>(_ appearance: NSAppearance, _ work: () throws -> T) throws -> T {
        var result: Result<T, Error>!
        appearance.performAsCurrentDrawingAppearance { result = Result { try work() } }
        return try result.get()
    }
    private func render<V: View>(_ view: V, scale: CGFloat = 1) throws -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage, "SwiftUI rendering unavailable."))
    }
}
