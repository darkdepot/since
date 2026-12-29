import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

@MainActor final class WonderAlignmentTests: XCTestCase {
    private let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/MeetKit")

    func testUpdatedMetricsAndSingleContentColumnAreUsedByConsumers() throws {
        XCTAssertEqual(MeetSize.noteRow, 44)
        XCTAssertEqual(MeetLayout.utteranceGap, 24)
        XCTAssertEqual(MeetLayout.content, 805) // Linear-style project column.
        XCTAssertEqual(MeetRadius.window, 16)
        XCTAssertEqual(MeetRadius.panel, 8)
        let shell = try source("DesignSystem/Shells.swift")
        let note = try source("DesignSystem/MeetNotePage.swift")
        XCTAssertTrue(shell.contains("content.frame(maxWidth: MeetLayout.content"))
        XCTAssertTrue(note.contains("MeetNoteColumn.frame(paneWidth:"))
        XCTAssertFalse(shell.contains("MeetLayout.note :"))
        XCTAssertFalse(try source("DesignSystem/MeetMetrics.swift").contains("note: CGFloat"))
        XCTAssertEqual(shell.components(separatedBy: "cornerRadius: MeetRadius.panel").count - 1, 3) // clip, shadow backing, border
        XCTAssertTrue(shell.contains("spacing: settings ? .zero : MeetLayout.sidebarItemGap"))
        XCTAssertTrue(shell.contains("padding(.bottom, MeetLayout.sidebarTopGap + MeetSpace.s025)"))
        XCTAssertEqual(MeetSpace.s025, 2)
    }

    func testToolbarHasOneWindowOwnerAndStaticButtonAndIconFramesInBothHomeStates() async throws {
        let view = try source("MeetView.swift")
        let shell = try source("DesignSystem/Shells.swift")
        XCTAssertEqual(view.components(separatedBy: "MeetToolbarControls(").count - 1, 1)
        // Meetings and People pages share the sidebar and its window-owned controls.
        XCTAssertNotNil(view.range(of: #"if route\.isMainSection\s*\{\s*MeetToolbarControls"#, options: .regularExpression))
        XCTAssertTrue(view.contains("navigation.isCollapsed ? (fullScreen ? MeetSpace.s200 : MeetWindowChromeMetrics.collapsedToolbarLeading) : MeetWindowChromeMetrics.toolbarLeading"))
        let sidebar = try XCTUnwrap(shell.components(separatedBy: "struct MeetAppSidebar:").last?
            .components(separatedBy: "struct MeetPage").first)
        XCTAssertFalse(sidebar.contains("MeetSearchSoonButton"))
        XCTAssertFalse(sidebar.contains("navSidebar"))
        XCTAssertFalse(sidebar.contains("actionSearch"))
        XCTAssertTrue(sidebar.contains("Color.clear.frame(height: MeetSpace.s300).padding(.bottom, MeetSpace.s200)"))
        XCTAssertFalse(view.contains("MeetShowSidebar"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sources.appendingPathComponent("DesignSystem/PlatformActions.swift").path))
        XCTAssertTrue(view.contains("NotePageScreen(model: model, note: note).id(note.id)"))
        XCTAssertTrue(view.contains("withTransaction(Transaction(animation: nil))"))
        XCTAssertFalse(view.contains(".transaction {"), "Window-wide suppression also cancels spinner animations")
        let now = Date()
        let database = try MeetDatabase(url: nil)
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(now))
        await model.start()
        let navigation = SidebarCoordinator { false }
        let home = MeetView(model: model, navigation: navigation)
        for collapsed in [false, true] {
            if navigation.isCollapsed != collapsed { navigation.toggleOnHome() }
            let frames = try toolbarFrames(home)
            XCTAssertEqual(Set(frames.buttons.keys), [.sidebar, .search])
            let sidebarButton = try XCTUnwrap(frames.buttons[.sidebar])
            let searchButton = try XCTUnwrap(frames.buttons[.search])
            XCTAssertEqual(sidebarButton, collapsed ? CGRect(x: 86, y: 14, width: 24, height: 24) : CGRect(x: 188, y: 14, width: 16, height: 24))
            XCTAssertEqual(searchButton, collapsed ? CGRect(x: 116, y: 14, width: 24, height: 24) : CGRect(x: 168, y: 14, width: 16, height: 24))
            XCTAssertEqual(try XCTUnwrap(frames.glyphs[.sidebar]), CGRect(x: collapsed ? 90 : 188, y: 18, width: 16, height: 16))
            XCTAssertEqual(try XCTUnwrap(frames.glyphs[.search]), CGRect(x: collapsed ? 120 : 168, y: 18, width: 16, height: 16))
        }
        XCTAssertTrue(try toolbarFrames(MeetView(model: model, initialSettings: .integrations)).buttons.isEmpty)
        let note = try XCTUnwrap(database.save(recording: syntheticRecord("toolbar-note", "2026-11-04T09:00:00"), transcript: "Test transcript"))
        await model.waitForNotes { !$0.isEmpty }
        model.selectedID = note.id
        XCTAssertTrue(try toolbarFrames(MeetView(model: model)).buttons.isEmpty)
    }

    func testGlyphMeasurementsDefaultOffAndOrdinaryButtonsDoNotOptIn() throws {
        let toolbar = MeetToolbarControls(toggleSidebar: {})
        XCTAssertTrue(try toolbarFrames(toolbar, measureGlyphs: nil).glyphs.isEmpty, "Production toolbar must not publish glyph preferences")
        let ordinary = HStack {
            MeetButton(variant: .ghost, size: .sm, icon: .navSidebar) {}
            MeetButton(variant: .ghost, size: .sm, icon: .actionSearch) {}
        }
        XCTAssertTrue(try toolbarFrames(ordinary).glyphs.isEmpty, "Test flag alone must not instrument unrelated buttons")
    }

    func testAllMeasurementAnchorsAreAbsentWithoutTestOptIn() async throws {
        let now = Date()
        let model = MeetModel(source: ImportSource([[]]), database: try MeetDatabase(url: nil), preferences: MemoryFeedPreferences(now))
        await model.start()
        let navigation = SidebarCoordinator { false }
        let home = MeetView(model: model, navigation: navigation)
        let fixtures: [(String, AnyView)] = [
            ("Home expanded", AnyView(home)),
            ("Settings", AnyView(MeetView(model: model, initialSettings: .integrations)))
        ]
        for flag in [nil, false] as [Bool?] {
            for (name, view) in fixtures {
                let frames = try toolbarFrames(view, measureGlyphs: flag)
                XCTAssertTrue(frames.shells.isEmpty, "\(name) published shell anchors without opt-in")
                XCTAssertTrue(frames.buttons.isEmpty, "\(name) published toolbar anchors without opt-in")
                XCTAssertTrue(frames.glyphs.isEmpty, "\(name) published glyph anchors without opt-in")
            }
            navigation.toggleOnHome()
            let frames = try toolbarFrames(home, measureGlyphs: flag)
            XCTAssertTrue(frames.shells.isEmpty, "Home collapsed published shell anchors without opt-in")
            XCTAssertTrue(frames.buttons.isEmpty, "Home collapsed published toolbar anchors without opt-in")
            XCTAssertTrue(frames.glyphs.isEmpty, "Home collapsed published glyph anchors without opt-in")
            navigation.toggleOnHome()
        }
    }

    func testOtherButtonsWithSameIconsCannotReplaceToolbarGlyphBounds() async throws {
        let now = Date()
        let model = MeetModel(source: ImportSource([[]]), database: try MeetDatabase(url: nil), preferences: MemoryFeedPreferences(now))
        await model.start()
        let navigation = SidebarCoordinator { false }
        let home = MeetView(model: model, navigation: navigation)
            .overlay(alignment: .bottomTrailing) {
                HStack {
                    MeetButton(variant: .ghost, size: .sm, icon: .navSidebar) {}
                    MeetButton(variant: .ghost, size: .sm, icon: .actionSearch) {}
                }
            }
        for collapsed in [false, true] {
            if navigation.isCollapsed != collapsed { navigation.toggleOnHome() }
            XCTAssertEqual(try toolbarFrames(home).glyphs, [
                .sidebar: CGRect(x: collapsed ? 90 : 188, y: 18, width: 16, height: 16),
                .search: CGRect(x: collapsed ? 120 : 168, y: 18, width: 16, height: 16)
            ])
            XCTAssertTrue(try toolbarFrames(home, measureGlyphs: nil).glyphs.isEmpty)
        }
    }

    func testNativeTrafficLightRectsConsumeSizeAndConvertBothParentOrientations() throws {
        let chromeSource = try source("DesignSystem/MeetWindowChrome.swift")
        XCTAssertTrue(chromeSource.contains("let converted = convert(frame, to: parent)"))
        XCTAssertTrue(chromeSource.contains("button.frame = converted"))
        XCTAssertFalse(chromeSource.contains("frame.midX"))
        for flipped in [false, true] {
            let parent = flipped ? FlippedGeometryView() : NSView()
            parent.frame = NSRect(x: 0, y: 0, width: 200, height: 100)
            let chrome = MeetWindowChrome.ChromeView()
            chrome.frame = parent.bounds
            parent.addSubview(chrome)
            for layout in MeetWindowLayout.allCases {
                for width: CGFloat in [12, 14] {
                    for index in 0..<3 {
                        let frame = MeetWindowChrome.trafficLightFrame(index: index, size: CGSize(width: width, height: width), layout: layout)
                        let converted = chrome.convert(frame, to: parent)
                        let button = NSView(frame: converted)
                        parent.addSubview(button)
                        let origin = layout.trafficLightsOrigin
                        let expectedX: CGFloat = origin.x + CGFloat(index * 20) - (width == 14 ? 1 : 0)
                        let expectedY: CGFloat = flipped ? (origin.y - (width == 14 ? 1 : 0)) : (100 - origin.y - 12 - (width == 14 ? 1 : 0))
                        XCTAssertEqual(button.frame, CGRect(x: expectedX, y: expectedY, width: width, height: width))
                        button.removeFromSuperview()
                    }
                }
            }
        }
    }

    func testEveryTextLineFitsItsApprovedControlHeight() throws {
        let controls: [(String, MeetType, CGFloat)] = [
            ("Button md", .footnoteStrong, MeetSize.controlMd), ("Button sm", .captionStrong, MeetSize.controlSm),
            ("Tab", .footnoteStrong, MeetSize.controlMd),
            ("Date Field", .footnoteStrong, MeetSize.controlMd), ("Sidebar Item", .footnoteStrong, MeetSize.controlLg),
            ("Settings nav", .footnoteStrong, MeetSize.controlLg),
            ("Range day", .caption, MeetSize.day), ("Range weekday", .captionStrong, MeetSize.weekday),
            ("Note Row", .bodyStrong, MeetSize.noteRow), ("Settings Row", .body, 82)
        ]
        for (name, style, height) in controls {
            XCTAssertLessThanOrEqual(style.lineHeight, height, name)
            XCTAssertLessThanOrEqual(CGFloat(try image(Text("Hg jp 09:30").meetText(style)).height), height, name)
        }
        XCTAssertLessThanOrEqual(MeetType.bodyStrong.lineHeight, MeetSize.noteRow)
    }

    func testNoteTimeKeepsFullSizeAndOneLineInTwelveHourReadyColumn() throws {
        let time = Text("09:00").meetText(.caption).monospacedDigit().lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        XCTAssertEqual(MeetSize.noteTime, 80)
        // The unchanged Inter tabular digits have a 46-pixel natural box at scale 1.
        // Keep that upper bound explicit; the wider column also accommodates 11:59 PM.
        XCTAssertLessThanOrEqual(try image(time).width, 46, "The unchanged time font must not grow into the row gap")
        XCTAssertEqual(try image(time.frame(width: MeetSize.noteTime)).height, 18, "09:00 must never wrap or scale down")
        let reference = (try pdf(time).string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        for width: CGFloat in [668, 700] {
            let row = try pdf(MeetNoteRow(title: String(repeating: "Planning ", count: 30), time: "09:00").frame(width: width))
            let page = try XCTUnwrap(row.page(at: 0))
            let selection = try XCTUnwrap(row.findString(reference, withOptions: []).first, "Time must stay untruncated")
            let bounds = selection.bounds(for: page)
            XCTAssertLessThanOrEqual(bounds.maxX, width + 1)
            // No title cap; the full time glyph box stays inside its 80 pt column at the row's end.
            XCTAssertGreaterThanOrEqual(bounds.minX, width - MeetSize.noteTime)
            XCTAssertLessThanOrEqual(bounds.width, 46)
        }
    }

    func testLongRealLabelsAndMultilineCardsFitMinimumWindowColumnWithoutOverlap() throws {
        // 960 - 216 sidebar - 4 panel margin - 96 horizontal gutters = 644.
        let width = MeetLayout.minimumWidth - MeetLayout.sidebar - MeetSpace.s050 - 2 * MeetLayout.pageGutter
        XCTAssertEqual(width, 644)
        let fixtures: [(String, AnyView, [String])] = [
            ("note", AnyView(MeetNoteRow(title: "Партнёрская консультация", time: "16:29")), ["Партнёрская консультация"]),
            ("settings", AnyView(MeetSettingsCard {
                MeetSettingsRow(title: "Sync new recordings automatically", detail: "New recordings from Plaud appear in Meet on their own.") {
                    MeetToggle(label: "Sync new recordings automatically", isOn: .constant(true))
                }
                MeetCardDivider()
                MeetSettingsRow(title: "Connected", detail: "Last synced 3h ago", status: .connected) { MeetButton(title: "Sync now", variant: .secondary) {} }
            }), ["Sync new recordings automatically", "New recordings from Plaud appear in Meet on their own.", "Connected", "Last synced 3h ago", "Sync now"])
        ]
        for (name, fixture, labels) in fixtures {
            let document = try pdf(fixture.frame(width: width).fixedSize(horizontal: false, vertical: true)
                .environment(\.colorScheme, .dark))
            let text = normalized(document.string ?? "")
            for label in labels { XCTAssertTrue(text.contains(normalized(label)), "\(name) clipped: \(text)") }
            let page = try XCTUnwrap(document.page(at: 0))
            let bounds = page.bounds(for: .mediaBox)
            // PDFKit groups nonaligned HStack baselines into one selection. Check individual
            // glyph boxes instead; tabular digits may use private-use glyphs in the PDF cmap.
            let string = page.string ?? ""
            let characters = Array(string.utf16)
            var glyphs: [(String, CGRect)] = []
            for index in 0..<min(page.numberOfCharacters, characters.count) {
                guard let scalar = UnicodeScalar(characters[index]), !CharacterSet.whitespacesAndNewlines.contains(scalar) else { continue }
                let rect = page.characterBounds(at: index)
                XCTAssertTrue(bounds.insetBy(dx: -1, dy: -1).contains(rect), "\(name) text outside container: \(rect)")
                glyphs.append((String(scalar), rect))
            }
            XCTAssertGreaterThan(glyphs.count, 20)
            for (index, glyph) in glyphs.enumerated() {
                for other in glyphs.dropFirst(index + 1) {
                    let overlap = glyph.1.intersection(other.1)
                    XCTAssertTrue(overlap.isNull || overlap.width < 1 || overlap.height < 1,
                                  "\(name) overlapping glyphs: \(glyph) / \(other)")
                }
            }
        }
    }

    private func toolbarFrames<V: View>(_ view: V, measureGlyphs: Bool? = true) throws -> (buttons: [MeetToolbarControl: CGRect], glyphs: [MeetToolbarControl: CGRect], shells: [String: CGRect]) {
        var buttons: [MeetToolbarControl: CGRect] = [:]
        var glyphs: [MeetToolbarControl: CGRect] = [:]
        var shells: [String: CGRect] = [:]
        let measured = view.environment(\.meetNativeControls, false)
            .transformEnvironment(\.meetMeasureToolbarGlyphs) { if let measureGlyphs { $0 = measureGlyphs } }
            .frame(width: 960, height: 640)
            .overlayPreferenceValue(MeetToolbarBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { buttons = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
            .overlayPreferenceValue(MeetButtonGlyphBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { glyphs = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { shells = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
        _ = try image(measured)
        return (buttons, glyphs, shells)
    }

    private func normalized(_ value: String) -> String { value.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    private func source(_ file: String) throws -> String { try String(contentsOf: sources.appendingPathComponent(file)) }
    private func image<V: View>(_ view: V) throws -> CGImage {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        return try XCTUnwrap(renderer.cgImage, "SwiftUI rendering unavailable")
    }
    private func pdf<V: View>(_ view: V) throws -> PDFDocument {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        var didRender = false
        ImageRenderer(content: view).render { size, render in
            var bounds = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
            context.beginPDFPage(nil); render(context); context.endPDFPage(); context.closePDF()
            didRender = true
        }
        XCTAssertTrue(didRender, "SwiftUI rendering unavailable")
        return try XCTUnwrap(PDFDocument(data: data as Data))
    }
}

private final class FlippedGeometryView: NSView { override var isFlipped: Bool { true } }
