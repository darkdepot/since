import SwiftUI

struct SummarySettingsScreen: View {
    @ObservedObject var model: GeneralSettingsModel
    @State private var focused = false

    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s300) {
            MeetSettingsPageHeader(title: "Summary")
            MeetSettingsCard {
                MeetCardContent {
                    HStack(alignment: .top, spacing: MeetSpace.s200) {
                        MeetCardHeading(title: "Summary prompt", detail: "Copy prompt on a meeting copies this text. {title}, {date} and {id} become that meeting’s details.")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        MeetButton(title: "Reset to default", variant: .secondary, size: .sm, action: model.resetSummaryPrompt)
                            .disabled(!model.canResetSummaryPrompt)
                    }
                    SummaryPromptField(text: $model.summaryPrompt, focused: $focused)
                        .padding(.horizontal, MeetSpace.s150).padding(.vertical, MeetSpace.s125)
                        .frame(minHeight: SummaryPromptField.minimumHeight, alignment: .topLeading)
                        .background(MeetColor.bgMain.color, in: RoundedRectangle(cornerRadius: MeetRadius.popover))
                        .overlay(RoundedRectangle(cornerRadius: MeetRadius.popover)
                            .strokeBorder(MeetColor.borderStrong.color, lineWidth: MeetBorder.hairline))
                        .meetFocus(focused, radius: MeetRadius.popover)
                }
            }
        }.padding(.top, MeetSettingsMetrics.top - MeetLayout.pageTop)
    }
}
