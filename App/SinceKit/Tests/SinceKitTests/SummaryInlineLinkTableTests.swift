import XCTest
import SwiftUI
import AppKit
import ObjectiveC.runtime
import CoreText
@testable import MarkdownEngine
@testable import MeetKit

@MainActor final class SummaryInlineLinkTableTests: XCTestCase {
    // Linear-style mention chip: filled, 0.5 border, radius 4.
    func testSharedLinkStyleIsLinearMentionChipInBothThemes() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            appearance.performAsCurrentDrawingAppearance {
                let chip = MeetMarkdownTheme.configuration().link.chip!
                XCTAssertEqual(chip.fillColor, NSColor(MeetColor.chipBg.color))
                XCTAssertEqual(chip.hoverFillColor, NSColor(MeetColor.chipHover.color))
                XCTAssertEqual(chip.borderColor, NSColor(MeetColor.borderStrong.color))
                XCTAssertEqual(chip.borderWidth, 0.5)
                XCTAssertEqual(chip.height, 23)
                XCTAssertEqual(chip.horizontalPadding, 3)
                XCTAssertEqual(chip.trailingPadding, 4.5)
                XCTAssertEqual(chip.iconSize, 16); XCTAssertEqual(chip.iconGap, 4)
                XCTAssertNil(chip.fontWeight, "Chip label keeps the body weight; the fill sets it apart")
                XCTAssertEqual(chip.cornerRadius, 4)
                XCTAssertEqual(SummaryMarkdownTheme.configuration().link, MeetMarkdownTheme.configuration().link)
            }
        }
    }

    func testShortValuesKeepTheirFullWidthBesideLongTextWithoutHorizontalOverflow() throws {
        _ = NSApplication.shared
        let c = MeetMarkdownTheme.configuration()
        let source = "| Description | Current | Plan | Change |\n| --- | ---: | --- | ---: |\n" +
            "| A deliberately long description that must wrap and leave room for the short values | 12 400 | Q4 план | +9 п.п. |\n" +
            "| Another long description with several words for wrapping in the text column | 18 000 | Q4 план | +9 п.п. |"
        let table = try XCTUnwrap(MarkdownStyler.parseTableSource(source))
        for width: CGFloat in [480, 700] {
            let image = try XCTUnwrap(MarkdownStyler.renderTable(table,
                baseFont: MeetTypography.font(size: 16, weight: 400) as NSFont, theme: c.theme,
                codeBackgroundColor: .clear, latex: NoOpLatexRenderer(),
                appearance: NSAppearance(named: .darkAqua)!, availableWidth: width,
                extensions: c.extensions, style: c.table, paragraph: c.paragraph) as? RenderedTableImage)
            XCTAssertEqual(image.size.width, width, accuracy: 0.01)
            for row in image.bodyCells {
                for col in 1..<4 {
                    XCTAssertGreaterThanOrEqual(image.columnWidths[col], ceil(row[col].size().width), row[col].string)
                }
            }
            XCTAssertGreaterThan(image.rowContentHeights[1], 24, "Long text must still wrap")
        }
    }

    func testInlineLinksKeepSourceAndNativeNavigationAcrossSummaryNotesAndDocumentTheme() async throws {
        let source = "Read [Linear I-264](https://linear.app/acme/issue/I-264) and https://github.com/acme/Meet\n\nTail"
        for dark in [false, true] {
            for editable in [false, true] {
                let configuration = editable ? MeetMarkdownTheme.configuration() : SummaryMarkdownTheme.configuration()
                let (window, editor) = try await mount(source, configuration: configuration, editable: editable, dark: dark)
                defer { window.close() }
                let links = try decorations(editor).filter { $0.kind == "link" }
                XCTAssertEqual(links.count, 2)
                let named = try XCTUnwrap(links.first), bare = try XCTUnwrap(links.last)
                XCTAssertEqual(named.iconRect?.size, CGSize(width: 16, height: 16))
                XCTAssertEqual(named.iconRect!.minX - named.rect.minX, 3, accuracy: 0.1)
                XCTAssertEqual(named.rect.height, 23)
                XCTAssertEqual(named.style.fillColor, NSColor(MeetColor.chipBg.color)); XCTAssertEqual(named.style.borderWidth, 0.5)
                XCTAssertEqual(named.style.iconGap, 4)
                XCTAssertEqual(bare.content?.label?.string, "github.com")
                XCTAssertEqual(bare.content?.label?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
                               NSColor(MeetColor.textBody.color))
                XCTAssertEqual(editor.string, source, "Rendering must not replace agent Markdown or Notes storage")
                let storage = try XCTUnwrap(editor.textStorage)
                let label = (source as NSString).range(of: "Linear I-264")
                XCTAssertEqual((storage.attribute(.font, at: label.location, effectiveRange: nil) as? NSFont)?.pointSize, 16)
                XCTAssertEqual(storage.attribute(.foregroundColor, at: label.location, effectiveRange: nil) as? NSColor,
                               NSColor(MeetColor.textBody.color))
                XCTAssertEqual(storage.attribute(.underlineStyle, at: label.location, effectiveRange: nil) as? Int, 0)
                XCTAssertEqual((editor.linkTextAttributes?[.cursor] as? NSCursor), NSCursor.pointingHand)
                for link in links {
                    let point = CGPoint(x: link.rect.midX + editor.textContainerOrigin.x,
                                        y: link.rect.midY + editor.textContainerOrigin.y)
                    XCTAssertTrue(editor.isOverLink(at: point))
                    let move = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved,
                        location: editor.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
                    NSCursor.arrow.set(); editor.mouseMoved(with: move)
                    XCTAssertEqual(NSCursor.current, NSCursor.pointingHand, "URL links keep the system hand in Summary and Notes")
                    let delegate = try XCTUnwrap(editor.delegate as? NativeTextViewCoordinator)
                    XCTAssertFalse(delegate.textView(editor, clickedOnLink: link.content!.url, at: label.location),
                        "Web navigation stays on the standard AppKit path")
                }
                // Force paint: exercises the actual icon provider, not just configuration.
                let bitmap = try XCTUnwrap(editor.bitmapImageRepForCachingDisplay(in: editor.bounds))
                editor.cacheDisplay(in: editor.bounds, to: bitmap)
                if !editable {
                    let file = FileManager.default.temporaryDirectory.appendingPathComponent("summary-inline-\(dark ? "dark" : "light").png")
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: file)
                }
                if !editable {
                    let url = try XCTUnwrap(named.content?.url)
                    let point = CGPoint(x: named.iconRect!.midX + editor.textContainerOrigin.x,
                                        y: named.iconRect!.midY + editor.textContainerOrigin.y)
                    XCTAssertEqual(try workspaceOpens {
                        let location = editor.convert(point, to: nil)
                        let up = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
                        NSApp.postEvent(up, atStart: true)
                        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
                            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                        editor.mouseDown(with: down)
                        if let pending = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .eventTracking, dequeue: true) {
                            editor.mouseUp(with: pending)
                        }
                    }, [url], "Clicking the favicon must open exactly the unchanged target")
                }
            }
        }
    }

    func testBareURLAndUntitledMarkdownLinkBothShowDomainAndCaretRestoresSource() async throws {
        let source = "https://github.com/acme/Meet [https://linear.app/path](https://linear.app/path) [](https://localhost:8443/path)\n\nTail"
        let (window, editor) = try await mount(source, configuration: MeetMarkdownTheme.configuration(), editable: true, dark: true)
        defer { window.close() }
        XCTAssertEqual(try decorations(editor).compactMap { $0.content?.label?.string }, ["github.com", "linear.app", "localhost:8443"])
        let index = (source as NSString).range(of: "github.com").location
        try selectByKeyboard(index, editor: editor); try await settle(editor)
        XCTAssertNil(editor.textStorage?.attribute(.markdownInlineChip, at: index, effectiveRange: nil))
        XCTAssertEqual(editor.string, source)
        try selectByKeyboard(source.utf16.count, editor: editor); try await settle(editor)
        XCTAssertEqual(try decorations(editor).first?.content?.label?.string, "github.com")
    }

    func testSixteenDisplayedCharactersAreKeptTogetherAndLongCellWraps() throws {
        _ = NSApplication.shared
        let c = MeetMarkdownTheme.configuration()
        let short = "1234 5678 90 abc" // exactly 16 Characters, spaces included
        XCTAssertEqual(short.count, 16)
        let source = "| Long description | Value |\n| --- | --- |\n| " + String(repeating: "words ", count: 30) + " | **\(short)** |"
        let table = try XCTUnwrap(MarkdownStyler.parseTableSource(source))
        let image = try XCTUnwrap(MarkdownStyler.renderTable(table, baseFont: NSFont.systemFont(ofSize: 16), theme: c.theme,
            codeBackgroundColor: .clear, latex: NoOpLatexRenderer(), appearance: NSAppearance(named: .aqua)!,
            availableWidth: 480, extensions: c.extensions, style: c.table, paragraph: c.paragraph) as? RenderedTableImage)
        XCTAssertEqual(image.bodyCells[0][1].string, short)
        XCTAssertGreaterThanOrEqual(image.columnWidths[1], ceil(image.bodyCells[0][1].size().width))
        XCTAssertGreaterThan(image.rowContentHeights[1], 24)
        XCTAssertEqual(image.size.width, 480, accuracy: 0.01)
    }

    func testInlineFaviconLoadsThroughTheLinksStoreAndRepaintsWithoutChangingSource() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("test-summary-favicon-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixtures = FaviconStoreTests()
        let png = try fixtures.png()
        let transport = FaviconStub([fixtures.page(), fixtures.image(png)], gated: true)
        defer { Task { await transport.release() } }
        let provider = MeetMarkdownLinkIcons(store: FaviconStore(transport: transport, directory: directory))
        var c = MeetMarkdownTheme.configuration(); c.services.linkIcons = provider
        let source = "[External](https://example.com/docs)\n\nTail"
        let (window, editor) = try await mount(source, configuration: c, editable: false, dark: false)
        defer { window.close() }
        (window as? InlineLinkProbeWindow)?.forcedScale = 2
        let chip = try XCTUnwrap(try decorations(editor).first)
        let content = try XCTUnwrap(chip.content)
        let placeholder = try XCTUnwrap(content.icon(provider: provider, textView: editor))
        await transport.release()
        var loaded: NSImage?
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            loaded = content.icon(provider: provider, textView: editor)
            if loaded !== placeholder { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(loaded === placeholder, "The same styled occurrence must refresh after the favicon arrives")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(loaded?.tiffRepresentation)))
        XCTAssertEqual(bitmap.pixelsWide, 32, "Downloaded favicon must stay sharp at 16 pt on a 2x display")
        let pixel = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        // SwiftUI's display color management can change the numeric channels;
        // the loaded red fixture must remain distinct from the gray link icon.
        XCTAssertGreaterThan(pixel.redComponent - pixel.greenComponent, 0.7)
        XCTAssertGreaterThan(pixel.redComponent - pixel.blueComponent, 0.7)
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.absoluteString), ["https://example.com/", "https://example.com/favicon.ico"])
        XCTAssertEqual(editor.string, source)
    }

    func testBrandAndPlaceholderIconsFollowDisplayScaleAndCacheSeparately() throws {
        _ = NSApplication.shared
        let window = InlineLinkProbeWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let editor = NSTextView(frame: window.contentView!.bounds); window.contentView = editor
        let provider = MeetMarkdownLinkIcons()
        for url in [URL(string: "https://linear.app/path")!, URL(string: "https://localhost/path")!] {
            let content = InlineLinkContent(url: url)
            window.forcedScale = 2
            let retina = try XCTUnwrap(content.icon(provider: provider, textView: editor))
            XCTAssertTrue(editor.window === window)
            // NSCGImageRep.pixelsWide reports the logical 16pt size here;
            // TIFF preserves the actual CGImage's 32px backing raster.
            XCTAssertEqual(try bitmapWidth(retina), 32)
            window.forcedScale = 1
            let normal = try XCTUnwrap(content.icon(provider: provider, textView: editor))
            XCTAssertEqual(try bitmapWidth(normal), 16)
            XCTAssertFalse(normal === retina, "A cache entry from another display scale must not be reused")
            XCTAssertTrue(content.icon(provider: provider, textView: editor) === normal)
        }
    }

    func testNilIconProviderIsCalledOncePerKeyUntilDataChanges() async throws {
        _ = NSApplication.shared
        let window = InlineLinkProbeWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let editor = NSTextView(frame: window.contentView!.bounds); window.contentView = editor
        let provider = NilInlineIconProvider()
        let content = InlineLinkContent(url: URL(string: "https://example.com/path")!)
        editor.appearance = NSAppearance(named: .aqua); window.forcedScale = 1
        for _ in 0..<3 { XCTAssertNil(content.icon(provider: provider, textView: editor)) }
        XCTAssertEqual(provider.calls, 1, "A failed render is cached for repeated paints")
        window.forcedScale = 2
        for _ in 0..<2 { XCTAssertNil(content.icon(provider: provider, textView: editor)) }
        XCTAssertEqual(provider.calls, 2, "Another scale has its own cache entry")
        editor.appearance = NSAppearance(named: .darkAqua)
        for _ in 0..<2 { XCTAssertNil(content.icon(provider: provider, textView: editor)) }
        XCTAssertEqual(provider.calls, 3, "Another appearance has its own cache entry")
        editor.appearance = NSAppearance(named: .aqua); window.forcedScale = 1
        XCTAssertNil(content.icon(provider: provider, textView: editor))
        XCTAssertEqual(provider.calls, 3, "Returning to a prior key preserves the negative result")
        for _ in 0..<10 where provider.update == nil { await Task.yield() }
        let update = try XCTUnwrap(provider.update)
        update(Data([1]))
        for _ in 0..<2 { XCTAssertNil(content.icon(provider: provider, textView: editor)) }
        XCTAssertEqual(provider.calls, 4, "Fresh favicon data invalidates negative entries")
    }

    func testTwoBareURLsBothKeepDomainChipsAndOriginalTargets() async throws {
        let source = "https://a.example and https://b.example\n\nTail"
        for editable in [false, true] {
            var configuration = editable ? MeetMarkdownTheme.configuration() : SummaryMarkdownTheme.configuration()
            configuration.services.linkIcons = NilInlineIconProvider()
            let (window, editor) = try await mount(source, configuration: configuration, editable: editable, dark: true)
            defer { window.close() }
            let links = try decorations(editor).filter { $0.kind == "link" }
            XCTAssertEqual(links.compactMap { $0.content?.label?.string }, ["a.example", "b.example"])
            XCTAssertEqual(links.compactMap { $0.content?.url.absoluteString }, ["https://a.example", "https://b.example"])
            for link in links {
                XCTAssertEqual(editor.textStorage?.attribute(.link, at: link.characterIndex, effectiveRange: nil) as? URL,
                               link.content?.url)
            }
            XCTAssertEqual(editor.string, source)
        }
    }

    func testBareEmailAutoLinkOmitsSchemeAndKeepsOriginalTarget() async throws {
        try await assertHostlessAutoLink("user@example.com", label: "user@example.com",
                                        target: "mailto:user@example.com")
    }

    func testTelephoneAutoLinkOmitsSchemeAndKeepsOriginalTarget() async throws {
        try await assertHostlessAutoLink("tel:+15550100", label: "+15550100", target: "tel:+15550100")
        try await assertHostlessAutoLink("tel:+1%20555%200100", label: "+1 555 0100",
                                        target: "tel:+1%20555%200100")
    }

    private func assertHostlessAutoLink(_ address: String, label: String, target: String) async throws {
        let source = "Read \(address) after.\n\nTail", url = try XCTUnwrap(URL(string: target))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("test-summary-hostless-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = FaviconStub([])
        let provider = MeetMarkdownLinkIcons(store: FaviconStore(transport: transport, directory: directory))
        for dark in [false, true] {
            for editable in [false, true] {
                var configuration = editable ? MeetMarkdownTheme.configuration() : SummaryMarkdownTheme.configuration()
                configuration.services.linkIcons = provider
                let (window, editor) = try await mount(source, configuration: configuration, editable: editable, dark: dark)
                defer { window.close() }
                let links = try decorations(editor).filter { $0.kind == "link" }
                XCTAssertEqual(links.count, 1, "Exercise the actual auto-detection path")
                let link = try XCTUnwrap(links.first), content = try XCTUnwrap(link.content)
                XCTAssertEqual(content.label?.string, label)
                XCTAssertEqual(content.url, url, "Scheme removal affects only the painted label")
                XCTAssertEqual(editor.textStorage?.attribute(.link, at: link.characterIndex, effectiveRange: nil) as? URL, url)
                XCTAssertEqual(editor.string, source)
                XCTAssertNil(BuiltInLinkIcon.match(url))
                let appearance = try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
                let icon = try XCTUnwrap(provider.image(for: url, data: nil, appearance: appearance, scale: 1))
                let generic = try XCTUnwrap(provider.image(for: URL(fileURLWithPath: "/"), data: nil, appearance: appearance, scale: 1))
                XCTAssertEqual(icon.tiffRepresentation, generic.tiffRepresentation, "Host-less links retain the generic link icon")
                await provider.load(for: url) { _ in XCTFail("A host-less URL has no site favicon") }
                if !editable {
                    let rect = try XCTUnwrap(link.iconRect)
                    let point = CGPoint(x: rect.midX + editor.textContainerOrigin.x, y: rect.midY + editor.textContainerOrigin.y)
                    XCTAssertEqual(try workspaceOpens {
                        editor.mouseDown(with: try mouseEvent(.leftMouseDown, at: point, editor: editor))
                        editor.mouseUp(with: try mouseEvent(.leftMouseUp, at: point, editor: editor))
                    }, [url], "Click opens the original scheme-qualified URL")
                }
            }
        }
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty, "Host-less links must not start favicon network requests")
    }

    func testHoverRequiresPointerEventsAndClearsOnExitAndExclusion() async throws {
        let (window, editor) = try await mount("[Linear](https://linear.app/path)\n\nTail",
            configuration: MeetMarkdownTheme.configuration(), editable: false, dark: false)
        defer { window.close() }
        let chip = try XCTUnwrap(try decorations(editor).first)
        let point = CGPoint(x: chip.rect.midX + editor.textContainerOrigin.x,
                            y: chip.rect.midY + editor.textContainerOrigin.y)
        let location = editor.convert(point, to: nil)
        (window as? InlineLinkProbeWindow)?.forcedMouseLocation = location
        XCTAssertLessThan(try hoverPixels(editor), 20, "A global cursor position alone must not hover an occluded editor") // a few antialiased favicon pixels share the hover tone
        let move = try mouseEvent(.mouseMoved, at: point, editor: editor)
        editor.mouseMoved(with: move)
        XCTAssertGreaterThan(try hoverPixels(editor), 100)
        let inset = editor.textContainerInset
        editor.textContainerInset = NSSize(width: inset.width + 120, height: inset.height)
        XCTAssertLessThan(try hoverPixels(editor), 20, "Layout changes must not leave hover on a link away from the pointer") // a few antialiased favicon pixels share the hover tone
        editor.textContainerInset = inset
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertLessThan(try hoverPixels(editor), 20, "A deactivated window must drop its last pointer hover") // a few antialiased favicon pixels share the hover tone
        editor.mouseMoved(with: move)
        editor.mouseExited(with: try mouseEvent(.mouseExited, at: point, editor: editor))
        XCTAssertLessThan(try hoverPixels(editor), 20, "Exit clears hover even if the global cursor has not moved") // a few antialiased favicon pixels share the hover tone
        editor.mouseMoved(with: move)
        editor.isCursorExcluded = { _ in true }
        editor.mouseMoved(with: move)
        XCTAssertLessThan(try hoverPixels(editor), 20, "A panel covering the editor owns hover") // a few antialiased favicon pixels share the hover tone
    }

    func testHoverInvalidatesOnlyChangedLinkRectsAndNoOpInvalidatesNothing() async throws {
        let (window, editor) = try await mount("[Linear](https://linear.app/path)\n\nTail",
            configuration: MeetMarkdownTheme.configuration(), editable: false, dark: true)
        defer { window.close() }
        let chip = try XCTUnwrap(try decorations(editor).first)
        let point = CGPoint(x: chip.rect.midX + editor.textContainerOrigin.x,
                            y: chip.rect.midY + editor.textContainerOrigin.y)
        let first = editor.updateInlineLinkHover(at: point)
        XCTAssertEqual(first.count, 1)
        XCTAssertLessThan(first[0].width, editor.bounds.width / 2)
        XCTAssertLessThan(first[0].height, 30)
        XCTAssertTrue(editor.updateInlineLinkHover(at: point).isEmpty)
        XCTAssertEqual(editor.updateInlineLinkHover(at: nil), first, "Exit dirties only the old link")
        // AppKit's aggregate needsDisplay flag can remain true after setting
        // false. The consumer's requested dirty regions are the precise seam.
        XCTAssertTrue(editor.updateInlineLinkHover(at: CGPoint(x: 500, y: 150)).isEmpty)
    }

    func testUnicodeBareURLsReserveTheWholeDisplayedDomainWidth() async throws {
        for source in ["https://example.com/👩‍👩‍👧‍👦", "https://example.com/cafe\u{301}",
                       "https://example.com/لا", "https://example.com/क्ष", "https://example.com/🇺🇳"] {
            let out = MarkdownThemeTests().styled(source, configuration: MeetMarkdownTheme.configuration())
            let content = try XCTUnwrap(out.attribute(.markdownInlineChip, at: 0, effectiveRange: nil) as? InlineLinkContent)
            let label = try XCTUnwrap(content.label)
            let width = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(out), nil, nil, nil)
            XCTAssertEqual(width, 3 + 16 + 4 + label.size().width + 4.5, accuracy: 0.3, source)
            XCTAssertEqual(out.string, source)
            let (window, editor) = try await mount(source + "\n\nTail", configuration: MeetMarkdownTheme.configuration(),
                editable: false, dark: true)
            defer { window.close() }
            let chip = try XCTUnwrap(try decorations(editor).first)
            let actualLabel = try XCTUnwrap(chip.content?.label)
            XCTAssertEqual(chip.rect.width, 27.5 + actualLabel.size().width, accuracy: 0.3, source)
        }
    }

    private func bitmapWidth(_ image: NSImage) throws -> Int {
        try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation))).pixelsWide
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: CGPoint, editor: NSTextView) throws -> NSEvent {
        let location = editor.convert(point, to: nil)
        if type == .mouseExited || type == .mouseEntered {
            return try XCTUnwrap(NSEvent.enterExitEvent(with: type, location: location, modifierFlags: [],
                timestamp: 0, windowNumber: editor.window!.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
        }
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
            timestamp: 0, windowNumber: editor.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
    }

    private func hoverPixels(_ editor: NSTextView) throws -> Int {
        let bitmap = try XCTUnwrap(editor.oneXBitmapForCachingDisplay(in: editor.bounds))
        bitmap.bitmapData?.initialize(repeating: 0, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        editor.cacheDisplay(in: editor.bounds, to: bitmap)
        var target: NSColor!
        editor.effectiveAppearance.performAsCurrentDrawingAppearance { target = NSColor(MeetColor.chipHover.color).usingColorSpace(.sRGB) }
        var result = 0
        for y in 0..<bitmap.pixelsHigh { for x in 0..<bitmap.pixelsWide {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.95 else { continue }
            // Rest and hover fills are 4/255 apart, so match tightly.
            if abs(color.redComponent-target.redComponent) < 0.006 && abs(color.greenComponent-target.greenComponent) < 0.006
                && abs(color.blueComponent-target.blueComponent) < 0.006 { result += 1 }
        } }
        return result
    }

    func testInlineLinkDoesNotNavigateOnPressOutsideReleaseDragOrStaleTarget() async throws {
        for cancellation in ["outside", "drag", "stale"] {
            let source = "[Linear](https://linear.app/path)\n\nTail"
            let (window, editor) = try await mount(source, configuration: SummaryMarkdownTheme.configuration(), editable: false, dark: true)
            defer { window.close() }
            let chip = try XCTUnwrap(try decorations(editor).first)
            let icon = try XCTUnwrap(chip.iconRect)
            let point = CGPoint(x: icon.midX + editor.textContainerOrigin.x, y: icon.midY + editor.textContainerOrigin.y)
            func event(_ type: NSEvent.EventType, _ at: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: editor.convert(at, to: nil), modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
            }
            XCTAssertTrue(try workspaceOpens { editor.mouseDown(with: try event(.leftMouseDown, point)) }.isEmpty)
            let moved = CGPoint(x: point.x + 200, y: point.y)
            if cancellation == "drag" { editor.mouseDragged(with: try event(.leftMouseDragged, moved)) }
            if cancellation == "stale" { editor.textStorage?.removeAttribute(.link, range: NSRange(location: chip.characterIndex, length: 1)) }
            XCTAssertTrue(try workspaceOpens {
                editor.mouseUp(with: try event(.leftMouseUp, cancellation == "outside" ? moved : point))
            }.isEmpty, cancellation)
            XCTAssertEqual(editor.string, source)
        }
    }

    func testInlineLinkTextDelegatesToNativeSelectionTracking() async throws {
        for value in ["[Linear](https://linear.app/path)", "https://linear.app/path"] {
            let source = "Read \(value) after the link and more text.\n\nTail"
            let (window, editor) = try await mount(source, configuration: SummaryMarkdownTheme.configuration(), editable: false, dark: true)
            defer { window.close() }
            let chip = try XCTUnwrap(try decorations(editor).first)
            let start = CGPoint(x: chip.rect.minX + 44 + editor.textContainerOrigin.x,
                                y: chip.rect.midY + editor.textContainerOrigin.y)
            XCTAssertNil(editor.extensionLink(at: start), "Link label presses belong to native text selection")
            XCTAssertTrue(editor.isOverLink(at: start), "The label keeps the standard URL cursor")
            editor.setSelectedRange(NSRange(location: 0, length: 1))
            let method = try XCTUnwrap(class_getInstanceMethod(NSTextView.self, #selector(NSTextView.mouseDown(with:))))
            var nativeCalls = 0
            // AppKit's modal tracking requires WindowServer mouse state. Observe
            // the native entry point instead; live dragging requires a live GUI host.
            let block: @convention(block) (NSTextView, NSEvent) -> Void = { view, _ in
                XCTAssertTrue(view === editor)
                nativeCalls += 1
            }
            let replacement = imp_implementationWithBlock(block), original = method_setImplementation(method, replacement)
            defer { method_setImplementation(method, original); imp_removeBlock(replacement) }
            let opens = try workspaceOpens {
                editor.mouseDown(with: try mouseEvent(.leftMouseDown, at: start, editor: editor))
            }
            XCTAssertEqual(nativeCalls, 1, "AppKit owns the label's mouse tracking: \(value)")
            XCTAssertNil(editor.extensionLinkPress, "No custom gesture may swallow subsequent drags")
            XCTAssertTrue(opens.isEmpty)
            XCTAssertEqual(editor.string, source)
        }
    }

    func testLongTableTokensWrapWithoutClippingShortValuesOrHorizontalOverflow() throws {
        _ = NSApplication.shared
        let c = MeetMarkdownTheme.configuration()
        for token in [String(repeating: "Identifier", count: 8),
                      "https://example.com/" + String(repeating: "segment/", count: 12)] {
            let source = "| Description | Current | Plan |\n| --- | ---: | --- |\n| \(token) | 12 400 | Q4 план |"
            let table = try XCTUnwrap(MarkdownStyler.parseTableSource(source))
            // Short headers/values alone need 281pt including table chrome.
            // Keep a feasible width while squeezing the much longer tokens.
            for width: CGFloat in [320, 480] {
                let image = try XCTUnwrap(MarkdownStyler.renderTable(table,
                    baseFont: MeetTypography.font(size: 16, weight: 400) as NSFont, theme: c.theme,
                    codeBackgroundColor: .clear, latex: NoOpLatexRenderer(), appearance: NSAppearance(named: .darkAqua)!,
                    availableWidth: width, extensions: c.extensions, style: c.table, paragraph: c.paragraph) as? RenderedTableImage)
                XCTAssertEqual(image.size.width, width, accuracy: 0.01)
                let cell = image.bodyCells[0][0], columnWidth = image.columnWidths[0]
                let storage = NSTextStorage(attributedString: cell), manager = NSLayoutManager()
                let container = NSTextContainer(size: CGSize(width: columnWidth, height: 10000))
                container.lineFragmentPadding = 0
                storage.addLayoutManager(manager); manager.addTextContainer(container)
                manager.ensureLayout(for: container)
                let glyphs = manager.glyphRange(for: container)
                XCTAssertEqual(manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil),
                               NSRange(location: 0, length: cell.length), "Every source character must be laid out")
                var lineCount = 0
                manager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, _, _ in
                    lineCount += 1
                    XCTAssertLessThanOrEqual(used.maxX, columnWidth + 0.5, "Long token must wrap inside its cell")
                }
                XCTAssertGreaterThan(lineCount, 1)
                XCTAssertGreaterThanOrEqual(image.rowContentHeights[1] + 0.5, manager.usedRect(for: container).height)
                for col in 1..<3 {
                    XCTAssertGreaterThanOrEqual(image.columnWidths[col], ceil(image.bodyCells[0][col].size().width))
                }
                print("Long-token layout: table=\(width), textColumn=\(columnWidth), lines=\(lineCount), glyphs=\(glyphs.length)")
            }
        }
    }

    func testBareDomainStaysInsideOneLineWhenURLStartsNearTheRightEdge() async throws {
        let url = "https://github.com/" + String(repeating: "path/", count: 12) + "?one=1&two=2"
        for value in [url, "[\(url)](\(url))"] {
            for width: CGFloat in [180, 260] {
                let source = String(repeating: "Text ", count: 5) + value + " after\n\nTail"
                var configuration = SummaryMarkdownTheme.configuration()
                configuration.readingWidth = width
                let (window, editor) = try await mount(source, configuration: configuration,
                                                       editable: false, dark: true, width: width)
                defer { window.close() }
                let chips = try decorations(editor).filter { $0.kind == "link" }
                let first = try XCTUnwrap(chips.first(where: \.firstLine))
                let label = try XCTUnwrap(first.content?.label)
                let paintedWidth = 24 + label.size().width
                XCTAssertEqual(try XCTUnwrap(editor.textContainer).size.width, width)
                XCTAssertEqual(chips.count, 1, "A domain chip must not leave blank continuation lines")
                XCTAssertGreaterThanOrEqual(first.rect.width + 0.3, paintedWidth, "The entire painted label must fit its first-line hit rect")
                XCTAssertLessThanOrEqual(first.rect.minX + paintedWidth, try XCTUnwrap(editor.textContainer).size.width + 0.5)
                XCTAssertEqual(editor.string, source)
                print("Domain layout: container=\(width), rects=\(chips.map(\.rect)), paintWidth=\(paintedWidth)")
            }
        }
    }

    private func mount(_ source: String, configuration: MarkdownEditorConfiguration, editable: Bool, dark: Bool, width: CGFloat = 700) async throws -> (NSWindow, NativeTextView) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: NativeTextViewWrapper(text: .constant(source), configuration: configuration,
            fontName: MeetTypography.fontName, fontSize: 16, isEditable: editable)
            .frame(width: width, height: 300).environment(\.colorScheme, dark ? .dark : .light))
        let window = InlineLinkProbeWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 300), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        func find(_ view: NSView) -> NativeTextView? {
            (view as? NativeTextView) ?? view.subviews.lazy.compactMap(find).first
        }
        let deadline = ContinuousClock.now + .seconds(5)
        var editor: NativeTextView?
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if let found = find(host) { editor = found; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let mounted = try XCTUnwrap(editor)
        mounted.setSelectedRange(NSRange(location: source.utf16.count, length: 0)); try await settle(mounted)
        return (window, mounted)
    }

    private func settle(_ editor: NSTextView) async throws {
        for _ in 0..<5 { editor.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        let manager = try XCTUnwrap(editor.textLayoutManager)
        manager.ensureLayout(for: manager.documentRange)
    }

    private func selectByKeyboard(_ index: Int, editor: NSTextView) throws {
        // AppKit retains the last event across tests. A prior mouseUp correctly
        // suppresses source reveal for navigation; this scenario is a key move.
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: editor.window?.windowNumber ?? 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 124))
        NSApp.postEvent(key, atStart: true)
        _ = NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true)
        editor.setSelectedRange(NSRange(location: index, length: 0))
    }

    private func decorations(_ editor: NSTextView) throws -> [MarkdownTextLayoutFragment.InlineChipDecoration] {
        let manager = try XCTUnwrap(editor.textLayoutManager)
        manager.ensureLayout(for: manager.documentRange)
        var result: [MarkdownTextLayoutFragment.InlineChipDecoration] = []
        manager.enumerateTextLayoutFragments(from: manager.documentRange.location, options: [.ensuresLayout]) { fragment in
            if let fragment = fragment as? MarkdownTextLayoutFragment {
                result += fragment.inlineChipDecorations(at: fragment.layoutFragmentFrame.origin)
            }
            return true
        }
        return result
    }

    private func workspaceOpens(_ action: () throws -> Void) throws -> [URL] {
        let method = try XCTUnwrap(class_getInstanceMethod(NSWorkspace.self, NSSelectorFromString("openURL:")))
        var urls: [URL] = []
        let block: @convention(block) (NSWorkspace, NSURL) -> Bool = { _, url in urls.append(url as URL); return true }
        let replacement = imp_implementationWithBlock(block), original = method_setImplementation(method, replacement)
        defer { method_setImplementation(method, original); imp_removeBlock(replacement) }
        try action(); return urls
    }
}

@MainActor private final class InlineLinkProbeWindow: NSWindow {
    var forcedScale: CGFloat = 1
    var forcedMouseLocation = NSPoint(x: -10000, y: -10000)
    override var backingScaleFactor: CGFloat { forcedScale }
    override var mouseLocationOutsideOfEventStream: NSPoint { forcedMouseLocation }
}

@MainActor private final class NilInlineIconProvider: InlineLinkIconProvider {
    var calls = 0
    var update: (@MainActor @Sendable (Data) -> Void)?
    func image(for url: URL, data: Data?, appearance: NSAppearance, scale: CGFloat) -> NSImage? {
        calls += 1
        return nil
    }
    func load(for url: URL, update: @escaping @MainActor @Sendable (Data) -> Void) async {
        self.update = update
    }
}

extension SummaryInlineLinkTableTests {
    func testRestyleRefreshesChangedURLAndDomainPresentation() throws {
        var configuration = MeetMarkdownTheme.configuration()
        let storage = NSMutableAttributedString(attributedString:
            MarkdownThemeTests().styled("https://a.example", configuration: configuration))
        let original = try XCTUnwrap(storage.attribute(.markdownInlineChip, at: 0, effectiveRange: nil) as? InlineLinkContent)
        func restyle(_ text: String) {
            storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
            let base = TextStylingService.makeBaseFontAndStyle(fontName: "Helvetica", fontSize: 16, configuration: configuration)
            let ranges = MarkdownStyler.styleAttributes(text: text, fontName: "Helvetica", fontSize: 16,
                caretLocation: -1, activeTokenIndices: [], configuration: configuration)
            TextStylingService.applyStyledRanges(ranges, paragraphs: [NSRange(location: 0, length: storage.length)],
                baseAttributes: [.font: base.font, .paragraphStyle: base.style], to: storage)
        }
        restyle("https://b.example")
        let retargeted = try XCTUnwrap(storage.attribute(.markdownInlineChip, at: 0, effectiveRange: nil) as? InlineLinkContent)
        XCTAssertFalse(retargeted === original)
        XCTAssertEqual(retargeted.url.absoluteString, "https://b.example")
        XCTAssertEqual(retargeted.label?.string, "b.example")
        configuration.paragraph.tracking = 2
        restyle("https://b.example")
        let restyled = try XCTUnwrap(storage.attribute(.markdownInlineChip, at: 0, effectiveRange: nil) as? InlineLinkContent)
        XCTAssertFalse(restyled === retargeted)
        XCTAssertEqual(restyled.label?.attribute(.kern, at: 0, effectiveRange: nil) as? CGFloat, 2)
        XCTAssertEqual(storage.string, "https://b.example")
    }

    func testWarmFaviconFirstFrameSurvivesSameParagraphRestyle() async throws {
        try await assertWarmFaviconSurvivesRestyle("[External](https://example.com/docs)")
    }

    func testWarmBareURLFaviconSurvivesSameParagraphRestyle() async throws {
        try await assertWarmFaviconSurvivesRestyle("https://example.com/docs")
    }

    private func assertWarmFaviconSurvivesRestyle(_ linkSource: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("test-summary-restyle-probe-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixtures = FaviconStoreTests(), png = try FaviconStoreTests().png()
        let transport = FaviconStub([fixtures.page(), fixtures.image(png)])
        let store = FaviconStore(transport: transport, directory: directory)
        let url = URL(string: "https://example.com/docs")!
        let warmedData = await store.icon(for: url)
        XCTAssertFalse(try XCTUnwrap(warmedData).isEmpty)
        let warmRequests = await transport.requests.count
        XCTAssertEqual(warmRequests, 2)
        let provider = WarmRestyleIconProvider(base: MeetMarkdownLinkIcons(store: store))
        var configuration = MeetMarkdownTheme.configuration()
        configuration.services.linkIcons = provider
        let source = "Read \(linkSource) after this word.\n\nTail"
        let edit = (source as NSString).range(of: "word").location + 4
        let (window, editor) = try await mount(source, configuration: configuration, editable: true, dark: false)
        defer { window.close() }
        try selectByKeyboard(edit, editor: editor)
        try await settle(editor)
        let before = try XCTUnwrap(try decorations(editor).first?.content)
        _ = before.icon(provider: provider, textView: editor)
        for _ in 0..<60 {
            if provider.completedLoads > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThan(provider.completedLoads, 0, "Warm-up must complete before testing a restyle")
        func paint() throws {
            let bitmap = try XCTUnwrap(editor.oneXBitmapForCachingDisplay(in: editor.bounds))
            editor.cacheDisplay(in: editor.bounds, to: bitmap)
        }
        let warmIcon = try XCTUnwrap(before.icon(provider: provider, textView: editor))
        try paint()
        let rendersBefore = provider.events.count
        let loadedBefore = provider.events.last?.hasData ?? false
        XCTAssertTrue(loadedBefore, "Baseline must be the loaded favicon rather than a placeholder")
        // No suspension between the edit and the first paint: an asynchronous
        // favicon callback cannot hide a placeholder frame in this measurement.
        editor.insertText("!", replacementRange: NSRange(location: edit, length: 0))
        editor.layoutSubtreeIfNeeded()
        let after = try XCTUnwrap(try decorations(editor).first?.content)
        try paint()
        let firstIcon = try XCTUnwrap(after.icon(provider: provider, textView: editor))
        let rendersAfter = provider.events.count
        let firstPaintHasData = provider.events.last?.hasData ?? false
        func redness(_ image: NSImage) throws -> CGFloat {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
            let color = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            return color.redComponent - max(color.greenComponent, color.blueComponent)
        }
        let warmRed = try redness(warmIcon), firstRed = try redness(firstIcon)
        let requestsAfter = await transport.requests.count
        print("RESTYLE_CACHE networkBefore=\(warmRequests) networkAfter=\(requestsAfter) contentReused=\(before === after) rendersBefore=\(rendersBefore) rendersAfterFirstPaint=\(rendersAfter) firstPaintHasData=\(firstPaintHasData) warmRedDominance=\(warmRed) firstPaintRedDominance=\(firstRed)")
        XCTAssertGreaterThan(warmRed, 0.7, "Baseline icon must be the loaded red favicon")
        XCTAssertEqual(editor.string, (source as NSString).replacingCharacters(in: NSRange(location: edit, length: 0), with: "!"))
        XCTAssertEqual(requestsAfter, warmRequests, "A warm favicon must not trigger another network request")
        XCTAssertEqual(rendersAfter, rendersBefore, "A cached key must not run ImageRenderer again on the first restyled frame")
        XCTAssertTrue(firstPaintHasData, "The first restyled frame must not use placeholder data")
        XCTAssertGreaterThan(firstRed, 0.7, "The first frame must retain the loaded red favicon")
    }
}

@MainActor private final class WarmRestyleIconProvider: InlineLinkIconProvider {
    struct Event { let hasData: Bool }
    let base: MeetMarkdownLinkIcons
    var events: [Event] = []
    var completedLoads = 0
    init(base: MeetMarkdownLinkIcons) { self.base = base }
    func image(for url: URL, data: Data?, appearance: NSAppearance, scale: CGFloat) -> NSImage? {
        events.append(Event(hasData: data != nil))
        // Both branches of the real provider construct ImageRenderer; this
        // counter observes those real invocations without replacing rendering.
        return base.image(for: url, data: data, appearance: appearance, scale: scale)
    }
    func load(for url: URL, update: @escaping @MainActor @Sendable (Data) -> Void) async {
        await base.load(for: url, update: update)
        completedLoads += 1
    }
}
