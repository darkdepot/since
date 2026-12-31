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
    @State private var focusTracker = DSDialogFocusTracker()
    @State private var closeHover = false

    var body: some View {
        ZStack {
            DSScrim(action: done)
            card.padding(DSSpace.s300)
        }
        .background {
            DSDialogHost(dismiss: done, primaryAction: done, focusTracker: focusTracker).allowsHitTesting(false)
        }
        .dsModalExit(done)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: DSSpace.s200) {
            HStack(alignment: .top, spacing: DSSpace.s150) {
                VStack(alignment: .leading, spacing: DSSpace.s025) {
                    Text(Self.title).dsText(.title3).foregroundStyle(DSColor.textPrimary.color)
                    Text(Self.subtitle).dsText(.footnote).foregroundStyle(DSColor.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button(action: done) {
                    DSIconView(icon: .actionClose, size: DSSize.iconSm)
                        .foregroundStyle((closeHover ? DSColor.textPrimary : .textSecondary).color)
                        .frame(width: RestoreTrimmedMetrics.close, height: RestoreTrimmedMetrics.close)
                        .background((closeHover ? DSColor.bgActive : .bgHover).color, in: Circle())
                        .contentShape(Circle())
                }.buttonStyle(.plain).dsHover($closeHover).help("Close").accessibilityLabel("Close")
            }
            rows
            DSInlineError(message: list.error)
            HStack(spacing: DSSpace.s150) {
                Text(Self.footer).dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
                Spacer(minLength: 0)
                DSButton(title: "Done", variant: .primary, action: done).dsModalShortcut(.defaultAction)
                    .accessibilityIdentifier("restore-trimmed-done").dsShellMeasurement("restore-trimmed-done")
            }
        }
        .environment(\.dsDialogFocus, focusTracker)
        .padding(DSSpace.s250).frame(width: RestoreTrimmedMetrics.width, alignment: .leading)
        .background(DSColor.bgSurface.color, in: RoundedRectangle(cornerRadius: DSRadius.popover))
        .overlay(RoundedRectangle(cornerRadius: DSRadius.popover).strokeBorder(DSColor.borderTertiary.color, lineWidth: DSBorder.hairline))
        .compositingGroup()
        .shadow(color: DSColor.shadowPopover.color, radius: DSLayout.shadowRadius, y: DSLayout.shadowY)
        .accessibilityElement(children: .contain).accessibilityLabel(Self.title)
        .accessibilityIdentifier("restore-trimmed")
    }

    @ViewBuilder private var rows: some View {
        if list.loading && list.rows.isEmpty {
            HStack { DSSpinner(color: .textSecondary); Spacer(minLength: 0) }.frame(height: DSSize.controlLg)
        } else if !list.rows.isEmpty {
            // Many cuts scroll inside the sheet; the header and Done stay in the window.
            ViewThatFits(in: .vertical) {
                table
                ScrollView { table }.scrollBounceBehavior(.basedOnSize)
            }
            .clipShape(RoundedRectangle(cornerRadius: DSRadius.panel))
            .background(DSColor.bgSurface.color, in: RoundedRectangle(cornerRadius: DSRadius.panel))
            .overlay(RoundedRectangle(cornerRadius: DSRadius.panel).strokeBorder(DSColor.borderSubtle.color, lineWidth: DSBorder.hairline))
            .dsShellMeasurement("restore-trimmed-rows")
        }
    }

    private var table: some View {
        VStack(spacing: .zero) {
            ForEach(Array(list.rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { DSColor.borderSubtle.color.frame(height: DSBorder.hairline) }
                HStack(spacing: DSSpace.s150) {
                    VStack(alignment: .leading, spacing: DSSpace.s025) {
                        Text(row.title).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color)
                        Text(row.detail).dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
                    }
                    Spacer(minLength: 0)
                    if list.restoring == row.id {
                        DSButton(title: list.buttonTitle(row.id), variant: .secondary, size: .sm, icon: .statusLoader,
                                   iconSize: DSSize.iconSm) {}
                            .accessibilityLabel(list.buttonTitle(row.id))
                    } else {
                        DSButton(title: list.buttonTitle(row.id), variant: .secondary, size: .sm) {
                            Task { await list.restore(row.id) }
                        }
                        .disabled(list.restoring != nil)
                        .accessibilityLabel("Restore " + row.title)
                    }
                }.padding(.horizontal, DSSpace.s150).padding(.vertical, DSSpace.s125)
            }
        }
    }
}
