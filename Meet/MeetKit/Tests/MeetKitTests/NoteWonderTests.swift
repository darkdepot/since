import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

@MainActor final class NoteWonderTests: XCTestCase {
    func testNoteTopBarControlsHaveWonderGeometry() throws {
        let transcript = TranscriptCopy(transcript: .ready("Text"))
        let frames = try measured(MeetWindowTopBar(back: {}, copyTranscript: transcript,
            copy: NoteCopy(noteID: UUID(), tab: .transcript, transcript: transcript)).frame(width: 960))
        XCTAssertEqual(try XCTUnwrap(frames["note-more"]).height, 32)
        let copy = try XCTUnwrap(frames["note-copy"])
        XCTAssertEqual(copy.height, 32)
        XCTAssertEqual(copy.maxX, 948)
        let back = try XCTUnwrap(frames["note-back"])
        XCTAssertEqual(back, CGRect(x: 79, y: 5, width: 62, height: 32))
        XCTAssertEqual(copy.minX - (try XCTUnwrap(frames["note-more"])).maxX, 8) // Wonder N1 top bar gap-2
    }

    func testLongTitleAndDescriptionWrapWithoutLosingTheLastWords() throws {
        let title = String(repeating: "Long meeting title ", count: 12) + "TITLE END"
        let description = String(repeating: "Full description with details ", count: 30) + "DESCRIPTION END"
        let header = MeetNoteHeader(title: title, date: "Oct 28", description: description).frame(width: 700)
        let frames = try measured(header)
        XCTAssertGreaterThan(try XCTUnwrap(frames["note-title"]).height, 64)
        XCTAssertGreaterThan(try XCTUnwrap(frames["note-description"]).height, 48)
        let text = try pdfText(header).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(text.contains("TITLE END"), text)
        XCTAssertTrue(text.contains("DESCRIPTION END"), text)
    }

    func testShortHeaderHasWonderTitleLineHeightAndLinksGap() throws {
        let frames = try measured(MeetNoteHeader(title: "Встреча Quarry", date: "Oct 28", description: "Description").frame(width: 700))
        let title = try XCTUnwrap(frames["note-title"])
        XCTAssertEqual(title.height, 32)
        XCTAssertEqual(title.minY - (try XCTUnwrap(frames["note-icon"])).maxY, 16)
        XCTAssertEqual(try XCTUnwrap(frames["note-links"]).minY - XCTUnwrap(frames["note-description"]).maxY, 16)
    }

    func testUtteranceBodyUsesTwentyFourPointLineHeight() throws {
        let frames = try measured(MeetTranscriptUtterance(speaker: "Speaker 1", initials: "S1", timecode: "00:00", text: "Single line").frame(width: 700))
        let text = try XCTUnwrap(frames["utterance-text"])
        let speaker = try XCTUnwrap(frames["utterance-speaker"])
        let avatar = try XCTUnwrap(frames["utterance-avatar"])
        XCTAssertEqual(text.height, 24)
        XCTAssertEqual(speaker.height, 24)
        XCTAssertEqual(text.minY - speaker.maxY, 4)
        XCTAssertEqual(text.minX - avatar.maxX, 12)
    }

    func testTabsKeepSurfaceAndActiveFillAtThirtyTwoPointsInBothThemes() throws {
        for scheme in [ColorScheme.light, .dark] {
            for selected in [false, true] {
                let image = NSBitmapImageRep(cgImage: try bitmap(MeetTab(title: "Transcript", selected: selected).environment(\.colorScheme, scheme)))
                XCTAssertEqual(image.pixelsHigh, 32)
                let swatch = NSBitmapImageRep(cgImage: try bitmap((selected ? MeetColor.bgActive : .bgSurface).color
                    .frame(width: 8, height: 8).environment(\.colorScheme, scheme)))
                let actual = try XCTUnwrap(image.colorAt(x: image.pixelsWide / 2, y: 3)?.usingColorSpace(.sRGB))
                let expected = try XCTUnwrap(swatch.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
                XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.005)
                XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.005)
                XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.005)
            }
        }
    }

    func testRenamingLongTitleKeepsTheRestingHeaderHeight() throws {
        let title = String(repeating: "Long meeting title ", count: 12) + "TITLE END"
        for native in [false, true] {
            let resting = try measured(MeetNoteHeader(title: title, date: "Oct 28").frame(width: 700), nativeControls: native)
            let editing = try measured(MeetNoteHeader(title: title, date: "Oct 28", renaming: true,
                titleDraft: .constant(title)).frame(width: 700), nativeControls: native)
            XCTAssertEqual(try XCTUnwrap(editing["note-title"]).height, try XCTUnwrap(resting["note-title"]).height)
            XCTAssertEqual(try XCTUnwrap(editing["note-links"]).minY, try XCTUnwrap(resting["note-links"]).minY)
        }
    }

    func testEditingLongDescriptionKeepsTheRestingHeaderHeight() throws {
        let description = String(repeating: "Full meeting description with details ", count: 12)
        for native in [false, true] {
            let resting = try measured(MeetNoteHeader(title: "Встреча Quarry", date: "Oct 28", description: description)
                .frame(width: 700), nativeControls: native)
            let editing = try measured(MeetNoteHeader(title: "Встреча Quarry", date: "Oct 28", description: description,
                editingDescription: true, descriptionDraft: .constant(description)).frame(width: 700), nativeControls: native)
            XCTAssertEqual(try XCTUnwrap(editing["note-description"]).height, try XCTUnwrap(resting["note-description"]).height)
            XCTAssertEqual(try XCTUnwrap(editing["note-links"]).minY, try XCTUnwrap(resting["note-links"]).minY)
        }
    }

    private func measured<V: View>(_ view: V, nativeControls: Bool = false) throws -> [String: CGRect] {
        var frames: [String: CGRect] = [:]
        _ = try bitmap(view.environment(\.meetNativeControls, nativeControls).environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            })
        return frames
    }
    private func bitmap<V: View>(_ view: V) throws -> CGImage { try XCTUnwrap(ImageRenderer(content: view).cgImage) }
    private func pdfText<V: View>(_ view: V) throws -> String {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view).render { size, render in
            var bounds = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
            context.beginPDFPage(nil); render(context); context.endPDFPage(); context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data)).string ?? ""
    }
}
