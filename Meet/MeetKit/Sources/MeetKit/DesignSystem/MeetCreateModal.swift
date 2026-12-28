import SwiftUI

/// Shared create modal, Linear's «New issue» pattern: a header with what is
/// being made on the left and × on the right, the fields, then a footer with options on
/// the left and the primary button on the right (⌘↩). Esc, × and a click on the scrim close it.
struct MeetCreateModal<Header: View, Fields: View, Options: View>: View {
    var width: CGFloat
    var top: CGFloat = MeetPromisesMetrics.composerTop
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
        MeetPromiseSheet(width: width, top: top, isCreateForm: true, dismiss: dismiss) {
            VStack(alignment: .leading, spacing: .zero) {
                HStack(spacing: MeetSpace.s075) {
                    header
                    Spacer(minLength: 0)
                    MeetPromiseIconButton(icon: .actionClose, label: "Close", action: dismiss)
                }.padding(.leading, MeetSpace.s250).padding(.trailing, MeetSpace.s200).frame(height: MeetPromisesMetrics.composerHeader)
                VStack(alignment: .leading, spacing: MeetSpace.s100) { fields }
                    .padding(.horizontal, MeetSpace.s250).padding(.top, MeetSpace.s050).padding(.bottom, MeetSpace.s200)
                HStack(spacing: MeetSpace.s150) {
                    // Options fill the room left of the button and sit next to it, as in Linear.
                    HStack(spacing: MeetSpace.s150) { options }.frame(maxWidth: .infinity, alignment: .trailing)
                    MeetButton(title: primaryTitle, variant: .primary, size: .md, action: submit)
                        .disabled(!canSubmit).help(submitHelp)
                        .meetModalShortcut(KeyboardShortcut(.return, modifiers: .command))
                }.padding(.horizontal, MeetSpace.s200).frame(height: MeetPromisesMetrics.composerFooter)
                    .overlay(alignment: .top) { MeetColor.borderSubtle.color.frame(height: MeetBorder.hairline) }
                    .meetShellMeasurement("create-modal-footer")
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel(label)
    }
}

/// The header's caption when nothing else names the modal («New space»).
struct MeetCreateModalTitle: View {
    let title: String
    var body: some View { Text(title).meetText(.footnoteStrong).foregroundStyle(MeetColor.textSecondary.color) }
}
