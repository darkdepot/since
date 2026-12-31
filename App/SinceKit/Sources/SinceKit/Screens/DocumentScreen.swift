import SwiftUI

/// A meeting document in place of the tabs. The page
/// follows the shared column rules of MeetNotePage and has no meeting panel.
struct DocumentPageScreen: View {
    @Bindable var model: MeetModel
    let page: MeetModel.DocumentPageState
    let note: NoteFeedItem
    var body: some View {
        let _ = MeetRenderProbe.hit("DocumentPageScreen")
        MeetNotePage(back: { model.selectedID = nil }, fillsViewport: true, scrollIdentity: page.id,
            breadcrumb: AnyView(breadcrumb), documentCopy: model.documentCopy) {
            DocumentScreen(model: model, id: page.id)
        }
    }
    private var breadcrumb: some View {
        MeetDocumentBreadcrumb(meetingTitle: note.title, meetingIcon: note.icon, tileColor: note.tileColor,
            documentTitle: model.renamingDocumentID == page.id && !model.documentTitleDraft.isEmpty
                ? model.documentTitleDraft : model.currentDocument?.displayTitle ?? "Untitled",
            documentIcon: model.currentDocument.map(MeetDocumentIcon.init) ?? MeetDocumentIcon(icon: nil, iconColor: nil),
            back: model.closeDocument)
    }
}

struct DocumentScreen: View {
    @Bindable var model: MeetModel
    let id: UUID
    @State private var iconPresented = false
    @StateObject private var recents: RecentIcons
    init(model: MeetModel, id: UUID) {
        self.model = model
        self.id = id
        _recents = StateObject(wrappedValue: RecentIcons(defaults: model.defaults))
    }
    private var icon: MeetDocumentIcon {
        model.currentDocument.map(MeetDocumentIcon.init) ?? MeetDocumentIcon(icon: nil, iconColor: nil)
    }
    private var renaming: Bool { model.renamingDocumentID == id }
    var body: some View {
        let _ = MeetRenderProbe.hit("DocumentScreen")
        VStack(alignment: .leading, spacing: .zero) {
            if model.documentLoaded && model.currentDocument == nil {
                Text("This document was deleted.").meetText(.body).foregroundStyle(MeetColor.textTertiary.color)
                    .accessibilityIdentifier("document-deleted")
            } else {
                MeetPageIconButton(label: "Change icon", open: iconPresented, action: { iconPresented.toggle() }) { MeetDocumentTile(icon: icon) }
                    .accessibilityIdentifier("document-icon").meetShellMeasurement("document-icon")
                    .meetPopover(isPresented: $iconPresented, constrainToWindow: true) {
                        MeetNoteIconPicker(recents: recents, cardID: id, currentIcon: icon.pickerValue, tileColor: .gray,
                            select: model.setDocumentIcon, close: { iconPresented = false })
                    }
                title.padding(.top, MeetSpace.s200).meetShellMeasurement("document-title")
                MeetInlineError(message: model.documentError).padding(.top, MeetSpace.s100)
                if let notes = model.notesModel {
                    NotesTabContent(model: notes, id: id, kind: .document).padding(.top, MeetSpace.s200)
                }
            }
        }
        .onExitCommand(perform: model.cancelDocumentTitleEditing)
    }
    @ViewBuilder private var title: some View {
        let stored = model.currentDocument?.title ?? ""
        if renaming {
            let session = model.documentTitleEditSession
            MeetInPlaceTextEditor(text: $model.documentTitleDraft, style: MeetType.docTitle, color: .textPrimary,
                                  placeholder: "Untitled", limit: CardTextLimit.maximum, limitMode: .reject,
                                  accessibilityName: "Document title", accessibilityIdentifier: "document-title-field",
                                  tryCommit: { _, kind in model.finishDocumentTitleEditing(for: id, session: session, kind: kind) },
                                  cancel: { model.cancelDocumentTitleEditing(for: id, session: session) })
                .accessibilityIdentifier("document-title-field")
        } else {
            Text(stored.isEmpty ? "Untitled" : stored).meetDocumentText(MeetType.docTitle)
                .foregroundStyle((stored.isEmpty ? MeetColor.textTertiary : .textPrimary).color)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                .meetEditTrigger("Rename", action: model.beginDocumentRenaming)
                .accessibilityLabel(stored.isEmpty ? "Untitled" : stored)
                .accessibilityIdentifier("document-title")
        }
    }
}
