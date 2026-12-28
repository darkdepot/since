import AppKit
import SwiftUI

/// A shared trigger can present locally or use a bar-wide anchor (note actions).
struct MeetMenuButton: View {
    var title = "Sample action"
    var label: String = "Meeting actions"
    var copyTranscript: TranscriptCopy? = nil
    var rename: (() -> Void)? = nil
    var size: MeetButtonSize = .md
    var presentation: Binding<Bool>? = nil
    var triggerView: NSView? = nil
    let action: () -> Void
    @State private var localOpen = false
    private var open: Binding<Bool> { presentation ?? $localOpen }

    var body: some View {
        let button = MeetButton(variant: .ghost, size: size, icon: .actionMore, active: open.wrappedValue) {
            open.wrappedValue.toggle()
        }.accessibilityLabel(label)
            .background { if let triggerView { MeetMenuTriggerAnchor(view: triggerView).allowsHitTesting(false) } }
        if presentation != nil { button }
        else {
            button.meetGlassMenu(isPresented: open, width: MeetGlassMenuMetrics.noteWidth, items: actions.items, label: label)
        }
    }
    private var actions: MeetActionsMenu {
        copyTranscript.map { MeetActionsMenu(copyTranscript: $0, rename: rename) } ?? MeetActionsMenu(title: title, action: action)
    }
}

private struct MeetMenuTriggerAnchor: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

@MainActor final class MeetActionsMenu: NSObject {
    let menu = NSMenu()
    private let action: () -> Void
    private var rename: (() -> Void)?
    /// The SwiftUI menu consumes these descriptors. NSMenu remains a command adapter
    /// for existing callers; the application never opens its native presentation.
    var items: [MeetGlassMenuItem] {
        menu.items.enumerated().map { index, item in
            MeetGlassMenuItem(id: item.title, title: item.title, icon: item.action == #selector(performRename) ? .pencil : .copy,
                shortcut: item.keyEquivalent.isEmpty ? nil : (item.keyEquivalentModifierMask.contains(.shift) ? "⇧⌘" : "⌘") + item.keyEquivalent.uppercased(),
                key: item.keyEquivalent.first.map { KeyEquivalent($0) },
                modifiers: item.keyEquivalentModifierMask.contains(.shift) ? [.command, .shift] : .command,
                enabled: item.isEnabled, action: { [self] in menu.performActionForItem(at: index) })
        }
    }
    init(title: String, action: @escaping () -> Void) {
        self.action = action
        super.init()
        let item = NSMenuItem(title: title, action: #selector(performAction), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }
    convenience init(copyTranscript: TranscriptCopy, rename: (() -> Void)? = nil, write: @escaping @MainActor (String) -> Void = { TranscriptCopy.writeToPasteboard($0) }) {
        self.init(title: "Copy transcript") { copyTranscript.perform(write: write) }
        menu.autoenablesItems = false
        let item = menu.items[0]
        item.keyEquivalent = "c"
        item.keyEquivalentModifierMask = [.command, .shift]
        item.isEnabled = copyTranscript.isAvailable
        item.image = MeetIcon.bundle.image(forResource: MeetIcon.copy.rawValue)?.copy() as? NSImage
        item.image?.isTemplate = true
        if let rename {
            self.rename = rename
            let item = NSMenuItem(title: "Rename", action: #selector(performRename), keyEquivalent: "r")
            item.target = self; item.keyEquivalentModifierMask = [.command]
            item.image = MeetIcon.bundle.image(forResource: MeetIcon.pencil.rawValue)?.copy() as? NSImage
            item.image?.isTemplate = true
            menu.insertItem(item, at: 0)
        }
    }
    @objc func performRename() { rename?() }
    @objc func performAction() { action() }
}
