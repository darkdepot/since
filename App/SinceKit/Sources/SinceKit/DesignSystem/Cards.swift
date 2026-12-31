import SwiftUI

enum MeetSettingsMetrics {
    static let top: CGFloat = 46
    static let accountTop: CGFloat = 14
    static let calendarSquare: CGFloat = 10
    static let calendarSquareRadius: CGFloat = 3
    static let appearanceRadius: CGFloat = 9
    static let appearanceButtonRadius: CGFloat = 7
    static let calendarRowHeight: CGFloat = 48
    static let modelProgressWidth: CGFloat = 120
}
struct MeetSettingsCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(MeetColor.bgSurface.color, in: RoundedRectangle(cornerRadius: MeetRadius.popover))
            .overlay(RoundedRectangle(cornerRadius: MeetRadius.popover).strokeBorder(MeetColor.borderSubtle.color, lineWidth: MeetBorder.hairline))
            .environment(\.meetSurface, .bgSurface)
    }
}
struct MeetCardDivider: View {
    var inset: CGFloat = MeetSpace.s250
    var color: MeetColor = .borderSubtle
    @Environment(\.displayScale) private var displayScale
    var body: some View {
        Rectangle().fill(color.color)
            .frame(height: 1 / max(displayScale, 1))
            .padding(.horizontal, inset)
    }
}
struct MeetSettingsGroupHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(spacing: MeetSpace.s100) {
            Text(title).meetText(.captionStrong).foregroundStyle(MeetColor.textSecondary.color)
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
    }
}
extension MeetSettingsGroupHeader where Trailing == EmptyView {
    init(title: String) { self.init(title: title) { EmptyView() } }
}
struct MeetRowDescription: View {
    let text: String
    var body: some View {
        Text(text).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color).fixedSize(horizontal: false, vertical: true)
    }
}
struct MeetSettingsRow<Accessory: View>: View {
    let title: String
    var detail: String? = nil
    var secondaryDetail: String? = nil
    var status: MeetConnectionStatus? = nil
    var icon: MeetIcon? = nil
    @ViewBuilder var accessory: Accessory
    var body: some View {
        HStack(spacing: MeetSpace.s200) {
            VStack(alignment: .leading, spacing: MeetSpace.s025) {
                if let status { MeetStatusIndicator(status: status, title: title) }
                else {
                    HStack(spacing: MeetSpace.s100) {
                        if let icon { MeetIconView(icon: icon, size: MeetSize.iconSm).foregroundStyle(MeetColor.textSecondary.color) }
                        Text(title).meetText(.bodyStrong).foregroundStyle(MeetColor.textPrimary.color)
                    }
                }
                if let detail { MeetRowDescription(text: detail) }
                if let secondaryDetail {
                    Text(secondaryDetail).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            accessory
        }.padding(.horizontal, MeetSpace.s250).padding(.vertical, MeetSpace.s200)
    }
}
struct MeetSettingsPageHeader: View {
    let title: String
    var detail: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s100) {
            Text(title).meetText(.title1).foregroundStyle(MeetColor.textPrimary.color)
                .meetShellMeasurement("settings-page-title")
            if let detail { MeetRowDescription(text: detail) }
        }
    }
}
struct MeetCardContent<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s150) { content }
            .padding(.horizontal, MeetSpace.s250).padding(.vertical, MeetSpace.s200)
    }
}
struct MeetCardHeading: View {
    let title: String
    let detail: String
    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s025) {
            Text(title).meetText(.bodyStrong).foregroundStyle(MeetColor.textPrimary.color)
            MeetRowDescription(text: detail)
        }
    }
}
struct MeetSetupError<Actions: View>: View {
    let error: String
    @ViewBuilder var actions: Actions
    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s100) {
            if !error.isEmpty { MeetRowDescription(text: error) }
            actions
        }.padding(.horizontal, MeetSpace.s250).padding(.bottom, MeetSpace.s200)
    }
}
struct MeetPopover<Content: View>: View {
    var padded = true
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s025) { content }
            .padding(padded ? MeetSpace.s075 : 0)
            .clipShape(RoundedRectangle(cornerRadius: MeetRadius.popover))
            .background {
                // Keep the shadow independent of the scrolling native views;
                // shadowing their content requires a composite backing image.
                RoundedRectangle(cornerRadius: MeetRadius.popover).fill(MeetColor.glassSheet.color)
                    .shadow(color: MeetColor.shadowPopover.color, radius: MeetLayout.shadowRadius, y: MeetLayout.shadowY)
            }
            .overlay(RoundedRectangle(cornerRadius: MeetRadius.popover).strokeBorder(MeetColor.borderTertiary.color, lineWidth: MeetBorder.hairline))
            .environment(\.meetSurface, .glassSheet)
    }
}

/// Persistent database error, including when no cached notes are available.
struct MeetErrorBanner: View {
    let title: String
    let detail: String
    var retry: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: MeetSpace.s150) {
            MeetIconView(icon: .statusAlert).foregroundStyle(MeetColor.statusError.color)
                .padding(.top, MeetSpace.s025)
            VStack(alignment: .leading, spacing: MeetSpace.s050) {
                Text(title).meetText(.body).foregroundStyle(MeetColor.textPrimary.color)
                MeetRowDescription(text: detail)
            }.frame(maxWidth: .infinity, alignment: .leading)
            MeetButton(title: "Try again", variant: .secondary, action: retry)
        }.padding(.horizontal, MeetSpace.s200).padding(.vertical, MeetSpace.s150)
            .frame(maxWidth: MeetLayout.content, alignment: .leading)
            .background(MeetColor.bgSurface.color, in: RoundedRectangle(cornerRadius: MeetRadius.popover))
            .overlay(RoundedRectangle(cornerRadius: MeetRadius.popover).strokeBorder(MeetColor.borderSubtle.color, lineWidth: MeetBorder.hairline))
            .environment(\.meetSurface, .bgSurface)
            // Arrives with a short fade; a new failure replays it.
            .meetArrive().id(title + detail)
    }
}
