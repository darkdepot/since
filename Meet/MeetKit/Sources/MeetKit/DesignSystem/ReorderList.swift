import SwiftUI
import AppKit
import UniformTypeIdentifiers

// Drag-to-reorder for a short list of fixed-height rows (Spaces in the sidebar and in
// Settings › Spaces), Linear-style: the whole row drags (no handle), the drag image follows
// the pointer while the other rows slide apart around a dimmed placeholder, the drop
// persists at once. AppKit starts the drag only past its movement threshold, so a click
// still reaches the row's button. The payload is a private type, visible to this process
// only: text views, Finder and other apps refuse it, and a list accepts only its own rows.

extension UTType {
    /// A row dragged inside one Meet list (declared in the app's Info.plist).
    static let meetReorderRow = UTType(exportedAs: "io.darkdepot.meet.reorder-row")
}

protocol MeetReorderID: Hashable, Sendable {
    var reorderPayload: String { get }
    init?(reorderPayload: String)
}
extension UUID: MeetReorderID {
    var reorderPayload: String { uuidString }
    init?(reorderPayload: String) { self.init(uuidString: reorderPayload) }
}
extension String: MeetReorderID {
    var reorderPayload: String { self }
    init?(reorderPayload: String) { self = reorderPayload }
}
/// Tracks the single in-process reorder drag so a stale `dragging` left after dropping
/// outside one list cannot match a drag started in another list on the same page.
@MainActor enum MeetReorderSession {
    struct Active: Equatable { let listID: UUID; let itemID: String }
    static var active: Active?
}

struct MeetReorderList<Item: Identifiable, Row: View>: View where Item.ID: MeetReorderID {
    let items: [Item]
    /// Default row height; individual measured heights override this when a row expands.
    let rowHeight: CGFloat
    var spacing: CGFloat = 0
    /// Extra drop area below the last row that takes no layout space (the empty sidebar
    /// below Spaces): a drop there puts the row last.
    var dropTail: CGFloat = 0
    /// Inset of the empty slot inside the row (a list inside a card keeps the slot off its edges).
    var slotInset: CGFloat = 0
    /// Optional coordinate space attached to the list so row hit targets share `tapPoint`'s coordinates.
    var coordinateSpace: AnyHashable? = nil
    var clickSlop: CGFloat = MeetReorderMetrics.clickSlop
    /// False for a row with an open text editor so dragging to select text never starts a reorder.
    var canDrag: (Item) -> Bool = { _ in true }
    /// The drop: the dragged row's final index in `items`; true when the order changed.
    let move: (Item.ID, Int) -> Bool
    /// A press that moved less than the drag threshold: AppKit already began a drag, so the
    /// row's own click never fires; this stands in for it (nil: nothing).
    var tap: ((Item.ID) -> Void)? = nil
    /// Same jittery click with its list-local start point for rows with multiple hit targets.
    var tapPoint: ((Item.ID, CGPoint) -> Void)? = nil
    var testHooks: ((_ preview: @escaping (Item.ID) -> AnyView?, _ jitterTap: @escaping (Item.ID, CGPoint) -> Void) -> Void)? = nil
    /// The row at its drawn index; `lifted` is the dragged row's placeholder.
    @ViewBuilder let row: (_ item: Item, _ index: Int, _ lifted: Bool) -> Row
    @State private var listID = UUID()
    @State private var dragging: Item.ID?
    @State private var target: Int?
    @State private var dropped = false
    @State private var start: CGPoint?
    @State private var width: CGFloat = 0
    @State private var heights: [Item.ID: CGFloat] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    /// `drag` draws a drag in progress (renders): that row's placeholder at that index.
    init(items: [Item], rowHeight: CGFloat, spacing: CGFloat = 0, dropTail: CGFloat = 0, slotInset: CGFloat = 0,
         drag: (id: Item.ID, index: Int)? = nil, coordinateSpace: AnyHashable? = nil,
         clickSlop: CGFloat = MeetReorderMetrics.clickSlop,
         canDrag: @escaping (Item) -> Bool = { _ in true },
         move: @escaping (Item.ID, Int) -> Bool, tap: ((Item.ID) -> Void)? = nil,
         tapPoint: ((Item.ID, CGPoint) -> Void)? = nil,
         testHooks: ((_ preview: @escaping (Item.ID) -> AnyView?, _ jitterTap: @escaping (Item.ID, CGPoint) -> Void) -> Void)? = nil,
         @ViewBuilder row: @escaping (_ item: Item, _ index: Int, _ lifted: Bool) -> Row) {
        self.items = items; self.rowHeight = rowHeight; self.spacing = spacing; self.dropTail = dropTail; self.slotInset = slotInset
        self.coordinateSpace = coordinateSpace; self.clickSlop = clickSlop; self.canDrag = canDrag
        self.move = move; self.tap = tap; self.tapPoint = tapPoint; self.testHooks = testHooks; self.row = row
        _dragging = State(initialValue: drag?.id); _target = State(initialValue: drag?.index)
    }

    var body: some View {
        let ids = items.map(\.id)
        let order = Self.order(ids, dragging: dragging, target: target)
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let rowHeights = ids.map { heights[$0] ?? rowHeight }
        let stack = VStack(alignment: .leading, spacing: spacing) {
            ForEach(Array(order.enumerated()), id: \.element) { index, id in
                if let item = byID[id] {
                    let lifted = target != nil && dragging == id
                    // Wonder Motion M2a: the row's future place is an empty filled slot, not a dimmed copy.
                    // Drawn over the row (not opacity 0), so VoiceOver still reads the dragged row.
                    row(item, index, lifted)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights[id] = $0 }
                        .overlay { if lifted { slot } }
                        .onDrag {
                            guard canDrag(item) else { return NSItemProvider() }
                            MeetReorderSession.active = .init(listID: listID, itemID: id.reorderPayload)
                            dragging = id; target = nil; dropped = false; start = nil
                            return Self.provider(id)
                        } preview: { card(row(item, index, false), height: heights[id] ?? rowHeight) }
                }
            }
        }
        Group {
            if let coordinateSpace { stack.coordinateSpace(name: coordinateSpace) } else { stack }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .padding(.bottom, dropTail)
        .contentShape(Rectangle())
        .onDrop(of: [.meetReorderRow], delegate: MeetReorderDropDelegate(listID: listID, ids: ids, heights: rowHeights, spacing: spacing,
                                                                         clickSlop: clickSlop, dragging: $dragging, target: $target, dropped: $dropped,
                                                                         start: $start, move: move, tap: tap, tapPoint: tapPoint))
        .padding(.bottom, -dropTail)
        .animation(reduceMotion ? nil : .snappy(duration: MeetReorderMetrics.slide), value: order)
        // A dropped row stays drawn in place until the store reports the new order (the
        // database observation lands a moment after the write), so it never snaps back.
        .onChange(of: ids) { _, _ in if dragging != nil, target != nil, !isTracking { dragging = nil; target = nil } }
        .onAppear {
            testHooks?({ id in
                guard let idx = items.firstIndex(where: { $0.id == id }) else { return nil }
                return AnyView(card(row(items[idx], idx, false), height: heights[id] ?? rowHeight))
            }, { id, start in
                guard MeetReorder.isClick(from: start, to: CGPoint(x: start.x + 2, y: start.y + 1), slop: clickSlop) else { return }
                tap?(id); tapPoint?(id, start)
            })
        }
    }
    private var slot: some View {
        RoundedRectangle(cornerRadius: MeetRadius.item)
            .fill((colorScheme == .light ? MeetColor.chipHover : .bgHover).color)
            .padding(slotInset)
    }
    /// The lifted row: a solid card with the popover shadow (M2a). macOS may draw it slightly translucent.
    private func card(_ content: Row, height: CGFloat) -> some View {
        let light = colorScheme == .light
        return content
            .frame(width: max(width, 1), height: height)
            .background((light ? MeetColor.bgWindow : .glassSheet).color, in: RoundedRectangle(cornerRadius: MeetRadius.item))
            .overlay(RoundedRectangle(cornerRadius: MeetRadius.item)
                .strokeBorder((light ? MeetColor.borderCard : .borderSubtle).color, lineWidth: MeetBorder.hairline))
            .shadow(color: (light ? MeetColor.shadowPopoverKey : .shadowPopover).color, radius: 1, y: 1)
            .shadow(color: (light ? MeetColor.shadowPopover : .shadowPanel).color, radius: 12, y: 8)
            .padding(MeetReorderMetrics.previewInset)
            .environment(\.colorScheme, colorScheme)
            .environment(\.meetReorderPreview, true)
    }
    /// True while a drag is over the list; false once dropped.
    private var isTracking: Bool { dropped == false }

    /// The order as drawn: the dragged row already at its target while the pointer is over the list.
    static func order(_ ids: [Item.ID], dragging: Item.ID?, target: Int?) -> [Item.ID] {
        guard let dragging, let target else { return ids }
        return MeetReorder.moved(ids, dragging, to: target)
    }

    static func provider(_ id: Item.ID) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.meetReorderRow.identifier, visibility: .ownProcess) { done in
            done(Data(id.reorderPayload.utf8), nil)
            return nil
        }
        return provider
    }
}

enum MeetReorderMetrics {
    static let slide: Double = 0.18
    /// Room around the drag preview so its shadow is not clipped.
    static let previewInset: CGFloat = 24
    /// Under this much pointer travel a drag counts as a click (absorbs 1-2 pt click jitter).
    static let clickSlop: CGFloat = 4
    /// Empty sidebar area below the last space that still accepts a drop.
    static let sidebarDropTail: CGFloat = 96
}

/// Tracks the pointer over the list and drops the row there. Only a row of this list
/// (the one that started the drag here) is accepted; leaving the list restores the order.
struct MeetReorderDropDelegate<ID: MeetReorderID>: DropDelegate {
    let listID: UUID
    let ids: [ID]
    let heights: [CGFloat]
    let spacing: CGFloat
    var clickSlop: CGFloat = MeetReorderMetrics.clickSlop
    @Binding var dragging: ID?
    @Binding var target: Int?
    @Binding var dropped: Bool
    /// The first pointer location seen over the list in this drag (about where it began).
    @Binding var start: CGPoint?
    let move: (ID, Int) -> Bool
    var tap: ((ID) -> Void)?
    var tapPoint: ((ID, CGPoint) -> Void)?

    static func accepts(listID: UUID, dragging: ID?, ids: [ID], active: MeetReorderSession.Active?) -> Bool {
        guard let dragging, ids.contains(dragging) else { return false }
        return active == .init(listID: listID, itemID: dragging.reorderPayload)
    }

    func validateDrop(info: DropInfo) -> Bool {
        Self.accepts(listID: listID, dragging: dragging, ids: ids, active: MeetReorderSession.active)
            && info.hasItemsConforming(to: [.meetReorderRow])
    }
    func dropEntered(info: DropInfo) { if validateDrop(info: info) { track(info) } }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info) else {
            if target != nil { target = nil }
            return DropProposal(operation: .forbidden)
        }
        track(info)
        return DropProposal(operation: .move)
    }
    func dropExited(info: DropInfo) { if !dropped { target = nil } }
    func performDrop(info: DropInfo) -> Bool {
        guard validateDrop(info: info), let id = dragging else { return false }
        if let start, MeetReorder.isClick(from: start, to: info.location, slop: clickSlop) {
            // A jittery click: put the row back and run the click it swallowed.
            if MeetReorderSession.active?.listID == listID { MeetReorderSession.active = nil }
            dragging = nil; target = nil; self.start = nil
            tap?(id); tapPoint?(id, start)
            return true
        }
        let index = MeetReorder.slot(y: info.location.y, heights: heights, spacing: spacing)
        guard let provider = info.itemProviders(for: [.meetReorderRow]).first else { return false }
        // The payload must be the row this list started dragging (another window's list keeps its own state).
        dropped = true
        let finish = { (payload: ID?) in
            if MeetReorderSession.active?.listID == listID { MeetReorderSession.active = nil }
            let moved = payload == id && move(id, index)
            if moved, target == index {
                // Cleared by the list when the new order arrives; a store that never reports it still lets go.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if dropped, dragging == id { dragging = nil; target = nil } }
            } else {
                dragging = nil; target = nil
            }
        }
        _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.meetReorderRow.identifier) { data, _ in
            let payload = data.flatMap { String(data: $0, encoding: .utf8) }.flatMap(ID.init(reorderPayload:))
            DispatchQueue.main.async { finish(payload) }
        }
        return true
    }
    private func track(_ info: DropInfo) {
        guard let dragging, ids.contains(dragging) else { return }
        if start == nil { start = info.location }
        let index = MeetReorder.slot(y: info.location.y, heights: heights, spacing: spacing)
        if target != index {
            // A light trackpad tick each time the gap moves to a new slot (like Keynote snapping).
            if target != nil { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
            target = index
        }
    }
}

extension View {
    /// Measures a row's hit target in the list's coordinate space, skipping the offscreen drag preview copy.
    func meetReorderHitFrame<Space: Hashable>(in space: Space, update: @escaping (CGRect) -> Void) -> some View {
        modifier(MeetReorderHitFrameModifier(space: space, update: update))
    }

    /// VoiceOver Move up / Move down, offered only where the row can move (as the row menu does).
    func meetMoveActions(up: Bool, down: Bool, move: @escaping (Int) -> Void) -> some View {
        accessibilityActions {
            if up { Button("Move up") { move(-1) } }
            if down { Button("Move down") { move(1) } }
        }
    }
}

private struct MeetReorderPreviewKey: EnvironmentKey { static let defaultValue = false }
private extension EnvironmentValues {
    var meetReorderPreview: Bool {
        get { self[MeetReorderPreviewKey.self] }
        set { self[MeetReorderPreviewKey.self] = newValue }
    }
}

private struct MeetReorderHitFrameModifier<Space: Hashable>: ViewModifier {
    let space: Space
    let update: (CGRect) -> Void
    @Environment(\.meetReorderPreview) private var isPreview
    func body(content: Content) -> some View {
        if isPreview {
            content
        } else {
            content.onGeometryChange(for: CGRect.self) { $0.frame(in: .named(space)) } action: { update($0) }
        }
    }
}

extension SpacesModel {
    /// Drag, the Move up/down menu items and VoiceOver actions: writes, then tells VoiceOver where the space landed.
    @discardableResult func moveAnnounced(_ id: UUID, to index: Int) -> Bool {
        let ids = spaces.map(\.id), name = space(id)?.name ?? ""
        guard move(id, to: index) else { return false }
        let next = MeetReorder.moved(ids, id, to: index)
        let position = (next.firstIndex(of: id) ?? 0) + 1
        AccessibilityNotification.Announcement("\(name) moved to position \(position) of \(next.count)").post()
        return true
    }
    func moveAnnounced(_ id: UUID, by offset: Int) {
        guard let next = MeetReorder.moved(spaces.map(\.id), id, by: offset), let index = next.firstIndex(of: id) else { return }
        moveAnnounced(id, to: index)
    }
}
