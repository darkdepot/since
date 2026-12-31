import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

@MainActor final class WindowShell272Tests: XCTestCase {
    func testPanelInsetIsEightWithAndWithoutSidebar() throws {
        for leading in [false, true] {
            let frames = try measure(MeetMainPanel(insetLeading: leading) {
                Color.red.meetShellMeasurement("panel-content")
            }.frame(width: 960, height: 640))
            let panel = try XCTUnwrap(frames["panel-content"])
            XCTAssertEqual(panel.minY, 8)
            XCTAssertEqual(960 - panel.maxX, 8)
            XCTAssertEqual(640 - panel.maxY, 8)
            XCTAssertEqual(panel.minX, leading ? 8 : 0)
        }
        XCTAssertEqual(MeetRadius.panel, 8)
    }

    func testMeetingsContentStartsThirtyTwoBelowToolbar() throws {
        let frames = try measure(MeetPage(kind: .home) {
            Color.red.frame(height: 20).meetShellMeasurement("coming-up")
        }.frame(width: 960, height: 640))
        XCTAssertEqual(try XCTUnwrap(frames["coming-up"]).minY, 32)
    }

    func testNoteTopBarHasOpaqueMainBackgroundAcrossButtonRow() throws {
        for scheme in [ColorScheme.light, .dark] {
            let view = MeetWindowTopBar(back: {}).frame(width: 960)
                .background(Color.red).environment(\.colorScheme, scheme)
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(x: 0, y: 0, width: 960, height: 42)
            host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            host.layoutSubtreeIfNeeded()
            let shot = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: shot)
            let swatchHost = NSHostingView(rootView: MeetColor.bgMain.color.environment(\.colorScheme, scheme))
            swatchHost.appearance = host.appearance
            swatchHost.frame = CGRect(x: 0, y: 0, width: 4, height: 4)
            swatchHost.layoutSubtreeIfNeeded()
            let swatch = try XCTUnwrap(swatchHost.bitmapImageRepForCachingDisplay(in: swatchHost.bounds))
            swatchHost.cacheDisplay(in: swatchHost.bounds, to: swatch)
            let expected = try XCTUnwrap(swatch.colorAt(x: 2, y: 2)?.usingColorSpace(.deviceRGB))
            // x=500 is the empty space between the back button and the right actions.
            for y in [2, 20, 40] {
                let color = try XCTUnwrap(shot.colorAt(x: 500 * shot.pixelsWide / 960, y: y * shot.pixelsHigh / 42)?.usingColorSpace(.deviceRGB))
                // A transparent toolbar leaks the red fixture here.
                XCTAssertEqual(color.redComponent, expected.redComponent, accuracy: 0.005)
                XCTAssertEqual(color.greenComponent, expected.greenComponent, accuracy: 0.005)
                XCTAssertEqual(color.blueComponent, expected.blueComponent, accuracy: 0.005)
                XCTAssertGreaterThan(color.alphaComponent, 0.99)
            }
        }
    }

    func testMeetingsToolbarAndComingUpOriginMatchWonderInBothSidebarStates() throws {
        let model = MeetModel(source: ImportSource([[]]), database: try MeetDatabase(url: nil), preferences: MemoryFeedPreferences(Date()))
        for collapsed in [false, true] {
            let frames = try measure(MeetMainPanel(insetLeading: collapsed) {
                VStack(spacing: 0) {
                    MeetMeetingsToolbar(model: model, collapsed: collapsed)
                    MeetPage(kind: .home) {
                        Color.red.frame(height: 20).meetShellMeasurement("coming-up")
                    }
                }
            }.frame(width: 960, height: 640))
            let toolbar = try XCTUnwrap(frames["meetings-toolbar"])
            let title = try XCTUnwrap(frames["meetings-title"])
            XCTAssertEqual(toolbar.minY, 8)
            // Every section bar is 42 high, as the note bar.
            XCTAssertEqual(toolbar.height, 42)
            XCTAssertEqual(title.minX - toolbar.minX, collapsed ? 144 : 16)
            XCTAssertEqual(try XCTUnwrap(frames["coming-up"]).minY, 82)
        }
        XCTAssertEqual(MeetBorder.hairline, 0.5)
    }

    func testFullscreenNoteBackUsesElevenPointInsetAndRestoresNormalReserve() throws {
        for fullScreen in [false, true, false] {
            let frames = try measure(MeetWindowTopBar(back: {}).frame(width: 960)
                .environment(\.meetFullScreen, fullScreen))
            let back = try XCTUnwrap(frames["note-back"])
            XCTAssertEqual(back.minX, fullScreen ? 11 : 79)
            XCTAssertEqual(back.minY, 5)
            XCTAssertEqual(back.height, 32)
        }
    }

    func testSidebarCallsThePageMeetingsAndListsSpaces() throws {
        // Meet Spaces replaced the «Coming soon» / «My notes» stub with Inbox and the Spaces section.
        let view = MeetAppSidebar(settings: .constant(false), section: .constant(.general), spaces: SpacesPreview.model())
            .frame(height: 640)
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view).render { size, draw in
            var rect = CGRect(origin: .zero, size: size)
            let context = CGContext(consumer: consumer, mediaBox: &rect, nil)!
            context.beginPDFPage(nil); draw(context); context.endPDFPage(); context.closePDF()
        }
        let text = try XCTUnwrap(PDFDocument(data: data as Data)).string ?? ""
        XCTAssertTrue(text.contains("Meetings"))
        XCTAssertFalse(text.contains("Home"))
        XCTAssertFalse(text.contains("Coming soon"))
        XCTAssertFalse(text.contains("My notes"))
        XCTAssertTrue(text.contains("Inbox"))
        XCTAssertTrue(text.contains("Spaces"))
        XCTAssertTrue(text.contains("Platform"))
        XCTAssertFalse(text.contains("Actions"))
        // People sits under Meetings.
        XCTAssertTrue(text.contains("People"))
    }

    private func measure<V: View>(_ view: V) throws -> [String: CGRect] {
        var frames: [String: CGRect] = [:]
        let measured = view.environment(\.meetNativeControls, false)
            .environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
        _ = try XCTUnwrap(ImageRenderer(content: measured).cgImage)
        return frames
    }
}
