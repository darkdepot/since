import SwiftUI
import AppKit

/// The opaque bar protects controls; the system edge effect softens the scroll boundary.
struct MeetNotePage<Content: View>: View {
    var back: () -> Void
    var copyTranscript = TranscriptCopy(transcript: .processing)
    var rename: (() -> Void)? = nil
    var record: (() -> Void)? = nil
    var deleteRecording: (() -> Void)? = nil
    var editActions: [MeetGlassMenuItem] = []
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
    var jump: MeetNoteJump? = nil
    @AppStorage(MeetNoteSidebarMetrics.storageKey) private var sidebarVisible = true
    /// The last jump that reached its place, and the last one whose wait ran out.
    @State private var landed: UUID?
    @State private var waited: UUID?
    /// A jump without its line resets to the top like another tab.
    @State private var topJump: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewBuilder var content: Content

    var body: some View {
        let _ = MeetRenderProbe.hit("MeetNotePage")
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
        MeetWindowTopBar(back: back, copyTranscript: breadcrumb == nil ? copyTranscript : nil, rename: rename, record: record,
                     deleteRecording: deleteRecording, editActions: editActions, copy: copy,
                     sidebarVisible: sidebar == nil ? nil : $sidebarVisible, breadcrumb: breadcrumb, documentCopy: documentCopy)
    }
    private var page: some View {
        GeometryReader { pane in
            let inline = MeetNoteSidebarPlacement.placement(paneWidth: pane.size.width) == .beside
            let panelShown = sidebar != nil && sidebarVisible
            let column = MeetNoteColumn.frame(paneWidth: pane.size.width,
                reserved: inline && panelShown ? MeetNoteSidebarMetrics.width : 0)
            // Never overlap the column. When too narrow for both, the cards go under the title
            // block (Linear style), so Space and Event stay one glance away on long pages.
            ZStack(alignment: .topTrailing) {
                note(column: column, height: pane.size.height)
                    .environment(\.meetNarrowPanel, !inline && panelShown ? sidebar : nil)
                    // Keyed on the stored value: @AppStorage writes arrive outside any transaction.
                    .animation(reduceMotion ? nil : MeetMotion.panel, value: sidebarVisible)
                ZStack(alignment: .topTrailing) {
                    if inline, let sidebar, sidebarVisible { panel(sidebar) }
                }
                .frame(width: MeetNoteSidebarMetrics.width, height: pane.size.height, alignment: .topTrailing)
                .allowsHitTesting(inline && panelShown)
                .animation(MeetMotion.panel, value: sidebarVisible)
            }
        }.clipped()
    }
    /// Like Linear: the panel scrolls on its own and slides in from the trailing edge.
    private func panel(_ sidebar: AnyView) -> some View {
        ScrollView {
            sidebar.padding(.top, MeetNoteSidebarMetrics.top).padding(.trailing, MeetNoteSidebarMetrics.trailing)
                .padding(.bottom, MeetSpace.s300)
        }.scrollIndicators(.never).frame(width: MeetNoteSidebarMetrics.width)
            .meetShellMeasurement("note-sidebar-panel")
            // Reduce Motion: the panel fades instead of sliding.
            .transition(reduceMotion ? .opacity : .move(edge: .trailing))
    }
    private var pending: MeetNoteJump? { jump.flatMap { $0.token == landed ? nil : $0 } }
    private func note(column: MeetNoteColumn, height: CGFloat) -> some View {
        ScrollViewReader { proxy in noteScroll(column: column, height: height)
            // Covers the page background under the bar until the target line is in place.
            .opacity(pending.map { $0.token != waited } ?? false ? 0 : 1)
            .onChange(of: pending, initial: true) { _, jump in land(jump, proxy) }
            // Left Transcript before the line came: coming back later is an ordinary open.
            .onChange(of: jump?.token) { old, _ in if let old { landed = old } }
            .task(id: pending?.token) {
                guard let token = pending?.token else { return }
                try? await Task.sleep(for: MeetNoteJump.wait)
                if !Task.isCancelled { waited = token }
            }
        }
    }
    private func land(_ jump: MeetNoteJump?, _ proxy: ScrollViewProxy) {
        guard let jump else { return }
        switch jump.target {
        case .waiting: return
        case .line(let id): proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.2))
        case .top: topJump = jump.token
        }
        landed = jump.token
    }
    private func noteScroll(column: MeetNoteColumn, height: CGFloat) -> some View {
        ScrollView {
            MeetFillHeight(minHeight: fillsViewport ? max(0, height - MeetLayout.noteTop) : 0) {
                content.environment(\.meetReadingWidth, column.width)
            }
            .padding(.bottom, fillsViewport ? 0 : MeetLayout.pageBottom)
            .frame(width: column.width, alignment: .topLeading)
            .padding(.leading, column.x)
            .padding(.top, MeetLayout.noteTop)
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
                    .meetShellMeasurement("notes-hints")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, MeetSpace.s300)
            }
        }
        // ⌘R Rename and ⇧⌘C Copy transcript live in the Edit menu (`MeetWindowCommands`):
        // hidden shortcut buttons here stayed in the Accessibility tree on every tab.
    }
}

/// «Said at the meeting»: the transcript opens on the line, the first visible frame
/// already there. The screen says when the line can be shown; until then the column stays blank,
/// never longer than `wait`.
struct MeetNoteJump: Equatable {
    enum Target: Equatable { case waiting, line(AnyHashable), top }
    let token: UUID
    let target: Target
    static let wait = Duration.milliseconds(500)
}

/// Where the details cards go: beside the column while it keeps at least 532 pt
/// (pane 1024 pt, Linear style), otherwise under the title block, never over the column.
enum MeetNoteSidebarPlacement: Equatable {
    case beside, underTitle
    static func placement(paneWidth: CGFloat) -> Self {
        paneWidth - MeetNoteSidebarMetrics.width - 2 * MeetLayout.pageGutter >= MeetNoteSidebarMetrics.inlineMinimumColumn ? .beside : .underTitle
    }
}

private struct MeetNarrowPanelKey: EnvironmentKey { static let defaultValue: AnyView? = nil }
extension EnvironmentValues {
    /// The page panel when the pane is too narrow to keep it beside the column.
    var meetNarrowPanel: AnyView? {
        get { self[MeetNarrowPanelKey.self] }
        set { self[MeetNarrowPanelKey.self] = newValue }
    }
}

/// Each page puts this right after its title block, before tabs or feed. In a
/// narrow pane it shows the page panel (Properties and the other cards) there, like
/// Linear moves issue properties under the title; otherwise it takes no space.
/// The top bar panel toggle hides it as it hides the side panel.
struct MeetNarrowPanelSlot: View {
    var top: CGFloat = MeetSpace.s300
    @Environment(\.meetNarrowPanel) private var panel
    @Environment(\.meetReadingWidth) private var readingWidth
    var body: some View {
        if let panel {
            panel.frame(maxWidth: min(readingWidth, MeetNoteSidebarMetrics.width - MeetNoteSidebarMetrics.trailing), alignment: .topLeading)
                .meetShellMeasurement("note-sidebar-below")
                .padding(.top, top)
        }
    }
}

/// The note column stays centred in the window; the meeting
/// panel pushes it left only when the centred column would run under the panel,
/// and narrows it only when even that is not enough.
struct MeetNoteColumn: Equatable {
    let x: CGFloat
    let width: CGFloat
    static func frame(paneWidth: CGFloat, reserved: CGFloat) -> MeetNoteColumn {
        let gutter = MeetLayout.pageGutter
        let width = max(0, min(MeetLayout.content, paneWidth - reserved - 2 * gutter))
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
private struct MeetFillHeight: Layout {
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
