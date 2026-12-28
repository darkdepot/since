import XCTest
import AppKit
import SwiftUI
import Darwin
@testable import MeetKit

@MainActor final class PickerScrollRenderTests: XCTestCase {
    /// A/B the existing content shadow against the backing-shape pattern that
    /// MeetMainPanel already uses. The grid/controller/glyph source are identical.
    func testMountedCollectionScrollCPUAndPostCloseRSS() async throws {
        guard let variant = ProcessInfo.processInfo.environment["MEET_PICKER_SCROLL_RENDER"] else {
            throw XCTSkip("Opt in to the mounted scroll/render comparison")
        }
        _ = NSApplication.shared
        let displayOnly = variant.hasSuffix("-display")
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MEET_PICKER_ATLAS_DIRECTORY"]
            ?? "/private/tmp/I263AtlasBuild/Built Products/Meet Dev.app/Contents/Resources/EmojiAtlas")
        let note = NSHostingView(rootView: Text("Meeting notes").frame(width: 700, height: 640))
        note.frame.size = NSSize(width: 700, height: 640)
        try autoreleasepool { try paint(note) }
        try await Task.sleep(for: .seconds(20))
        let baseline = rss()
        print("SCROLL_RENDER variant=\(variant) baseline=\(baseline)")
        let ids = try XCTUnwrap(EmojiAtlasManifest.renderableIDs(directory: directory))
        let snapshot = try NoteIconPickerPreparation.snapshot(.init(query: "", icons: [], emojis: IconCatalog.shared.emojis,
            iconHint: ""), ids, [], [])
        let sections = try XCTUnwrap(snapshot.emojiSections)
        for cycle in 1...2 {
            var host: NSHostingView<AnyView>?
            var window: NSWindow?
            var scroll: NSScrollView?
            var controller: IconPickerCollectionController? = IconPickerCollectionController(cache:
                EmojiGlyphCache(atlasSource: { try? EmojiAtlas(directory: directory) },
                    fallback: { _ in XCTFail("An atlas is required for this comparison"); return PreparedEmojiGlyph("") }))
            weak var weakCollection: IconPickerCollection?
            weak var weakAtlas: EmojiAtlas?
            try autoreleasepool {
                let value = try XCTUnwrap(controller)
                let grid = ScrollRenderGrid(controller: value, sections: sections).frame(width: 412, height: 508)
                let root: AnyView
                if variant.hasPrefix("content") || variant.hasPrefix("product") {
                    root = AnyView(MeetPopover(padded: false) { grid }.padding(56))
                } else {
                    root = AnyView(grid
                        .clipShape(RoundedRectangle(cornerRadius: MeetRadius.popover))
                        .background {
                            RoundedRectangle(cornerRadius: MeetRadius.popover).fill(MeetColor.glassSheet.color)
                                .shadow(color: MeetColor.shadowPopover.color, radius: MeetLayout.shadowRadius, y: MeetLayout.shadowY)
                        }
                        .overlay(RoundedRectangle(cornerRadius: MeetRadius.popover)
                            .strokeBorder(MeetColor.borderTertiary.color, lineWidth: MeetBorder.hairline))
                        .padding(56))
                }
                let view = NSHostingView(rootView: root)
                let panel = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 524, height: 620),
                    styleMask: [.borderless], backing: .buffered, defer: true)
                panel.isReleasedWhenClosed = false
                panel.contentView = view; view.frame.size = NSSize(width: 524, height: 620)
                window = panel; host = view
                if displayOnly, let screen = NSScreen.screens.first {
                    panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.maxX - 524, y: screen.visibleFrame.minY))
                    panel.ignoresMouseEvents = true; panel.alphaValue = 0.01; panel.level = .floating
                    panel.orderFrontRegardless()
                } else { panel.orderFront(nil) }
                try paint(view)
            }
            try await Task.sleep(for: .seconds(1))
            try autoreleasepool {
                if let host { try paint(host); scroll = findScroll(host) }
                weakCollection = controller?.collection; weakAtlas = controller?.cache.atlas
                XCTAssertNotNil(scroll)
            }
            let maximum = max(0, (controller?.collection.collectionViewLayout?.collectionViewContentSize.height ?? 0)
                - (scroll?.contentSize.height ?? 0))
            XCTAssertGreaterThan(maximum, 1000, "The comparison must scroll a real, complete document")
            let cpuBefore = cpu(), started = ProcessInfo.processInfo.systemUptime
            var position: CGFloat = 0, direction: CGFloat = 1
            for _ in 0..<240 {
                position += direction * max(20, maximum / 100)
                if position > maximum { position = max(0, 2 * maximum - position); direction = -1 }
                if position < 0 { position = -position; direction = 1 }
                try autoreleasepool {
                    if let scroll, let host {
                        scroll.contentView.scroll(to: NSPoint(x: 0, y: position))
                        scroll.reflectScrolledClipView(scroll.contentView)
                        controller?.collection.needsLayout = true
                        controller?.collection.layoutSubtreeIfNeeded()
                        if displayOnly {
                            for case let item as IconPickerCollectionItem in controller?.collection.visibleItems() ?? [] {
                                if item.cell.needsDisplay {
                                    if item.cell.wantsUpdateLayer { item.cell.updateLayer(); item.cell.needsDisplay = false }
                                    else { item.cell.displayIfNeeded() }
                                }
                            }
                            window?.displayIfNeeded(); CATransaction.flush()
                        } else { try paint(host) }
                    }
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - started, usedCPU = cpu() - cpuBefore
            let prepared = controller?.cache.preparationCount ?? 0
            XCTAssertGreaterThanOrEqual(prepared, sections.reduce(0) { $0 + $1.items.count }, "Every group must be visited")
            print("SCROLL_RENDER variant=\(variant) cycle=\(cycle) wall=\(elapsed) cpu=\(usedCPU) avgCPU=\(100 * usedCPU / elapsed) prepared=\(prepared) maximum=\(maximum) open_rss=\(rss()) unoccluded=\(window?.occlusionState.contains(.visible) ?? false)")
            autoreleasepool {
                window?.close(); window?.contentView = nil
                if let host {
                    host.rootView = AnyView(EmptyView()); host.layoutSubtreeIfNeeded()
                    host.layer?.contents = nil; host.wantsLayer = false; host.layer = nil
                }
                controller?.close(); controller = nil; scroll = nil; window = nil; host = nil
            }
            CATransaction.flush()
            try await Task.sleep(for: .seconds(5))
            let after5 = rss()
            print("SCROLL_RENDER variant=\(variant) cycle=\(cycle) after5=\(after5) delta=\(Int64(after5)-Int64(baseline)) collection_nil=\(weakCollection == nil) atlas_nil=\(weakAtlas == nil)")
            try await Task.sleep(for: .seconds(15))
            print("SCROLL_RENDER variant=\(variant) cycle=\(cycle) after20=\(rss()) delta=\(Int64(rss())-Int64(baseline)) growth=\(Int64(rss())-Int64(after5)) collection_nil=\(weakCollection == nil) atlas_nil=\(weakAtlas == nil)")
        }
        withExtendedLifetime(note) {}
    }

    private func findScroll(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.documentView is IconPickerCollection { return scroll }
        return view.subviews.lazy.compactMap(findScroll).first
    }
    private func paint(_ view: NSView) throws {
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
    }
    private func rss() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { p in p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }}
        return status == KERN_SUCCESS ? info.resident_size : 0
    }
    private func cpu() -> Double {
        var info = rusage(); getrusage(RUSAGE_SELF, &info)
        return Double(info.ru_utime.tv_sec + info.ru_stime.tv_sec) + Double(info.ru_utime.tv_usec + info.ru_stime.tv_usec) / 1_000_000
    }
}

@MainActor private struct ScrollRenderGrid: NSViewRepresentable {
    let controller: IconPickerCollectionController
    let sections: [IconPickerSection<CatalogEmoji>]
    private let revision = UUID()
    func makeNSView(context: Context) -> NSScrollView { controller.makeScrollView() }
    func updateNSView(_ view: NSScrollView, context: Context) {
        controller.update(sections: sections, revision: revision, currentIcon: nil, activate: { _ in })
    }
    static func dismantleNSView(_ view: NSScrollView, coordinator: ()) {
        (view.documentView as? IconPickerCollection)?.dataSource.flatMap { $0 as? IconPickerCollectionController }?.close()
        view.documentView = nil
    }
}
