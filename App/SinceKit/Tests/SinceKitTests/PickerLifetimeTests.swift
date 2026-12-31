import XCTest
import SwiftUI
import AppKit
import Darwin
@testable import MeetKit

@MainActor final class PickerLifetimeTests: XCTestCase {
    private final class Owner {
        var presented = true
    }
    private struct PayloadView: View {
        let owner: Owner
        var body: some View { Text(owner.presented ? "Open" : "Closed") }
    }

    func testCloseReleasesStoredContentAndBindingEvenIfThePresenterIsRetained() {
        let presenter = MeetPopoverPresenter()
        let anchor = NSView()
        weak var owner: Owner?
        autoreleasepool {
            let value = Owner(); owner = value
            presenter.update(anchor: anchor, isPresented: Binding(get: { value.presented }, set: { value.presented = $0 }),
                content: AnyView(PayloadView(owner: value)))
        }
        XCTAssertNotNil(owner)
        presenter.close(); presenter.close()
        XCTAssertNil(owner, "A retained anchor's presenter must release the closed content and Binding captures")
    }

    func testAnUnpresentedUpdateDoesNotKeepThePickerPreparationAlive() throws {
        let presenter = MeetPopoverPresenter()
        let anchor = NSView()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "test-picker-closed-" + UUID().uuidString))
        weak var preparation: NoteIconPickerPreparation?
        autoreleasepool {
            let value = NoteIconPickerPreparation(); preparation = value
            presenter.update(anchor: anchor, isPresented: .constant(false), content: AnyView(
                MeetNoteIconPicker(recents: RecentIcons(defaults: defaults), preparation: value)))
        }
        XCTAssertNil(preparation, "Closed popovers must not keep an unused picker's prepared catalog/search state")
    }

    func testClosedPopoverDoesNotConstructItsContentAndOpenPopoverStillDoes() {
        var builds = 0
        func content() -> Text { builds += 1; return Text("Popover") }
        _ = Text("Anchor").meetPopover(isPresented: .constant(false)) { content() }
        XCTAssertEqual(builds, 0)
        _ = Text("Anchor").meetPopover(isPresented: .constant(true)) { content() }
        XCTAssertEqual(builds, 1)
    }

    /// Run each mode in a fresh process. Headless RSS is a diagnostic, not a GUI memory proof.
    func testHeadlessMemoryBreakdown() async throws {
        guard let mode = ProcessInfo.processInfo.environment["MEET_PICKER_MEMORY_MODE"] else {
            throw XCTSkip("Opt in to a single fresh-process picker memory probe")
        }
        let scenario = mode.replacingOccurrences(of: "-reset", with: "").replacingOccurrences(of: "note-", with: "")
        let atlasDirectory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MEET_PICKER_ATLAS_DIRECTORY"] ?? "/private/tmp/I263AtlasBuild/Built Products/Meet Dev.app/Contents/Resources/EmojiAtlas")
        // This optional comparison keeps a hosted note present before opening
        // the picker. It never opens/warms the picker before its baseline.
        var note: NSHostingView<AnyView>?
        if mode.hasPrefix("note-") {
            note = try autoreleasepool { try paint(AnyView(Text("Meeting notes").frame(width: 700, height: 640)),
                size: NSSize(width: 700, height: 640), reset: false) }
            CATransaction.flush()
        }
        let before = resident(), footprintBefore = footprint()
        print("PICKER_MEMORY mode=\(mode) baseline_rss=\(before) footprint=\(footprintBefore)")
        for cycle in 1...2 {
            weak var weakHost: NSHostingView<AnyView>?
            weak var weakPreparation: NoteIconPickerPreparation?
            let images = NSHashTable<NSImage>.weakObjects()
            if scenario == "baked-metadata" {
                let directory = atlasDirectory
                let ids = try NoteIconPickerPreparation.pickerRenderableIDs(atlasDirectory: directory) {
                    throw NSError(domain: "UnexpectedCoreTextFallback", code: 1)
                }
                XCTAssertFalse(ids.isEmpty)
            } else if scenario == "native-icons" {
                try autoreleasepool {
                    let controller = IconPickerCollectionController()
                    let scroll = controller.makeScrollView()
                    let icons = IconCatalog.shared.icons
                    controller.updateIcons(sections: [.init(id: "all", title: "Icons", items: icons)], revision: UUID(),
                        currentIcon: nil, color: .purple, activate: { _ in })
                    let items = (0..<14).map { _ in IconPickerCollectionItem() }
                    let context = try bitmap(width: 56, height: 56)
                    context.cgContext.scaleBy(x: 2, y: 2)
                    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
                    defer { NSGraphicsContext.restoreGraphicsState() }
                    for index in icons.indices {
                        let item = items[index % items.count]
                        item.prepareForReuse(); controller.configure(item, at: IndexPath(item: index, section: 0))
                        item.cell.draw(item.cell.bounds)
                    }
                    weak var glyph = items.last?.cell.iconGlyph
                    controller.close(); scroll.documentView = nil
                    print("NATIVE_ICONS cache_after_close=\(controller.iconCache.count) glyph_nil=\(glyph == nil) emoji_atlas_nil=\(controller.cache.atlas == nil)")
                }
            } else if scenario == "catalog" {
                print("CATALOG icons=\(IconCatalog.shared.icons.count) emojis=\(IconCatalog.shared.emojis.count) valid=\(IconCatalog.shared.validEmojis.count)")
            } else if ["preparation", "emoji-preparation", "search"].contains(scenario) {
                var preparation: NoteIconPickerPreparation? = NoteIconPickerPreparation()
                weakPreparation = preparation
                if scenario == "emoji-preparation" { await preparation?.prepareEmojis() }
                if scenario == "search" {
                    for query in ["fire", "огонь", "meeting", "zzqx", "квитанция", "", "receipt", "елка", "card", ""] {
                        await preparation?.updateQuery(query)
                    }
                }
                print("PICKER_MEMORY mode=\(mode) prepared_rss=\(resident())")
                preparation?.cancel(); preparation = nil
            } else if scenario == "named" || scenario == "named-no-cache" {
                try autoreleasepool {
                    let context = try bitmap(width: 32, height: 32)
                    context.cgContext.scaleBy(x: 2, y: 2)
                    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
                    defer { NSGraphicsContext.restoreGraphicsState() }
                    for icon in IconCatalog.shared.icons {
                        try autoreleasepool {
                            let image = try XCTUnwrap(MeetIcon.bundle.image(forResource: NSImage.Name(icon.assetName)))
                            images.add(image)
                            if scenario == "named-no-cache" { image.cacheMode = .never }
                            image.draw(in: NSRect(x: 0, y: 0, width: 16, height: 16))
                        }
                    }
                }
            } else if scenario == "plain" {
                try autoreleasepool { weakHost = try paint(AnyView(Text("Icon Picker").frame(width: 412, height: 640)), size: NSSize(width: 412, height: 640)) }
            } else {
                let defaults = try XCTUnwrap(UserDefaults(suiteName: "test-picker-memory-" + UUID().uuidString))
                var preparation: NoteIconPickerPreparation?
                if scenario == "picker-baked" {
                    let directory = atlasDirectory
                    preparation = NoteIconPickerPreparation(emojiSource: {
                        try NoteIconPickerPreparation.pickerRenderableIDs(atlasDirectory: directory) {
                            throw NSError(domain: "UnexpectedCoreTextFallback", code: 1)
                        }
                    })
                } else {
                    preparation = (scenario == "picker-no-emojis" || scenario == "empty")
                        ? NoteIconPickerPreparation(emojiSource: { [] }) : NoteIconPickerPreparation()
                }
                weakPreparation = preparation
                if scenario == "picker" || scenario == "picker-baked" { await preparation?.prepareEmojis() }
                if scenario == "picker-baked" { XCTAssertGreaterThan(preparation?.state.renderableEmojiIDs?.count ?? 0, 0) }
                if scenario == "empty" { await preparation?.updateQuery("zzqx") }
                try autoreleasepool {
                    let root = AnyView(MeetNoteIconPicker(recents: RecentIcons(defaults: defaults), query: scenario == "empty" ? "zzqx" : "",
                        preparation: preparation).environment(\.meetNativeControls, false))
                    weakHost = try paint(root, size: NSSize(width: 412, height: 640))
                }
                preparation?.cancel(); preparation = nil
            }
            CATransaction.flush()
            print("PICKER_MEMORY mode=\(mode) cycle=\(cycle) drained_rss=\(resident()) footprint=\(footprint()) host_nil=\(weakHost == nil) preparation_nil=\(weakPreparation == nil) named_images_alive=\(images.allObjects.count)")
            try await Task.sleep(for: .seconds(5))
            print("PICKER_MEMORY mode=\(mode) cycle=\(cycle) after5_rss=\(resident()) footprint=\(footprint()) delta=\(Int64(resident()) - Int64(before)) host_nil=\(weakHost == nil) preparation_nil=\(weakPreparation == nil) named_images_alive=\(images.allObjects.count)")
            try await Task.sleep(for: .seconds(15))
            print("PICKER_MEMORY mode=\(mode) cycle=\(cycle) after20_rss=\(resident()) footprint=\(footprint()) delta=\(Int64(resident()) - Int64(before)) host_nil=\(weakHost == nil) preparation_nil=\(weakPreparation == nil) named_images_alive=\(images.allObjects.count)")
        }
        withExtendedLifetime(note) {}
    }

    /// The caller only keeps a weak reference after this returns.
    private func paint(_ view: AnyView, size: NSSize, reset: Bool = true) throws -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        if reset && ProcessInfo.processInfo.environment["MEET_PICKER_MEMORY_MODE"]?.hasSuffix("-reset") == true {
            host.rootView = AnyView(EmptyView()); host.layoutSubtreeIfNeeded()
        }
        return host
    }

    private func bitmap(width: Int, height: Int) throws -> NSGraphicsContext {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: width * 4, bitsPerPixel: 32))
        return try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
    }

    private func resident() -> UInt64 {
        var info = mach_task_basic_info(); var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { p in p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }}
        return status == KERN_SUCCESS ? info.resident_size : 0
    }
    private func footprint() -> UInt64 {
        var info = task_vm_info_data_t(); var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { p in p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }}
        return status == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
