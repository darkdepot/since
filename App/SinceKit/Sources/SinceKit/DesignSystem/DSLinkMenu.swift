import AppKit
import SwiftUI

enum NoteLinkOpening {
    @MainActor @discardableResult static func open(_ link: NoteLink, using open: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }) -> Bool {
        guard let url = URL(string: link.url) else { return false }
        return open(url)
    }
}

@MainActor struct DSLinkMenu {
    let items: [DSGlassMenuItem]

    init(link: NoteLink, write: @escaping @MainActor (String) -> Void = { TranscriptCopy.writeToPasteboard($0) },
         edit: @escaping () -> Void, delete: @escaping () -> Void) {
        items = [
            DSGlassMenuItem(id: "copy-link", title: "Copy link", icon: .link, action: { write(link.url) }),
            DSGlassMenuItem(id: "edit-link", title: "Edit", icon: .pencil, action: edit),
            DSGlassMenuItem(id: "delete-link", title: "Delete", icon: .trash2, action: delete)
        ]
    }
}

struct DSLinkMenuButton: View {
    let link: NoteLink
    @Binding var open: Bool
    var focusChanged: (Bool) -> Void
    var edit: () -> Void
    var delete: () -> Void
    @FocusState private var focused: Bool
    @Environment(\.dsNativeControls) private var nativeControls

    var body: some View {
        Button { open.toggle() } label: {
            DSIconView(icon: .actionMore, size: DSSize.iconSm).rotationEffect(.degrees(90))
                .foregroundStyle(DSColor.textSecondary.color)
                .frame(width: DSNoteLinkMetrics.actionSize, height: DSNoteLinkMetrics.actionSize)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).focused($focused).focusEffectDisabled().dsFocus(focused)
            .onChange(of: focused, initial: true) { _, value in focusChanged(value) }
            .accessibilityLabel("Link actions for " + link.displayTitle)
            .background {
                if nativeControls {
                    Color.clear.dsGlassMenu(isPresented: $open, width: DSNoteLinkMetrics.menuWidth,
                        items: DSLinkMenu(link: link, edit: edit, delete: delete).items, label: "Link actions")
                }
            }
    }
}
