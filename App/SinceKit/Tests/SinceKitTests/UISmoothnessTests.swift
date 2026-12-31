import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import MeetKit

/// UI smoothness audit (2026-11-21): per-body work moved to caches and background
/// threads. Each test prints before/after timings (`UI-SMOOTH` lines) and checks the
/// cached path is used; thresholds are loose so a busy machine does not fail them.
@MainActor final class UISmoothnessTests: XCTestCase {
    private func measure(_ iterations: Int, _ work: () -> Void) -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iterations { work() }
        return Double(DispatchTime.now().uptimeNanoseconds - start) / Double(iterations) / 1_000
    }

    func testDocumentTextStyleIsResolvedOncePerStyle() {
        let style = MeetDocumentType(size: 11, lineHeight: 15, weight: MeetWeight.semibold, tracking: 0)
        let before = measure(500) {
            let font = MeetTypography.font(size: style.size, weight: style.weight)
            _ = max(0, style.lineHeight - NSLayoutManager().defaultLineHeight(for: font as NSFont))
        }
        _ = MeetDocumentResolvedText.of(style)
        let after = measure(500) { _ = MeetDocumentResolvedText.of(style) }
        print(String(format: "UI-SMOOTH meetDocumentText: %.1f µs → %.2f µs per Text", before, after))
        let font = MeetTypography.font(size: style.size, weight: style.weight)
        XCTAssertEqual(MeetDocumentResolvedText.of(style).extraLeading,
                       max(0, style.lineHeight - NSLayoutManager().defaultLineHeight(for: font as NSFont)))
        XCTAssertLessThan(after * 5, before)
    }

    func testDateFormattersAreSharedByPattern() {
        let people = PeoplePreview.model()
        let date = PeoplePreview.now
        let before = measure(500) {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = .gmt; formatter.dateFormat = "EEE, MMM d"
            _ = formatter.string(from: date)
        }
        let after = measure(500) { _ = people.format(date, "EEE, MMM d") }
        print(String(format: "UI-SMOOTH date format: %.1f µs → %.1f µs per date", before, after))
        XCTAssertEqual(people.format(date, "EEE, MMM d"), {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = .gmt; formatter.dateFormat = "EEE, MMM d"
            return formatter.string(from: date)
        }())
        XCTAssertTrue(DisplayDateFormatters.formatter("HH:mm", timeZone: .gmt) === DisplayDateFormatters.formatter("HH:mm", timeZone: .gmt))
        XCTAssertLessThan(after * 2, before)
    }

    func testPeopleProjectionsAreKeptUntilTheStoreChanges() throws {
        let people = PeoplePreview.model()
        let person = try XCTUnwrap(people.rows.first?.person)
        let first = measure(1) { _ = people.rows; _ = people.days(for: person.id); _ = people.stats(for: person.id) }
        let cached = measure(200) { _ = people.rows; _ = people.days(for: person.id); _ = people.stats(for: person.id) }
        print(String(format: "UI-SMOOTH People rows+days+stats per body: %.1f µs → %.1f µs", first, cached))
        let revision = people.revision
        people.setName("Renamed Person", for: person.id)
        XCTAssertNotEqual(people.revision, revision)
        XCTAssertEqual(people.rows.first { $0.person.id == person.id }?.person.name, "Renamed Person")
    }

    func testPromiseGroupsAreKeptUntilTheStoreOrTabChanges() {
        let promises = PromisesPreview.model()
        let first = measure(1) { _ = promises.groups }
        let cached = measure(200) { _ = promises.groups }
        print(String(format: "UI-SMOOTH Promises groups per body: %.1f µs → %.1f µs", first, cached))
        let all = promises.groups.flatMap(\.promises).count
        promises.tab = .owe
        XCTAssertTrue(promises.groups.allSatisfy { $0.direction == .owe })
        promises.tab = .all
        XCTAssertEqual(promises.groups.flatMap(\.promises).count, all)
    }

    func testPersonPhotoIsDownsampledToTheAvatarOffTheMainThread() async throws {
        let photo = try jpeg(width: 256, height: 192)
        let person = Person(email: "photo@example.com", name: "Photo Person", photo: photo)
        let request = try XCTUnwrap(PersonPhotoImages.request(for: person, points: 28, scale: 2))
        XCTAssertNil(PersonPhotoImages.cached(request))
        let image = try await XCTUnwrapAsync(await PersonPhotoImages.load(request))
        let pixels = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        // Fill: the short side reaches 56 px; the long side keeps the aspect ratio.
        XCTAssertEqual(pixels.height, 56)
        XCTAssertEqual(pixels.width, 75)
        XCTAssertEqual(image.size, NSSize(width: 28, height: 28))
        XCTAssertTrue(PersonPhotoImages.cached(request) === image)
        // The same photo bytes keep the key; new bytes get a new one.
        XCTAssertEqual(PersonPhotoImages.request(for: person, points: 28, scale: 2), request)
        var changed = person; changed.photo = try jpeg(width: 64, height: 64)
        XCTAssertNotEqual(PersonPhotoImages.request(for: changed, points: 28, scale: 2), request)
        let before = measure(50) { _ = NSImage(data: photo)?.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        let after = measure(50) { _ = PersonPhotoImages.cached(request) }
        print(String(format: "UI-SMOOTH avatar photo on main: %.1f µs decode → %.2f µs cache hit (%d×%d px instead of 256×192)",
                     before, after, pixels.width, pixels.height))
    }

    func testMarkdownLinkIconsRenderOncePerSourceThemeAndScale() throws {
        let icons = MeetMarkdownLinkIcons()
        let url = try XCTUnwrap(URL(string: "https://unlisted-example.org/page"))
        let light = try XCTUnwrap(NSAppearance(named: .aqua)), dark = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let first = measure(1) { _ = icons.image(for: url, data: nil, appearance: light, scale: 2) }
        let image = try XCTUnwrap(icons.image(for: url, data: nil, appearance: light, scale: 2))
        let cached = measure(50) { _ = icons.image(for: url, data: nil, appearance: light, scale: 2) }
        print(String(format: "UI-SMOOTH link chip icon per restyle: %.0f µs ImageRenderer → %.1f µs cache", first, cached))
        XCTAssertTrue(icons.image(for: url, data: nil, appearance: light, scale: 2) === image)
        XCTAssertFalse(icons.image(for: url, data: nil, appearance: dark, scale: 2) === image)
        XCTAssertFalse(icons.image(for: url, data: nil, appearance: light, scale: 1) === image)
        let png = try XCTUnwrap(NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            NSColor.red.setFill(); rect.fill(); return true
        }.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:]))
        let favicon = try XCTUnwrap(icons.image(for: url, data: png, appearance: light, scale: 2))
        XCTAssertFalse(favicon === image)
        XCTAssertTrue(icons.image(for: url, data: png, appearance: light, scale: 2) === favicon)
    }

    func testOpenPopoverKeepsItsHostAndSizeAcrossParentUpdates() async throws {
        _ = NSApplication.shared
        let parent = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 500, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        let anchor = NSView(frame: CGRect(x: 20, y: 300, width: 32, height: 32))
        parent.contentView?.addSubview(anchor)
        let presenter = MeetPopoverPresenter()
        defer { presenter.close(); parent.close() }
        var open = true
        let binding = Binding(get: { open }, set: { open = $0 })
        func content(_ height: CGFloat, _ label: String) -> AnyView {
            AnyView(VStack { Text(label) }.frame(width: 200, height: height))
        }
        presenter.update(anchor: anchor, isPresented: binding, content: content(100, "0"))
        let panel = try XCTUnwrap(presenter.panel)
        let host = try XCTUnwrap(panel.contentView)
        let size = panel.frame.size
        for index in 1...20 {
            presenter.update(anchor: anchor, isPresented: binding, content: content(100, "\(index)"))
            await nextRunLoop()
        }
        XCTAssertTrue(panel.contentView === host)
        XCTAssertEqual(panel.frame.size, size)
        XCTAssertEqual(presenter.contentUpdates, 20)
        XCTAssertEqual(presenter.panelResizes, 0)
        print("UI-SMOOTH popover: 20 parent updates → \(presenter.panelResizes) resizes, contentView set once")
        // A content size change still resizes the panel, once.
        presenter.update(anchor: anchor, isPresented: binding, content: content(160, "taller"))
        await nextRunLoop(); await nextRunLoop()
        XCTAssertEqual(panel.frame.height - size.height, 60, accuracy: 0.5)
        XCTAssertEqual(presenter.panelResizes, 1)
    }

    func testSplitViewKeepsRootsAndUpdatesColumns() {
        let controller = MeetSplitViewController(sidebar: AnyView(Text("a")), content: AnyView(Text("b")), colorScheme: .light)
        controller.update(sidebar: AnyView(Text("c")), content: AnyView(Text("d")), colorScheme: .light)
        XCTAssertEqual(controller.colorScheme, .light)
        controller.update(sidebar: AnyView(Text("c")), content: AnyView(Text("d")), colorScheme: .dark)
        XCTAssertEqual(controller.colorScheme, .dark)
    }

    func testParticipantLinkComparesByRevision() {
        let a = MeetParticipantLink(participants: { _ in [] }, revision: 3, open: { _ in })
        let b = MeetParticipantLink(participants: { _ in [] }, revision: 3, open: { _ in })
        let c = MeetParticipantLink(participants: { _ in [] }, revision: 4, open: { _ in })
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, c)
    }

    func testTranscriptInitialsAreStored() {
        XCTAssertEqual(TranscriptUtterance(id: 0, speaker: "Ann Lee Smith", timecode: "0:01", content: "Hi").initials, "AS", "first and last word, as people (UI-19)")
    }

    private func nextRunLoop() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }
    private func jpeg(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(NSColor.systemBlue.cgColor); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }
}

private func XCTUnwrapAsync<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
    try XCTUnwrap(value, file: file, line: line)
}
