import SwiftUI

public enum MeetWindowDimensions {
    public static let galleryWidth: CGFloat = 1600
    public static let galleryHeight: CGFloat = 900
    public static let width = MeetLayout.windowWidth
    public static let height = MeetLayout.windowHeight
    public static let minimumWidth = MeetLayout.minimumWidth
    public static let minimumHeight = MeetLayout.minimumHeight
}
/// Settings groups in display order, matching Linear Settings:
/// App (Profile, General, Storage), Meetings (Calendars, Integrations, Recording, Summary),
/// Organize (Spaces, Labels, Promise statuses).
enum MeetSettingsGroup: String, CaseIterable, Identifiable {
    case app = "App", meetings = "Meetings", organize = "Organize"
    var id: Self { self }
    func sections(showsRecording: Bool) -> [MeetSettingsSection] {
        MeetSettingsSection.allCases.filter { $0.group == self && ($0 != .recording || showsRecording) }
    }
}
enum MeetSettingsSection: String, CaseIterable, Identifiable {
    case profile = "Profile", general = "General", storage = "Storage"
    case calendars = "Calendars", integrations = "Integrations", recording = "Recording", summary = "Summary"
    case spaces = "Spaces", labels = "Labels", promiseStatuses = "Promise statuses"
    var id: Self { self }
    var group: MeetSettingsGroup {
        switch self {
        case .profile, .general, .storage: .app
        case .calendars, .integrations, .recording, .summary: .meetings
        case .spaces, .labels, .promiseStatuses: .organize
        }
    }
    var icon: MeetIcon { switch self { case .profile: .objectSliders; case .general: .objectSliders; case .calendars: .objectCalendar; case .labels: .objectDocument; case .spaces: .objectDocument; case .integrations: .objectWaveform; case .recording: .objectMic; case .summary: .objectDocument; case .storage: .objectCloud; case .promiseStatuses: .objectDocument } }
    /// Labels draws the Lucide `tag`, Profile `user`, Spaces `box` (a new space's icon), outside the design-library icons.
    var lucide: String? { self == .labels ? "tag" : self == .profile ? "user" : self == .spaces ? "box" : self == .promiseStatuses ? "circle-dashed" : nil }
}
struct MeetShellBounds: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}
private struct MeetShellMeasurement: ViewModifier {
    let id: String
    @Environment(\.meetMeasureToolbarGlyphs) private var measureBounds
    @ViewBuilder func body(content: Content) -> some View {
        if measureBounds {
            content.transformAnchorPreference(key: MeetShellBounds.self, value: .bounds) { $0[id] = $1 }
        } else {
            content
        }
    }
}
extension View {
    func meetShellMeasurement(_ id: String) -> some View { modifier(MeetShellMeasurement(id: id)) }
}
/// Main sidebar sections (Settings has its own sidebar).
enum MeetMainSection: Hashable { case meetings, promises, people, companies, inbox, space(UUID) }
struct MeetAppSidebar: View {
    @Binding var settings: Bool
    @Binding var section: MeetSettingsSection
    var showsRecording = false
    var main: MeetMainSection = .meetings
    /// Inbox (first item, with its count) and the Spaces section; nil in old galleries.
    var spaces: SpacesModel? = nil
    /// A broken background source (agent channel, calendar, Plaud); nil hides the row.
    var syncIssue: MeetSyncIssue? = nil
    var selectMain: (MeetMainSection) -> Void = { _ in }
    var body: some View {
        let _ = MeetRenderProbe.hit("MeetAppSidebar")
        VStack(alignment: .leading, spacing: settings ? .zero : MeetLayout.sidebarItemGap) {
            if settings {
                Color.clear.frame(height: MeetSpace.s300)
                    .meetShellMeasurement("window-buttons")
                    .padding(.bottom, MeetLayout.sidebarTopGap + MeetSpace.s025)
                MeetSettingsNavItem(title: "Back to app", icon: .navBack, back: true) { settings = false }
                    .meetShellMeasurement("back")
                ForEach(MeetSettingsGroup.allCases) { group in
                    let items = group.sections(showsRecording: showsRecording)
                    if !items.isEmpty {
                        MeetSectionHeader(title: group.rawValue)
                            .meetShellMeasurement("heading-" + group.rawValue.lowercased())
                            .padding(.top, MeetLayout.sectionTop).padding(.bottom, MeetSpace.s050)
                        VStack(spacing: MeetLayout.sidebarItemGap) {
                            ForEach(items) { item in
                                MeetSettingsNavItem(title: item.rawValue, icon: item.icon, lucide: item.lucide, active: section == item) { section = item }
                                    .meetShellMeasurement(item.rawValue)
                            }
                        }
                    }
                }
            } else {
                Color.clear.frame(height: MeetSpace.s300).padding(.bottom, MeetSpace.s200)
                if let spaces {
                    MeetInboxNavItem(spaces: spaces, active: main == .inbox) { settings = false; selectMain(.inbox) }
                }
                MeetSidebarItem(title: "Meetings", icon: .objectCalendar, active: main == .meetings, identifier: "sidebar-meetings") { settings = false; selectMain(.meetings) }
                MeetSidebarItem(title: "Promises", icon: .objectCalendar, glyph: AnyView(MeetPromisesNavGlyph()), active: main == .promises, identifier: "sidebar-promises") { settings = false; selectMain(.promises) }
                    .meetShellMeasurement("sidebar-promises")
                MeetSidebarItem(title: "People", icon: .objectCalendar, lucide: "users", active: main == .people, identifier: "sidebar-people") { settings = false; selectMain(.people) }
                    .meetShellMeasurement("sidebar-people")
                MeetSidebarItem(title: "Companies", icon: .objectCalendar, lucide: "building-2", active: main == .companies, identifier: "sidebar-companies") { settings = false; selectMain(.companies) }
                    .meetShellMeasurement("sidebar-companies")
                if let spaces {
                    let selected: UUID? = { if case .space(let id) = main { return id }; return nil }()
                    MeetSpacesSidebarSection(spaces: spaces, selected: selected) { id in settings = false; selectMain(.space(id)) }
                }
            }
            Spacer(minLength: 0)
            if !settings, let syncIssue {
                MeetSyncIssueItem(issue: syncIssue) { section = .general; settings = true }
            }
            if !settings { MeetSidebarItem(title: "Settings", icon: .navSettings, identifier: "sidebar-settings") { settings = true } }
        }.padding(.horizontal, MeetSpace.s100).padding(.vertical, MeetSize.rowGap)
            .frame(width: MeetLayout.sidebar).background(MeetColor.bgSidebar.color).environment(\.meetSurface, .bgSidebar)
    }
}
struct MeetPage<Content: View>: View {
    enum Kind { case home, settings, note }
    let kind: Kind
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView {
            content.frame(maxWidth: MeetLayout.content, alignment: .leading)
                .padding(.horizontal, MeetLayout.pageGutter)
                .padding(.top, kind == .settings ? MeetLayout.pageTop : MeetSpace.s400)
                .padding(.bottom, kind == .settings ? MeetLayout.pageTop : MeetLayout.pageBottom)
                .frame(maxWidth: .infinity, alignment: .top)
        }
    }
}
struct MeetMainPanel<Content: View>: View {
    var insetLeading = false
    var inset = MeetSpace.s100
    @ViewBuilder var content: Content
    var body: some View {
        // The shadow belongs to a plain backing shape: on the content it forces an
        // offscreen pass of the whole page tree on every resize frame.
        content.frame(maxWidth: .infinity, maxHeight: .infinity)
            .meetShellMeasurement("main-panel")
            .clipShape(RoundedRectangle(cornerRadius: MeetRadius.panel))
            .background {
                RoundedRectangle(cornerRadius: MeetRadius.panel).fill(MeetColor.bgMain.color)
                    .shadow(color: MeetColor.shadowPanel.color, radius: MeetBorder.thin, y: MeetBorder.hairline)
            }
            .overlay(RoundedRectangle(cornerRadius: MeetRadius.panel).strokeBorder(MeetColor.borderPanel.color, lineWidth: MeetBorder.hairline))
            .padding(.vertical, inset).padding(.trailing, inset)
            .meetSidebarPadding(shown: 0, hidden: inset, collapsed: insetLeading)
    }
}
struct MeetRoot<Content: View>: View {
    var searchPresented = false
    var layoutKind: MeetWindowLayout? = nil
    @Environment(\.meetNativeControls) private var nativeControls
    @ViewBuilder var content: Content
    var body: some View {
        content.background(MeetColor.bgSidebar.color)
            .background { if nativeControls { MeetWindowChrome(searchPresented: searchPresented, layoutKind: layoutKind).allowsHitTesting(false) } }
            .foregroundStyle(MeetColor.textPrimary.color)
            .ignoresSafeArea(.container, edges: .top).environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.meetSearchPresented, searchPresented)
    }
}
struct MeetEmptyPlacement<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View { content.padding(.top, MeetLayout.emptyTop).padding(.bottom, MeetSpace.s150) }
}

enum MeetToolbarControl: Hashable { case sidebar, search }

/// Bounds propagate through the composed window, so geometry checks exercise the real owner.
struct MeetToolbarBounds: PreferenceKey {
    static var defaultValue: [MeetToolbarControl: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [MeetToolbarControl: Anchor<CGRect>], nextValue: () -> [MeetToolbarControl: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

/// One persistent pair, owned by the window rather than either split column.
struct MeetToolbarControls: View {
    var toggleSidebar: () -> Void
    var searchAction: (() -> Void)? = nil
    var collapsed = false
    @Environment(\.meetMeasureToolbarGlyphs) private var measureBounds
    @Environment(\.meetFullScreen) private var fullScreen
    var body: some View {
        HStack(spacing: collapsed ? MeetSpace.s075 : MeetWindowChromeMetrics.toolbarGap) {
            ForEach(collapsed ? [MeetToolbarControl.sidebar, .search] : [.search, .sidebar], id: \.self) { control in
                measuredControl(control, button: MeetToolbarIconButton(control: control, collapsed: collapsed,
                    action: control == .sidebar ? toggleSidebar : searchAction ?? {}))
                    // Both glyphs travel with the sidebar and cross on the way.
                    .meetSidebarOffset(Self.glyphX(control, collapsed: true, fullScreen: fullScreen)
                        - Self.glyphX(control, collapsed: false, fullScreen: fullScreen), collapsed: collapsed)
            }
        }
    }
    /// A glyph's window x at rest: shown, `[search, sidebar]` 16 wide and 4 apart from
    /// `toolbarLeading`; hidden, `[sidebar, search]` 24 wide and 6 apart past the window controls.
    static func glyphX(_ control: MeetToolbarControl, collapsed: Bool, fullScreen: Bool) -> CGFloat {
        guard collapsed else {
            return MeetWindowChromeMetrics.toolbarLeading + (control == .sidebar ? MeetSize.iconMd + MeetWindowChromeMetrics.toolbarGap : 0)
        }
        let leading = fullScreen ? MeetSpace.s200 : MeetWindowChromeMetrics.collapsedToolbarLeading
        return leading + (MeetSize.controlXs - MeetSize.iconMd) / 2 + (control == .search ? MeetSize.controlXs + MeetSpace.s075 : 0)
    }
    @ViewBuilder private func measuredControl<Button: View>(_ control: MeetToolbarControl, button: Button) -> some View {
        if measureBounds {
            button.anchorPreference(key: MeetToolbarBounds.self, value: .bounds) { [control: $0] }
        } else {
            button
        }
    }
}

private struct MeetToolbarIconButton: View {
    let control: MeetToolbarControl
    let collapsed: Bool
    let action: () -> Void
    @Environment(\.meetMeasureToolbarGlyphs) private var measureBounds
    @State private var hover = false
    @FocusState private var focus: Bool
    var body: some View {
        Button(action: action) {
            glyph.frame(width: collapsed ? MeetSize.controlXs : MeetSize.iconMd, height: MeetSize.controlXs)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle((hover ? MeetColor.textPrimary : .textSecondary).color)
            .background(hover ? MeetColor.bgHover.color : .clear, in: Capsule())
            .meetHover($hover).focused($focus).focusEffectDisabled().meetFocus(focus)
            .accessibilityLabel(control == .sidebar ? "Toggle sidebar" : "Search meetings and transcripts")
    }
    @ViewBuilder private var glyph: some View {
        let icon = MeetIconView(icon: control == .sidebar ? .navSidebar : .actionSearch, size: MeetSize.iconMd)
            .accessibilityHidden(true)
        if measureBounds {
            icon.anchorPreference(key: MeetButtonGlyphBounds.self, value: .bounds) { [control: $0] }
        } else { icon }
    }
}


/// A5 belongs only to Meetings; notes and Settings keep their own chrome.
struct MeetMeetingsToolbar: View {
    @Bindable var model: MeetModel
    var collapsed = false
    var fullScreen = false
    var body: some View {
        let _ = MeetRenderProbe.hit("MeetMeetingsToolbar")
        MeetPageBar(id: "meetings-toolbar", collapsed: collapsed, fullScreen: fullScreen, divider: true) {
            Text("Meetings").meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color)
                .meetShellMeasurement("meetings-title")
        } trailing: {
            if model.recordings?.canRequestRecording == true {
                RecordButton(title: "New recording") { model.record() }
            }
            if model.plaudEnabled {
                MeetMeetingsSyncButton(model: model)
            }
        }
    }
}
