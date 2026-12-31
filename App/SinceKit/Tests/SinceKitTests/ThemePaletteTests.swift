import XCTest
import SwiftUI
import AppKit
import MarkdownEngine
@testable import MeetKit

@MainActor final class ThemePaletteTests: XCTestCase {
    func testSecondaryTextAndCyanHaveApprovedLightPairs() throws {
        XCTAssertEqual(MeetColor.textSecondary.pair.light, "#5c5c5e")
        XCTAssertEqual(MeetColor.textSecondary.pair.dark, "#959597")
        XCTAssertEqual(MeetColor.calendarCyan.pair.light, "#26b5ce")
        let components = [92.0, 92.0, 94.0].map { value -> Double in
            let channel = value / 255
            return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        let luminance = zip(components, [0.2126, 0.7152, 0.0722]).reduce(0) { $0 + $1.0 * $1.1 }
        XCTAssertGreaterThan(1.05 / (luminance + 0.05), 6.3)
    }

    func testPresetsResolveToApprovedThemeColors() throws {
        let expected: [(NoteTileColor, String, String)] = [
            (.gray, "#5c5c5e", "#959597"), (.slate, "#95a2b3", "#95a2b3"),
            (.indigo, "#6d78d5", "#5e6ad2"), (.blue, "#4ea7fc", "#4ea7fc"),
            (.teal, "#26b5ce", "#26b5ce"), (.green, "#4cb782", "#4cb782"),
            (.yellow, "#d8a900", "#ffd300"), (.purple, "#bb87fc", "#bb87fc"),
            (.red, "#eb5757", "#eb5757")
        ]
        for dark in [false, true] {
            try appearance(dark).performAsCurrentDrawingAppearance {
                for (preset, light, night) in expected {
                    do { try assertColor(NSColor(preset.color), hex: dark ? night : light) }
                    catch { XCTFail("\(error)") }
                }
            }
        }
    }

    func testPersistedTealIconStillResolvesThroughTheCardReader() throws {
        let db = try MeetDatabase(url: nil, profileColor: { .teal })
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "cyan-preset", name: "Cyan note",
            start: Date(timeIntervalSince1970: 0), duration: 60), transcript: "Text"))
        try db.updateCard(note.id, icon: .lucide("calendar", color: .teal))
        let card = try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(note.id.uuidString)
        XCTAssertEqual(card.icon, "lucide:calendar:teal")
        XCTAssertEqual(NoteIconAppearance(title: card.title, icon: card.icon, tileColor: card.tileColor).color, .teal)
    }

    func testLetterAndLucideTilesUseQuarterOpacityWithoutChangingGeometry() throws {
        XCTAssertEqual(MeetIconPickerMetrics.tileOpacity, 0.25)
        for dark in [false, true] {
            for icon in [nil, "lucide:calendar:green"] as [String?] {
                let bitmap = try render(MeetNoteIcon(title: "Green", icon: icon, tileColor: .green)
                    .background(MeetColor.bgMain.color), dark: dark)
                XCTAssertEqual(bitmap.pixelsWide, Int(MeetSize.tile))
                XCTAssertEqual(bitmap.pixelsHigh, Int(MeetSize.tile))
                // The left middle misses the glyph and the rounded corners.
                let background = dark ? [18.0, 18.0, 19.0] : [249.0, 249.0, 250.0]
                let components = zip([76.0, 183.0, 130.0], background).map { Int(($0 * 0.25 + $1 * 0.75).rounded()) }
                let expected = try reference(String(format: "#%02x%02x%02x", components[0], components[1], components[2]))
                let pixel = try XCTUnwrap(bitmap.colorAt(x: 3, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
                for (actual, value) in zip([pixel.redComponent, pixel.greenComponent, pixel.blueComponent],
                                          [expected.redComponent, expected.greenComponent, expected.blueComponent]) {
                    XCTAssertEqual(actual, value, accuracy: 2.0 / 255)
                }
                XCTAssertGreaterThan(try count(bitmap, hex: "#4cb782"), 1, "The glyph must keep its full color")
            }
        }
    }

    func testOffToggleHasWhiteKnobInBothThemes() throws {
        for dark in [false, true] {
            let bitmap = try render(MeetToggle(label: "Calendar", isOn: .constant(false)), dark: dark)
            XCTAssertEqual(bitmap.pixelsWide, 34); XCTAssertEqual(bitmap.pixelsHigh, 20)
            try assertRenderedColor(XCTUnwrap(bitmap.colorAt(x: 10, y: 10)), hex: dark ? "#ffffff" : "#fffeff")
            try assertRenderedColor(XCTUnwrap(bitmap.colorAt(x: 25, y: 10)), hex: dark ? "#707172" : "#909091")
        }
    }

    func testSelectedSwatchCheckUsesPageBackgroundWhenReadableAndContrastsOtherwise() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "test-theme-picker-" + UUID().uuidString))
        let recents = RecentIcons(defaults: defaults)
        let scale = 2
        for dark in [false, true] {
            // Indigo contrasts >= 3:1 with bgMain in both themes; Purple needs black in light theme.
            let indigo = try render(MeetNoteIconPicker(recents: recents, tileColor: .indigo, query: "no-matching-icon"), dark: dark, scale: CGFloat(scale))
            let indigoCenter = 102
            XCTAssertGreaterThan(try count(indigo, hex: dark ? "#121213" : "#f9f9fa",
                rect: CGRect(x: (indigoCenter - 6) * scale, y: (32 + 26 - 6) * scale, width: 12 * scale, height: 12 * scale)), 2)

            let purple = try render(MeetNoteIconPicker(recents: recents, tileColor: .purple, query: "no-matching-icon"), dark: dark, scale: CGFloat(scale))
            // Swatches are the 52-point row below the 32-point tabs. Sample only
            // the middle of the eighth circle so the surrounding surface cannot pass.
            // N6 adds the Custom circle and divider; Purple is now centered at 293 pt.
            let purpleCenter = 293
            XCTAssertGreaterThan(try count(purple, hex: dark ? "#121213" : "#000000",
                rect: CGRect(x: (purpleCenter - 6) * scale, y: (32 + 26 - 6) * scale, width: 12 * scale, height: 12 * scale)), 2)
        }
    }

    func testNotesCaretKeepsAccentAfterTheEngineChangesSelection() async throws {
        let db = try MeetDatabase(url: nil)
        let (window, editor) = try await NotesEditorTests().mount(db.notesModel, id: UUID(), text: "Hello world")
        defer { window.close() }
        for dark in [false, true] {
            window.appearance = try appearance(dark)
            window.makeFirstResponder(editor)
            editor.setSelectedRange(NSRange(location: dark ? 5 : 1, length: 0))
            try await Task.sleep(for: .milliseconds(30))
            var actual: NSColor?
            editor.effectiveAppearance.performAsCurrentDrawingAppearance {
                actual = editor.insertionPointColor.usingColorSpace(.sRGB)
            }
            try assertColor(XCTUnwrap(actual), hex: dark ? "#5e6ad2" : "#6d78d5")
            let indicator = try XCTUnwrap(editor.subviews.first { $0 is NSTextInsertionIndicator })
            XCTAssertEqual(indicator.frame.width, 1)
            XCTAssertEqual(indicator.frame.height, 16)
        }
    }

    func testCyanNameDoesNotChangeItsStoredIdentifier() {
        XCTAssertEqual(NoteTileColor.teal.rawValue, "teal")
        XCTAssertEqual(NoteTileColor.teal.displayName, "Cyan")
    }

    func testNotesCaretKeepsBodySizeAndNativeHeadingHeightAndAlignment() async throws {
        let source = "# Heading one\n\n## Heading two\n\n### Heading three\n\nBody text\n\n`Small code`"
        let db = try MeetDatabase(url: nil)
        let (window, editor) = try await NotesEditorTests().mount(db.notesModel, id: UUID(), text: source)
        defer { window.close() }
        // A second real engine without the size override is the native geometry
        // reference. Both editors use the same document typography and insets.
        var config = MeetMarkdownTheme.configuration()
        config.insertionPointColor = NotesEditorStyle.color(.accentDefault)
        let host = NSHostingView(rootView: NativeTextViewWrapper(text: .constant(source), configuration: config,
            fontName: MeetTypography.fontName, fontSize: MeetType.docBody.size,
            documentId: UUID().uuidString, isEditable: true, isFocused: .constant(true)))
        let nativeWindow = CaretKeyWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        nativeWindow.isReleasedWhenClosed = false; nativeWindow.contentView = host
        defer { nativeWindow.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
        let native = try XCTUnwrap(NotesEditorTests().findEditor(host))
        let cases: [(String, CGFloat)] = [
            ("Body text", 16), ("Heading one", 20), ("Heading two", 18),
            ("Heading three", 16), ("Small code", 14), ("Body text", 16)
        ]
        for dark in [false, true] {
            window.appearance = try appearance(dark); nativeWindow.appearance = try appearance(dark)
            for (text, pointSize) in cases {
                let location = (source as NSString).range(of: text).location + 2
                window.makeFirstResponder(editor); nativeWindow.makeFirstResponder(native)
                editor.setSelectedRange(NSRange(location: location, length: 0))
                native.setSelectedRange(NSRange(location: location, length: 0))
                try await Task.sleep(for: .milliseconds(30))
                let actual = try XCTUnwrap(editor.subviews.first { $0 is NSTextInsertionIndicator })
                let reference = try XCTUnwrap(native.subviews.first { $0 is NSTextInsertionIndicator })
                let font = try XCTUnwrap(editor.textStorage?.attribute(.font, at: location, effectiveRange: nil) as? NSFont)
                XCTAssertEqual(font.pointSize, pointSize, accuracy: 0.01)
                XCTAssertEqual(actual.frame.width, 1)
                if pointSize <= 16 {
                    XCTAssertEqual(actual.frame.height, 16)
                    XCTAssertEqual(actual.frame.midY, reference.frame.midY, accuracy: 0.01)
                } else {
                    XCTAssertGreaterThanOrEqual(actual.frame.height, pointSize)
                    XCTAssertEqual(actual.frame.height, reference.frame.height, accuracy: 0.01)
                    XCTAssertEqual(actual.frame.minY, reference.frame.minY, accuracy: 0.01)
                }
                var color: NSColor?
                editor.effectiveAppearance.performAsCurrentDrawingAppearance {
                    color = editor.insertionPointColor.usingColorSpace(.sRGB)
                }
                try assertColor(XCTUnwrap(color), hex: dark ? "#5e6ad2" : "#6d78d5")
            }
        }
    }

    private final class CaretKeyWindow: NSWindow { override var isKeyWindow: Bool { true } }

    private func appearance(_ dark: Bool) throws -> NSAppearance {
        try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
    }
    private func render<V: View>(_ view: V, dark: Bool, scale: CGFloat = 1) throws -> NSBitmapImageRep {
        var image: CGImage?
        try appearance(dark).performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: view.environment(\.meetNativeControls, false)
                .environment(\.colorScheme, dark ? .dark : .light))
            renderer.scale = scale; image = renderer.cgImage
        }
        return NSBitmapImageRep(cgImage: try XCTUnwrap(image))
    }
    private func assertColor(_ color: NSColor, hex: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let actual = try XCTUnwrap(color.usingColorSpace(.sRGB), file: file, line: line)
        let expected = try XCTUnwrap(MeetColor.nsColor(hex: hex).usingColorSpace(.sRGB))
        for (a, e) in zip([actual.redComponent, actual.greenComponent, actual.blueComponent, actual.alphaComponent],
                          [expected.redComponent, expected.greenComponent, expected.blueComponent, expected.alphaComponent]) {
            XCTAssertEqual(a, e, accuracy: 2.0 / 255, hex, file: file, line: line)
        }
    }
    // ImageRenderer's bitmap profile is not necessarily sRGB. Send the independent
    // expected solid through the same color-management path before comparing ink.
    private func reference(_ hex: String) throws -> NSColor {
        let bitmap = try render(Rectangle().fill(Color(nsColor: MeetColor.nsColor(hex: hex))).frame(width: 4, height: 4), dark: false)
        return try XCTUnwrap(bitmap.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB))
    }
    private func assertRenderedColor(_ color: NSColor, hex: String) throws {
        let actual = try XCTUnwrap(color.usingColorSpace(.sRGB)), expected = try reference(hex)
        for (a, e) in zip([actual.redComponent, actual.greenComponent, actual.blueComponent],
                          [expected.redComponent, expected.greenComponent, expected.blueComponent]) {
            XCTAssertEqual(a, e, accuracy: 2.0 / 255, hex)
        }
    }
    private func count(_ bitmap: NSBitmapImageRep, hex: String, rect: CGRect? = nil) throws -> Int {
        let expected = try reference(hex)
        let rect = rect ?? CGRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
        var matches = 0
        for y in Int(rect.minY)..<Int(rect.maxY) {
            for x in Int(rect.minX)..<Int(rect.maxX) {
                guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if zip([pixel.redComponent, pixel.greenComponent, pixel.blueComponent],
                       [expected.redComponent, expected.greenComponent, expected.blueComponent]).allSatisfy({ abs($0 - $1) < 2.0 / 255 }) {
                    matches += 1
                }
            }
        }
        return matches
    }
}
