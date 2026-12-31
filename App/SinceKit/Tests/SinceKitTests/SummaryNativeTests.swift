import XCTest
import SwiftUI
import AppKit
import Combine
import CoreText
@testable import MarkdownEngine
@testable import MeetKit

@MainActor final class SummaryNativeTests: XCTestCase {
    private var windows: [NSWindow] = []
    override func tearDown() { windows.forEach { $0.close() }; windows.removeAll(); super.tearDown() }
    let now = calendarDate("2026-11-10T12:00:00Z")
    func settle() async {
        for _ in 0..<8 { try? await Task.sleep(for: .milliseconds(5)) }
    }
    func textViews(_ view: NSView) -> [NSTextView] {
        (view as? NativeTextView).map { [$0 as NSTextView] } ?? view.subviews.flatMap(textViews)
    }
    func titleFields(_ view: NSView) -> [MeetInPlaceTextView.TextView] {
        (view as? MeetInPlaceTextView.TextView).map { [$0] } ?? view.subviews.flatMap(titleFields)
    }
    func scrollViews(_ view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
    }
    func host<V: View>(_ view: V, width: CGFloat = 960, height: CGFloat = 640) -> NSHostingView<some View> {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: width, height: height))
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        windows.append(window)
        host.layoutSubtreeIfNeeded()
        return host
    }
    func testPreparedFootnoteAndImageBlockAreReadableInActualReadOnlyEngine() async throws {
        let source = "# Decisions\n\nA readable note[^1] and [Docs](https://example.com/docs).\n\n- [ ] Read-only task\n\n![Demo](https://example.com/a.png)\n\n[^1]: A readable footnote.\n"
        let summary = NoteSummary(id: UUID(), body: source, writtenAt: "2026-11-10T11:00:00.000Z")
        let host = host(SummaryDocument(summary: summary, signature: "Written by your agent via MCP · Nov 10, 11:00"))
        await settle(); host.layoutSubtreeIfNeeded()
        let text = try XCTUnwrap(textViews(host).first)
        XCTAssertFalse(text.isEditable); XCTAssertTrue(text.isSelectable)
        XCTAssertNil(text.linkTextAttributes?[.foregroundColor], "AppKit must leave the chip's textBody token intact")
        XCTAssertEqual(text.linkTextAttributes?[.underlineStyle] as? Int, 0)
        XCTAssertEqual(text.string, SummaryDisplay.prepare(source))
        let headingIndex = (text.string as NSString).range(of: "Decisions").location
        let headingFont = try XCTUnwrap(text.textStorage?.attribute(.font, at: headingIndex, effectiveRange: nil) as? NSFont)
        let variation = CTFontCopyVariation(headingFont as CTFont) as? [NSNumber: NSNumber]
        XCTAssertEqual(variation?[NSNumber(value: MeetTypography.weightAxis)]?.doubleValue, 600,
            "The shared theme must use the approved semibold variable-font weight")
        XCTAssertFalse(text.string.contains("!["))
        let storage = try XCTUnwrap(text.textStorage)
        for (word, expectedSize) in [(":1:", CGFloat(11)), ("A readable footnote.", CGFloat(14))] {
            var range = (text.string as NSString).range(of: word)
            if word == ":1:" { range.location += 1; range.length = 1 }
            XCTAssertNotEqual(range.location, NSNotFound)
            let font = try XCTUnwrap(storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
            XCTAssertEqual(font.pointSize, expectedSize, accuracy: 0.01)
            XCTAssertGreaterThan((storage.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor)?.alphaComponent ?? 0, 0.9)
        }
        for (label, expected) in [("Docs", "https://example.com/docs"), (SummaryMarkup.imageFence, "https://example.com/a.png")] {
            let range = (text.string as NSString).range(of: label)
            let link = storage.attribute(.link, at: range.location, effectiveRange: nil)
            XCTAssertEqual((link as? URL)?.absoluteString ?? link as? String, expected)
            // The real delegate declines ordinary web URLs, delegating opening
            // to AppKit; no browser is launched by this sandbox test.
            let delegate = try XCTUnwrap(text.delegate as? NativeTextViewCoordinator)
            XCTAssertFalse(delegate.textView(text, clickedOnLink: try XCTUnwrap(link), at: range.location))
        }
        XCTAssertTrue(SummaryMarkdownTheme.configuration().services.images is NoOpEmbeddedImageProvider)
        XCTAssertEqual(MeetMarkdownTheme.configuration().readingWidth, MeetLayout.content)
        XCTAssertEqual(MeetMarkdownTheme.configuration().extensions.map(\.id), [StrikethroughExtension().id])
        let native = try XCTUnwrap(text as? NativeTextView)
        var hitPoint: NSPoint?
        for y in stride(from: 0, to: 350, by: 2) {
            for x in stride(from: 0, to: 50, by: 2) where hitPoint == nil {
                if native.taskCheckboxHit(at: CGPoint(x: x, y: y)) != nil { hitPoint = NSPoint(x: x, y: y) }
            }
        }
        let hit = try XCTUnwrap(hitPoint, "Fixture must hit the drawn checkbox before testing read-only")
        let windowPoint = native.convert(NSPoint(x: hit.x + native.textContainerOrigin.x, y: hit.y + native.textContainerOrigin.y), to: nil)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: windowPoint, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        _ = native.toggleTaskCheckboxIfHit(event: event)
        XCTAssertEqual(native.string, SummaryDisplay.prepare(source), "Read-only task checkbox must not change native text")
        text.setSelectedRange(NSRange(location: 2, length: min(100, storage.length - 2)))
        XCTAssertGreaterThan(text.selectedRange().length, 50, "Selection spans several Markdown blocks")
    }
    func testLiveSummaryReplacementRecreatesNativeViewAndKeepsOuterScrollWhileClearingSelection() async throws {
        let db = try MeetDatabase(url: nil)
        let record = try syntheticRecord("native-summary", "2026-11-10T08:00:00")
        let note = try XCTUnwrap(db.save(recording: record, transcript: "Transcript"))
        let long = "# First\n\n" + String(repeating: "A paragraph across blocks with enough content to scroll.\n\n", count: 180)
        _ = try await db.setSummary(id: note.id, markdown: long)
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now.addingTimeInterval(-86400)), timeZone: .gmt, now: { self.now })
        model.selectedID = note.id
        model.beginRenaming()
        model.titleDraft = "Unfinished title"
        let host = host(SummaryPageProbe(model: model))
        await settle(); host.layoutSubtreeIfNeeded()
        let oldText = try XCTUnwrap(textViews(host).first)
        let oldOuter = try XCTUnwrap(scrollViews(host).first)
        let oldTitle = try XCTUnwrap(titleFields(host).first)
        oldText.setSelectedRange(NSRange(location: 100, length: 300))
        oldOuter.contentView.scroll(to: NSPoint(x: 0, y: 400)); oldOuter.reflectScrolledClipView(oldOuter.contentView)
        await settle(); host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(oldText.selectedRange().length, 0)
        XCTAssertGreaterThan(oldOuter.contentView.bounds.minY, 0)
        let second = try await db.setSummary(id: note.id, markdown: "# Replacement\n\n" + long)
        for _ in 0..<100 {
            await settle(); host.layoutSubtreeIfNeeded()
            if textViews(host).first?.string.contains("Replacement") == true { break }
        }
        await settle(); host.layoutSubtreeIfNeeded()
        let newText = try XCTUnwrap(textViews(host).first)
        XCTAssertFalse(newText === oldText)
        XCTAssertTrue(try XCTUnwrap(titleFields(host).first) === oldTitle, "Summary replacement must preserve the active title editor")
        XCTAssertTrue(try XCTUnwrap(scrollViews(host).first) === oldOuter, "Reset offset without replacing the page subtree")
        XCTAssertEqual(model.renamingNoteID, note.id)
        XCTAssertEqual(model.titleDraft, "Unfinished title")
        XCTAssertEqual(newText.string, SummaryDisplay.prepare(second.body))
        XCTAssertEqual(newText.selectedRange().length, 0)
        XCTAssertEqual(try XCTUnwrap(scrollViews(host).first).contentView.bounds.minY, 400, accuracy: 0.5)
        XCTAssertEqual(model.selectedTab, .summary)
        XCTAssertEqual(model.selectedSummary?.writtenAt, second.writtenAt)
        // Timestamp-only replacement is a new NoteSummary identity as well.
        newText.setSelectedRange(NSRange(location: 20, length: 40))
        oldOuter.contentView.scroll(to: NSPoint(x: 0, y: 300)); oldOuter.reflectScrolledClipView(oldOuter.contentView)
        XCTAssertGreaterThan(oldOuter.contentView.bounds.minY, 0)
        let third = try await db.setSummary(id: note.id, markdown: second.body)
        XCTAssertNotEqual(third.writtenAt, second.writtenAt)
        for _ in 0..<100 {
            await settle(); host.layoutSubtreeIfNeeded()
            if let latest = textViews(host).first, latest !== newText { break }
        }
        await settle(); host.layoutSubtreeIfNeeded()
        let latestText = try XCTUnwrap(textViews(host).first)
        XCTAssertFalse(latestText === newText)
        XCTAssertEqual(latestText.selectedRange().length, 0)
        XCTAssertEqual(oldOuter.contentView.bounds.minY, 300, accuracy: 0.5)
        XCTAssertTrue(try XCTUnwrap(titleFields(host).first) === oldTitle)
        XCTAssertEqual(model.titleDraft, "Unfinished title")
        XCTAssertEqual(model.selectedTab, .summary)
    }
    /// «Said at the meeting» still lands on its transcript line after the tab reset.
    func testSaidAtTheMeetingScrollsToTheLineDespiteTheTabReset() async throws {
        let db = try MeetDatabase(url: nil)
        let lines = (0..<200).map { "**Ira** · \($0 / 60):\(String(format: "%02d", $0 % 60))\nLine \($0) of the meeting, said out loud." }
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("jump-scroll", "2026-11-10T08:00:00"), transcript: lines.joined(separator: "\n\n")))
        _ = try await db.setSummary(id: note.id, markdown: "Short summary.")
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { self.now })
        model.selectedID = note.id
        model.selectedTab = .summary
        let host = host(SummaryPageProbe(model: model))
        await settle(); host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(scrollViews(host).first)
        let top = -scroll.contentInsets.top
        model.openMeeting(at: PromiseJump(cardID: note.id, utterance: 150))
        for _ in 0..<6 { await settle(); host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(model.selectedTab, .transcript)
        XCTAssertGreaterThan(try XCTUnwrap(scrollViews(host).first).contentView.bounds.minY, top + 500, "The jump scrolls to line 150")
    }
    /// QA 2026-11-21: another tab starts at its top (was: tabs kept the previous offset).
    func testEveryTabAndAnotherNoteStartAtTop() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("tab-scroll", "2026-11-10T08:00:00"),
            transcript: String(repeating: "Long transcript paragraph.\n\n", count: 250)))
        let other = try XCTUnwrap(db.save(recording: syntheticRecord("other-scroll", "2026-11-09T08:00:00"), transcript: "Other"))
        let long = String(repeating: "Long summary paragraph.\n\n", count: 250)
        _ = try await db.setSummary(id: note.id, markdown: long)
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { self.now })
        model.selectedID = note.id
        let identity = NotePageScreen(model: model, note: try XCTUnwrap(model.selectedNote)).scrollIdentity
        let host = host(SummaryPageProbe(model: model))
        await settle(); host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(scrollViews(host).first)
        let top = -scroll.contentInsets.top
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 400)); scroll.reflectScrolledClipView(scroll.contentView)
        model.selectedTab = .transcript
        await settle(); host.layoutSubtreeIfNeeded()
        XCTAssertTrue(try XCTUnwrap(scrollViews(host).first) === scroll)
        XCTAssertEqual(scroll.contentView.bounds.minY, top, accuracy: 0.5, "Transcript starts at its top")
        XCTAssertNotEqual(NotePageScreen(model: model, note: try XCTUnwrap(model.selectedNote)).scrollIdentity, identity)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 400)); scroll.reflectScrolledClipView(scroll.contentView)
        model.selectedTab = .summary
        await settle(); host.layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.contentView.bounds.minY, top, accuracy: 0.5, "Summary starts at its top")
        XCTAssertEqual(NotePageScreen(model: model, note: try XCTUnwrap(model.selectedNote)).scrollIdentity, identity,
                       "The same tab of the same note keeps one identity (a Summary rewrite never scrolls)")
        model.selectedID = other.id
        await settle(); host.layoutSubtreeIfNeeded()
        XCTAssertNotEqual(NotePageScreen(model: model, note: try XCTUnwrap(model.selectedNote)).scrollIdentity, identity)
        let nextScroll = try XCTUnwrap(scrollViews(host).first)
        XCTAssertEqual(nextScroll.contentView.bounds.minY, -nextScroll.contentInsets.top, accuracy: 0.5)
    }
    func testPublicConfigurationUpdatesRestyleTheSameNativeViewWithoutTextMutation() async throws {
        let state = NativeConfigState()
        let host = host(NativeConfigProbe(state: state))
        await settle(); host.layoutSubtreeIfNeeded()
        let original = try XCTUnwrap(textViews(host).first)
        original.linkTextAttributes?[.cursor] = NSCursor.pointingHand
        original.linkTextAttributes?[.toolTip] = "Preserve embedder attributes"
        state.configuration.headings.typography[0].fontSize = 28
        state.configuration.paragraph.lineHeight = 32
        await settle(); host.layoutSubtreeIfNeeded()
        let updated = try XCTUnwrap(textViews(host).first)
        XCTAssertTrue(updated === original)
        XCTAssertEqual(updated.linkTextAttributes?[.cursor] as? NSCursor, NSCursor.pointingHand)
        XCTAssertEqual(updated.linkTextAttributes?[.toolTip] as? String, "Preserve embedder attributes")
        let storage = try XCTUnwrap(updated.textStorage)
        XCTAssertEqual((storage.attribute(.font, at: 2, effectiveRange: nil) as? NSFont)?.pointSize, 28)
        let body = (updated.string as NSString).range(of: "Body").location
        XCTAssertEqual((storage.attribute(.paragraphStyle, at: body, effectiveRange: nil) as? NSParagraphStyle)?.minimumLineHeight, 32)
        XCTAssertEqual(updated.string, "# Heading\n\nBody")
    }
    func testTableRestylesAndScrollsAcrossReadingWidthChanges() async throws {
        let source = """
        ### Action Items

        | Task | Owner | Due | Status |
        | --- | --- | --- | --- |
        | Prepare onboarding checklist for new hires | Avery Chen | Nov 24 | Open |
        | Finalize API migration guide and review | Robin Montgomery | Nov 28 | Pending |
        """
        let state = NativeConfigState()
        state.source = source
        var configuration = SummaryMarkdownTheme.configuration()
        configuration.readingWidth = 640
        state.configuration = configuration
        _ = NSApplication.shared
        let host = NSHostingView(rootView: NativeConfigProbe(state: state))
        host.frame = CGRect(x: 0, y: 0, width: 640, height: 640)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; windows.append(window)
        await settle(); host.layoutSubtreeIfNeeded()
        let original = try XCTUnwrap(textViews(host).first as? NativeTextView)
        func tableImage(in textView: NativeTextView) -> NSImage? {
            guard let storage = textView.textStorage else { return nil }
            var found: NSImage?
            storage.enumerateAttribute(.latexImage, in: NSRange(location: 0, length: storage.length)) { value, _, stop in
                if let image = value as? NSImage { found = image; stop.pointee = true }
            }
            return found
        }
        var sawShrunkFit = false
        var sawHorizontalScroll = false
        for width in [CGFloat(640), 472, 332, 180, 640] {
            window.setContentSize(NSSize(width: width, height: 640))
            host.frame = CGRect(x: 0, y: 0, width: width, height: 640)
            state.configuration.readingWidth = width
            await settle(); host.layoutSubtreeIfNeeded()
            let current = try XCTUnwrap(textViews(host).first as? NativeTextView)
            XCTAssertTrue(current === original, "Reading width \(width) must keep the same NativeTextView")
            XCTAssertEqual(current.string, source, "Reading width \(width) must not mutate document text")
            let image = try XCTUnwrap(tableImage(in: current), "Table must remain rendered at width \(width)")
            let hasHorizontalScroll = !current.wideTableOverlays.isEmpty
                && current.wideTableOverlays.values.allSatisfy { $0.superview != nil && $0.hasHorizontalScroller }
            XCTAssertTrue(image.size.width <= width + 0.5 || hasHorizontalScroll,
                          "At readingWidth \(width), table width \(image.size.width) must fit or use horizontal scroll")
            if width < 640 && image.size.width <= width + 0.5 { sawShrunkFit = true }
            if hasHorizontalScroll {
                let overlay = try XCTUnwrap(current.wideTableOverlays.values.first)
                overlay.layoutSubtreeIfNeeded()
                XCTAssertLessThanOrEqual(overlay.frame.width, width + 0.5, "Overlay must narrow with window \(width)")
                XCTAssertLessThan(overlay.documentVisibleRect.maxX, image.size.width - 1, "Table must overflow window \(width)")
                let end = overlay.contentView.constrainBoundsRect(NSRect(origin: NSPoint(x: image.size.width, y: 0), size: overlay.contentView.bounds.size))
                overlay.horizontalOffset = end.origin.x
                XCTAssertGreaterThan(overlay.horizontalOffset, 0, "Table must scroll right at width \(width)")
                XCTAssertEqual(overlay.documentVisibleRect.maxX, image.size.width, accuracy: 1, "Scrolling right must reach the last column at width \(width)")
                sawHorizontalScroll = true
            }
        }
        XCTAssertTrue(sawShrunkFit, "At least one narrower width must re-render the table narrower than 640")
        XCTAssertTrue(sawHorizontalScroll, "A very narrow width must enable the horizontal scroll overlay")
        let finalImage = try XCTUnwrap(tableImage(in: original))
        XCTAssertEqual(finalImage.size.width, 640, accuracy: 1, "Returning to 640 must restore the full table width")
        XCTAssertTrue(original.wideTableOverlays.isEmpty, "Returning to 640 must remove the horizontal scroll overlay")
    }
    func testNarrowTableLongTextColumnKeepsReadableMinimumWidth() async throws {
        let source = """
        | Task | Owner | Due | Status |
        | --- | --- | --- | --- |
        | Prepare onboarding checklist for new hires | Avery Chen | Nov 24 | In progress with two open questions |
        | Finalize API migration guide and review | Robin Montgomery | Nov 28 | Pending analytics verification |
        """
        let state = NativeConfigState()
        state.source = source
        var configuration = SummaryMarkdownTheme.configuration()
        configuration.readingWidth = 332
        state.configuration = configuration
        let host = host(NativeConfigProbe(state: state), width: 960, height: 640)
        await settle(); host.layoutSubtreeIfNeeded()
        let textView = try XCTUnwrap(textViews(host).first as? NativeTextView)
        var rendered: RenderedTableImage?
        textView.textStorage?.enumerateAttribute(.latexImage, in: NSRange(location: 0, length: textView.string.utf16.count)) { value, _, stop in
            if let image = value as? RenderedTableImage { rendered = image; stop.pointee = true }
        }
        let image = try XCTUnwrap(rendered)
        let statusColumnWidth = image.columnWidths[3]
        let widestStatusWord = image.bodyCells
            .map { $0[3] }
            .flatMap { cell -> [CGFloat] in
                let ns = cell.string as NSString
                return cell.string.split(whereSeparator: \.isWhitespace).map { word in
                    let range = ns.range(of: String(word))
                    return ceil(cell.attributedSubstring(from: range).size().width)
                }
            }
            .max() ?? 0
        XCTAssertGreaterThanOrEqual(statusColumnWidth, widestStatusWord, "Status column must not split its longest word")
        XCTAssertFalse(textView.wideTableOverlays.isEmpty, "Table wider than readingWidth must scroll horizontally")
    }
    func testLongTableURLDemands120PointsAndPreservesOrdinaryWordsAndShortValues() throws {
        _ = NSApplication.shared
        let c = SummaryMarkdownTheme.configuration()
        let font = MeetTypography.font(size: MeetType.docBody.size, weight: MeetType.docBody.weight) as NSFont
        let appearance = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let longURL = "https://example.com/teams/whispr/meetings/quarterly-architecture-review-notes"
        func render(_ source: String, style: MarkdownEngine.TableStyle = c.table) throws -> RenderedTableImage {
            let parsed = try XCTUnwrap(MarkdownStyler.parseTableSource(source))
            return try XCTUnwrap(MarkdownStyler.renderTable(parsed, baseFont: font, theme: c.theme,
                codeBackgroundColor: .clear, latex: NoOpLatexRenderer(), appearance: appearance,
                availableWidth: 160, extensions: c.extensions, style: style, paragraph: c.paragraph) as? RenderedTableImage)
        }
        func wordWidth(_ word: String, in cell: NSAttributedString) -> CGFloat {
            let range = (cell.string as NSString).range(of: word)
            XCTAssertNotEqual(range.location, NSNotFound)
            return ceil(cell.attributedSubstring(from: range).size().width)
        }
        let urlImage = try render("| Item | Link |\n| --- | --- |\n| Spec | \(longURL) |")
        XCTAssertGreaterThan(wordWidth(longURL, in: urlImage.bodyCells[0][1]), 200)
        XCTAssertEqual(urlImage.columnWidths[1], 120, accuracy: 0.01)

        let mixedWord = "Counterrevolutionary"
        let mixedImage = try render("| Item | Notes |\n| --- | --- |\n| Spec | \(mixedWord) \(longURL) |")
        let mixedWidth = wordWidth(mixedWord, in: mixedImage.bodyCells[0][1])
        XCTAssertTrue(mixedWidth > 120 && mixedWidth <= 200)
        XCTAssertEqual(mixedImage.columnWidths[1], mixedWidth, accuracy: 0.01)

        let shortImage = try render("| Item | Link |\n| --- | --- |\n| One | WWWWWWWWWWWW |\n| Two | \(longURL) |")
        let wideShortWidth = ceil(shortImage.bodyCells[0][1].size().width)
        XCTAssertGreaterThan(wideShortWidth, 120)
        XCTAssertEqual(shortImage.columnWidths[1], wideShortWidth, accuracy: 0.01)

        var defaultStyle = c.table; defaultStyle.nonWrappingCharacterLimit = nil
        XCTAssertGreaterThan(try render("| Item | Link |\n| --- | --- |\n| Spec | \(longURL) |", style: defaultStyle).columnWidths[1], 200)
    }
    func testWideWindowTableColumnWidthsStayUnchanged() throws {
        _ = NSApplication.shared
        let c = SummaryMarkdownTheme.configuration()
        let font = MeetTypography.font(size: MeetType.docBody.size, weight: MeetType.docBody.weight) as NSFont
        let source = """
        | Task | Owner | Due | Status |
        | --- | --- | --- | --- |
        | Prepare onboarding checklist for new hires | Avery Chen | Nov 24 | In progress with two open questions |
        | Finalize API migration guide and review | Robin Montgomery | Nov 28 | Pending analytics verification |
        """
        let parsed = try XCTUnwrap(MarkdownStyler.parseTableSource(source))
        let availableWidth: CGFloat = 1000
        let image = try XCTUnwrap(MarkdownStyler.renderTable(parsed, baseFont: font, theme: c.theme,
            codeBackgroundColor: .clear, latex: NoOpLatexRenderer(), appearance: try XCTUnwrap(NSAppearance(named: .darkAqua)),
            availableWidth: availableWidth, extensions: c.extensions, style: c.table, paragraph: c.paragraph) as? RenderedTableImage)
        var expectedMax = [CGFloat](repeating: 16, count: 4), textCols = Set<Int>()
        for row in [image.headerCells] + image.bodyCells {
            for (col, cell) in row.enumerated() {
                expectedMax[col] = max(expectedMax[col], ceil(cell.size().width))
                if let limit = c.table.nonWrappingCharacterLimit, cell.string.count > limit { textCols.insert(col) }
            }
        }
        let chrome = 4 * 2 * c.table.cellHorizontalPadding + 5 * c.table.borderWidth
        let contentAvailable = availableWidth - chrome, sumMax = expectedMax.reduce(0, +)
        XCTAssertGreaterThan(contentAvailable, sumMax)
        let extra = (contentAvailable - sumMax) / CGFloat(textCols.count)
        XCTAssertEqual(image.size.width, availableWidth, accuracy: 0.01)
        for col in 0..<4 {
            XCTAssertEqual(image.columnWidths[col], expectedMax[col] + (textCols.contains(col) ? extra : 0), accuracy: 0.01)
        }
    }
    func testExtensionPresentationUpdatesRestyleAndRemoveDecorationsWithoutChangingTextOrView() async throws {
        let state = NativeConfigState()
        state.source = SummaryDisplay.prepare("![Caption](https://example.com/a.png)")
        state.configuration = SummaryMarkdownTheme.configuration()
        let host = host(NativeConfigProbe(state: state))
        await settle(); host.layoutSubtreeIfNeeded()
        let original = try XCTUnwrap(textViews(host).first)
        func height() -> CGFloat? {
            (original.textStorage?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.minimumLineHeight
        }
        XCTAssertEqual(height(), 240)
        let index = try XCTUnwrap(state.configuration.extensions.firstIndex { $0.id == "meet-summary-image" })
        state.configuration.extensions[index] = ResizedBlockExtension(base: state.configuration.extensions[index], height: 180)
        await settle(); host.layoutSubtreeIfNeeded()
        XCTAssertTrue(try XCTUnwrap(textViews(host).first) === original)
        XCTAssertEqual(height(), 180)
        XCTAssertEqual(original.string, state.source)
        state.configuration = MeetMarkdownTheme.configuration()
        await settle(); host.layoutSubtreeIfNeeded()
        XCTAssertTrue(try XCTUnwrap(textViews(host).first) === original)
        XCTAssertEqual(height(), 24)
        XCTAssertNil(original.textStorage?.attribute(.markdownExtensionPlaceholder, at: 0, effectiveRange: nil))
        XCTAssertEqual(original.string, state.source)
    }

    func testCopySourceConfigurationRefreshesWhenThePreparedTextIsUnchanged() async throws {
        let first = "Before[^first].\n\n[^first]: Note"
        let second = "Before[^second].\n\n[^second]: Note"
        let originalSource = SummaryDisplay.document(first), replacement = SummaryDisplay.document(second)
        XCTAssertEqual(originalSource.markdown, replacement.markdown)
        let state = NativeConfigState()
        state.source = originalSource.markdown
        state.configuration = SummaryMarkdownTheme.configuration(copySource: originalSource)
        let host = host(NativeConfigProbe(state: state))
        await settle(); host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(textViews(host).first as? NativeTextView)
        editor.setSelectedRange(NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertEqual(editor.markdownSelectionRepresentations()?[.string], Data(first.utf8))
        state.configuration = SummaryMarkdownTheme.configuration(copySource: replacement)
        await settle(); host.layoutSubtreeIfNeeded()
        XCTAssertTrue(try XCTUnwrap(textViews(host).first) === editor)
        XCTAssertEqual(editor.markdownSelectionRepresentations()?[.string], Data(second.utf8))
        state.configuration = MeetMarkdownTheme.configuration()
        await settle(); host.layoutSubtreeIfNeeded()
        XCTAssertNil(editor.configuration.selectionCopySource)
        XCTAssertEqual(editor.markdownSelectionRepresentations()?[.string], Data(originalSource.markdown.utf8))
    }

    func testSharedThemeUsesDocumentTokensForLinkChipsAndCodeSize() throws {
        let c = MeetMarkdownTheme.configuration()
        let out = MarkdownThemeTests().styled("# [Link](https://example.com)\n\nBody `code`\n\n```\nblock\n```", configuration: c)
        let ns = out.string as NSString
        let linkIndex = ns.range(of: "Link").location
        XCTAssertEqual((out.attribute(.font, at: linkIndex, effectiveRange: nil) as? NSFont)?.pointSize, 16)
        XCTAssertNotNil(out.attribute(.link, at: linkIndex, effectiveRange: nil))
        XCTAssertEqual(out.attribute(.foregroundColor, at: linkIndex, effectiveRange: nil) as? NSColor, NSColor(MeetColor.textBody.color))
        XCTAssertEqual(out.attribute(.underlineStyle, at: linkIndex, effectiveRange: nil) as? Int, 0)
        for code in ["code", "block"] {
            let i = ns.range(of: code).location
            XCTAssertEqual((out.attribute(.font, at: i, effectiveRange: nil) as? NSFont)?.pointSize, 14)
            XCTAssertEqual(out.attribute(.kern, at: i, effectiveRange: nil) as? CGFloat, 0)
        }
    }
}
private struct SummaryPageProbe: View {
    @Bindable var model: MeetModel
    var body: some View {
        if let note = model.selectedNote { NotePageScreen(model: model, note: note).id(note.id) }
    }
}

@MainActor private final class NativeConfigState: ObservableObject {
    @Published var configuration = MeetMarkdownTheme.configuration()
    @Published var source = "# Heading\n\nBody"
}
private struct NativeConfigProbe: View {
    @ObservedObject var state: NativeConfigState
    var body: some View {
        NativeTextViewWrapper(text: .constant(state.source), configuration: state.configuration,
            fontName: MeetTypography.fontName, fontSize: MeetType.docBody.size, isEditable: false)
    }
}

private struct ResizedBlockExtension: MarkdownExtension {
    let base: any MarkdownExtension
    let height: CGFloat
    var id: String { base.id }
    var block: BlockSyntax? { base.block }
    var presentationFingerprint: String { "height-\(height)" }
    func contentAttributes(theme: MarkdownEditorTheme) -> [NSAttributedString.Key: Any] { base.contentAttributes(theme: theme) }
    func html(childrenHTML: String) -> String { base.html(childrenHTML: childrenHTML) }
    func blockPresentation(info: String) -> MarkdownBlockPresentation? {
        var presentation = base.blockPresentation(info: info)
        presentation?.placeholder?.height = height
        return presentation
    }
}
