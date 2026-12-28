import AppKit
import SwiftUI
import XCTest
@testable import MeetKit

/// Guards against calling `withAnimation` inside `.onAppear`: an explicit animation
/// transaction in `onAppear` captures the initial panel/view layout pass and animates
/// frames from origin zero instead of only animating opacity, scale, or offset.
final class OnAppearAnimationGuardTests: XCTestCase {
    struct Violation: Equatable, CustomStringConvertible {
        let typeName: String?
        let file: String
        let line: Int
        var description: String {
            if let typeName { return "\(typeName) (\(file):\(line))" }
            return "\(file):\(line)"
        }
    }

    private var sourcesRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/MeetKit")
    }

    func testNoWithAnimationInsideOnAppearInMeetKitSources() throws {
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: sourcesRoot, includingPropertiesForKeys: nil))
        var swiftFiles: [URL] = []
        for case let file as URL in enumerator where file.pathExtension == "swift" {
            swiftFiles.append(file)
        }
        swiftFiles.sort { $0.path < $1.path }
        XCTAssertGreaterThan(swiftFiles.count, 0, "Guard must scan MeetKit Swift sources")

        var totalOnAppearCalls = 0
        var violations: [Violation] = []
        for file in swiftFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            let result = Self.scan(source: source, file: file.lastPathComponent)
            totalOnAppearCalls += result.onAppearCount
            violations.append(contentsOf: result.violations)
        }

        XCTAssertGreaterThan(totalOnAppearCalls, 0, "Guard must inspect real onAppear modifiers in MeetKit")
        XCTAssertTrue(
            violations.isEmpty,
            "Found withAnimation inside onAppear (use scoped .animation(_:body:) instead): "
                + violations.map(\.description).joined(separator: ", ")
        )
    }

    func testGuardDetectsWithAnimationInsideOnAppearAndIgnoresSafePatterns() {
        let sample = """
        struct SamplePopIn: ViewModifier {
            func body(content: Content) -> some View {
                content
                    .onAppear { withAnimation(MeetMotion.popIn) { shown = true } }
            }
        }
        struct SampleCaughtUp: ViewModifier {
            func body(content: Content) -> some View {
                content
                    .onAppear {
                        if play {
                            withAnimation(MeetMotion.caughtUp) {
                                shown = true
                            }
                        }
                    }
            }
        }
        struct SamplePerform: ViewModifier {
            func body(content: Content) -> some View {
                content
                    .onAppear(perform: { withAnimation { shown = true } })
            }
        }
        struct SampleSafe: ViewModifier {
            // .onAppear { withAnimation(MeetMotion.popIn) { shown = true } }
            /* .onAppear { withAnimation { shown = true } } */
            let note = ".onAppear { withAnimation { shown = true } }"
            func body(content: Content) -> some View {
                content
                    .animation(MeetMotion.popIn) { $0.opacity(shown ? 1 : 0) }
                    .onAppear {
                        let label = "withAnimation { \\("}") }"
                        _ = label
                        shown = true
                    }
                    .onHover { inside in
                        if !inside { withAnimation(MeetMotion.hoverOut) { hovering = false } }
                    }
            }
        }
        """

        let result = Self.scan(source: sample, file: "Sample.swift")
        XCTAssertEqual(result.onAppearCount, 4)
        XCTAssertEqual(result.violations.map(\.typeName), ["SamplePopIn", "SampleCaughtUp", "SamplePerform"])
    }

    @MainActor
    func testArrivalModifiersPreserveScopedMotionAndRenderContracts() throws {
        let marker = Color.red.frame(width: 24, height: 24)

        // ImageRenderer runs onAppear and captures the settled view state for each modifier.
        XCTAssertGreaterThan(try renderAlphaSum(marker.meetArrive().environment(\.meetPreviewState, .normal)), 0)
        XCTAssertGreaterThan(try renderAlphaSum(marker.meetArrive()), 0)
        XCTAssertGreaterThan(try renderAlphaSum(marker.meetCaughtUp(false)), 0)
        XCTAssertGreaterThan(try renderAlphaSum(marker.meetCaughtUp(true)), 0)
        XCTAssertGreaterThan(try renderAlphaSum(marker.modifier(MeetPopIn(anchor: .topLeading))), 0)

        // Motion constants and scoped animation contracts remain intact.
        XCTAssertEqual(MeetMotion.popScale, 0.97)
        XCTAssertEqual(MeetMotion.arriveOffset, -4)
        XCTAssertEqual(MeetMotion.caughtUpRise, 6)
        XCTAssertEqual(MeetMotion.popOut, 0.1)

        let design = sourcesRoot.appendingPathComponent("DesignSystem")
        let popover = try String(contentsOf: design.appendingPathComponent("MeetPopoverPresentation.swift"), encoding: .utf8)
        XCTAssertTrue(popover.contains(".animation(MeetMotion.popIn) { $0"))
        XCTAssertTrue(popover.contains(".scaleEffect(shown || reduceMotion ? 1 : MeetMotion.popScale, anchor: anchor)"))
        XCTAssertTrue(popover.contains("context.duration = MeetMotion.popOut"))

        let interaction = try String(contentsOf: design.appendingPathComponent("Interaction.swift"), encoding: .utf8)
        XCTAssertTrue(interaction.contains(".animation(MeetMotion.arrive) { $0"))
        XCTAssertTrue(interaction.contains("let visible = shown || preview != nil"))
        XCTAssertTrue(interaction.contains(".offset(y: visible || reduceMotion ? 0 : MeetMotion.arriveOffset)"))
        XCTAssertTrue(interaction.contains(".animation(play ? MeetMotion.caughtUp : nil) { $0"))
        XCTAssertTrue(interaction.contains("let visible = shown || !play"))
        XCTAssertTrue(interaction.contains(".offset(y: visible || reduceMotion ? 0 : MeetMotion.caughtUpRise)"))
    }

    @MainActor
    func testMeetCaughtUpStaysVisibleWhenPlayTurnsOnAfterAppear() throws {
        struct ProbeView: View {
            let driver: CaughtUpDriver
            var body: some View {
                Color.red.frame(width: 40, height: 40)
                    .meetCaughtUp(driver.play)
                    .frame(width: 80, height: 80)
                    .background(Color.white)
            }
        }

        let driver = CaughtUpDriver()
        let (window, host) = mountLiveWindow(ProbeView(driver: driver), size: NSSize(width: 80, height: 80))
        defer { window.orderOut(nil); window.contentView = nil }

        pumpLiveWindow(window, host, for: 0.05)
        let before = try redPixelCount(in: host)
        XCTAssertGreaterThan(before, 1000, "Content must be visible when play starts false")

        driver.play = true
        pumpLiveWindow(window, host, for: 0.45)
        let after = try redPixelCount(in: host)
        XCTAssertEqual(after, before, "MeetCaughtUp must keep content visible when play turns true after appear")
    }

    @MainActor
    func testAlreadyEmptyInboxShowsCaughtUpOnFirstFrame() throws {
        let spaces = SpacesPreview.model(store: SpacesPreview.emptyInboxStore(), people: SpacesPreview.peopleModel())
        spaces.showInbox()
        let size = NSSize(width: 960, height: 640)
        let (window, host) = mountLiveWindow(
            InboxScreen(spaces: spaces).frame(width: size.width, height: size.height).background(MeetColor.bgMain.color),
            size: size
        )
        defer { window.orderOut(nil); window.contentView = nil }

        // First frame without waiting for the 0.3 s caught-up animation.
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()

        let paneRect = CGRect(x: MeetSpacesMetrics.inboxList + 20, y: MeetSize.topBar + 20,
                              width: size.width - MeetSpacesMetrics.inboxList - 40,
                              height: size.height - MeetSize.topBar - 40)
        let firstFrame = try nonBackgroundBounds(in: host, region: paneRect)
        XCTAssertGreaterThan(firstFrame.count, 80, "Already-empty Inbox must show caught-up content on the first frame")
    }

    @MainActor
    func testClearingLastInboxItemShowsCaughtUpAtEmptyInboxPosition() throws {
        let size = NSSize(width: 960, height: 640)
        let paneRect = CGRect(x: MeetSpacesMetrics.inboxList + 20, y: MeetSize.topBar + 20,
                              width: size.width - MeetSpacesMetrics.inboxList - 40,
                              height: size.height - MeetSize.topBar - 40)

        // Reference: visiting an already-empty Inbox.
        let referenceSpaces = SpacesPreview.model(store: SpacesPreview.emptyInboxStore(), people: SpacesPreview.peopleModel())
        referenceSpaces.showInbox()
        let (refWindow, refHost) = mountLiveWindow(
            InboxScreen(spaces: referenceSpaces).frame(width: size.width, height: size.height).background(MeetColor.bgMain.color),
            size: size
        )
        pumpLiveWindow(refWindow, refHost, for: 0.1)
        let reference = try nonBackgroundBounds(in: refHost, region: paneRect)
        refWindow.orderOut(nil); refWindow.contentView = nil
        XCTAssertGreaterThan(reference.count, 80, "Reference already-empty Inbox must render visible caught-up content")

        // 1. Moving the last meeting to a space.
        try assertClearedInboxMatchesReference(size: size, paneRect: paneRect, reference: reference, label: "move meeting") {
            let store = SpacesPreview.emptyInboxStore()
            try store.assign(nil, card: SpacesPreview.cabinCall)
            let spaces = SpacesPreview.model(store: store, people: SpacesPreview.peopleModel())
            spaces.showInbox()
            XCTAssertEqual(spaces.inboxCount, 1)
            return (spaces, {
                spaces.move(card: SpacesPreview.cabinCall, to: SpacesPreview.personal)
                XCTAssertEqual(spaces.inboxCount, 0)
            })
        }

        // 2. Accepting the last triage promise.
        try assertClearedInboxMatchesReference(size: size, paneRect: paneRect, reference: reference, label: "accept promise") {
            let triagePromise = try XCTUnwrap(SpacesPreview.promises.first { $0.id == SpacesPreview.domainPromise })
            let store = SpacesPreview.emptyInboxStore()
            store.replacePromises([triagePromise])
            let promisesStore = InMemoryPromisesStore(promises: [Promise(record: triagePromise.promise)])
            let promises = PromisesModel(store: promisesStore, timeZone: .gmt, now: { SpacesPreview.now })
            let spaces = SpacesPreview.model(store: store, people: SpacesPreview.peopleModel())
            spaces.promises = promises
            spaces.showInbox()
            XCTAssertEqual(spaces.inboxCount, 1)
            return (spaces, {
                spaces.accept(promise: triagePromise.id)
                XCTAssertEqual(promises.store.promise(id: triagePromise.id)?.status.id, PromiseStatus.todo.id)
                store.replacePromises([])
                XCTAssertEqual(spaces.inboxCount, 0)
            })
        }

        // 3. Declining the last triage promise.
        try assertClearedInboxMatchesReference(size: size, paneRect: paneRect, reference: reference, label: "decline promise") {
            let triagePromise = try XCTUnwrap(SpacesPreview.promises.first { $0.id == SpacesPreview.domainPromise })
            let store = SpacesPreview.emptyInboxStore()
            store.replacePromises([triagePromise])
            let promisesStore = InMemoryPromisesStore(promises: [Promise(record: triagePromise.promise)])
            let promises = PromisesModel(store: promisesStore, timeZone: .gmt, now: { SpacesPreview.now })
            let spaces = SpacesPreview.model(store: store, people: SpacesPreview.peopleModel())
            spaces.promises = promises
            spaces.showInbox()
            XCTAssertEqual(spaces.inboxCount, 1)
            return (spaces, {
                spaces.decline(promise: triagePromise.id)
                XCTAssertEqual(promises.store.promise(id: triagePromise.id)?.status.id, PromiseStatus.canceled.id)
                store.replacePromises([])
                XCTAssertEqual(spaces.inboxCount, 0)
            })
        }
    }

    @MainActor
    private func assertClearedInboxMatchesReference(
        size: NSSize,
        paneRect: CGRect,
        reference: (count: Int, bounds: CGRect),
        label: String,
        setup: () throws -> (SpacesModel, () -> Void),
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let (spaces, clearLast) = try setup()
        let (window, host) = mountLiveWindow(
            InboxScreen(spaces: spaces).frame(width: size.width, height: size.height).background(MeetColor.bgMain.color),
            size: size
        )
        defer { window.orderOut(nil); window.contentView = nil }

        pumpLiveWindow(window, host, for: 0.1)
        clearLast()
        pumpLiveWindow(window, host, for: 0.5)

        let settled = try nonBackgroundBounds(in: host, region: paneRect)
        XCTAssertGreaterThan(settled.count, reference.count / 2, "Caught-up content must be visible after \(label)", file: file, line: line)
        XCTAssertEqual(settled.bounds.minX, reference.bounds.minX, accuracy: 2, "minX after \(label)", file: file, line: line)
        XCTAssertEqual(settled.bounds.maxX, reference.bounds.maxX, accuracy: 2, "maxX after \(label)", file: file, line: line)
        XCTAssertEqual(settled.bounds.minY, reference.bounds.minY, accuracy: 2, "minY after \(label)", file: file, line: line)
        XCTAssertEqual(settled.bounds.maxY, reference.bounds.maxY, accuracy: 2, "maxY after \(label)", file: file, line: line)
    }

    @MainActor
    private func mountLiveWindow<V: View>(_ view: V, size: NSSize) -> (NSWindow, NSHostingView<AnyView>) {
        MeetTextRendering.configure()
        _ = NSApplication.shared
        let root = AnyView(view.environment(\.meetNativeControls, false).environment(\.colorScheme, .light))
        let host = NSHostingView(rootView: root)
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.orderFront(nil)
        return (window, host)
    }

    @MainActor
    private func pumpLiveWindow(_ window: NSWindow, _ host: NSView, for duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        repeat {
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        } while Date() < deadline
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    @MainActor
    private func redPixelCount(in host: NSView) throws -> Int {
        let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        var count = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.redComponent > 0.7 && color.greenComponent < 0.3 && color.blueComponent < 0.3 {
                    count += 1
                }
            }
        }
        return count
    }

    @MainActor
    private func nonBackgroundBounds(in host: NSView, region: CGRect) throws -> (count: Int, bounds: CGRect) {
        let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let background = MeetColor.nsColor(hex: "#f9f9fa")
        let minX = max(0, Int(region.minX.rounded(.down)))
        let maxX = min(bitmap.pixelsWide, Int(region.maxX.rounded(.up)))
        let minY = max(0, Int(region.minY.rounded(.down)))
        let maxY = min(bitmap.pixelsHigh, Int(region.maxY.rounded(.up)))
        var count = 0
        var left = Int.max, right = Int.min, top = Int.max, bottom = Int.min
        for y in minY..<maxY {
            for x in minX..<maxX {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let diff = abs(color.redComponent - background.redComponent)
                    + abs(color.greenComponent - background.greenComponent)
                    + abs(color.blueComponent - background.blueComponent)
                if diff > 0.08 {
                    count += 1
                    left = min(left, x); right = max(right, x)
                    top = min(top, y); bottom = max(bottom, y)
                }
            }
        }
        let bounds = count > 0 ? CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1) : .zero
        return (count, bounds)
    }

    @MainActor
    private func renderAlphaSum<V: View>(_ view: V) throws -> Int {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let cgImage = try XCTUnwrap(renderer.cgImage)
        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        var visiblePixels = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                if let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0.01 {
                    visiblePixels += 1
                }
            }
        }
        return visiblePixels
    }

    // MARK: - Swift source scanner

    private enum TokenKind: Equatable {
        case identifier(String)
        case dot, openBrace, closeBrace, openParen, closeParen, semicolon, equals, other
    }

    private struct Token {
        let kind: TokenKind
        let line: Int
    }

    private static let typeKeywords: Set<String> = ["struct", "class", "enum", "actor", "extension"]
    private static let memberKeywords: Set<String> = ["func", "var", "let", "init", "case", "typealias", "associatedtype"]

    static func scan(source: String, file: String) -> (onAppearCount: Int, violations: [Violation]) {
        let tokens = tokenize(source)
        var braceDepth = 0
        var typeStack: [(name: String, depth: Int)] = []
        var pendingType: (name: String, ownerDepth: Int)?
        var onAppearCount = 0
        var violations: [Violation] = []

        var i = 0
        while i < tokens.count {
            let token = tokens[i]
            switch token.kind {
            case .identifier(let word):
                let prevKind = i > 0 ? tokens[i - 1].kind : nil
                if typeKeywords.contains(word), prevKind != .dot, i + 1 < tokens.count,
                   case .identifier(let name) = tokens[i + 1].kind {
                    pendingType = (name: name, ownerDepth: braceDepth)
                } else if memberKeywords.contains(word), let pending = pendingType, braceDepth == pending.ownerDepth {
                    pendingType = nil
                }
                i += 1

            case .openBrace:
                braceDepth += 1
                if let pending = pendingType, braceDepth == pending.ownerDepth + 1 {
                    typeStack.append((name: pending.name, depth: braceDepth))
                    pendingType = nil
                }
                i += 1

            case .closeBrace:
                if let last = typeStack.last, braceDepth == last.depth {
                    typeStack.removeLast()
                }
                if let pending = pendingType, braceDepth <= pending.ownerDepth {
                    pendingType = nil
                }
                braceDepth = max(0, braceDepth - 1)
                i += 1

            case .semicolon, .equals:
                if let pending = pendingType, braceDepth == pending.ownerDepth {
                    pendingType = nil
                }
                i += 1

            case .dot:
                if i + 1 < tokens.count, case .identifier("onAppear") = tokens[i + 1].kind {
                    onAppearCount += 1
                    let enclosingType = typeStack.last?.name
                    var cursor = i + 2
                    if cursor < tokens.count, tokens[cursor].kind == .openParen {
                        let endParen = matchingClose(in: tokens, from: cursor, open: .openParen, close: .closeParen)
                        for idx in (cursor + 1)..<endParen {
                            if case .identifier("withAnimation") = tokens[idx].kind {
                                violations.append(Violation(typeName: enclosingType, file: file, line: tokens[idx].line))
                            }
                        }
                        cursor = min(endParen + 1, tokens.count)
                    }
                    if cursor < tokens.count, tokens[cursor].kind == .openBrace {
                        let endBrace = matchingClose(in: tokens, from: cursor, open: .openBrace, close: .closeBrace)
                        for idx in (cursor + 1)..<endBrace {
                            if case .identifier("withAnimation") = tokens[idx].kind {
                                violations.append(Violation(typeName: enclosingType, file: file, line: tokens[idx].line))
                            }
                        }
                    }
                    i += 2
                } else {
                    i += 1
                }

            default:
                i += 1
            }
        }

        return (onAppearCount, violations)
    }

    private static func matchingClose(in tokens: [Token], from start: Int, open: TokenKind, close: TokenKind) -> Int {
        var depth = 0
        var idx = start
        while idx < tokens.count {
            if tokens[idx].kind == open { depth += 1 }
            else if tokens[idx].kind == close {
                depth -= 1
                if depth == 0 { return idx }
            }
            idx += 1
        }
        return tokens.count
    }

    private static func tokenize(_ source: String) -> [Token] {
        let chars = Array(source)
        var tokens: [Token] = []
        var i = 0
        var line = 1

        func skipString(hashes: Int) {
            let multiline = i + 2 < chars.count && chars[i] == "\"" && chars[i + 1] == "\"" && chars[i + 2] == "\""
            i += multiline ? 3 : 1
            while i < chars.count {
                if chars[i] == "\n" { line += 1; i += 1; continue }
                if chars[i] == "\\" {
                    let afterHashes = i + 1 + hashes
                    let hashesMatch = (0..<hashes).allSatisfy { i + 1 + $0 < chars.count && chars[i + 1 + $0] == "#" }
                    if hashesMatch && afterHashes < chars.count {
                        if chars[afterHashes] == "(" {
                            i = afterHashes + 1
                            var parenDepth = 1
                            while i < chars.count && parenDepth > 0 {
                                if chars[i] == "\n" { line += 1; i += 1 }
                                else if chars[i] == "(" { parenDepth += 1; i += 1 }
                                else if chars[i] == ")" { parenDepth -= 1; i += 1 }
                                else if chars[i] == "\"" { skipString(hashes: 0) }
                                else if chars[i] == "#" {
                                    var nestedHashes = 0
                                    while i + nestedHashes < chars.count && chars[i + nestedHashes] == "#" { nestedHashes += 1 }
                                    if i + nestedHashes < chars.count && chars[i + nestedHashes] == "\"" {
                                        i += nestedHashes
                                        skipString(hashes: nestedHashes)
                                    } else {
                                        i += 1
                                    }
                                } else {
                                    i += 1
                                }
                            }
                            continue
                        }
                        if chars[afterHashes] == "\n" { line += 1 }
                        i = afterHashes + 1
                        continue
                    }
                }
                if multiline {
                    if i + 2 < chars.count && chars[i] == "\"" && chars[i + 1] == "\"" && chars[i + 2] == "\"" {
                        let after = i + 3
                        if (0..<hashes).allSatisfy({ after + $0 < chars.count && chars[after + $0] == "#" }) {
                            i = after + hashes
                            return
                        }
                    }
                } else if chars[i] == "\"" {
                    let after = i + 1
                    if (0..<hashes).allSatisfy({ after + $0 < chars.count && chars[after + $0] == "#" }) {
                        i = after + hashes
                        return
                    }
                }
                i += 1
            }
        }

        while i < chars.count {
            let c = chars[i]
            if c == "\n" { line += 1; i += 1; continue }
            if c.isWhitespace { i += 1; continue }
            // Line comment
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "/" {
                i += 2
                while i < chars.count && chars[i] != "\n" { i += 1 }
                continue
            }
            // Nested block comment
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                i += 2
                var depth = 1
                while i < chars.count && depth > 0 {
                    if chars[i] == "\n" { line += 1; i += 1 }
                    else if chars[i] == "/" && i + 1 < chars.count && chars[i + 1] == "*" { depth += 1; i += 2 }
                    else if chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "/" { depth -= 1; i += 2 }
                    else { i += 1 }
                }
                continue
            }
            // Raw string #"..."#
            if c == "#" {
                var hashes = 0
                while i + hashes < chars.count && chars[i + hashes] == "#" { hashes += 1 }
                if i + hashes < chars.count && chars[i + hashes] == "\"" {
                    i += hashes
                    skipString(hashes: hashes)
                    tokens.append(Token(kind: .other, line: line))
                    continue
                }
            }
            // String literal
            if c == "\"" {
                skipString(hashes: 0)
                tokens.append(Token(kind: .other, line: line))
                continue
            }
            // Identifier (including backticked)
            if c.isLetter || c == "_" {
                let start = i
                while i < chars.count && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_") { i += 1 }
                tokens.append(Token(kind: .identifier(String(chars[start..<i])), line: line))
                continue
            }
            switch c {
            case ".": tokens.append(Token(kind: .dot, line: line))
            case "{": tokens.append(Token(kind: .openBrace, line: line))
            case "}": tokens.append(Token(kind: .closeBrace, line: line))
            case "(": tokens.append(Token(kind: .openParen, line: line))
            case ")": tokens.append(Token(kind: .closeParen, line: line))
            case ";": tokens.append(Token(kind: .semicolon, line: line))
            case "=": tokens.append(Token(kind: .equals, line: line))
            default: tokens.append(Token(kind: .other, line: line))
            }
            i += 1
        }
        return tokens
    }
}

@MainActor @Observable
private final class CaughtUpDriver {
    var play = false
}
