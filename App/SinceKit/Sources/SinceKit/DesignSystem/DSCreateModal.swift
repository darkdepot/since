import SwiftUI

/// Shared create modal, Linear's «New issue» pattern: a header with what is
/// being made on the left and × on the right, the fields, then a footer with options on
/// the left and the primary button on the right (⌘↩). Esc, × and a click on the scrim close it.
struct DSCreateModal<Header: View, Fields: View, Options: View>: View {
    var width: CGFloat
    var top: CGFloat = DSPromisesMetrics.composerTop
    let label: String
    let primaryTitle: String
    var canSubmit = true
    var submitHelp = ""
    var dismiss: () -> Void
    var submit: () -> Void
    @ViewBuilder var header: Header
    @ViewBuilder var fields: Fields
    @ViewBuilder var options: Options
    var body: some View {
        DSPromiseSheet(width: width, top: top, isCreateForm: true, dismiss: dismiss) {
            VStack(alignment: .leading, spacing: .zero) {
                HStack(spacing: DSSpace.s075) {
                    header
                    Spacer(minLength: 0)
                    DSPromiseIconButton(icon: .actionClose, label: "Close", action: dismiss)
                }.padding(.leading, DSSpace.s250).padding(.trailing, DSSpace.s200).frame(height: DSPromisesMetrics.composerHeader)
                VStack(alignment: .leading, spacing: DSSpace.s100) { fields }
                    .padding(.horizontal, DSSpace.s250).padding(.top, DSSpace.s050).padding(.bottom, DSSpace.s200)
                HStack(spacing: DSSpace.s150) {
                    // Options fill the room left of the button and sit next to it, as in Linear.
                    HStack(spacing: DSSpace.s150) { options }.frame(maxWidth: .infinity, alignment: .trailing)
                    DSButton(title: primaryTitle, variant: .primary, size: .md, action: submit)
                        .disabled(!canSubmit).help(submitHelp)
                        .dsModalShortcut(KeyboardShortcut(.return, modifiers: .command))
                }.padding(.horizontal, DSSpace.s200).frame(height: DSPromisesMetrics.composerFooter)
                    .overlay(alignment: .top) { DSColor.borderSubtle.color.frame(height: DSBorder.hairline) }
                    .dsShellMeasurement("create-modal-footer")
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel(label)
    }
}

/// The header's caption when nothing else names the modal («New space»).
struct DSCreateModalTitle: View {
    let title: String
    var body: some View { Text(title).dsText(.footnoteStrong).foregroundStyle(DSColor.textSecondary.color) }
}
