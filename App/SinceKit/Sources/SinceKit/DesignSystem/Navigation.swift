import AppKit
import SwiftUI

struct DSSidebarItem: View {
    let title: String
    let icon: DSIcon
    /// A Lucide glyph outside the design-library icons (People = `users`).
    var lucide: String? = nil
    /// A drawn glyph (Promises).
    var glyph: AnyView? = nil
    /// A count on the right (Inbox).
    var trailing: String? = nil
    var active = false
    var identifier: String? = nil
    var action: () -> Void = {}
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.dsPreviewState) private var preview
    var body: some View {
        let disabled = !enabled || preview == .disabled
        let selected = active || preview == .active
        Button(action: action) {
            HStack(spacing: DSSpace.s125) {
                // Sidebar = chrome: inactive rows step down to secondary, the active row is primary.
                Group {
                    if let glyph { glyph } else if let lucide { DSLucideIcon(name: lucide) } else { DSIconView(icon: icon) }
                }.foregroundStyle((disabled ? DSColor.textDisabled : selected ? .textPrimary : .textSecondary).color)
                Text(title).dsText(disabled ? .footnote : .footnoteStrong).foregroundStyle((disabled ? DSColor.textFaint : selected ? .textPrimary : .textSecondary).color)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if let trailing { Text(trailing).dsText(.caption).monospacedDigit().foregroundStyle((selected ? DSColor.textPrimary : .textSecondary).color) }
            }.padding(.horizontal, DSSpace.s125).frame(height: DSSize.controlSm)
                .background(selected ? DSColor.sidebarSelected : !disabled && (hover || preview == .hover) ? DSColor.sidebarHover : .clear,
                            in: RoundedRectangle(cornerRadius: DSRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: DSRadius.item))
        }.buttonStyle(.plain).dsHover($hover).focused($focus).focusEffectDisabled()
            .dsFocus(focus || preview == .focus, radius: DSRadius.item)
            .dsAccessibilityIdentifier(identifier)
    }
}

extension View {
    @ViewBuilder func dsAccessibilityIdentifier(_ identifier: String?) -> some View {
        if let identifier {
            self.accessibilityIdentifier(identifier)
        } else {
            self
        }
    }
}
struct DSSettingsNavItem: View {
    let title: String
    let icon: DSIcon
    /// A Lucide glyph outside the design-library icons (Labels = `tag`).
    var lucide: String? = nil
    var active = false
    var back = false
    var action: () -> Void = {}
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.dsPreviewState) private var preview
    var body: some View {
        let selected = active || preview == .active
        Button(action: action) {
            HStack(spacing: DSSpace.s125) {
                Group {
                    if let lucide { DSLucideIcon(name: lucide, size: DSSize.iconMd) }
                    else { DSIconView(icon: icon, size: back ? DSSize.iconSm : DSSize.iconMd) }
                }.foregroundStyle((selected ? DSColor.textPrimary : .textSecondary).color)
                Text(title).dsText(.footnoteStrong).foregroundStyle((selected ? DSColor.textPrimary : .textSecondary).color)
                Spacer(minLength: 0)
            }.padding(.horizontal, DSSpace.s125).frame(height: DSSize.controlSm)
                .background(selected ? DSColor.sidebarSelected : hover || preview == .hover ? DSColor.sidebarHover : .clear,
                            in: RoundedRectangle(cornerRadius: DSRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: DSRadius.item))
        }.buttonStyle(.plain).dsHover($hover).focused($focus).focusEffectDisabled()
            .dsFocus(focus || preview == .focus, radius: DSRadius.item)
    }
}
struct DSSectionHeader: View {
    let title: String
    var body: some View {
        HStack {
            Text(title).dsText(.captionStrong).foregroundStyle(DSColor.textSecondary.color)
            Spacer(minLength: 0)
        }.padding(.horizontal, DSSpace.s125)
    }
}
struct DSTrafficLights: View {
    // The actual application reserves this slot for native controls, positioned by MeetWindowChrome.
    var native: Bool? = nil
    @Environment(\.dsNativeControls) private var nativeControls
    @Environment(\.dsSearchPresented) private var searchPresented
    var body: some View {
        HStack(spacing: DSSpace.s100) {
            ForEach(DSSystemColor.allCases, id: \.self) { role in
                Circle().fill((native ?? (nativeControls && !searchPresented)) ? .clear : role.color)
                    .frame(width: DSSize.iconXs, height: DSSize.iconXs)
            }
        }.accessibilityHidden(true)
    }
}
/// The top bar of every section page: 42 high as the note bar, so the right card starts
/// at one height; content from 16 pt, past the window controls with the app sidebar hidden;
/// trailing controls 8 apart and 12 from the edge; a hairline only under a list.
struct DSPageBar<Leading: View, Trailing: View>: View {
    /// Measurement id of the bar; its slots add «-leading» and «-trailing».
    let id: String
    var collapsed = false
    var fullScreen = false
    var divider = false
    /// A pane's bar away from the app sidebar (Inbox's right pane) keeps its 16 pt start.
    var besideSidebar = true
    var spacing = DSSpace.s100
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing
    /// The traffic lights and the toolbar controls sit over the panel with the app sidebar hidden.
    static func leadingInset(collapsed: Bool, fullScreen: Bool) -> CGFloat {
        DSSpace.s200 + (collapsed ? (fullScreen ? 60 : 128) : 0)
    }
    var body: some View {
        HStack(spacing: .zero) {
            HStack(spacing: spacing) { leading }.dsShellMeasurement(id + "-leading")
            Spacer(minLength: DSSpace.s100)
            HStack(spacing: DSSpace.s100) { trailing }.dsShellMeasurement(id + "-trailing")
        }
        .dsSidebarPadding(shown: Self.leadingInset(collapsed: false, fullScreen: fullScreen),
                            hidden: Self.leadingInset(collapsed: true, fullScreen: fullScreen), collapsed: collapsed,
                            follows: besideSidebar)
        .padding(.trailing, DSSpace.s150)
        .frame(height: DSSize.topBar)
        .background(DSColor.bgMain.color)
        .overlay(alignment: .bottom) { if divider { DSColor.borderSubtle.color.frame(height: DSBorder.hairline) } }
        .dsShellMeasurement(id)
    }
}
extension DSPageBar where Trailing == EmptyView {
    init(id: String, collapsed: Bool = false, fullScreen: Bool = false, divider: Bool = false,
         @ViewBuilder leading: () -> Leading) {
        self.init(id: id, collapsed: collapsed, fullScreen: fullScreen, divider: divider, leading: leading, trailing: { EmptyView() })
    }
}
struct DSWindowTopBar: View {
    var back: (() -> Void)? = nil
    var copyTranscript: TranscriptCopy? = nil
    var rename: (() -> Void)? = nil
    var record: (() -> Void)? = nil
    var deleteRecording: (() -> Void)? = nil
    /// Recording edits of a part or a trimmed meeting (Undo split, Restore trimmed…), their own group.
    var editActions: [DSGlassMenuItem] = []
    var copy: NoteCopy? = nil
    var sidebarVisible: Binding<Bool>? = nil
    var breadcrumb: AnyView? = nil
    var documentCopy: DocumentCopy? = nil
    @Environment(\.dsFullScreen) private var fullScreen
    @State private var menuOpen = false
    @State private var menuTrigger = NSView(frame: .zero)
    var noteActions: [DSGlassMenuItem] {
        guard let copyTranscript else { return [] }
        var items = DSActionsMenu(copyTranscript: copyTranscript, rename: rename).items
        // Screen 10: the edits sit between Rename and Delete recording, each group under a hairline.
        for (offset, var item) in editActions.enumerated() {
            item.separated = offset == 0
            items.append(item)
        }
        if let deleteRecording {
            items.append(DSGlassMenuItem(id: "recording-delete", title: "Delete recording", icon: .trash2,
                                           separated: !editActions.isEmpty, action: deleteRecording))
        }
        if deleteRecording != nil || !editActions.isEmpty {
            for index in items.indices { items[index].iconColor = .textPrimary }
        }
        return items
    }
    var body: some View {
        HStack(spacing: DSSpace.s200) {
            if !fullScreen { Color.clear.frame(width: DSSize.trafficWidth, height: DSSize.iconXs) }
            if let back {
                DSButton(variant: .secondary, size: .sm, icon: .navBack, secondIcon: .navHome, iconColor: .textBody, horizontalPadding: DSSpace.s150, action: back).accessibilityLabel("Back to Home").accessibilityIdentifier("note-back-button").dsShellMeasurement("note-back")
            }
            // Breadcrumbs sit 8 pt after Back (the bar spaces its items 16).
            if let breadcrumb { breadcrumb.padding(.leading, -DSSpace.s100).dsShellMeasurement("document-breadcrumb") }
            Spacer(minLength: 0)
            // Wonder N1: trailing note controls sit 8 pt apart.
            HStack(spacing: DSSpace.s100) {
                if let copyTranscript {
                    DSMenuButton(copyTranscript: copyTranscript, rename: rename, size: .sm, presentation: $menuOpen, triggerView: menuTrigger, action: {}).accessibilityLabel("Meeting actions")
                        .dsShellMeasurement("note-more")
                }
                if let record { RecordButton(action: record) }
                if let copy { NoteCopyButton(copy: copy) }
                if let documentCopy { DocumentCopyButton(copy: documentCopy) }
                if let sidebarVisible { DSNoteSidebarToggle(visible: sidebarVisible) }
            }
        }.padding(.leading, DSSize.topBarLeading)
            .frame(height: DSSize.topBar)
            .dsGlassMenu(isPresented: $menuOpen, width: DSGlassMenuMetrics.noteWidth,
                items: noteActions,
                label: "Meeting actions", gap: DSSpace.s025, dismissalTrigger: menuTrigger)
            .padding(.trailing, DSSpace.s150)
            .background(DSColor.bgMain.color)
            .overlay(alignment: .bottom) {
                LinearGradient(colors: [DSColor.noteScrollEdge, DSColor.noteScrollEdge.opacity(.zero)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: DSSpace.s150)
                    .offset(y: DSSpace.s150)
                    .allowsHitTesting(false)
            }
    }
}
