import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

@MainActor final class TranscriptCopyTests: XCTestCase {
    func testUtteranceDefaultHidesTimeAndHoverRevealsItWithoutMovingText() throws {
        let row = MeetTranscriptUtterance(speaker: "Speaker 1", initials: "S1", timecode: "01:41", text: "Synthetic content")
        let normal = try document(row.frame(width: 700))
        let hover = try document(row.environment(\.meetPreviewState, .hover).frame(width: 700))
        let time = try XCTUnwrap(document(Text("01:41").meetText(.captionTabular)).string).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse((normal.string ?? "").contains(time))
        XCTAssertTrue((hover.string ?? "").contains(time))
        let focus = try document(row.environment(\.meetPreviewState, .focus).frame(width: 700))
        XCTAssertTrue((focus.string ?? "").contains(time))
        let normalText = try XCTUnwrap(normal.findString("Synthetic content", withOptions: []).first)
        let hoverText = try XCTUnwrap(hover.findString("Synthetic content", withOptions: []).first)
        XCTAssertEqual(normalText.bounds(for: normalText.pages[0]), hoverText.bounds(for: hoverText.pages[0]))
    }

    func testMenuAndUtteranceWriteTheSameSpeakerTimeAndBodyWithoutBoldMarkup() throws {
        _ = NSApplication.shared
        let source = "**Speaker 1** · 01:41\nFirst line.\n\nSecond paragraph.\n"
        let row = MeetTranscriptUtterance(speaker: "Speaker 1", initials: "S1", timecode: "01:41", text: "First line.\n\nSecond paragraph.")
        var copied: [String] = []
        row.copyAction.perform { copied.append($0) }
        let menu = MeetActionsMenu(copyTranscript: TranscriptCopy(transcript: .ready(source))) { copied.append($0) }
        menu.menu.performActionForItem(at: 0)
        XCTAssertEqual(copied, Array(repeating: "Speaker 1 · 01:41\nFirst line.\n\nSecond paragraph.", count: 2))
    }

    func testWholeTranscriptKeepsConversationOrderAndOneBlankLineBetweenUtterances() {
        let source = "**Speaker 2** · 01:41\nSecond speaker first.\n\n**Speaker 1** · 00:42\nFirst speaker later.\n\n**Sam \\*Guest\\*** · 101:09\nLast.\n"
        var copied = ""
        TranscriptCopy(transcript: .ready(source)).perform { copied = $0 }
        XCTAssertEqual(copied, "Speaker 2 · 01:41\nSecond speaker first.\n\nSpeaker 1 · 00:42\nFirst speaker later.\n\nSam *Guest* · 101:09\nLast.")
    }

    func testUnparsedTranscriptIncludingMissingSpeakerOrTimeIsCopiedVerbatim() {
        for source in ["  Plain text\r\n\r\nKeep **bold** and trailing spaces.  \n", "**Speaker 1**\nNo time.\n", "01:41\nNo speaker.\n", "Preface\n**Speaker 1** · 01:41\nText."] {
            var copied = ""
            let menu = MeetActionsMenu(copyTranscript: TranscriptCopy(transcript: .ready(source))) { copied = $0 }
            menu.performAction()
            XCTAssertEqual(copied, source)
        }
    }

    func testMenuContainsOnlyCopyTranscriptWithShiftCommandCAndDisablesUnavailableText() throws {
        for (transcript, error, enabled) in [(NoteTranscript.ready("Text"), nil, true), (.processing, nil, false), (.ready(""), nil, false), (.ready("Cached text"), "Read failed", false)] as [(NoteTranscript, String?, Bool)] {
            var copied: [String] = []
            let menu = MeetActionsMenu(copyTranscript: TranscriptCopy(transcript: transcript, error: error)) { copied.append($0) }
            XCTAssertEqual(menu.menu.items.map(\.title), ["Copy transcript"])
            let item = try XCTUnwrap(menu.menu.items.first)
            XCTAssertEqual(item.keyEquivalent, "c")
            XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .shift])
            XCTAssertEqual(item.isEnabled, enabled)
            XCTAssertNotNil(item.image)
            XCTAssertFalse(menu.menu.autoenablesItems)
            // Even a stale queued event must not replace the clipboard without text.
            menu.performAction()
            XCTAssertEqual(copied, enabled ? ["Text"] : [])
        }
    }

    func testMenuUsesAnIndependentTemplateImageWithoutMutatingTheCachedSource() throws {
        let source = try XCTUnwrap(MeetIcon.bundle.image(forResource: MeetIcon.copy.rawValue))
        let originalTemplate = source.isTemplate
        defer { source.isTemplate = originalTemplate }
        source.isTemplate = false

        let menu = MeetActionsMenu(copyTranscript: TranscriptCopy(transcript: .ready("Text")))
        let image = try XCTUnwrap(menu.menu.items.first?.image)
        XCTAssertFalse(image === source)
        XCTAssertTrue(image.isTemplate)
        XCTAssertFalse(source.isTemplate)
    }

    func testCopyAndMoreUseApprovedGeometryAndCopyIsIconOnlyGhost() throws {
        var frames: [String: CGRect] = [:]
        let row = MeetTranscriptUtterance(speaker: "Speaker 1", initials: "S1", timecode: "01:41", text: "Synthetic content")
        _ = try bitmap(row.environment(\.meetPreviewState, .hover).frame(width: 700).environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            })
        let copy = try XCTUnwrap(frames["utterance-copy"])
        let time = try XCTUnwrap(frames["utterance-time"])
        XCTAssertEqual(copy.size, CGSize(width: 24, height: 24))
        XCTAssertEqual(copy.minX - time.maxX, 4)
        XCTAssertEqual(copy.maxX, 700)
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/MeetKit")
        let rowSource = try String(contentsOf: sources.appendingPathComponent("DesignSystem/IdentityRows.swift"))
        XCTAssertTrue(rowSource.contains("variant: .ghost, size: .xs, icon: .copy, iconSize: MeetSize.iconSm, iconColor: .textSecondary"))
        XCTAssertTrue(rowSource.contains("onFocusChange: { copyFocused = $0 }"))
        let utteranceSource = try XCTUnwrap(rowSource.components(separatedBy: "struct MeetTranscriptUtterance:").last?.components(separatedBy: "struct MeetNoteHeader:").first)
        XCTAssertFalse(utteranceSource.contains("@FocusState"))
        XCTAssertFalse(utteranceSource.contains(".focused("))
        let buttonSource = try String(contentsOf: sources.appendingPathComponent("DesignSystem/Buttons.swift"))
        XCTAssertTrue(buttonSource.contains(".focused($focused).focusEffectDisabled()"))
        XCTAssertTrue(buttonSource.contains(".onChange(of: focused, initial: true) { _, value in onFocusChange(value) }"))
        XCTAssertTrue(rowSource.contains("hover || copyFocused"))
        XCTAssertTrue(rowSource.contains(".accessibilityHidden(false)"))
        XCTAssertFalse(rowSource.contains(".disabled(!hovered)"))
        XCTAssertFalse(rowSource.contains(".accessibilityHidden(!hovered)"))
        let commands = try String(contentsOf: sources.appendingPathComponent("MeetWindowCommands.swift"))
        XCTAssertTrue(commands.contains(".keyboardShortcut(\"c\", modifiers: [.command, .shift])"))
        XCTAssertTrue(commands.contains("!model.selectedTranscriptCopy.isAvailable"))
        let normal = try bitmap(row.environment(\.meetPreviewState, .normal).frame(width: 700))
        let hover = try bitmap(row.environment(\.meetPreviewState, .hover).frame(width: 700))
        XCTAssertEqual(normal.pixelsHigh, hover.pixelsHigh)
        var changed = 0
        for y in 0..<normal.pixelsHigh { for x in 0..<700 {
            // Ignore 1/255 antialiasing noise; a revealed control changes pixels far more.
            if let n = normal.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), let h = hover.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
               max(abs(n.redComponent - h.redComponent), abs(n.greenComponent - h.greenComponent), abs(n.blueComponent - h.blueComponent), abs(n.alphaComponent - h.alphaComponent)) > 2.0 / 255 {
                changed += 1
                XCTAssertGreaterThanOrEqual(CGFloat(x), time.minX - 1)
                XCTAssertLessThan(CGFloat(y), copy.maxY + 1)
            }
        } }
        XCTAssertGreaterThan(changed, 20)
    }

    /// ⇧⌘C and ⌘R are Edit menu commands, so the page keeps no hidden
    /// shortcut buttons that VoiceOver would list on every tab.
    func testShortcutsAreMenuCommandsAndThePageHasNoHiddenShortcutButtons() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/MeetKit")
        let page = try String(contentsOf: sources.appendingPathComponent("DesignSystem/MeetNotePage.swift"))
        XCTAssertFalse(page.contains("Button(\"Copy transcript\")"))
        XCTAssertFalse(page.contains("Button(\"Rename\""))
        let commands = try String(contentsOf: sources.appendingPathComponent("MeetWindowCommands.swift"))
        let copy = try XCTUnwrap(commands.components(separatedBy: "Button(\"Copy Transcript\")").last)
        XCTAssertTrue(copy.contains("model.selectedTranscriptCopy.perform()"))
        XCTAssertTrue(copy.contains(".keyboardShortcut(\"c\", modifiers: [.command, .shift])"))
        XCTAssertTrue(commands.contains("Button(\"Rename Meeting\") { model.beginRenaming() }"))
        XCTAssertTrue(commands.contains(".keyboardShortcut(\"r\", modifiers: .command)"))
    }

    func testRenderingAndMenuAvailabilityDoNotFormatTranscriptUntilCopyIsInvoked() throws {
        let source = "**Speaker 1** · 01:41\nSynthetic content."
        var formattedSources: [String] = []
        var copied: [String] = []
        let copy = TranscriptCopy(transcript: .ready(source), formatTranscript: { text in
            formattedSources.append(text)
            return "Formatted only on invocation"
        })
        XCTAssertTrue(copy.isAvailable)
        let menu = MeetActionsMenu(copyTranscript: copy) { copied.append($0) }
        XCTAssertTrue(try XCTUnwrap(menu.menu.items.first).isEnabled)
        _ = try document(MeetNotePage(back: {}, copyTranscript: copy) {
            Text("Synthetic note")
        }.frame(width: 960, height: 640))
        _ = try bitmap(MeetWindowTopBar(back: {}, copyTranscript: copy).frame(width: 960))
        XCTAssertTrue(formattedSources.isEmpty, "Rendering, availability and menu creation must not parse or format the transcript")
        XCTAssertTrue(copied.isEmpty)
        menu.performAction()
        XCTAssertEqual(formattedSources, [source])
        XCTAssertEqual(copied, ["Formatted only on invocation"])
        copy.perform { copied.append($0) }
        XCTAssertEqual(formattedSources, [source, source])
        XCTAssertEqual(copied, Array(repeating: "Formatted only on invocation", count: 2))
    }

    func testUnavailableTranscriptNeverFormatsOrWritesEvenWhenInvoked() {
        for (transcript, error) in [(NoteTranscript.processing, nil), (.ready(""), nil), (.ready("Cached text"), "Read failed")] as [(NoteTranscript, String?)] {
            var formattingCalls = 0
            var writes: [String] = []
            let copy = TranscriptCopy(transcript: transcript, error: error, formatTranscript: { text in
                formattingCalls += 1
                return text
            })
            XCTAssertFalse(copy.isAvailable)
            let menu = MeetActionsMenu(copyTranscript: copy) { writes.append($0) }
            XCTAssertFalse(menu.menu.items[0].isEnabled)
            menu.performAction()
            copy.perform { writes.append($0) }
            XCTAssertEqual(formattingCalls, 0)
            XCTAssertTrue(writes.isEmpty)
        }
    }

    func testMoreTriggerIs32SquareAtTheRightEdgeOnlyOnNotePages() throws {
        var frames: [String: CGRect] = [:]
        _ = try bitmap(MeetWindowTopBar(back: {}, copyTranscript: TranscriptCopy(transcript: .ready("Text")))
            .frame(width: 1440).environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            })
        let more = try XCTUnwrap(frames["note-more"])
        XCTAssertEqual(more.size, CGSize(width: 32, height: 32))
        XCTAssertEqual(more.maxX, 1440 - 12)
        XCTAssertEqual(more.midY, 21)
    }

    private func bitmap<V: View>(_ view: V) throws -> NSBitmapImageRep {
        NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: view.environment(\.colorScheme, .dark)).cgImage))
    }

    private func document<V: View>(_ view: V) throws -> PDFDocument {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view.environment(\.colorScheme, .dark)).render { size, render in
            var bounds = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
            context.beginPDFPage(nil); render(context); context.endPDFPage(); context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data))
    }
}
