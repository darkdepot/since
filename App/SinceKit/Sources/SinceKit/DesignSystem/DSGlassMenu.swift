import AppKit
import Carbon
import SwiftUI

enum DSGlassMenuMetrics {
    static let noteWidth: CGFloat = 260
}

/// Shared by note actions and link actions. No checkmark column is reserved.
struct DSGlassMenuItem: Identifiable {
    let id: String
    let title: String
    let icon: DSIcon
    var iconColor: DSColor = .textSecondary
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

enum DSGlassMenuNavigation {
    static func next(from current: Int?, direction: Int, items: [DSGlassMenuItem]) -> Int? {
        guard !items.isEmpty else { return nil }
        var index = current ?? (direction > 0 ? -1 : 0)
        for _ in items.indices {
            index = (index + direction + items.count) % items.count
            if items[index].enabled { return index }
        }
        return nil
    }
}

@MainActor final class DSGlassMenuController: ObservableObject, DSPopoverKeyHandler {
    var items: [DSGlassMenuItem] = []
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
            highlighted = DSGlassMenuNavigation.next(from: highlighted, direction: event.keyCode == 125 ? 1 : -1, items: items)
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

struct DSGlassMenu: View {
    var width: CGFloat
    let items: [DSGlassMenuItem]
    var label = "Actions"
    var dismiss: () -> Void
    @StateObject private var controller = DSGlassMenuController()

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if item.separated && index > 0 {
                    Rectangle().fill(DSColor.borderSubtle.color).frame(height: DSBorder.hairline)
                        .padding(.horizontal, DSSpace.s075).padding(.vertical, DSSpace.s075)
                        .accessibilityHidden(true)
                }
                DSGlassMenuRow(item: item, highlighted: controller.highlighted == index) {
                    _ = controller.activate(at: index)
                }.onHover { inside in
                    if inside && item.enabled { controller.highlighted = index }
                    else if controller.highlighted == index { controller.highlighted = nil }
                }
            }
        }
        .padding(DSSpace.s075).frame(width: width)
        .background(DSColor.glassSheet.color, in: RoundedRectangle(cornerRadius: DSRadius.popover))
        .clipShape(RoundedRectangle(cornerRadius: DSRadius.popover))
        .overlay(RoundedRectangle(cornerRadius: DSRadius.popover)
            .strokeBorder(DSColor.borderTertiary.color, lineWidth: DSBorder.hairline))
        .compositingGroup()
        .shadow(color: DSColor.shadowPopover.color, radius: DSLayout.shadowRadius, y: DSLayout.shadowY)
        .environment(\.dsSurface, .glassSheet)
        .background(DSPopoverKeyBridge(handler: controller, onUpdate: {
            controller.items = items
            controller.dismiss = dismiss
        }).allowsHitTesting(false))
        .accessibilityElement(children: .contain).accessibilityLabel(label)
    }
}

struct DSGlassMenuRow: View {
    let item: DSGlassMenuItem
    var highlighted = false
    let action: () -> Void
    @State private var hover = false
    @Environment(\.dsPreviewState) private var preview
    var body: some View {
        Button(action: action) {
            HStack(spacing: DSSpace.s125) {
                Group {
                    if let lucide = item.lucide { DSLucideIcon(name: lucide, size: DSSize.iconSm) }
                    else { DSIconView(icon: item.icon, size: DSSize.iconSm) }
                }.foregroundStyle(item.iconColor.color)
                Text(item.title).dsText(.footnote).foregroundStyle(DSColor.textPrimary.color)
                Spacer(minLength: DSSpace.s125)
                if let shortcut = item.shortcut {
                    Text(shortcut).dsText(.caption).foregroundStyle((item.enabled ? DSColor.textTertiary : .textDisabled).color)
                }
                if item.submenu {
                    DSLucideIcon(name: "chevron-right", size: DSSize.iconSm).foregroundStyle(DSColor.textTertiary.color)
                }
            }.padding(.horizontal, DSSpace.s125).frame(height: DSSize.controlMd)
                .background((item.selected ? DSColor.accentTint : item.enabled && (highlighted || hover || preview == .hover) ? .bgActive : .glassSheet).color,
                            in: RoundedRectangle(cornerRadius: DSRadius.card))
                .contentShape(RoundedRectangle(cornerRadius: DSRadius.card))
                .opacity(item.enabled ? 1 : DSMotion.disabledOpacity)
        }.buttonStyle(.plain).disabled(!item.enabled).dsHover($hover)
            .accessibilityLabel(item.title).accessibilityValue(item.shortcut ?? "")
            .accessibilityHint(item.enabled ? "" : item.reason ?? "")
            .accessibilityAddTraits(item.selected ? .isSelected : [])
            // A disabled control takes no tooltip of its own; the wrapper stays hoverable.
            .overlay { if !item.enabled, let reason = item.reason { Color.clear.contentShape(Rectangle()).help(reason) } }
    }
}

extension View {
    func dsGlassMenu(isPresented: Binding<Bool>, width: CGFloat, items: [DSGlassMenuItem],
                       label: String = "Actions", alignment: HorizontalAlignment = .trailing,
                       gap: CGFloat = DSSpace.s050, dismissalTrigger: NSView? = nil) -> some View {
        dsPopover(isPresented: isPresented, alignment: alignment, gap: gap, dismissalTrigger: dismissalTrigger) {
            DSGlassMenu(width: width, items: items, label: label, dismiss: { isPresented.wrappedValue = false })
        }
    }
}
