import SwiftUI
import AppKit

extension NoteLink {
    var displayTitle: String {
        guard title.isEmpty else { return title }
        guard let parts = URLComponents(string: url), let host = parts.host else { return url }
        return host + (parts.port.map { ":\($0)" } ?? "")
    }
}

@MainActor final class NoteLinksPresentation: ObservableObject {
    @Published private(set) var editor: NoteLinkEditor?
    @Published private(set) var deleteError: String?
    private var activeKey: LinkDraftKey?

    func open(_ link: NoteLink? = nil, cardID: UUID? = nil, drafts: LinkDraftStore? = nil) {
        deleteError = nil
        let key: LinkDraftKey? = link.map { .noteLink($0.id) } ?? cardID.map { .meeting($0) }
        activeKey = key
        if let key, let drafts {
            editor = drafts.editor(for: key, link: link)
        } else {
            editor = NoteLinkEditor(link: link)
        }
    }
    func close(_ current: NoteLinkEditor) {
        if editor === current { editor = nil; activeKey = nil }
    }
    func cancel(_ current: NoteLinkEditor, drafts: LinkDraftStore? = nil) {
        if editor === current {
            if let activeKey { drafts?.discard(for: activeKey) }
            editor = nil
            activeKey = nil
        }
    }
    func linksChanged() { deleteError = nil }
    func save(_ current: NoteLinkEditor, drafts: LinkDraftStore? = nil, using save: (UUID?, String, String) async throws -> Void) async {
        let key = editor === current ? activeKey : nil
        if await current.submit(save: save) {
            if let key { drafts?.discard(for: key) }
            deleteError = nil
            close(current)
        }
    }
    func delete(id: UUID, drafts: LinkDraftStore? = nil, using delete: (UUID) async throws -> Void) async {
        deleteError = nil
        do {
            try await delete(id)
            drafts?.discard(for: .noteLink(id))
        } catch { deleteError = NoteLinkEditor.message(for: error, fallback: "Could not delete link. Try again.") }
    }
}

struct DSLinkRevealState {
    var hover = false
    var linkFocus = false
    var menuFocus = false
    var menuOpen = false
    var preview: DSControlState?
    var revealed: Bool { hover || linkFocus || menuFocus || menuOpen || preview == .hover || preview == .focus }
}

/// Owner actions on the documents of the Resources row.
struct DSNoteDocumentActions {
    var create: () -> Void = {}
    var open: (MeetingDocument) -> Void = { _ in }
    var remove: (MeetingDocument) -> Void = { _ in }
    var delete: (MeetingDocument) -> Void = { _ in }
}

struct DSNoteLinksRow: View {
    var cardID: UUID? = nil
    var links: [NoteLink] = []
    /// Documents come first in the row, in the order they were linked.
    var documents: [MeetingDocument] = []
    var documentActions = DSNoteDocumentActions()
    var save: (UUID?, String, String) async throws -> Void = { _, _, _ in }
    var delete: (UUID) async throws -> Void = { _ in }
    var store: FaviconStore = .shared
    var shortcutsEnabled = true
    @StateObject private var presentation = NoteLinksPresentation()
    @Environment(\.dsNativeControls) private var nativeControls
    @Environment(\.dsLinkDrafts) private var linkDrafts
    private var shortcutsActive: Bool { shortcutsEnabled && DSOpenDialogs.isPageOnTop() }
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpace.s075) {
            Group {
                DSLinkFlow {
                    ForEach(documents) { document in
                        DSDocumentChip(document: document, open: { documentActions.open(document) },
                            remove: { documentActions.remove(document) }, delete: { documentActions.delete(document) })
                            .dsShellMeasurement("note-document-\(document.id)")
                    }
                    ForEach(links, id: \.id) { link in
                        DSLinkChip(link: link, store: store, edit: { presentation.open(link, cardID: cardID, drafts: linkDrafts) }, delete: {
                            Task { await presentation.delete(id: link.id, drafts: linkDrafts, using: delete) }
                        })
                            .dsShellMeasurement("note-link-\(link.id)")
                            .background {
                                if nativeControls {
                                    Color.clear.dsPopover(isPresented: presented(for: link.id), onCancel: { cancelEditor(for: link.id) }) { editorContent }
                                }
                            }
                    }
                    DSAddResourceButton(empty: links.isEmpty && documents.isEmpty,
                        active: presentation.editor?.linkID == nil && presentation.editor != nil,
                        newDocument: documentActions.create, addLink: { presentation.open(cardID: cardID, drafts: linkDrafts) })
                        .background {
                            if nativeControls {
                                Color.clear.dsPopover(isPresented: presented(for: nil), onCancel: { cancelEditor(for: nil) }) { editorContent }
                            }
                        }
                        .dsShellMeasurement("note-links-add")
                }
            }.dsShellMeasurement("note-links")
            .background {
                // The «+» menu shows ⌘D and ⌘L; keep them working only while the meeting page is on top.
                if nativeControls && shortcutsActive {
                    Group {
                        Button("New document", action: documentActions.create).keyboardShortcut("d", modifiers: [.command])
                        Button("Add link") { presentation.open(cardID: cardID, drafts: linkDrafts) }.keyboardShortcut("l", modifiers: [.command])
                    }.opacity(.zero).frame(width: .zero, height: .zero).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            DSInlineError(message: presentation.deleteError, style: .caption)
        }.onChange(of: links) { _, _ in presentation.linksChanged() }
    }
    private func presented(for id: UUID?) -> Binding<Bool> {
        Binding(get: { presentation.editor != nil && presentation.editor?.linkID == id }, set: {
            if !$0, let current = presentation.editor, current.linkID == id { presentation.close(current) }
        })
    }
    private func cancelEditor(for id: UUID?) {
        if let current = presentation.editor, current.linkID == id {
            presentation.cancel(current, drafts: linkDrafts)
        }
    }
    @ViewBuilder private var editorContent: some View {
        if let current = presentation.editor {
            DSLinkEditor(editor: current, cancel: { presentation.cancel(current, drafts: linkDrafts) }, save: {
                Task { await presentation.save(current, drafts: linkDrafts, using: save) }
            })
        }
    }
}

struct DSLinkChip: View {
    let link: NoteLink
    var store: FaviconStore = .shared
    var edit: () -> Void = {}
    var delete: () -> Void = {}
    @State private var hover = false
    @State private var menuOpen = false
    @State private var menuFocused = false
    @FocusState private var focused: Bool
    @Environment(\.dsPreviewState) private var preview
    var body: some View {
        let revealed = DSLinkRevealState(hover: hover, linkFocus: focused, menuFocus: menuFocused, menuOpen: menuOpen, preview: preview).revealed
        Group {
            if let url = URL(string: link.url) {
                Link(destination: url) {
                    label(url: url, revealed: revealed)
                }.buttonStyle(.plain).focused($focused).focusEffectDisabled()
                    .accessibilityLabel(link.displayTitle)
            } else {
                Button { NoteLinkOpening.open(link) } label: {
                    label(url: nil, revealed: revealed)
                }.buttonStyle(.plain).focused($focused).focusEffectDisabled()
                    .accessibilityLabel(link.displayTitle)
                    .accessibilityAddTraits(.isLink)
            }
        }
        .background(revealed ? DSColor.bgHover.color : .clear, in: Capsule())
        .overlay(alignment: .trailing) {
            DSLinkMenuButton(link: link, open: $menuOpen, focusChanged: { menuFocused = $0 }, edit: edit, delete: delete)
                .dsShellMeasurement("note-link-actions-\(link.id)")
                .padding(.horizontal, DSSpace.s050).frame(height: DSSize.controlSm)
                .background(DSColor.bgHover.color)
                .opacity(revealed ? 1 : 0).allowsHitTesting(revealed)
                .environment(\.dsPreviewState, nil)
        }
        .clipShape(Capsule())
        .dsHover($hover).dsFocus(focused)
    }
    private func label(url: URL?, revealed: Bool) -> some View {
        HStack(spacing: DSSpace.s100) {
            if let url { DSLinkIconView(url: url, store: store) }
            else { DSIconView(icon: .link).foregroundStyle(DSColor.textSecondary.color) }
            Text(link.displayTitle).dsText(.footnoteStrong)
                .foregroundStyle((revealed ? DSColor.textPrimary : link.title.isEmpty ? .textSecondary : .textBody).color)
                .lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: DSNoteLinkMetrics.titleWidth, alignment: .leading)
                .dsShellMeasurement("note-link-title-\(link.id)")
        }.padding(.horizontal, DSSpace.s125).frame(height: DSSize.controlSm)
            .contentShape(Rectangle())
    }
}
