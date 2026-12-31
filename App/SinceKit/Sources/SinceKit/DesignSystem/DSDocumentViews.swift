import SwiftUI
import AppKit

/// Document chip, row, and page geometry.
enum MeetDocumentMetrics {
    static let addMenuWidth: CGFloat = 256
    static let chipMenuWidth: CGFloat = 232
    static let dialogWidth: CGFloat = 360
    static let tileGlyph: CGFloat = 18
    static let crumbHeight: CGFloat = 28
}

/// The stored document icon: `lucide:<name>` with its own color, or
/// `emoji:<cluster>`. No icon is the gray document glyph.
struct MeetDocumentIcon: Equatable {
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
    init(_ document: MeetDocument) { self.init(icon: document.icon, iconColor: document.iconColor) }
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

struct MeetDocumentGlyph: View {
    let icon: MeetDocumentIcon
    var size = MeetSize.iconMd
    var body: some View {
        Group {
            switch icon.glyph {
            case .lucide(let name):
                Image("lucide-" + name, bundle: .module).resizable().renderingMode(.template)
                    .frame(width: size, height: size)
                    .foregroundStyle(icon.isNeutral ? MeetColor.textSecondary.color : icon.color.color)
            case .emoji(let value):
                Text(value).font(.system(size: size)).frame(width: size, height: size)
            }
        }.accessibilityHidden(true)
    }
}

/// The 36 pt document tile above the title; the button opens the meeting icon picker.
struct MeetDocumentTile: View {
    let icon: MeetDocumentIcon
    var body: some View {
        MeetDocumentGlyph(icon: icon, size: MeetDocumentMetrics.tileGlyph)
            .frame(width: MeetSize.controlMd, height: MeetSize.controlMd)
            .background(icon.isNeutral || icon.glyph.isEmoji ? MeetColor.bgHover.color
                        : icon.color.color.opacity(MeetIconPickerMetrics.tileOpacity),
                        in: RoundedRectangle(cornerRadius: MeetRadius.item))
            .meetShellMeasurement("document-icon")
    }
}
private extension MeetDocumentIcon.Glyph {
    var isEmoji: Bool { if case .emoji = self { true } else { false } }
}

extension MeetDocument {
    /// A document without a title stays Untitled, like Linear.
    var displayTitle: String { title.isEmpty ? "Untitled" : title }
}

/// Chip menu: Remove from meeting only when the document is on several meetings.
struct MeetDocumentMenu {
    let items: [MeetGlassMenuItem]
    init(document: MeetDocument, open: @escaping () -> Void, remove: @escaping () -> Void, delete: @escaping () -> Void) {
        var items = [MeetGlassMenuItem(id: "open-document", title: "Open", icon: .arrowUpRight, action: open)]
        if document.meetings.count > 1 {
            items.append(MeetGlassMenuItem(id: "remove-document", title: "Remove from meeting", icon: .unlink, action: remove))
        }
        items.append(MeetGlassMenuItem(id: "delete-document", title: "Delete document…", icon: .trash2, action: delete))
        self.items = items
    }
}

/// Resources chip of a document: icon 16 and title like a link, the menu on hover.
struct MeetDocumentChip: View {
    let document: MeetDocument
    var open: () -> Void = {}
    var remove: () -> Void = {}
    var delete: () -> Void = {}
    @State private var hover = false
    @State private var menuOpen = false
    @State private var menuFocused = false
    @FocusState private var focused: Bool
    @Environment(\.meetPreviewState) private var preview
    @Environment(\.meetNativeControls) private var nativeControls
    var body: some View {
        let revealed = MeetLinkRevealState(hover: hover, linkFocus: focused, menuFocus: menuFocused, menuOpen: menuOpen, preview: preview).revealed
        Button(action: open) {
            HStack(spacing: MeetSpace.s100) {
                MeetDocumentGlyph(icon: MeetDocumentIcon(document))
                Text(document.displayTitle).meetText(.footnoteStrong)
                    .foregroundStyle((revealed ? MeetColor.textPrimary : .textBody).color)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: MeetNoteLinkMetrics.titleWidth, alignment: .leading)
                    .meetShellMeasurement("document-chip-title-\(document.id)")
            }.padding(.horizontal, MeetSpace.s125).frame(height: MeetSize.controlSm)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).focused($focused).focusEffectDisabled()
            .accessibilityLabel(document.displayTitle).accessibilityHint("Opens the document")
            .accessibilityIdentifier("document-chip-\(document.id)")
        .background(revealed ? MeetColor.bgHover.color : .clear, in: Capsule())
        .overlay(alignment: .trailing) {
            Button { menuOpen.toggle() } label: {
                MeetIconView(icon: .actionMore, size: MeetSize.iconSm).rotationEffect(.degrees(90))
                    .foregroundStyle(MeetColor.textSecondary.color)
                    .frame(width: MeetNoteLinkMetrics.actionSize, height: MeetNoteLinkMetrics.actionSize)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).focusEffectDisabled()
                .onHover { menuFocused = $0 }
                .accessibilityLabel("Document actions for " + document.displayTitle)
                .accessibilityIdentifier("document-actions-\(document.id)")
                .background {
                    if nativeControls {
                        Color.clear.meetGlassMenu(isPresented: $menuOpen, width: MeetDocumentMetrics.chipMenuWidth,
                            items: MeetDocumentMenu(document: document, open: open, remove: remove, delete: delete).items,
                            label: "Document actions", alignment: .leading)
                    }
                }
                .meetShellMeasurement("document-actions-\(document.id)")
                .padding(.horizontal, MeetSpace.s050).frame(height: MeetSize.controlSm)
                .background(MeetColor.bgHover.color)
                .opacity(revealed ? 1 : 0).allowsHitTesting(revealed)
                .environment(\.meetPreviewState, nil)
        }
        .clipShape(Capsule())
        .meetHover($hover).meetFocus(focused)
    }
}

/// «+» of the Resources row. Empty rows read «Add resource».
struct MeetAddResourceButton: View {
    var empty = false
    var active = false
    var newDocument: () -> Void = {}
    var addLink: () -> Void = {}
    @State private var hover = false
    @State private var menuOpen = false
    @FocusState private var focus: Bool
    @Environment(\.meetPreviewState) private var preview
    @Environment(\.meetNativeControls) private var nativeControls
    static func menuItems(newDocument: @escaping () -> Void, addLink: @escaping () -> Void) -> [MeetGlassMenuItem] {
        [MeetGlassMenuItem(id: "new-document", title: "New document…", icon: .objectDocument, shortcut: "⌘D", key: "d", action: newDocument),
         MeetGlassMenuItem(id: "add-link", title: "Add link…", icon: .link, shortcut: "⌘L", key: "l", action: addLink)]
    }
    var body: some View {
        let lit = active || menuOpen || hover || preview == .hover || preview == .open
        Button { menuOpen.toggle() } label: {
            HStack(spacing: MeetSpace.s100) {
                Image("lucide-plus", bundle: .module).resizable().renderingMode(.template)
                    .frame(width: MeetSize.iconSm, height: MeetSize.iconSm)
                    .frame(width: empty ? MeetSize.iconMd : nil, height: empty ? MeetSize.iconMd : nil)
                if empty { Text("Add resource").meetText(.footnote) }
            }
            .foregroundStyle((empty ? MeetColor.textSecondary : lit ? .textPrimary : .textSecondary).color)
            .padding(.horizontal, empty ? MeetSpace.s125 : 0)
            .frame(width: empty ? nil : MeetSize.controlSm, height: MeetSize.controlSm)
            .background(lit ? (empty ? MeetColor.bgHover : .bgActive).color : .clear, in: Capsule())
            .contentShape(Capsule())
        }.buttonStyle(.plain).meetHover($hover).focused($focus).focusEffectDisabled().meetFocus(focus)
            .accessibilityLabel("Add resource").accessibilityIdentifier("add-resource")
            .background {
                if nativeControls {
                    Color.clear.meetGlassMenu(isPresented: $menuOpen, width: MeetDocumentMetrics.addMenuWidth,
                        items: Self.menuItems(newDocument: newDocument, addLink: {
                            // The link editor anchors on this button once the menu has closed.
                            DispatchQueue.main.async(execute: addLink)
                        }), label: "Add resource", alignment: .leading)
                }
            }
    }
}

/// Deleting removes the document from every meeting it is on.
struct MeetDocumentDeleteDialog: View {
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
        MeetConfirmDialog(title: "Delete “\(title)”?", message: Self.message(meetings: meetings), confirmTitle: "Delete document",
                          label: "Delete document", width: MeetDocumentMetrics.dialogWidth, identifier: "document-delete",
                          showsScrim: false, cancel: cancel, confirm: delete)
            .meetShellMeasurement("document-delete-dialog")
    }
}

/// The scrim and dialog over the whole window.
struct MeetDocumentDeleteOverlay: View {
    let title: String
    let meetings: [String]
    var cancel: () -> Void = {}
    var delete: () -> Void = {}
    var body: some View {
        MeetConfirmDialog(title: "Delete “\(title)”?", message: MeetDocumentDeleteDialog.message(meetings: meetings),
                          confirmTitle: "Delete document", label: "Delete document", width: MeetDocumentMetrics.dialogWidth,
                          identifier: "document-delete", cancel: cancel, confirm: delete)
    }
}

/// Top bar «Meeting / Document». The meeting returns to its page.
struct MeetDocumentBreadcrumb: View {
    let meetingTitle: String
    var meetingIcon: String? = nil
    var tileColor: NoteTileColor = .gray
    let documentTitle: String
    var documentIcon = MeetDocumentIcon(icon: nil, iconColor: nil)
    var back: () -> Void = {}
    @State private var hover = false
    var body: some View {
        HStack(spacing: MeetSpace.s025) {
            Button(action: back) {
                HStack(spacing: MeetSpace.s075) {
                    MeetBreadcrumbTile(title: meetingTitle, icon: meetingIcon, tileColor: tileColor)
                    Text(meetingTitle).meetText(.footnote).foregroundStyle((hover ? MeetColor.textPrimary : .textSecondary).color)
                        .lineLimit(1)
                }.padding(.horizontal, MeetSpace.s075).frame(height: MeetDocumentMetrics.crumbHeight)
                    .background(hover ? MeetColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.item))
                    .contentShape(RoundedRectangle(cornerRadius: MeetRadius.item))
            }.buttonStyle(.plain).meetHover($hover)
                .accessibilityLabel(meetingTitle).accessibilityHint("Back to the meeting")
                .accessibilityIdentifier("breadcrumb-meeting")
                .meetShellMeasurement("breadcrumb-meeting")
            MeetIconView(icon: .chevronRight, size: MeetSize.iconSm).foregroundStyle(MeetColor.textTertiary.color)
                .frame(width: MeetSize.iconMd, height: MeetSize.iconMd)
            HStack(spacing: MeetSpace.s075) {
                MeetDocumentGlyph(icon: documentIcon, size: MeetSize.iconSm).frame(width: MeetSize.iconMd, height: MeetSize.iconMd)
                Text(documentTitle).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color).lineLimit(1)
            }.padding(.horizontal, MeetSpace.s075).frame(height: MeetDocumentMetrics.crumbHeight)
                .accessibilityElement(children: .combine).accessibilityIdentifier("breadcrumb-document")
                .meetShellMeasurement("breadcrumb-document")
        }
    }
}

/// The meeting's 16 pt tile in the breadcrumb: its letter, Lucide or emoji.
struct MeetBreadcrumbTile: View {
    let title: String
    var icon: String? = nil
    var tileColor: NoteTileColor = .gray
    var body: some View {
        let appearance = NoteIconAppearance(title: title, icon: icon, tileColor: tileColor)
        Group {
            switch appearance.glyph {
            case .letter(let value): Text(value).meetText(.initials).foregroundStyle(appearance.color.color)
            case .lucide(let name):
                Image("lucide-" + name, bundle: .module).resizable().renderingMode(.template)
                    .frame(width: MeetSize.iconXs, height: MeetSize.iconXs).foregroundStyle(appearance.color.color)
            case .emoji(let value): Text(value).font(.system(size: MeetSize.iconXs))
            case .calendar:
                MeetIconView(icon: .objectCalendar, size: MeetSize.iconXs).foregroundStyle(MeetColor.textSecondary.color)
            }
        }
        .frame(width: MeetSize.iconMd, height: MeetSize.iconMd)
        .background {
            switch appearance.glyph {
            case .letter, .lucide:
                RoundedRectangle(cornerRadius: MeetRadius.xs).fill(appearance.color.color.opacity(MeetIconPickerMetrics.tileOpacity))
            case .emoji, .calendar: Color.clear
            }
        }.accessibilityHidden(true)
    }
}
