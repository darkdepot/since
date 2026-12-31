import SwiftUI
import AppKit

/// Document chip, row, and page geometry.
enum DSDocumentMetrics {
    static let addMenuWidth: CGFloat = 256
    static let chipMenuWidth: CGFloat = 232
    static let dialogWidth: CGFloat = 360
    static let tileGlyph: CGFloat = 18
    static let crumbHeight: CGFloat = 28
}

/// The stored document icon: `lucide:<name>` with its own color, or
/// `emoji:<cluster>`. No icon is the gray document glyph.
struct DSDocumentIcon: Equatable {
    static let defaultGlyph = "file-text"
    enum Glyph: Equatable { case lucide(String), emoji(String) }
    let glyph: Glyph
    let color: NoteIconColor
    init(icon: String?, iconColor: String?) {
        let value = icon ?? ""
        if value.hasPrefix("lucide:"), IconCatalog.shared.containsIcon(String(value.dropFirst("lucide:".count))) {
            glyph = .lucide(String(value.dropFirst("lucide:".count)))
            color = iconColor.flatMap(NoteIconColor.init(rawValue:)) ?? .gray
        } else if value.hasPrefix("emoji:"), value.count > "emoji:".count {
            glyph = .emoji(String(value.dropFirst("emoji:".count))); color = .gray
        } else {
            glyph = .lucide(Self.defaultGlyph); color = .gray
        }
    }
    init(_ document: MeetingDocument) { self.init(icon: document.icon, iconColor: document.iconColor) }
    /// Gray keeps the neutral tile of the default icon; other colors tint it like a meeting tile.
    var isNeutral: Bool { color == .gray }
    /// The picker reads the meeting header form `lucide:<name>:<color>`.
    var pickerValue: String {
        switch glyph {
        case .lucide(let name): "lucide:\(name):\(color.rawValue)"
        case .emoji(let value): "emoji:\(value)"
        }
    }
}

struct DSDocumentGlyph: View {
    let icon: DSDocumentIcon
    var size = DSSize.iconMd
    var body: some View {
        Group {
            switch icon.glyph {
            case .lucide(let name):
                Image("lucide-" + name, bundle: .module).resizable().renderingMode(.template)
                    .frame(width: size, height: size)
                    .foregroundStyle(icon.isNeutral ? DSColor.textSecondary.color : icon.color.color)
            case .emoji(let value):
                Text(value).font(.system(size: size)).frame(width: size, height: size)
            }
        }.accessibilityHidden(true)
    }
}

/// The 36 pt document tile above the title; the button opens the meeting icon picker.
struct DSDocumentTile: View {
    let icon: DSDocumentIcon
    var body: some View {
        DSDocumentGlyph(icon: icon, size: DSDocumentMetrics.tileGlyph)
            .frame(width: DSSize.controlMd, height: DSSize.controlMd)
            .background(icon.isNeutral || icon.glyph.isEmoji ? DSColor.bgHover.color
                        : icon.color.color.opacity(DSIconPickerMetrics.tileOpacity),
                        in: RoundedRectangle(cornerRadius: DSRadius.item))
            .dsShellMeasurement("document-icon")
    }
}
private extension DSDocumentIcon.Glyph {
    var isEmoji: Bool { if case .emoji = self { true } else { false } }
}

extension MeetingDocument {
    /// A document without a title stays Untitled, like Linear.
    var displayTitle: String { title.isEmpty ? "Untitled" : title }
}

/// Chip menu: Remove from meeting only when the document is on several meetings.
struct DSDocumentMenu {
    let items: [DSGlassMenuItem]
    init(document: MeetingDocument, open: @escaping () -> Void, remove: @escaping () -> Void, delete: @escaping () -> Void) {
        var items = [DSGlassMenuItem(id: "open-document", title: "Open", icon: .arrowUpRight, action: open)]
        if document.meetings.count > 1 {
            items.append(DSGlassMenuItem(id: "remove-document", title: "Remove from meeting", icon: .unlink, action: remove))
        }
        items.append(DSGlassMenuItem(id: "delete-document", title: "Delete document…", icon: .trash2, action: delete))
        self.items = items
    }
}

/// Resources chip of a document: icon 16 and title like a link, the menu on hover.
struct DSDocumentChip: View {
    let document: MeetingDocument
    var open: () -> Void = {}
    var remove: () -> Void = {}
    var delete: () -> Void = {}
    @State private var hover = false
    @State private var menuOpen = false
    @State private var menuFocused = false
    @FocusState private var focused: Bool
    @Environment(\.dsPreviewState) private var preview
    @Environment(\.dsNativeControls) private var nativeControls
    var body: some View {
        let revealed = DSLinkRevealState(hover: hover, linkFocus: focused, menuFocus: menuFocused, menuOpen: menuOpen, preview: preview).revealed
        Button(action: open) {
            HStack(spacing: DSSpace.s100) {
                DSDocumentGlyph(icon: DSDocumentIcon(document))
                Text(document.displayTitle).dsText(.footnoteStrong)
                    .foregroundStyle((revealed ? DSColor.textPrimary : .textBody).color)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: DSNoteLinkMetrics.titleWidth, alignment: .leading)
                    .dsShellMeasurement("document-chip-title-\(document.id)")
            }.padding(.horizontal, DSSpace.s125).frame(height: DSSize.controlSm)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).focused($focused).focusEffectDisabled()
            .accessibilityLabel(document.displayTitle).accessibilityHint("Opens the document")
            .accessibilityIdentifier("document-chip-\(document.id)")
        .background(revealed ? DSColor.bgHover.color : .clear, in: Capsule())
        .overlay(alignment: .trailing) {
            Button { menuOpen.toggle() } label: {
                DSIconView(icon: .actionMore, size: DSSize.iconSm).rotationEffect(.degrees(90))
                    .foregroundStyle(DSColor.textSecondary.color)
                    .frame(width: DSNoteLinkMetrics.actionSize, height: DSNoteLinkMetrics.actionSize)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).focusEffectDisabled()
                .onHover { menuFocused = $0 }
                .accessibilityLabel("Document actions for " + document.displayTitle)
                .accessibilityIdentifier("document-actions-\(document.id)")
                .background {
                    if nativeControls {
                        Color.clear.dsGlassMenu(isPresented: $menuOpen, width: DSDocumentMetrics.chipMenuWidth,
                            items: DSDocumentMenu(document: document, open: open, remove: remove, delete: delete).items,
                            label: "Document actions", alignment: .leading)
                    }
                }
                .dsShellMeasurement("document-actions-\(document.id)")
                .padding(.horizontal, DSSpace.s050).frame(height: DSSize.controlSm)
                .background(DSColor.bgHover.color)
                .opacity(revealed ? 1 : 0).allowsHitTesting(revealed)
                .environment(\.dsPreviewState, nil)
        }
        .clipShape(Capsule())
        .dsHover($hover).dsFocus(focused)
    }
}

/// «+» of the Resources row. Empty rows read «Add resource».
struct DSAddResourceButton: View {
    var empty = false
    var active = false
    var newDocument: () -> Void = {}
    var addLink: () -> Void = {}
    @State private var hover = false
    @State private var menuOpen = false
    @FocusState private var focus: Bool
    @Environment(\.dsPreviewState) private var preview
    @Environment(\.dsNativeControls) private var nativeControls
    static func menuItems(newDocument: @escaping () -> Void, addLink: @escaping () -> Void) -> [DSGlassMenuItem] {
        [DSGlassMenuItem(id: "new-document", title: "New document…", icon: .objectDocument, shortcut: "⌘D", key: "d", action: newDocument),
         DSGlassMenuItem(id: "add-link", title: "Add link…", icon: .link, shortcut: "⌘L", key: "l", action: addLink)]
    }
    var body: some View {
        let lit = active || menuOpen || hover || preview == .hover || preview == .open
        Button { menuOpen.toggle() } label: {
            HStack(spacing: DSSpace.s100) {
                Image("lucide-plus", bundle: .module).resizable().renderingMode(.template)
                    .frame(width: DSSize.iconSm, height: DSSize.iconSm)
                    .frame(width: empty ? DSSize.iconMd : nil, height: empty ? DSSize.iconMd : nil)
                if empty { Text("Add resource").dsText(.footnote) }
            }
            .foregroundStyle((empty ? DSColor.textSecondary : lit ? .textPrimary : .textSecondary).color)
            .padding(.horizontal, empty ? DSSpace.s125 : 0)
            .frame(width: empty ? nil : DSSize.controlSm, height: DSSize.controlSm)
            .background(lit ? (empty ? DSColor.bgHover : .bgActive).color : .clear, in: Capsule())
            .contentShape(Capsule())
        }.buttonStyle(.plain).dsHover($hover).focused($focus).focusEffectDisabled().dsFocus(focus)
            .accessibilityLabel("Add resource").accessibilityIdentifier("add-resource")
            .background {
                if nativeControls {
                    Color.clear.dsGlassMenu(isPresented: $menuOpen, width: DSDocumentMetrics.addMenuWidth,
                        items: Self.menuItems(newDocument: newDocument, addLink: {
                            // The link editor anchors on this button once the menu has closed.
                            DispatchQueue.main.async(execute: addLink)
                        }), label: "Add resource", alignment: .leading)
                }
            }
    }
}

/// Deleting removes the document from every meeting it is on.
struct DSDocumentDeleteDialog: View {
    let title: String
    let meetings: [String]
    var cancel: () -> Void = {}
    var delete: () -> Void = {}
    static func message(meetings: [String]) -> String {
        switch meetings.count {
        case 0, 1: return "It will be removed from \(meetings.first ?? "this meeting"). This can’t be undone."
        case 2: return "It’s attached to 2 meetings: \(meetings[0]) and \(meetings[1]). It will be removed from both."
        default:
            let list = meetings.dropLast().joined(separator: ", ") + " and " + meetings[meetings.count - 1]
            return "It’s attached to \(meetings.count) meetings: \(list). It will be removed from all of them."
        }
    }
    var body: some View {
        DSConfirmDialog(title: "Delete “\(title)”?", message: Self.message(meetings: meetings), confirmTitle: "Delete document",
                          label: "Delete document", width: DSDocumentMetrics.dialogWidth, identifier: "document-delete",
                          showsScrim: false, cancel: cancel, confirm: delete)
            .dsShellMeasurement("document-delete-dialog")
    }
}

/// The scrim and dialog over the whole window.
struct DSDocumentDeleteOverlay: View {
    let title: String
    let meetings: [String]
    var cancel: () -> Void = {}
    var delete: () -> Void = {}
    var body: some View {
        DSConfirmDialog(title: "Delete “\(title)”?", message: DSDocumentDeleteDialog.message(meetings: meetings),
                          confirmTitle: "Delete document", label: "Delete document", width: DSDocumentMetrics.dialogWidth,
                          identifier: "document-delete", cancel: cancel, confirm: delete)
    }
}

/// Top bar «Meeting / Document». The meeting returns to its page.
struct DSDocumentBreadcrumb: View {
    let meetingTitle: String
    var meetingIcon: String? = nil
    var tileColor: NoteTileColor = .gray
    let documentTitle: String
    var documentIcon = DSDocumentIcon(icon: nil, iconColor: nil)
    var back: () -> Void = {}
    @State private var hover = false
    var body: some View {
        HStack(spacing: DSSpace.s025) {
            Button(action: back) {
                HStack(spacing: DSSpace.s075) {
                    DSBreadcrumbTile(title: meetingTitle, icon: meetingIcon, tileColor: tileColor)
                    Text(meetingTitle).dsText(.footnote).foregroundStyle((hover ? DSColor.textPrimary : .textSecondary).color)
                        .lineLimit(1)
                }.padding(.horizontal, DSSpace.s075).frame(height: DSDocumentMetrics.crumbHeight)
                    .background(hover ? DSColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.item))
                    .contentShape(RoundedRectangle(cornerRadius: DSRadius.item))
            }.buttonStyle(.plain).dsHover($hover)
                .accessibilityLabel(meetingTitle).accessibilityHint("Back to the meeting")
                .accessibilityIdentifier("breadcrumb-meeting")
                .dsShellMeasurement("breadcrumb-meeting")
            DSIconView(icon: .chevronRight, size: DSSize.iconSm).foregroundStyle(DSColor.textTertiary.color)
                .frame(width: DSSize.iconMd, height: DSSize.iconMd)
            HStack(spacing: DSSpace.s075) {
                DSDocumentGlyph(icon: documentIcon, size: DSSize.iconSm).frame(width: DSSize.iconMd, height: DSSize.iconMd)
                Text(documentTitle).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color).lineLimit(1)
            }.padding(.horizontal, DSSpace.s075).frame(height: DSDocumentMetrics.crumbHeight)
                .accessibilityElement(children: .combine).accessibilityIdentifier("breadcrumb-document")
                .dsShellMeasurement("breadcrumb-document")
        }
    }
}

/// The meeting's 16 pt tile in the breadcrumb: its letter, Lucide or emoji.
struct DSBreadcrumbTile: View {
    let title: String
    var icon: String? = nil
    var tileColor: NoteTileColor = .gray
    var body: some View {
        let appearance = NoteIconAppearance(title: title, icon: icon, tileColor: tileColor)
        Group {
            switch appearance.glyph {
            case .letter(let value): Text(value).dsText(.initials).foregroundStyle(appearance.color.color)
            case .lucide(let name):
                Image("lucide-" + name, bundle: .module).resizable().renderingMode(.template)
                    .frame(width: DSSize.iconXs, height: DSSize.iconXs).foregroundStyle(appearance.color.color)
            case .emoji(let value): Text(value).font(.system(size: DSSize.iconXs))
            case .calendar:
                DSIconView(icon: .objectCalendar, size: DSSize.iconXs).foregroundStyle(DSColor.textSecondary.color)
            }
        }
        .frame(width: DSSize.iconMd, height: DSSize.iconMd)
        .background {
            switch appearance.glyph {
            case .letter, .lucide:
                RoundedRectangle(cornerRadius: DSRadius.xs).fill(appearance.color.color.opacity(DSIconPickerMetrics.tileOpacity))
            case .emoji, .calendar: Color.clear
            }
        }.accessibilityHidden(true)
    }
}
