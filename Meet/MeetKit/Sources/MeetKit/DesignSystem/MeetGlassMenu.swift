import AppKit
import Carbon
import SwiftUI

enum MeetGlassMenuMetrics {
    static let noteWidth: CGFloat = 260
}

/// Shared by note actions and link actions. No checkmark column is reserved.
struct MeetGlassMenuItem: Identifiable {
    let id: String
    let title: String
    let icon: MeetIcon
    var iconColor: MeetColor = .textSecondary
    var shortcut: String? = nil
    var key: KeyEquivalent? = nil
    var modifiers: SwiftUI.EventModifiers = .command
    var enabled = true
    var selected = false
    /// A Lucide glyph instead of `icon` (Undo split `undo-2`, Restore trimmed `rotate-ccw`).
    var lucide: String? = nil
    /// A hairline above the row starts a new group (screen 10).
    var separated = false
    /// Why a disabled row is unavailable, shown on hover instead of a line under it (O1).
    var reason: String? = nil
    /// A trailing chevron: the row opens another menu (screen 01, «Change speaker ›»).
    var submenu = false
    let action: () -> Void

    func perform() { if enabled { action() } }
}

enum MeetGlassMenuNavigation {
    static func next(from current: Int?, direction: Int, items: [MeetGlassMenuItem]) -> Int? {
        guard !items.isEmpty else { return nil }
        var index = current ?? (direction > 0 ? -1 : 0)
        for _ in items.indices {
            index = (index + direction + items.count) % items.count
            if items[index].enabled { return index }
        }
        return nil
    }
}

@MainActor final class MeetGlassMenuController: ObservableObject, MeetPopoverKeyHandler {
    var items: [MeetGlassMenuItem] = []
    var dismiss: () -> Void = {}
    @Published var highlighted: Int? = nil

    func activate(at index: Int) -> Bool {
        guard items.indices.contains(index), items[index].enabled else { return false }
        let item = items[index]
        dismiss()
        item.perform()
        return true
    }

    func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard !flags.isEmpty else { return false }
        guard let character = (Self.asciiCharacter(for: event) ?? event.charactersIgnoringModifiers)?.lowercased() else { return false }
        guard let index = items.firstIndex(where: { item in
            guard item.enabled, let key = item.key else { return false }
            var expected: NSEvent.ModifierFlags = []
            if item.modifiers.contains(.command) { expected.insert(.command) }
            if item.modifiers.contains(.shift) { expected.insert(.shift) }
            if item.modifiers.contains(.option) { expected.insert(.option) }
            if item.modifiers.contains(.control) { expected.insert(.control) }
            return flags == expected && character == String(key.character).lowercased()
        }) else { return false }
        return activate(at: index)
    }

    static func asciiCharacter(for event: NSEvent) -> String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        return withExtendedLifetime(data) {
            guard let bytes = CFDataGetBytePtr(data) else { return nil }
            let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
            var deadKeyState: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 4)
            // Match the unmodified shortcut character; modifier equality is checked separately.
            let status = UCKeyTranslate(layout, event.keyCode, UInt16(kUCKeyActionDown), 0,
                UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeyState,
                characters.count, &length, &characters)
            guard status == noErr, length > 0 else { return nil }
            return String(decoding: characters.prefix(length), as: UTF16.self)
        }
    }

    /// Called by the panel before responder dispatch; tests need no key window.
    func handleKeyDown(_ event: NSEvent) -> Bool {
        if performKeyEquivalent(with: event) { return true }
        guard event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty else { return false }
        switch event.keyCode {
        case 125, 126:
            highlighted = MeetGlassMenuNavigation.next(from: highlighted, direction: event.keyCode == 125 ? 1 : -1, items: items)
            return true
        case 36, 76, 49:
            return highlighted.map { activate(at: $0) } ?? false
        case 53:
            dismiss()
            return true
        default: return false
        }
    }
}

struct MeetGlassMenu: View {
    var width: CGFloat
    let items: [MeetGlassMenuItem]
    var label = "Actions"
    var dismiss: () -> Void
    @StateObject private var controller = MeetGlassMenuController()

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if item.separated && index > 0 {
                    Rectangle().fill(MeetColor.borderSubtle.color).frame(height: MeetBorder.hairline)
                        .padding(.horizontal, MeetSpace.s075).padding(.vertical, MeetSpace.s075)
                        .accessibilityHidden(true)
                }
                MeetGlassMenuRow(item: item, highlighted: controller.highlighted == index) {
                    _ = controller.activate(at: index)
                }.onHover { inside in
                    if inside && item.enabled { controller.highlighted = index }
                    else if controller.highlighted == index { controller.highlighted = nil }
                }
            }
        }
        .padding(MeetSpace.s075).frame(width: width)
        .background(MeetColor.glassSheet.color, in: RoundedRectangle(cornerRadius: MeetRadius.popover))
        .clipShape(RoundedRectangle(cornerRadius: MeetRadius.popover))
        .overlay(RoundedRectangle(cornerRadius: MeetRadius.popover)
            .strokeBorder(MeetColor.borderTertiary.color, lineWidth: MeetBorder.hairline))
        .compositingGroup()
        .shadow(color: MeetColor.shadowPopover.color, radius: MeetLayout.shadowRadius, y: MeetLayout.shadowY)
        .environment(\.meetSurface, .glassSheet)
        .background(MeetPopoverKeyBridge(handler: controller, onUpdate: {
            controller.items = items
            controller.dismiss = dismiss
        }).allowsHitTesting(false))
        .accessibilityElement(children: .contain).accessibilityLabel(label)
    }
}

struct MeetGlassMenuRow: View {
    let item: MeetGlassMenuItem
    var highlighted = false
    let action: () -> Void
    @State private var hover = false
    @Environment(\.meetPreviewState) private var preview
    var body: some View {
        Button(action: action) {
            HStack(spacing: MeetSpace.s125) {
                Group {
                    if let lucide = item.lucide { MeetLucideIcon(name: lucide, size: MeetSize.iconSm) }
                    else { MeetIconView(icon: item.icon, size: MeetSize.iconSm) }
                }.foregroundStyle(item.iconColor.color)
                Text(item.title).meetText(.footnote).foregroundStyle(MeetColor.textPrimary.color)
                Spacer(minLength: MeetSpace.s125)
                if let shortcut = item.shortcut {
                    Text(shortcut).meetText(.caption).foregroundStyle((item.enabled ? MeetColor.textTertiary : .textDisabled).color)
                }
                if item.submenu {
                    MeetLucideIcon(name: "chevron-right", size: MeetSize.iconSm).foregroundStyle(MeetColor.textTertiary.color)
                }
            }.padding(.horizontal, MeetSpace.s125).frame(height: MeetSize.controlMd)
                .background((item.selected ? MeetColor.accentTint : item.enabled && (highlighted || hover || preview == .hover) ? .bgActive : .glassSheet).color,
                            in: RoundedRectangle(cornerRadius: MeetRadius.card))
                .contentShape(RoundedRectangle(cornerRadius: MeetRadius.card))
                .opacity(item.enabled ? 1 : MeetMotion.disabledOpacity)
        }.buttonStyle(.plain).disabled(!item.enabled).meetHover($hover)
            .accessibilityLabel(item.title).accessibilityValue(item.shortcut ?? "")
            .accessibilityHint(item.enabled ? "" : item.reason ?? "")
            .accessibilityAddTraits(item.selected ? .isSelected : [])
            // A disabled control takes no tooltip of its own; the wrapper stays hoverable.
            .overlay { if !item.enabled, let reason = item.reason { Color.clear.contentShape(Rectangle()).help(reason) } }
    }
}

extension View {
    func meetGlassMenu(isPresented: Binding<Bool>, width: CGFloat, items: [MeetGlassMenuItem],
                       label: String = "Actions", alignment: HorizontalAlignment = .trailing,
                       gap: CGFloat = MeetSpace.s050, dismissalTrigger: NSView? = nil) -> some View {
        meetPopover(isPresented: isPresented, alignment: alignment, gap: gap, dismissalTrigger: dismissalTrigger) {
            MeetGlassMenu(width: width, items: items, label: label, dismiss: { isPresented.wrappedValue = false })
        }
    }
}
