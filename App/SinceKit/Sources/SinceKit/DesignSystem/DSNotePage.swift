import SwiftUI
import AppKit

/// The opaque bar protects controls; the system edge effect softens the scroll boundary.
struct DSNotePage<Content: View>: View {
    var back: () -> Void
    var copyTranscript = TranscriptCopy(transcript: .processing)
    var rename: (() -> Void)? = nil
    var record: (() -> Void)? = nil
    var deleteRecording: (() -> Void)? = nil
    var editActions: [DSGlassMenuItem] = []
    var fillsViewport = false
    var scrollIdentity: AnyHashable? = nil
    var copy: NoteCopy? = nil
    var showsNotesHints = false
    var sidebar: AnyView? = nil
    /// Document page: crumbs after Back, its own Copy, no actions menu.
    var breadcrumb: AnyView? = nil
    var documentCopy: DocumentCopy? = nil
    /// Person page: its own crumbs bar beside the app sidebar.
    var topBar: AnyView? = nil
    /// Opens the column on a transcript line; a new token scrolls again.
    var jump: DSNoteJump? = nil
    @AppStorage(DSNoteSidebarMetrics.storageKey) private var sidebarVisible = true
    /// The last jump that reached its place, and the last one whose wait ran out.
    @State private var landed: UUID?
    @State private var waited: UUID?
    /// A jump without its line resets to the top like another tab.
    @State private var topJump: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewBuilder var content: Content

    var body: some View {
        let _ = RenderProbe.hit("MeetNotePage")
        if let topBar {
            // Person page: a plain stacked bar, so the column starts below it in every host.
            VStack(spacing: .zero) { topBar; page }
        } else if #available(macOS 26, *) {
            page.safeAreaInset(edge: .top, spacing: .zero) { bar }.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            page.safeAreaInset(edge: .top, spacing: .zero) { bar }
        }
    }
    private var bar: some View {
        DSWindowTopBar(back: back, copyTranscript: breadcrumb == nil ? copyTranscript : nil, rename: rename, record: record,
                     deleteRecording: deleteRecording, editActions: editActions, copy: copy,
                     sidebarVisible: sidebar == nil ? nil : $sidebarVisible, breadcrumb: breadcrumb, documentCopy: documentCopy)
    }
    private var page: some View {
        GeometryReader { pane in
            let inline = DSNoteSidebarPlacement.placement(paneWidth: pane.size.width) == .beside
            let panelShown = sidebar != nil && sidebarVisible
            let column = DSNoteColumn.frame(paneWidth: pane.size.width,
                reserved: inline && panelShown ? DSNoteSidebarMetrics.width : 0)
            // Never overlap the column. When too narrow for both, the cards go under the title
            // block (Linear style), so Space and Event stay one glance away on long pages.
            ZStack(alignment: .topTrailing) {
                note(column: column, height: pane.size.height)
                    .environment(\.dsNarrowPanel, !inline && panelShown ? sidebar : nil)
                    // Keyed on the stored value: @AppStorage writes arrive outside any transaction.
                    .animation(reduceMotion ? nil : DSMotion.panel, value: sidebarVisible)
                ZStack(alignment: .topTrailing) {
                    if inline, let sidebar, sidebarVisible { panel(sidebar) }
                }
                .frame(width: DSNoteSidebarMetrics.width, height: pane.size.height, alignment: .topTrailing)
                .allowsHitTesting(inline && panelShown)
                .animation(DSMotion.panel, value: sidebarVisible)
            }
        }.clipped()
    }
    /// Like Linear: the panel scrolls on its own and slides in from the trailing edge.
    private func panel(_ sidebar: AnyView) -> some View {
        ScrollView {
            sidebar.padding(.top, DSNoteSidebarMetrics.top).padding(.trailing, DSNoteSidebarMetrics.trailing)
                .padding(.bottom, DSSpace.s300)
        }.scrollIndicators(.never).frame(width: DSNoteSidebarMetrics.width)
            .dsShellMeasurement("note-sidebar-panel")
            // Reduce Motion: the panel fades instead of sliding.
            .transition(reduceMotion ? .opacity : .move(edge: .trailing))
    }
    private var pending: DSNoteJump? { jump.flatMap { $0.token == landed ? nil : $0 } }
    private func note(column: DSNoteColumn, height: CGFloat) -> some View {
        ScrollViewReader { proxy in noteScroll(column: column, height: height)
            // Covers the page background under the bar until the target line is in place.
            .opacity(pending.map { $0.token != waited } ?? false ? 0 : 1)
            .onChange(of: pending, initial: true) { _, jump in land(jump, proxy) }
            // Left Transcript before the line came: coming back later is an ordinary open.
            .onChange(of: jump?.token) { old, _ in if let old { landed = old } }
            .task(id: pending?.token) {
                guard let token = pending?.token else { return }
                try? await Task.sleep(for: DSNoteJump.wait)
                if !Task.isCancelled { waited = token }
            }
        }
    }
    private func land(_ jump: DSNoteJump?, _ proxy: ScrollViewProxy) {
        guard let jump else { return }
        switch jump.target {
        case .waiting: return
        case .line(let id): proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.2))
        case .top: topJump = jump.token
        }
        landed = jump.token
    }
    private func noteScroll(column: DSNoteColumn, height: CGFloat) -> some View {
        ScrollView {
            DSFillHeight(minHeight: fillsViewport ? max(0, height - DSLayout.noteTop) : 0) {
                content.environment(\.dsReadingWidth, column.width)
            }
            .padding(.bottom, fillsViewport ? 0 : DSLayout.pageBottom)
            .frame(width: column.width, alignment: .topLeading)
            .padding(.leading, column.x)
            .padding(.top, DSLayout.noteTop)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background { NoteScrollReset(identity: [scrollIdentity, topJump], holds: pending != nil) }
        }
        // Scrolled by hand while a late transcript loads: it no longer moves the page.
        .onScrollPhaseChange { _, phase in
            if phase == .tracking || phase == .interacting || phase == .decelerating, let token = pending?.token { landed = token }
        }
        .safeAreaInset(edge: .bottom, spacing: .zero) {
            if showsNotesHints {
                NotesEmptyHints()
                    .dsShellMeasurement("notes-hints")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, DSSpace.s300)
            }
        }
        // ⌘R Rename and ⇧⌘C Copy transcript live in the Edit menu (`MeetWindowCommands`):
        // hidden shortcut buttons here stayed in the Accessibility tree on every tab.
    }
}

/// «Said at the meeting»: the transcript opens on the line, the first visible frame
/// already there. The screen says when the line can be shown; until then the column stays blank,
/// never longer than `wait`.
struct DSNoteJump: Equatable {
    enum Target: Equatable { case waiting, line(AnyHashable), top }
    let token: UUID
    let target: Target
    static let wait = Duration.milliseconds(500)
}

/// Where the details cards go: beside the column while it keeps at least 532 pt
/// (pane 1024 pt, Linear style), otherwise under the title block, never over the column.
enum DSNoteSidebarPlacement: Equatable {
    case beside, underTitle
    static func placement(paneWidth: CGFloat) -> Self {
        paneWidth - DSNoteSidebarMetrics.width - 2 * DSLayout.pageGutter >= DSNoteSidebarMetrics.inlineMinimumColumn ? .beside : .underTitle
    }
}

private struct DSNarrowPanelKey: EnvironmentKey { static let defaultValue: AnyView? = nil }
extension EnvironmentValues {
    /// The page panel when the pane is too narrow to keep it beside the column.
    var dsNarrowPanel: AnyView? {
        get { self[DSNarrowPanelKey.self] }
        set { self[DSNarrowPanelKey.self] = newValue }
    }
}

/// Each page puts this right after its title block, before tabs or feed. In a
/// narrow pane it shows the page panel (Properties and the other cards) there, like
/// Linear moves issue properties under the title; otherwise it takes no space.
/// The top bar panel toggle hides it as it hides the side panel.
struct DSNarrowPanelSlot: View {
    var top: CGFloat = DSSpace.s300
    @Environment(\.dsNarrowPanel) private var panel
    @Environment(\.dsReadingWidth) private var readingWidth
    var body: some View {
        if let panel {
            panel.frame(maxWidth: min(readingWidth, DSNoteSidebarMetrics.width - DSNoteSidebarMetrics.trailing), alignment: .topLeading)
                .dsShellMeasurement("note-sidebar-below")
                .padding(.top, top)
        }
    }
}

/// The note column stays centred in the window; the meeting
/// panel pushes it left only when the centred column would run under the panel,
/// and narrows it only when even that is not enough.
struct DSNoteColumn: Equatable {
    let x: CGFloat
    let width: CGFloat
    static func frame(paneWidth: CGFloat, reserved: CGFloat) -> DSNoteColumn {
        let gutter = DSLayout.pageGutter
        let width = max(0, min(DSLayout.content, paneWidth - reserved - 2 * gutter))
        let centred = (paneWidth - width) / 2
        return .init(x: max(gutter, min(centred, paneWidth - reserved - gutter - width)), width: width)
    }
}

/// Scrolls to the top when the identity changes: another note (a safety net, app
/// navigation normally recreates the page) or another meeting tab. Summary
/// replacements keep the identity and never request it. A jump to a line `holds` it.
private struct NoteScrollReset: NSViewRepresentable {
    let identity: AnyHashable?
    var holds = false
    func makeCoordinator() -> Coordinator { Coordinator(identity) }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        guard context.coordinator.identity != identity else { return }
        context.coordinator.identity = identity
        guard !holds else { return }
        DispatchQueue.main.async { [weak view] in
            guard let scroll = view?.enclosingScrollView else { return }
            // The top sits above zero by the bar's inset; .zero would hide the first lines under it.
            scroll.contentView.scroll(to: NSPoint(x: 0, y: -scroll.contentInsets.top))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }
    final class Coordinator {
        var identity: AnyHashable?
        init(_ identity: AnyHashable?) { self.identity = identity }
    }
}

/// Stretches viewport-filling pages (Notes, Document) so the editor's tail reaches
/// the bottom edge of the visible page without adding scroll height to short notes.
private struct DSFillHeight: Layout {
    var minHeight: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(proposal) ?? .zero
        return CGSize(width: proposal.width ?? size.width, height: max(size.height, minHeight))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}
