import SwiftUI

struct SummarySettingsScreen: View {
    @ObservedObject var model: GeneralSettingsModel
    @State private var focused = false

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpace.s300) {
            DSSettingsPageHeader(title: "Summary")
            DSSettingsCard {
                DSCardContent {
                    HStack(alignment: .top, spacing: DSSpace.s200) {
                        DSCardHeading(title: "Summary prompt", detail: "Copy prompt on a meeting copies this text. {title}, {date} and {id} become that meeting’s details.")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        DSButton(title: "Reset to default", variant: .secondary, size: .sm, action: model.resetSummaryPrompt)
                            .disabled(!model.canResetSummaryPrompt)
                    }
                    SummaryPromptField(text: $model.summaryPrompt, focused: $focused)
                        .padding(.horizontal, DSSpace.s150).padding(.vertical, DSSpace.s125)
                        .frame(minHeight: SummaryPromptField.minimumHeight, alignment: .topLeading)
                        .background(DSColor.bgMain.color, in: RoundedRectangle(cornerRadius: DSRadius.popover))
                        .overlay(RoundedRectangle(cornerRadius: DSRadius.popover)
                            .strokeBorder(DSColor.borderStrong.color, lineWidth: DSBorder.hairline))
                        .dsFocus(focused, radius: DSRadius.popover)
                }
            }
        }.padding(.top, DSSettingsMetrics.top - DSLayout.pageTop)
    }
}
