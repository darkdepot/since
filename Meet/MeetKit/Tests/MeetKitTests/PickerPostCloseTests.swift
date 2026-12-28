import XCTest
import AppKit
import SwiftUI
import Combine
import Darwin
@testable import MeetKit

@MainActor final class PickerPostCloseTests: XCTestCase {
    func testRealHeaderPopoverKeepsTheParentMountedAfterClose() async throws {
        guard ProcessInfo.processInfo.environment["MEET_POSTCLOSE_HEADER"] == "1" else {
            throw XCTSkip("Opt in to the actual header/popover lifecycle timeline")
        }
        _ = NSApplication.shared
        let state = HeaderTimelineState()
        let calls = PostCloseCalls()
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MEET_PICKER_ATLAS_DIRECTORY"]
            ?? "/private/tmp/I263AtlasBuild/Built Products/Meet Dev.app/Contents/Resources/EmojiAtlas")
        let suite = "test-picker-header-timeline-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let factory = HeaderTimelineFactory(calls: calls, defaults: defaults, directory: directory)
        let host = NSHostingView(rootView: HeaderTimelineRoot(state: state, factory: factory))
        let window = OffscreenTimelineWindow(contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 800),
            styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false; window.contentView = host
        window.orderFront(nil)
        defer { window.close(); defaults.removePersistentDomain(forName: suite) }
        try autoreleasepool { try paint(host) }
        try await Task.sleep(for: .seconds(20))
        let baseline = rss()
        print("HEADER_TIMELINE baseline=\(baseline) created=\(factory.models.count) calls=\(calls.events)")
        for cycle in 1...2 {
            calls.record("OPEN")
            state.presented = true
            try await Task.sleep(for: .seconds(1))
            try autoreleasepool { try paint(host) }
            print("HEADER_TIMELINE cycle=\(cycle) open=\(rss()) created=\(factory.models.count) alive=\(factory.models.filter { $0.value != nil }.count) calls=\(calls.events)")
            calls.record("CLOSE")
            state.presented = false
            try await Task.sleep(for: .seconds(5))
            let after5 = rss()
            print("HEADER_TIMELINE cycle=\(cycle) after5=\(after5) delta=\(Int64(after5)-Int64(baseline)) created=\(factory.models.count) alive=\(factory.models.filter { $0.value != nil }.count) calls=\(calls.events)")
            try await Task.sleep(for: .seconds(15))
            print("HEADER_TIMELINE cycle=\(cycle) after20=\(rss()) delta=\(Int64(rss())-Int64(baseline)) growth=\(Int64(rss())-Int64(after5)) created=\(factory.models.count) alive=\(factory.models.filter { $0.value != nil }.count) calls=\(calls.events)")
        }
        withExtendedLifetime((host, window, factory)) {}
    }

    /// Hidden windows attach real native controls and run their scheduled work,
    /// without bringing a test window in front of the user's application.
    func testMountedPickerTimelineWithNativeControls() async throws {
        guard let mode = ProcessInfo.processInfo.environment["MEET_POSTCLOSE_MODE"] else {
            throw XCTSkip("Opt in to a mounted native picker post-close timeline")
        }
        _ = NSApplication.shared
        let onScreen = mode.hasSuffix("-onscreen")
        let ordered = mode.hasSuffix("-ordered") || onScreen
        let literal = mode.contains("-literal")
        let kind = mode.replacingOccurrences(of: "-ordered", with: "").replacingOccurrences(of: "-literal", with: "")
            .replacingOccurrences(of: "-onscreen", with: "").replacingOccurrences(of: "-noanimation", with: "")
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MEET_PICKER_ATLAS_DIRECTORY"]
            ?? "/private/tmp/I263AtlasBuild/Built Products/Meet Dev.app/Contents/Resources/EmojiAtlas")
        let noteWindow = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 640),
            styleMask: [.titled], backing: .buffered, defer: true)
        noteWindow.isReleasedWhenClosed = false
        let note = NSHostingView(rootView: Text("Meeting notes").frame(width: 700, height: 640))
        noteWindow.contentView = note
        if ordered { noteWindow.orderFront(nil) }
        try autoreleasepool { try paint(note) }
        let initial = rss()
        try await Task.sleep(for: .seconds(20))
        let baseline = rss()
        print("POSTCLOSE mode=\(mode) note_initial=\(initial) baseline=\(baseline) note_visible=\(noteWindow.isVisible)")
        let suite = "test-picker-timeline-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); noteWindow.close() }
        for cycle in 1...2 {
            let calls = PostCloseCalls()
            var model: NoteIconPickerPreparation?
            var panel: MeetPopoverPanel?
            var host: NSHostingView<AnyView>?
            var subscription: AnyCancellable?
            weak var weakModel: NoteIconPickerPreparation?
            weak var weakHost: NSHostingView<AnyView>?
            weak var weakPanel: MeetPopoverPanel?
            autoreleasepool {
                if kind != "control" {
                    let value = NoteIconPickerPreparation(searchSource: { query in
                        calls.record("search \(query)")
                        let catalog = IconCatalog.shared
                        return .init(query: query, icons: catalog.searchIcons(query), emojis: catalog.searchEmojis(query),
                            iconHint: IconCatalog.defaultIconSearchHint)
                    }, emojiSource: {
                        calls.record("emoji-source")
                        return try NoteIconPickerPreparation.pickerRenderableIDs(atlasDirectory: directory) {
                            throw NSError(domain: "UnexpectedFontFallback", code: 1)
                        }
                    }, snapshotSource: { results, ids, icons, emojis in
                        calls.record("snapshot")
                        return try NoteIconPickerPreparation.snapshot(results, ids, icons, emojis)
                    })
                    model = value; weakModel = value
                    subscription = value.$state.sink { state in
                        calls.record("state icons=\(state.icons.count) emojis=\(state.emojis?.count ?? -1)")
                    }
                    let root: AnyView
                    if kind == "popover" {
                        root = AnyView(MeetPopover(padded: false) {
                            Text("Icon Picker").frame(width: 412, height: 640)
                        }.padding(56))
                    } else if kind == "field" {
                        root = AnyView(MeetSearchField(query: .constant(""), move: { _ in }, open: {}, close: {}, kind: .iconPicker)
                            .frame(width: 384, height: 40))
                    } else {
                        root = AnyView(MeetNoteIconPicker(recents: RecentIcons(defaults: defaults), preparation: value)
                            .environment(\.meetNativeControls, kind != "static"))
                    }
                    let view = NSHostingView(rootView: root)
                    host = view; weakHost = view
                    let window = MeetPopoverPanel()
                    window.setFrame(NSRect(x: -10000, y: -10000, width: 412, height: 640), display: false)
                    panel = window; weakPanel = window
                    window.contentView = view
                    view.frame.size = NSSize(width: 412, height: mode == "field" ? 40 : 640)
                    if mode.contains("-noanimation") { window.animationBehavior = .none }
                    if onScreen, let screen = NSScreen.screens.first {
                        let frame = NSRect(x: screen.visibleFrame.maxX - 524, y: screen.visibleFrame.minY, width: 524, height: 752)
                        window.setFrame(frame, display: false)
                        window.ignoresMouseEvents = true; window.alphaValue = 0.01; window.level = .floating
                    }
                    if literal, let editor = window.fieldEditor(true, for: nil) as? NSTextView {
                        editor.enabledTextCheckingTypes = 0
                        editor.isContinuousSpellCheckingEnabled = false; editor.isGrammarCheckingEnabled = false
                        editor.isAutomaticSpellingCorrectionEnabled = false; editor.isAutomaticTextReplacementEnabled = false
                        editor.isAutomaticQuoteSubstitutionEnabled = false; editor.isAutomaticDashSubstitutionEnabled = false
                        editor.isAutomaticLinkDetectionEnabled = false; editor.isAutomaticDataDetectionEnabled = false
                        editor.isAutomaticTextCompletionEnabled = false; editor.inlinePredictionType = .no
                        editor.smartInsertDeleteEnabled = false
                    }
                    if ordered {
                        noteWindow.addChildWindow(window, ordered: .above)
                        if onScreen { window.orderFrontRegardless() } else { window.makeKeyAndOrderFront(nil) }
                    }
                }
            }
            if let host { try autoreleasepool { try paint(host) } }
            try await Task.sleep(for: .seconds(1))
            if let host { try autoreleasepool { try paint(host) } }
            if let editor = panel?.firstResponder as? NSTextView {
                print("POSTCLOSE_EDITOR mode=\(mode) checking=\(editor.enabledTextCheckingTypes) spelling=\(editor.isContinuousSpellCheckingEnabled) grammar=\(editor.isGrammarCheckingEnabled) correction=\(editor.isAutomaticSpellingCorrectionEnabled) completion=\(editor.isAutomaticTextCompletionEnabled) prediction=\(editor.inlinePredictionType.rawValue)")
            }
            print("POSTCLOSE mode=\(mode) cycle=\(cycle) open=\(rss()) responder=\(panel?.firstResponder?.className ?? "none") visible=\(panel?.isVisible ?? false) unoccluded=\(panel?.occlusionState.contains(.visible) ?? false) calls=\(calls.events)")
            calls.record("CLOSE")
            autoreleasepool {
                if let panel { panel.parent?.removeChildWindow(panel) }
                panel?.close(); panel?.contentView = nil
                if let host {
                    host.rootView = AnyView(EmptyView()); host.layoutSubtreeIfNeeded()
                    host.layer?.removeAllAnimations(); host.layer?.contents = nil
                    host.wantsLayer = false; host.layer = nil
                }
                subscription?.cancel(); subscription = nil
                host = nil; panel = nil; model = nil
            }
            CATransaction.flush()
            try await Task.sleep(for: .seconds(5))
            let after5 = rss()
            print("POSTCLOSE mode=\(mode) cycle=\(cycle) after5=\(after5) delta=\(Int64(after5)-Int64(baseline)) model_nil=\(weakModel == nil) host_nil=\(weakHost == nil) panel_nil=\(weakPanel == nil) calls=\(calls.events)")
            try await Task.sleep(for: .seconds(15))
            let after20 = rss()
            print("POSTCLOSE mode=\(mode) cycle=\(cycle) after20=\(after20) delta=\(Int64(after20)-Int64(baseline)) growth=\(Int64(after20)-Int64(after5)) model_nil=\(weakModel == nil) host_nil=\(weakHost == nil) panel_nil=\(weakPanel == nil) calls=\(calls.events)")
            withExtendedLifetime((model, note, noteWindow)) {}
        }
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
}

private final class PostCloseCalls: @unchecked Sendable {
    private let lock = NSLock()
    private let start = ProcessInfo.processInfo.systemUptime
    private var values: [String] = []
    func record(_ value: String) {
        lock.lock(); defer { lock.unlock() }
        values.append(String(format: "%.3f", ProcessInfo.processInfo.systemUptime - start) + " " + value)
    }
    var events: [String] { lock.lock(); defer { lock.unlock() }; return values }
}

private final class OffscreenTimelineWindow: NSWindow {
    // Keep the real popover placement offscreen as well; it must not clamp to
    // the user's visible display while exercising the normal presenter.
    override var screen: NSScreen? { nil }
}

@MainActor private final class HeaderTimelineState: ObservableObject {
    @Published var presented = false
}

@MainActor private final class HeaderTimelineFactory {
    final class WeakModel { weak var value: NoteIconPickerPreparation?; init(_ value: NoteIconPickerPreparation) { self.value = value } }
    let calls: PostCloseCalls
    let recents: RecentIcons
    let directory: URL
    var models: [WeakModel] = []
    init(calls: PostCloseCalls, defaults: UserDefaults, directory: URL) {
        self.calls = calls; recents = RecentIcons(defaults: defaults); self.directory = directory
    }
    func make() -> NoteIconPickerPreparation {
        calls.record("model-init")
        let calls = calls, directory = directory
        let model = NoteIconPickerPreparation(searchSource: { query in
            calls.record("search \(query)")
            return .init(query: query, icons: IconCatalog.shared.searchIcons(query), emojis: IconCatalog.shared.searchEmojis(query),
                iconHint: IconCatalog.defaultIconSearchHint)
        }, emojiSource: {
            calls.record("emoji-source")
            return try NoteIconPickerPreparation.pickerRenderableIDs(atlasDirectory: directory) {
                throw NSError(domain: "UnexpectedFontFallback", code: 1)
            }
        }, snapshotSource: { results, ids, icons, emojis in
            calls.record("snapshot")
            return try NoteIconPickerPreparation.snapshot(results, ids, icons, emojis)
        })
        models.append(WeakModel(model)); return model
    }
}

@MainActor private struct HeaderTimelinePicker: View {
    let factory: HeaderTimelineFactory
    let close: () -> Void
    @StateObject private var model: NoteIconPickerPreparation
    init(factory: HeaderTimelineFactory, close: @escaping () -> Void) {
        self.factory = factory; self.close = close
        _model = StateObject(wrappedValue: factory.make())
    }
    var body: some View {
        MeetNoteIconPicker(recents: factory.recents, close: close, preparation: model)
            .onAppear { factory.calls.record("appear") }
            .onDisappear { factory.calls.record("disappear") }
    }
}

@MainActor private struct HeaderTimelineRoot: View {
    @ObservedObject var state: HeaderTimelineState
    let factory: HeaderTimelineFactory
    var body: some View {
        VStack {
            MeetNoteHeader(title: "Meeting", date: "Tuesday, Nov 17", iconPresented: $state.presented,
                iconPickerContent: AnyView(HeaderTimelinePicker(factory: factory, close: { state.presented = false })))
            Text("Meeting notes").frame(maxWidth: .infinity, maxHeight: .infinity)
        }.frame(width: 700, height: 800)
    }
}
