import SwiftUI

/// Keeps the last Add control in the same ordered, wrapping row as the links.
struct MeetLinkFlow: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width, subviews: subviews).size
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arrangement = arrange(width: bounds.width, subviews: subviews)
        for (view, frame) in zip(subviews, arrangement.frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       proposal: ProposedViewSize(frame.size))
        }
    }
    private func arrange(width: CGFloat?, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        let finiteWidth = width.flatMap { $0.isFinite ? max(0, $0) : nil }
        let available = finiteWidth ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, used: CGFloat = 0
        var frames: [CGRect] = []
        for view in subviews {
            let ideal = view.sizeThatFits(.unspecified)
            let size = ideal.width > available ? view.sizeThatFits(ProposedViewSize(width: available, height: nil)) : ideal
            if x > 0, x + size.width > available {
                x = 0; y += rowHeight + MeetNoteLinkMetrics.rowGap; rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            used = max(used, x + size.width)
            rowHeight = max(rowHeight, size.height)
            x += size.width + MeetSpace.s025
        }
        return (CGSize(width: finiteWidth ?? used, height: y + rowHeight), frames)
    }
}
