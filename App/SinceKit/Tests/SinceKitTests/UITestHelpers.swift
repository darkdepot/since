import AppKit
import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import MeetKit

/// Shared UI test helpers deduplicated across People, Companies, and dialog keyboard tests.
@MainActor enum MeetUITestHelpers {
    static func signedInModel() async throws -> MeetModel {
        let source = ImportSource([[]])
        let model = MeetModel(
            source: source,
            database: try MeetDatabase(url: nil),
            preferences: MemoryFeedPreferences(PeoplePreview.now.addingTimeInterval(-86_400 * 30)),
            timeZone: .gmt,
            now: { PeoplePreview.now }
        )
        await source.setAuth(.notSignedIn)
        await model.start()
        await model.connect()
        return model
    }

    static func renderedText<V: View>(_ view: V) throws -> String {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view.environment(\.meetNativeControls, false)).render { size, render in
            var bounds = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
            context.beginPDFPage(nil)
            render(context)
            context.endPDFPage()
            context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data)?.string)
    }

    static func capture<V: View>(
        _ view: V,
        name: String,
        width: CGFloat = 1440,
        height: CGFloat,
        checkContent: Bool = true,
        renderDirEnv: String,
        defaultDirName: String
    ) throws {
        MeetTextRendering.configure()
        for scheme in [ColorScheme.light, .dark] {
            let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
            let root = view
                .environment(\.meetNativeControls, false)
                .environment(\.colorScheme, scheme)
                .frame(width: width, height: height)
                .background(MeetColor.bgSidebar.color)
            let host = NSHostingView(rootView: root)
            host.appearance = appearance
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds), name)
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertEqual(bitmap.pixelsWide, Int(width))
            XCTAssertEqual(bitmap.pixelsHigh, Int(height))
            if checkContent {
                let background = MeetColor.nsColor(hex: scheme == .dark ? "#121213" : "#f9f9fa")
                var content = 0
                for y in stride(from: 60, to: bitmap.pixelsHigh - 40, by: 3) {
                    for x in stride(from: 400, to: bitmap.pixelsWide - 40, by: 3) {
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        if abs(color.redComponent - background.redComponent)
                            + abs(color.greenComponent - background.greenComponent)
                            + abs(color.blueComponent - background.blueComponent) > 0.1 {
                            content += 1
                        }
                    }
                }
                XCTAssertGreaterThan(content, 200, "Blank main content: \(name) \(scheme)")
            }
            if ProcessInfo.processInfo.environment["MEET_CAPTURE_SCREENSHOTS"] == "1" {
                let directory = ProcessInfo.processInfo.environment[renderDirEnv].map { URL(fileURLWithPath: $0) }
                    ?? FileManager.default.temporaryDirectory.appendingPathComponent(defaultDirName)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: directory.appendingPathComponent(name + (scheme == .dark ? "-dark.png" : "-light.png")))
            }
        }
    }

    static func mount<V: View>(_ view: V, width: CGFloat = 840, height: CGFloat = 80) -> (NSWindow, NSHostingView<AnyView>) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(view.environment(\.meetNativeControls, true)))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    static func makeWindow<V: View>(rootView: V, width: CGFloat = 760, height: CGFloat = 520) -> (NSWindow, NSHostingView<V>) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: -7600, y: -7600, width: width, height: height),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: rootView)
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        drain()
        return (window, host)
    }

    static func tearDownWindow(_ window: NSWindow) {
        window.contentView = nil
        window.orderOut(nil)
        drain(0.02)
    }

    static func drain(_ duration: TimeInterval = 0.08) {
        RunLoop.main.run(until: Date().addingTimeInterval(duration))
    }

    static func settle(_ host: NSView) async {
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Drives layout until `ready` holds or `timeout` elapses, avoiding fixed-duration sleeps.
    @discardableResult
    static func settle(
        _ host: NSView,
        timeout: Duration = .seconds(5),
        until ready: () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while true {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            if ready() { return true }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    static func findSubview<T: NSView>(of type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        if let match = view as? T { return match }
        for subview in view.subviews {
            if let match = findSubview(of: type, in: subview) { return match }
        }
        return nil
    }

    static func accessible(_ object: Any, _ match: (any NSAccessibilityProtocol) -> Bool) -> (any NSAccessibilityProtocol)? {
        guard let item = object as? any NSAccessibilityProtocol else { return nil }
        if match(item) { return item }
        for child in item.accessibilityChildren() ?? [] {
            if let found = accessible(child, match) { return found }
        }
        return nil
    }

    /// Traverses both AppKit views and SwiftUI `AccessibilityNode` elements (which implement
    /// NSAccessibility selectors dynamically without conforming to `NSAccessibilityProtocol`).
    static func accessibleElement(_ object: Any, _ match: (AnyObject) -> Bool) -> AnyObject? {
        let item = object as AnyObject
        if match(item) { return item }
        for child in item.accessibilityChildren?() ?? [] {
            if let found = accessibleElement(child, match) { return found }
        }
        return nil
    }

    static func accessibleLabels(_ object: Any) -> [String] {
        guard let item = object as? any NSAccessibilityProtocol else { return [] }
        var labels: [String] = []
        if let label = item.accessibilityLabel(), !label.isEmpty { labels.append(label) }
        for child in item.accessibilityChildren() ?? [] { labels.append(contentsOf: accessibleLabels(child)) }
        return labels
    }

    static func viewTreeDump(_ root: Any) -> String {
        var lines: [String] = []
        dump(root, to: &lines)
        return lines.joined(separator: "\n")
    }

    private static func dump(_ value: Any, to lines: inout [String]) {
        let typeName = String(describing: type(of: value))
        lines.append("\(typeName): \(String(describing: value))")
        for child in Mirror(reflecting: value).children {
            dump(child.value, to: &lines)
        }
    }

    static func descendants<T>(of value: Any, as type: T.Type) -> [T] {
        var result: [T] = []
        if let match = value as? T { result.append(match) }
        for child in Mirror(reflecting: value).children {
            result.append(contentsOf: descendants(of: child.value, as: type))
        }
        return result
    }

    static func makeOfflineFaviconStore(
        caching hosts: [String],
        directory: URL,
        onUnexpectedNetwork: @escaping @Sendable (URL) -> Void = { url in
            XCTFail("Unexpected network favicon request in UI test: \(url)")
        }
    ) async throws -> FaviconStore {
        let transport = FailingFaviconTransport(onRequest: onUnexpectedNetwork)
        let store = FaviconStore(transport: transport, directory: directory)
        let png = try makeSinglePixelPNG()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let now = Date()
        for host in Set(hosts.map(FaviconAddress.host)).filter({ !$0.isEmpty }) {
            let file = await store.file(for: host)
            try png.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        }
        return store
    }

    private static func makeSinglePixelPNG() throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}

struct FailingFaviconTransport: FaviconTransport {
    let onRequest: @Sendable (URL) -> Void
    func get(_ url: URL, body: FaviconBody, timeout: TimeInterval) async throws -> FaviconResponse {
        onRequest(url)
        throw URLError(.notConnectedToInternet)
    }
}
