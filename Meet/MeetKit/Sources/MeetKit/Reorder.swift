import Foundation

/// Index maths for drag-to-reorder lists (Spaces in the sidebar and in Settings › Spaces).
/// A drag tracks the row's final index: the pointer over row k of the list as drawn (with
/// the dragged row already in its new place) puts the dragged row at k.
enum MeetReorder {
    /// The final index for a pointer `y` points below the top of the rows; rows repeat every
    /// `pitch` points (row height plus spacing). Above the first row is 0, below the last is the last.
    static func slot(y: CGFloat, pitch: CGFloat, count: Int) -> Int {
        guard count > 0 else { return 0 }
        guard pitch > 0, y.isFinite else { return 0 }
        return min(max(Int((y / pitch).rounded(.down)), 0), count - 1)
    }

    /// The final index for a pointer `y` over rows with individual `heights` separated by `spacing`.
    static func slot(y: CGFloat, heights: [CGFloat], spacing: CGFloat = 0) -> Int {
        guard !heights.isEmpty, y.isFinite else { return 0 }
        var bottom: CGFloat = 0
        for (index, height) in heights.enumerated() {
            bottom += max(height, 1) + (index < heights.count - 1 ? spacing : 0)
            if y < bottom { return index }
        }
        return heights.count - 1
    }

    /// `ids` with `id` taken out and put back at `index` (clamped). An unknown id leaves the order.
    static func moved<ID: Equatable>(_ ids: [ID], _ id: ID, to index: Int) -> [ID] {
        guard let from = ids.firstIndex(of: id) else { return ids }
        var next = ids
        next.remove(at: from)
        next.insert(id, at: min(max(index, 0), next.count))
        return next
    }

    /// One step up (-1) or down (+1); nil at the edge or for an unknown id, so menus can hide the item.
    static func moved<ID: Equatable>(_ ids: [ID], _ id: ID, by offset: Int) -> [ID]? {
        guard let from = ids.firstIndex(of: id), ids.indices.contains(from + offset), offset != 0 else { return nil }
        return moved(ids, id, to: from + offset)
    }

    /// A press whose pointer moved less than `slop` points is a click, not a drag.
    static func isClick(from start: CGPoint, to end: CGPoint, slop: CGFloat) -> Bool {
        hypot(end.x - start.x, end.y - start.y) < slop
    }
}
