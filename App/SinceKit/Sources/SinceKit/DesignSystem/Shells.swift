import SwiftUI

public enum DSWindowDimensions {
    public static let galleryWidth: CGFloat = 1600
    public static let galleryHeight: CGFloat = 900
    public static let width = DSLayout.windowWidth
    public static let height = DSLayout.windowHeight
    public static let minimumWidth = DSLayout.minimumWidth
    public static let minimumHeight = DSLayout.minimumHeight
}
/// Settings groups in display order, matching Linear Settings:
/// App (Profile, General, Storage), Meetings (Calendars, Integrations, Recording, Summary),
/// Organize (Spaces, Labels, Promise statuses).
enum DSSettingsGroup: String, CaseIterable, Identifiable {
    case app = "App", meetings = "Meetings", organize = "Organize"
    var id: Self { self }
    func sections(showsRecording: Bool) -> [DSSettingsSection] {
        DSSettingsSection.allCases.filter { $0.group == self && ($0 != .recording || showsRecording) }
    }
}
enum DSSettingsSection: String, CaseIterable, Identifiable {
    case profile = "Profile", general = "General", storage = "Storage"
    case calendars = "Calendars", integrations = "Integrations", recording = "Recording", summary = "Summary"
    case spaces = "Spaces", labels = "Labels", promiseStatuses = "Promise statuses"
    var id: Self { self }
    var group: DSSettingsGroup {
        switch self {
        case .profile, .general, .storage: .app
        case .calendars, .integrations, .recording, .summary: .meetings
        case .spaces, .labels, .promiseStatuses: .organize
        }
    }
    var icon: DSIcon { switch self { case .profile: .objectSliders; case .general: .objectSliders; case .calendars: .objectCalendar; case .labels: .objectDocument; case .spaces: .objectDocument; case .integrations: .objectWaveform; case .recording: .objectMic; case .summary: .objectDocument; case .storage: .objectCloud; case .promiseStatuses: .objectDocument } }
    /// Labels draws the Lucide `tag`, Profile `user`, Spaces `box` (a new space's icon), outside the design-library icons.
    var lucide: String? { self == .labels ? "tag" : self == .profile ? "user" : self == .spaces ? "box" : self == .promiseStatuses ? "circle-dashed" : nil }
}
struct DSShellBounds: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}
private struct DSShellMeasurement: ViewModifier {
    let id: String
    @Environment(\.dsMeasureToolbarGlyphs) private var measureBounds
    @ViewBuilder func body(content: Content) -> some View {
        if measureBounds {
            content.transformAnchorPreference(key: DSShellBounds.self, value: .bounds) { $0[id] = $1 }
        } else {
            content
        }
    }
}
extension View {
    func dsShellMeasurement(_ id: String) -> some View { modifier(DSShellMeasurement(id: id)) }
}
/// Main sidebar sections (Settings has its own sidebar).
enum DSMainSection: Hashable { case meetings, promises, people, companies, inbox, space(UUID) }
struct DSAppSidebar: View {
    @Binding var settings: Bool
    @Binding var section: DSSettingsSection
    var showsRecording = false
    var main: DSMainSection = .meetings
    /// Inbox (first item, with its count) and the Spaces section; nil in old galleries.
    var spaces: SpacesModel? = nil
    /// A broken background source (agent channel, calendar, Plaud); nil hides the row.
    var syncIssue: SyncIssue? = nil
    var selectMain: (DSMainSection) -> Void = { _ in }
    var body: some View {
        let _ = RenderProbe.hit("MeetAppSidebar")
        VStack(alignment: .leading, spacing: settings ? .zero : DSLayout.sidebarItemGap) {
            if settings {
                Color.clear.frame(height: DSSpace.s300)
                    .dsShellMeasurement("window-buttons")
                    .padding(.bottom, DSLayout.sidebarTopGap + DSSpace.s025)
                DSSettingsNavItem(title: "Back to app", icon: .navBack, back: true) { settings = false }
                    .dsShellMeasurement("back")
                ForEach(DSSettingsGroup.allCases) { group in
                    let items = group.sections(showsRecording: showsRecording)
                    if !items.isEmpty {
                        DSSectionHeader(title: group.rawValue)
                            .dsShellMeasurement("heading-" + group.rawValue.lowercased())
                            .padding(.top, DSLayout.sectionTop).padding(.bottom, DSSpace.s050)
                        VStack(spacing: DSLayout.sidebarItemGap) {
                            ForEach(items) { item in
                                DSSettingsNavItem(title: item.rawValue, icon: item.icon, lucide: item.lucide, active: section == item) { section = item }
                                    .dsShellMeasurement(item.rawValue)
                            }
                        }
                    }
                }
            } else {
                Color.clear.frame(height: DSSpace.s300).padding(.bottom, DSSpace.s200)
                if let spaces {
                    DSInboxNavItem(spaces: spaces, active: main == .inbox) { settings = false; selectMain(.inbox) }
                }
                DSSidebarItem(title: "Meetings", icon: .objectCalendar, active: main == .meetings, identifier: "sidebar-meetings") { settings = false; selectMain(.meetings) }
                DSSidebarItem(title: "Promises", icon: .objectCalendar, glyph: AnyView(DSPromisesNavGlyph()), active: main == .promises, identifier: "sidebar-promises") { settings = false; selectMain(.promises) }
                    .dsShellMeasurement("sidebar-promises")
                DSSidebarItem(title: "People", icon: .objectCalendar, lucide: "users", active: main == .people, identifier: "sidebar-people") { settings = false; selectMain(.people) }
                    .dsShellMeasurement("sidebar-people")
                DSSidebarItem(title: "Companies", icon: .objectCalendar, lucide: "building-2", active: main == .companies, identifier: "sidebar-companies") { settings = false; selectMain(.companies) }
                    .dsShellMeasurement("sidebar-companies")
                if let spaces {
                    let selected: UUID? = { if case .space(let id) = main { return id }; return nil }()
                    DSSpacesSidebarSection(spaces: spaces, selected: selected) { id in settings = false; selectMain(.space(id)) }
                }
            }
            Spacer(minLength: 0)
            if !settings, let syncIssue {
                DSSyncIssueItem(issue: syncIssue) { section = .general; settings = true }
            }
            if !settings { DSSidebarItem(title: "Settings", icon: .navSettings, identifier: "sidebar-settings") { settings = true } }
        }.padding(.horizontal, DSSpace.s100).padding(.vertical, DSSize.rowGap)
            .frame(width: DSLayout.sidebar).background(DSColor.bgSidebar.color).environment(\.dsSurface, .bgSidebar)
    }
}
struct DSPage<Content: View>: View {
    enum Kind { case home, settings, note }
    let kind: Kind
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView {
            content.frame(maxWidth: DSLayout.content, alignment: .leading)
                .padding(.horizontal, DSLayout.pageGutter)
                .padding(.top, kind == .settings ? DSLayout.pageTop : DSSpace.s400)
                .padding(.bottom, kind == .settings ? DSLayout.pageTop : DSLayout.pageBottom)
                .frame(maxWidth: .infinity, alignment: .top)
        }
    }
}
struct DSMainPanel<Content: View>: View {
    var insetLeading = false
    var inset = DSSpace.s100
    @ViewBuilder var content: Content
    var body: some View {
        // The shadow belongs to a plain backing shape: on the content it forces an
        // offscreen pass of the whole page tree on every resize frame.
        content.frame(maxWidth: .infinity, maxHeight: .infinity)
            .dsShellMeasurement("main-panel")
            .clipShape(RoundedRectangle(cornerRadius: DSRadius.panel))
            .background {
                RoundedRectangle(cornerRadius: DSRadius.panel).fill(DSColor.bgMain.color)
                    .shadow(color: DSColor.shadowPanel.color, radius: DSBorder.thin, y: DSBorder.hairline)
            }
            .overlay(RoundedRectangle(cornerRadius: DSRadius.panel).strokeBorder(DSColor.borderPanel.color, lineWidth: DSBorder.hairline))
            .padding(.vertical, inset).padding(.trailing, inset)
            .dsSidebarPadding(shown: 0, hidden: inset, collapsed: insetLeading)
    }
}
struct DSRoot<Content: View>: View {
    var searchPresented = false
    var layoutKind: DSWindowLayout? = nil
    @Environment(\.dsNativeControls) private var nativeControls
    @ViewBuilder var content: Content
    var body: some View {
        content.background(DSColor.bgSidebar.color)
            .background { if nativeControls { DSWindowChrome(searchPresented: searchPresented, layoutKind: layoutKind).allowsHitTesting(false) } }
            .foregroundStyle(DSColor.textPrimary.color)
            .ignoresSafeArea(.container, edges: .top).environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.dsSearchPresented, searchPresented)
    }
}
struct DSEmptyPlacement<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View { content.padding(.top, DSLayout.emptyTop).padding(.bottom, DSSpace.s150) }
}

enum DSToolbarControl: Hashable { case sidebar, search }

/// Bounds propagate through the composed window, so geometry checks exercise the real owner.
struct DSToolbarBounds: PreferenceKey {
    static var defaultValue: [DSToolbarControl: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [DSToolbarControl: Anchor<CGRect>], nextValue: () -> [DSToolbarControl: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

/// One persistent pair, owned by the window rather than either split column.
struct DSToolbarControls: View {
    var toggleSidebar: () -> Void
    var searchAction: (() -> Void)? = nil
    var collapsed = false
    @Environment(\.dsMeasureToolbarGlyphs) private var measureBounds
    @Environment(\.dsFullScreen) private var fullScreen
    var body: some View {
        HStack(spacing: collapsed ? DSSpace.s075 : DSWindowChromeMetrics.toolbarGap) {
            ForEach(collapsed ? [DSToolbarControl.sidebar, .search] : [.search, .sidebar], id: \.self) { control in
                measuredControl(control, button: DSToolbarIconButton(control: control, collapsed: collapsed,
                    action: control == .sidebar ? toggleSidebar : searchAction ?? {}))
                    // Both glyphs travel with the sidebar and cross on the way.
                    .dsSidebarOffset(Self.glyphX(control, collapsed: true, fullScreen: fullScreen)
                        - Self.glyphX(control, collapsed: false, fullScreen: fullScreen), collapsed: collapsed)
            }
        }
    }
    /// A glyph's window x at rest: shown, `[search, sidebar]` 16 wide and 4 apart from
    /// `toolbarLeading`; hidden, `[sidebar, search]` 24 wide and 6 apart past the window controls.
    static func glyphX(_ control: DSToolbarControl, collapsed: Bool, fullScreen: Bool) -> CGFloat {
        guard collapsed else {
            return DSWindowChromeMetrics.toolbarLeading + (control == .sidebar ? DSSize.iconMd + DSWindowChromeMetrics.toolbarGap : 0)
        }
        let leading = fullScreen ? DSSpace.s200 : DSWindowChromeMetrics.collapsedToolbarLeading
        return leading + (DSSize.controlXs - DSSize.iconMd) / 2 + (control == .search ? DSSize.controlXs + DSSpace.s075 : 0)
    }
    @ViewBuilder private func measuredControl<Button: View>(_ control: DSToolbarControl, button: Button) -> some View {
        if measureBounds {
            button.anchorPreference(key: DSToolbarBounds.self, value: .bounds) { [control: $0] }
        } else {
            button
        }
    }
}

private struct DSToolbarIconButton: View {
    let control: DSToolbarControl
    let collapsed: Bool
    let action: () -> Void
    @Environment(\.dsMeasureToolbarGlyphs) private var measureBounds
    @State private var hover = false
    @FocusState private var focus: Bool
    var body: some View {
        Button(action: action) {
            glyph.frame(width: collapsed ? DSSize.controlXs : DSSize.iconMd, height: DSSize.controlXs)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle((hover ? DSColor.textPrimary : .textSecondary).color)
            .background(hover ? DSColor.bgHover.color : .clear, in: Capsule())
            .dsHover($hover).focused($focus).focusEffectDisabled().dsFocus(focus)
            .accessibilityLabel(control == .sidebar ? "Toggle sidebar" : "Search meetings and transcripts")
    }
    @ViewBuilder private var glyph: some View {
        let icon = DSIconView(icon: control == .sidebar ? .navSidebar : .actionSearch, size: DSSize.iconMd)
            .accessibilityHidden(true)
        if measureBounds {
            icon.anchorPreference(key: DSButtonGlyphBounds.self, value: .bounds) { [control: $0] }
        } else { icon }
    }
}


/// A5 belongs only to Meetings; notes and Settings keep their own chrome.
struct DSMeetingsToolbar: View {
    @Bindable var model: AppModel
    var collapsed = false
    var fullScreen = false
    var body: some View {
        let _ = RenderProbe.hit("MeetMeetingsToolbar")
        DSPageBar(id: "meetings-toolbar", collapsed: collapsed, fullScreen: fullScreen, divider: true) {
            Text("Meetings").dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color)
                .dsShellMeasurement("meetings-title")
        } trailing: {
            if model.recordings?.canRequestRecording == true {
                RecordButton(title: "New recording") { model.record() }
            }
            if model.plaudEnabled {
                DSMeetingsSyncButton(model: model)
            }
        }
    }
}
