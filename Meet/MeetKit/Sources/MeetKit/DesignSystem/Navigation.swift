import AppKit
import SwiftUI

struct MeetSidebarItem: View {
    let title: String
    let icon: MeetIcon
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
    @Environment(\.meetPreviewState) private var preview
    var body: some View {
        let disabled = !enabled || preview == .disabled
        let selected = active || preview == .active
        Button(action: action) {
            HStack(spacing: MeetSpace.s125) {
                // Sidebar = chrome: inactive rows step down to secondary, the active row is primary.
                Group {
                    if let glyph { glyph } else if let lucide { MeetLucideIcon(name: lucide) } else { MeetIconView(icon: icon) }
                }.foregroundStyle((disabled ? MeetColor.textDisabled : selected ? .textPrimary : .textSecondary).color)
                Text(title).meetText(disabled ? .footnote : .footnoteStrong).foregroundStyle((disabled ? MeetColor.textFaint : selected ? .textPrimary : .textSecondary).color)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if let trailing { Text(trailing).meetText(.caption).monospacedDigit().foregroundStyle((selected ? MeetColor.textPrimary : .textSecondary).color) }
            }.padding(.horizontal, MeetSpace.s125).frame(height: MeetSize.controlSm)
                .background(selected ? MeetColor.sidebarSelected : !disabled && (hover || preview == .hover) ? MeetColor.sidebarHover : .clear,
                            in: RoundedRectangle(cornerRadius: MeetRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: MeetRadius.item))
        }.buttonStyle(.plain).meetHover($hover).focused($focus).focusEffectDisabled()
            .meetFocus(focus || preview == .focus, radius: MeetRadius.item)
            .meetAccessibilityIdentifier(identifier)
    }
}

extension View {
    @ViewBuilder func meetAccessibilityIdentifier(_ identifier: String?) -> some View {
        if let identifier {
            self.accessibilityIdentifier(identifier)
        } else {
            self
        }
    }
}
struct MeetSettingsNavItem: View {
    let title: String
    let icon: MeetIcon
    /// A Lucide glyph outside the design-library icons (Labels = `tag`).
    var lucide: String? = nil
    var active = false
    var back = false
    var action: () -> Void = {}
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.meetPreviewState) private var preview
    var body: some View {
        let selected = active || preview == .active
        Button(action: action) {
            HStack(spacing: MeetSpace.s125) {
                Group {
                    if let lucide { MeetLucideIcon(name: lucide, size: MeetSize.iconMd) }
                    else { MeetIconView(icon: icon, size: back ? MeetSize.iconSm : MeetSize.iconMd) }
                }.foregroundStyle((selected ? MeetColor.textPrimary : .textSecondary).color)
                Text(title).meetText(.footnoteStrong).foregroundStyle((selected ? MeetColor.textPrimary : .textSecondary).color)
                Spacer(minLength: 0)
            }.padding(.horizontal, MeetSpace.s125).frame(height: MeetSize.controlSm)
                .background(selected ? MeetColor.sidebarSelected : hover || preview == .hover ? MeetColor.sidebarHover : .clear,
                            in: RoundedRectangle(cornerRadius: MeetRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: MeetRadius.item))
        }.buttonStyle(.plain).meetHover($hover).focused($focus).focusEffectDisabled()
            .meetFocus(focus || preview == .focus, radius: MeetRadius.item)
    }
}
struct MeetSectionHeader: View {
    let title: String
    var body: some View {
        HStack {
            Text(title).meetText(.captionStrong).foregroundStyle(MeetColor.textSecondary.color)
            Spacer(minLength: 0)
        }.padding(.horizontal, MeetSpace.s125)
    }
}
struct MeetTrafficLights: View {
    // The actual application reserves this slot for native controls, positioned by MeetWindowChrome.
    var native: Bool? = nil
    @Environment(\.meetNativeControls) private var nativeControls
    @Environment(\.meetSearchPresented) private var searchPresented
    var body: some View {
        HStack(spacing: MeetSpace.s100) {
            ForEach(MeetSystemColor.allCases, id: \.self) { role in
                Circle().fill((native ?? (nativeControls && !searchPresented)) ? .clear : role.color)
                    .frame(width: MeetSize.iconXs, height: MeetSize.iconXs)
            }
        }.accessibilityHidden(true)
    }
}
/// The top bar of every section page: 42 high as the note bar, so the right card starts
/// at one height; content from 16 pt, past the window controls with the app sidebar hidden;
/// trailing controls 8 apart and 12 from the edge; a hairline only under a list.
struct MeetPageBar<Leading: View, Trailing: View>: View {
    /// Measurement id of the bar; its slots add «-leading» and «-trailing».
    let id: String
    var collapsed = false
    var fullScreen = false
    var divider = false
    /// A pane's bar away from the app sidebar (Inbox's right pane) keeps its 16 pt start.
    var besideSidebar = true
    var spacing = MeetSpace.s100
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing
    /// The traffic lights and the toolbar controls sit over the panel with the app sidebar hidden.
    static func leadingInset(collapsed: Bool, fullScreen: Bool) -> CGFloat {
        MeetSpace.s200 + (collapsed ? (fullScreen ? 60 : 128) : 0)
    }
    var body: some View {
        HStack(spacing: .zero) {
            HStack(spacing: spacing) { leading }.meetShellMeasurement(id + "-leading")
            Spacer(minLength: MeetSpace.s100)
            HStack(spacing: MeetSpace.s100) { trailing }.meetShellMeasurement(id + "-trailing")
        }
        .meetSidebarPadding(shown: Self.leadingInset(collapsed: false, fullScreen: fullScreen),
                            hidden: Self.leadingInset(collapsed: true, fullScreen: fullScreen), collapsed: collapsed,
                            follows: besideSidebar)
        .padding(.trailing, MeetSpace.s150)
        .frame(height: MeetSize.topBar)
        .background(MeetColor.bgMain.color)
        .overlay(alignment: .bottom) { if divider { MeetColor.borderSubtle.color.frame(height: MeetBorder.hairline) } }
        .meetShellMeasurement(id)
    }
}
extension MeetPageBar where Trailing == EmptyView {
    init(id: String, collapsed: Bool = false, fullScreen: Bool = false, divider: Bool = false,
         @ViewBuilder leading: () -> Leading) {
        self.init(id: id, collapsed: collapsed, fullScreen: fullScreen, divider: divider, leading: leading, trailing: { EmptyView() })
    }
}
struct MeetWindowTopBar: View {
    var back: (() -> Void)? = nil
    var copyTranscript: TranscriptCopy? = nil
    var rename: (() -> Void)? = nil
    var record: (() -> Void)? = nil
    var deleteRecording: (() -> Void)? = nil
    /// Recording edits of a part or a trimmed meeting (Undo split, Restore trimmed…), their own group.
    var editActions: [MeetGlassMenuItem] = []
    var copy: NoteCopy? = nil
    var sidebarVisible: Binding<Bool>? = nil
    var breadcrumb: AnyView? = nil
    var documentCopy: DocumentCopy? = nil
    @Environment(\.meetFullScreen) private var fullScreen
    @State private var menuOpen = false
    @State private var menuTrigger = NSView(frame: .zero)
    var noteActions: [MeetGlassMenuItem] {
        guard let copyTranscript else { return [] }
        var items = MeetActionsMenu(copyTranscript: copyTranscript, rename: rename).items
        // Screen 10: the edits sit between Rename and Delete recording, each group under a hairline.
        for (offset, var item) in editActions.enumerated() {
            item.separated = offset == 0
            items.append(item)
        }
        if let deleteRecording {
            items.append(MeetGlassMenuItem(id: "recording-delete", title: "Delete recording", icon: .trash2,
                                           separated: !editActions.isEmpty, action: deleteRecording))
        }
        if deleteRecording != nil || !editActions.isEmpty {
            for index in items.indices { items[index].iconColor = .textPrimary }
        }
        return items
    }
    var body: some View {
        HStack(spacing: MeetSpace.s200) {
            if !fullScreen { Color.clear.frame(width: MeetSize.trafficWidth, height: MeetSize.iconXs) }
            if let back {
                MeetButton(variant: .secondary, size: .sm, icon: .navBack, secondIcon: .navHome, iconColor: .textBody, horizontalPadding: MeetSpace.s150, action: back).accessibilityLabel("Back to Home").accessibilityIdentifier("note-back-button").meetShellMeasurement("note-back")
            }
            // Breadcrumbs sit 8 pt after Back (the bar spaces its items 16).
            if let breadcrumb { breadcrumb.padding(.leading, -MeetSpace.s100).meetShellMeasurement("document-breadcrumb") }
            Spacer(minLength: 0)
            // Wonder N1: trailing note controls sit 8 pt apart.
            HStack(spacing: MeetSpace.s100) {
                if let copyTranscript {
                    MeetMenuButton(copyTranscript: copyTranscript, rename: rename, size: .sm, presentation: $menuOpen, triggerView: menuTrigger, action: {}).accessibilityLabel("Meeting actions")
                        .meetShellMeasurement("note-more")
                }
                if let record { RecordButton(action: record) }
                if let copy { NoteCopyButton(copy: copy) }
                if let documentCopy { DocumentCopyButton(copy: documentCopy) }
                if let sidebarVisible { MeetNoteSidebarToggle(visible: sidebarVisible) }
            }
        }.padding(.leading, MeetSize.topBarLeading)
            .frame(height: MeetSize.topBar)
            .meetGlassMenu(isPresented: $menuOpen, width: MeetGlassMenuMetrics.noteWidth,
                items: noteActions,
                label: "Meeting actions", gap: MeetSpace.s025, dismissalTrigger: menuTrigger)
            .padding(.trailing, MeetSpace.s150)
            .background(MeetColor.bgMain.color)
            .overlay(alignment: .bottom) {
                LinearGradient(colors: [MeetColor.noteScrollEdge, MeetColor.noteScrollEdge.opacity(.zero)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: MeetSpace.s150)
                    .offset(y: MeetSpace.s150)
                    .allowsHitTesting(false)
            }
    }
}
