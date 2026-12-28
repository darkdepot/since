import AppKit
import SwiftUI

enum NoteLinkOpening {
    @MainActor @discardableResult static func open(_ link: NoteLink, using open: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }) -> Bool {
        guard let url = URL(string: link.url) else { return false }
        return open(url)
    }
}

@MainActor struct MeetLinkMenu {
    let items: [MeetGlassMenuItem]

    init(link: NoteLink, write: @escaping @MainActor (String) -> Void = { TranscriptCopy.writeToPasteboard($0) },
         edit: @escaping () -> Void, delete: @escaping () -> Void) {
        items = [
            MeetGlassMenuItem(id: "copy-link", title: "Copy link", icon: .link, action: { write(link.url) }),
            MeetGlassMenuItem(id: "edit-link", title: "Edit", icon: .pencil, action: edit),
            MeetGlassMenuItem(id: "delete-link", title: "Delete", icon: .trash2, action: delete)
        ]
    }
}

struct MeetLinkMenuButton: View {
    let link: NoteLink
    @Binding var open: Bool
    var focusChanged: (Bool) -> Void
    var edit: () -> Void
    var delete: () -> Void
    @FocusState private var focused: Bool
    @Environment(\.meetNativeControls) private var nativeControls

    var body: some View {
        Button { open.toggle() } label: {
            MeetIconView(icon: .actionMore, size: MeetSize.iconSm).rotationEffect(.degrees(90))
                .foregroundStyle(MeetColor.textSecondary.color)
                .frame(width: MeetNoteLinkMetrics.actionSize, height: MeetNoteLinkMetrics.actionSize)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).focused($focused).focusEffectDisabled().meetFocus(focused)
            .onChange(of: focused, initial: true) { _, value in focusChanged(value) }
            .accessibilityLabel("Link actions for " + link.displayTitle)
            .background {
                if nativeControls {
                    Color.clear.meetGlassMenu(isPresented: $open, width: MeetNoteLinkMetrics.menuWidth,
                        items: MeetLinkMenu(link: link, edit: edit, delete: delete).items, label: "Link actions")
                }
            }
    }
}
