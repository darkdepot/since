import SwiftUI
import AppKit

struct DSSplitView<Sidebar: View, Content: View>: NSViewControllerRepresentable {
    let navigation: SidebarCoordinator
    var appStorage: UserDefaults = .standard
    var faviconStore: FaviconStore = .shared
    @ViewBuilder var sidebar: Sidebar
    @ViewBuilder var content: Content
    @Environment(\.colorScheme) private var colorScheme

    func makeNSViewController(context: Context) -> DSSplitViewController {
        let controller = DSSplitViewController(sidebar: sidebarView, content: AnyView(content), colorScheme: colorScheme,
                                                 motion: navigation.motion, appStorage: appStorage, faviconStore: faviconStore)
        navigation.attach(controller.sidebarAdapter)
        return controller
    }

    /// The hosts and their root views stay; only the column content is handed over.
    /// Assigning a new root to both NSHostingControllers on every MeetView update
    /// rebuilt their roots (theme, locale, foreground) and re-ran host bookkeeping.
    func updateNSViewController(_ controller: DSSplitViewController, context: Context) {
        controller.update(sidebar: sidebarView, content: AnyView(content), colorScheme: colorScheme)
    }

    private var sidebarView: AnyView { AnyView(sidebar.background(DSColor.bgSidebar.color)) }
}

/// One split column's current content, observed by the column's fixed root view.
@MainActor final class DSSplitColumn: ObservableObject {
    @Published var view: AnyView
    init(_ view: AnyView) { self.view = view }
}

private struct DSSplitColumnRoot: View {
    @ObservedObject var column: DSSplitColumn
    let colorScheme: ColorScheme
    let motion: DSSidebarMotion?
    let appStorage: UserDefaults
    let faviconStore: FaviconStore
    /// The sidebar keeps its width while its column narrows, so it slides out.
    var width: CGFloat? = nil
    var body: some View {
        if let width {
            content.frame(width: width).frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            content
        }
    }
    private var content: some View {
        column.view.environment(\.colorScheme, colorScheme)
            .environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.dsSidebarMotion, motion)
            .environment(\.dsFaviconStore, faviconStore)
            .defaultAppStorage(appStorage)
            .foregroundStyle(DSColor.textPrimary.color)
    }
}

@MainActor final class SplitItemSidebar: SidebarCollapsing {
    let item: NSSplitViewItem
    init(item: NSSplitViewItem) { self.item = item }
    /// An animated change arrives frame by frame from `MeetSidebarMotion` (`follow`).
    func setCollapsed(_ collapsed: Bool, animated: Bool) {
        if !animated { rest(collapsed) }
    }
    /// Mid-slide the column is pinned to the slide's width; at either end it rests at 216 pt.
    func follow(_ progress: CGFloat) {
        guard progress > 0, progress < 1 else { rest(progress >= 1); return }
        let width = DSLayout.sidebar * (1 - progress)
        item.minimumThickness = 0
        item.maximumThickness = width
        item.minimumThickness = width
        if item.isCollapsed { item.isCollapsed = false }
    }
    private func rest(_ collapsed: Bool) {
        item.maximumThickness = DSLayout.sidebar
        item.minimumThickness = DSLayout.sidebar
        if item.isCollapsed != collapsed { item.isCollapsed = collapsed }
    }
}

final class DSSplitViewController: NSSplitViewController {
    let sidebarHost: NSHostingController<AnyView>
    let contentHost: NSHostingController<AnyView>
    let sidebarAdapter: SplitItemSidebar
    let sidebarColumn: DSSplitColumn
    let contentColumn: DSSplitColumn
    private(set) var colorScheme: ColorScheme
    private let motion: DSSidebarMotion?
    private let appStorage: UserDefaults
    private let faviconStore: FaviconStore

    init(sidebar: AnyView, content: AnyView, colorScheme: ColorScheme = .light, motion: DSSidebarMotion? = nil,
         appStorage: UserDefaults = .standard, faviconStore: FaviconStore = .shared) {
        sidebarColumn = DSSplitColumn(sidebar)
        contentColumn = DSSplitColumn(content)
        self.colorScheme = colorScheme
        self.motion = motion
        self.appStorage = appStorage
        self.faviconStore = faviconStore
        sidebarHost = NSHostingController(rootView: Self.root(sidebarColumn, colorScheme, motion, appStorage: appStorage, faviconStore: faviconStore, width: DSLayout.sidebar))
        contentHost = NSHostingController(rootView: Self.root(contentColumn, colorScheme, motion, appStorage: appStorage, faviconStore: faviconStore))
        let item: NSSplitViewItem
        if #available(macOS 26, *) {
            // Sidebar behavior supplies a system material/overlay on macOS 26.
            // Keep Wonder's flat, fixed column while retaining native collapse.
            item = NSSplitViewItem(viewController: sidebarHost)
        } else {
            item = NSSplitViewItem(sidebarWithViewController: sidebarHost)
        }
        sidebarAdapter = SplitItemSidebar(item: item)
        super.init(nibName: nil, bundle: nil)
        sidebarHost.safeAreaRegions = []
        contentHost.safeAreaRegions = []
        // The split view owns both widths. Default sizing options re-measure the whole
        // SwiftUI tree (three proposals) on every layout pass, i.e. every collapse frame.
        sidebarHost.sizingOptions = []
        contentHost.sizingOptions = []
        item.canCollapse = true
        item.canCollapseFromWindowResize = false
        item.isSpringLoaded = false
        item.minimumThickness = DSLayout.sidebar
        item.maximumThickness = DSLayout.sidebar
        item.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        splitView = DSColumnSplitView()
        splitView.isVertical = true
        addSplitViewItem(item)
        addSplitViewItem(NSSplitViewItem(viewController: contentHost))
    }
    required init?(coder: NSCoder) { nil }

    /// Root views change only with the theme; content goes through the columns.
    func update(sidebar: AnyView, content: AnyView, colorScheme: ColorScheme) {
        sidebarColumn.view = sidebar
        contentColumn.view = content
        guard colorScheme != self.colorScheme else { return }
        self.colorScheme = colorScheme
        sidebarHost.rootView = Self.root(sidebarColumn, colorScheme, motion, appStorage: appStorage, faviconStore: faviconStore, width: DSLayout.sidebar)
        contentHost.rootView = Self.root(contentColumn, colorScheme, motion, appStorage: appStorage, faviconStore: faviconStore)
    }
    private static func root(_ column: DSSplitColumn, _ colorScheme: ColorScheme, _ motion: DSSidebarMotion?,
                             appStorage: UserDefaults, faviconStore: FaviconStore, width: CGFloat? = nil) -> AnyView {
        AnyView(DSSplitColumnRoot(column: column, colorScheme: colorScheme, motion: motion, appStorage: appStorage,
                                    faviconStore: faviconStore, width: width))
    }

    override func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect,
                            forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        _ = super.splitView(splitView, effectiveRect: proposedEffectiveRect, forDrawnRect: drawnRect, ofDividerAt: dividerIndex)
        return .zero
    }
    override func splitView(_ splitView: NSSplitView, additionalEffectiveRectOfDividerAt dividerIndex: Int) -> NSRect {
        _ = super.splitView(splitView, additionalEffectiveRectOfDividerAt: dividerIndex)
        return .zero
    }
}

private final class DSColumnSplitView: NSSplitView {
    override var dividerThickness: CGFloat { .zero }
    /// The default thick divider draws its grip dot even at zero thickness.
    override func drawDivider(in rect: NSRect) {}
}
