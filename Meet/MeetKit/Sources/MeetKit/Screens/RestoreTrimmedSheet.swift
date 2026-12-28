import SwiftUI

enum RestoreTrimmedMetrics {
    /// Screen 11: the sheet is 560 wide.
    static let width: CGFloat = 560
    static let close: CGFloat = 32
}

/// Every cut part still on this Mac with its dates; any one returns in any order.
struct RestoreTrimmedSheet: View {
    static let title = "Restore trimmed"
    static let subtitle = "Each cut part stays on this Mac until its date, then it is deleted."
    static let footer = "Your edits made after the cut are kept."

    let list: RestoreTrimmedModel
    let done: () -> Void
    @State private var focusTracker = MeetDialogFocusTracker()
    @State private var closeHover = false

    var body: some View {
        ZStack {
            MeetScrim(action: done)
            card.padding(MeetSpace.s300)
        }
        .background {
            MeetDialogHost(dismiss: done, primaryAction: done, focusTracker: focusTracker).allowsHitTesting(false)
        }
        .meetModalExit(done)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s200) {
            HStack(alignment: .top, spacing: MeetSpace.s150) {
                VStack(alignment: .leading, spacing: MeetSpace.s025) {
                    Text(Self.title).meetText(.title3).foregroundStyle(MeetColor.textPrimary.color)
                    Text(Self.subtitle).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button(action: done) {
                    MeetIconView(icon: .actionClose, size: MeetSize.iconSm)
                        .foregroundStyle((closeHover ? MeetColor.textPrimary : .textSecondary).color)
                        .frame(width: RestoreTrimmedMetrics.close, height: RestoreTrimmedMetrics.close)
                        .background((closeHover ? MeetColor.bgActive : .bgHover).color, in: Circle())
                        .contentShape(Circle())
                }.buttonStyle(.plain).meetHover($closeHover).help("Close").accessibilityLabel("Close")
            }
            rows
            MeetInlineError(message: list.error)
            HStack(spacing: MeetSpace.s150) {
                Text(Self.footer).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
                Spacer(minLength: 0)
                MeetButton(title: "Done", variant: .primary, action: done).meetModalShortcut(.defaultAction)
                    .accessibilityIdentifier("restore-trimmed-done").meetShellMeasurement("restore-trimmed-done")
            }
        }
        .environment(\.meetDialogFocus, focusTracker)
        .padding(MeetSpace.s250).frame(width: RestoreTrimmedMetrics.width, alignment: .leading)
        .background(MeetColor.bgSurface.color, in: RoundedRectangle(cornerRadius: MeetRadius.popover))
        .overlay(RoundedRectangle(cornerRadius: MeetRadius.popover).strokeBorder(MeetColor.borderTertiary.color, lineWidth: MeetBorder.hairline))
        .compositingGroup()
        .shadow(color: MeetColor.shadowPopover.color, radius: MeetLayout.shadowRadius, y: MeetLayout.shadowY)
        .accessibilityElement(children: .contain).accessibilityLabel(Self.title)
        .accessibilityIdentifier("restore-trimmed")
    }

    @ViewBuilder private var rows: some View {
        if list.loading && list.rows.isEmpty {
            HStack { MeetSpinner(color: .textSecondary); Spacer(minLength: 0) }.frame(height: MeetSize.controlLg)
        } else if !list.rows.isEmpty {
            // Many cuts scroll inside the sheet; the header and Done stay in the window.
            ViewThatFits(in: .vertical) {
                table
                ScrollView { table }.scrollBounceBehavior(.basedOnSize)
            }
            .clipShape(RoundedRectangle(cornerRadius: MeetRadius.panel))
            .background(MeetColor.bgSurface.color, in: RoundedRectangle(cornerRadius: MeetRadius.panel))
            .overlay(RoundedRectangle(cornerRadius: MeetRadius.panel).strokeBorder(MeetColor.borderSubtle.color, lineWidth: MeetBorder.hairline))
            .meetShellMeasurement("restore-trimmed-rows")
        }
    }

    private var table: some View {
        VStack(spacing: .zero) {
            ForEach(Array(list.rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { MeetColor.borderSubtle.color.frame(height: MeetBorder.hairline) }
                HStack(spacing: MeetSpace.s150) {
                    VStack(alignment: .leading, spacing: MeetSpace.s025) {
                        Text(row.title).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color)
                        Text(row.detail).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
                    }
                    Spacer(minLength: 0)
                    if list.restoring == row.id {
                        MeetButton(title: list.buttonTitle(row.id), variant: .secondary, size: .sm, icon: .statusLoader,
                                   iconSize: MeetSize.iconSm) {}
                            .accessibilityLabel(list.buttonTitle(row.id))
                    } else {
                        MeetButton(title: list.buttonTitle(row.id), variant: .secondary, size: .sm) {
                            Task { await list.restore(row.id) }
                        }
                        .disabled(list.restoring != nil)
                        .accessibilityLabel("Restore " + row.title)
                    }
                }.padding(.horizontal, MeetSpace.s150).padding(.vertical, MeetSpace.s125)
            }
        }
    }
}
