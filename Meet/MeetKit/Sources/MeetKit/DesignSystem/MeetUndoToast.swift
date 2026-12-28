import SwiftUI

// The shared Undo toast, Linear style: a small card at the bottom centre with what
// happened, «Undo» and its shortcut. Every undoable action shows it from `MeetUndo`;
// the motion pass animates it here: in from the bottom edge, out the same way.

enum MeetUndoToastMetrics {
    static let bottom: CGFloat = MeetSpace.s300
    static let maxWidth: CGFloat = 420
}

struct MeetUndoToast: View {
    let undo: MeetUndo
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: MeetUndo.Toast?
    @State private var presented = false
    @State private var clearTask: Task<Void, Never>?
    private var hiddenOffset: CGFloat { MeetSize.controlLg + MeetUndoToastMetrics.bottom }

    var body: some View {
        ZStack(alignment: .bottom) {
            if let toast = undo.toast ?? shown {
                MeetUndoToastCard(message: toast.message, working: toast.working, undo: undo.undoToast, close: { undo.dismiss(toast.id) })
                    .onHover { undo.hold($0) }
                    .padding(.bottom, MeetUndoToastMetrics.bottom).padding(.horizontal, MeetSpace.s200)
                    .animation(presented ? MeetMotion.toastIn : MeetMotion.toastOut) { content in
                        content.opacity(presented ? 1 : 0).offset(y: presented || reduceMotion ? 0 : hiddenOffset)
                    }
                    .allowsHitTesting(undo.toast != nil).accessibilityHidden(undo.toast == nil)
                    .onAppear { if undo.toast != nil { presented = true } }
            }
        }
        .onChange(of: undo.toast, initial: true) { _, next in
            clearTask?.cancel(); clearTask = nil
            if let next {
                let mounted = shown != nil; shown = next
                if mounted { presented = true }
            } else if shown != nil {
                presented = false
                clearTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(250))
                    if !Task.isCancelled, undo.toast == nil { shown = nil }
                }
            }
        }
        .onDisappear { clearTask?.cancel(); clearTask = nil }
    }
}

/// The card alone (component gallery and the window's toast).
struct MeetUndoToastCard: View {
    let message: String
    var working = false
    var undo: () -> Void = {}
    var close: () -> Void = {}
    var body: some View {
        HStack(spacing: MeetSpace.s150) {
            if working { MeetSpinner(color: .textSecondary) }
            Text(message).meetText(.footnote).foregroundStyle(MeetColor.textPrimary.color).lineLimit(1).truncationMode(.middle)
            if !working { actions }
        }
        // The same height with or without the buttons.
        .frame(minHeight: MeetSize.controlSm)
        .padding(.leading, MeetSpace.s200).padding(.trailing, working ? MeetSpace.s200 : MeetSpace.s075)
        .padding(.vertical, MeetSpace.s075)
        .meetMaxWidth(MeetUndoToastMetrics.maxWidth)
        .background(MeetColor.bgSurface.color, in: Capsule())
        .overlay(Capsule().strokeBorder(MeetColor.borderTertiary.color, lineWidth: MeetBorder.hairline))
        .contentShape(Capsule())
        .compositingGroup()
        .shadow(color: MeetColor.shadowPopover.color, radius: MeetLayout.shadowRadius, y: MeetLayout.shadowY)
        .environment(\.meetSurface, .bgSurface)
        .accessibilityElement(children: .contain).accessibilityLabel(message)
        .accessibilityIdentifier("undo-toast")
    }

    @ViewBuilder private var actions: some View {
        Button(action: undo) {
            HStack(spacing: MeetSpace.s075) {
                Text("Undo").meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color)
                Text("⌘Z").meetText(.caption).foregroundStyle(MeetColor.textTertiary.color)
            }
        }.buttonStyle(MeetButtonStyle(variant: .secondary, size: .sm, horizontalPadding: MeetSpace.s125))
            .fixedSize()
            .help("Undo (⌘Z)").accessibilityLabel("Undo").accessibilityIdentifier("undo-toast-undo")
        MeetButton(variant: .ghost, size: .sm, icon: .actionClose, iconSize: MeetSize.iconSm, action: close)
            .accessibilityLabel("Dismiss").help("Dismiss")
    }
}

/// Caps width without stretching narrower content to the limit.
private struct MaxWidthLayout: Layout {
    let maxWidth: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let limit = proposal.width.map { min($0, maxWidth) } ?? maxWidth
        let size = subview.sizeThatFits(ProposedViewSize(width: limit, height: proposal.height))
        return CGSize(width: min(size.width, limit), height: size.height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: ProposedViewSize(bounds.size))
    }
}
private extension View {
    func meetMaxWidth(_ maxWidth: CGFloat) -> some View { MaxWidthLayout(maxWidth: maxWidth) { self } }
}
