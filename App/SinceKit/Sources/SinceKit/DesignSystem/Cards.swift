import SwiftUI

enum DSSettingsMetrics {
    static let top: CGFloat = 46
    static let accountTop: CGFloat = 14
    static let calendarSquare: CGFloat = 10
    static let calendarSquareRadius: CGFloat = 3
    static let appearanceRadius: CGFloat = 9
    static let appearanceButtonRadius: CGFloat = 7
    static let calendarRowHeight: CGFloat = 48
    static let modelProgressWidth: CGFloat = 120
}
struct DSSettingsCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DSColor.bgSurface.color, in: RoundedRectangle(cornerRadius: DSRadius.popover))
            .overlay(RoundedRectangle(cornerRadius: DSRadius.popover).strokeBorder(DSColor.borderSubtle.color, lineWidth: DSBorder.hairline))
            .environment(\.dsSurface, .bgSurface)
    }
}
struct DSCardDivider: View {
    var inset: CGFloat = DSSpace.s250
    var color: DSColor = .borderSubtle
    @Environment(\.displayScale) private var displayScale
    var body: some View {
        Rectangle().fill(color.color)
            .frame(height: 1 / max(displayScale, 1))
            .padding(.horizontal, inset)
    }
}
struct DSSettingsGroupHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(spacing: DSSpace.s100) {
            Text(title).dsText(.captionStrong).foregroundStyle(DSColor.textSecondary.color)
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
    }
}
extension DSSettingsGroupHeader where Trailing == EmptyView {
    init(title: String) { self.init(title: title) { EmptyView() } }
}
struct DSRowDescription: View {
    let text: String
    var body: some View {
        Text(text).dsText(.footnote).foregroundStyle(DSColor.textSecondary.color).fixedSize(horizontal: false, vertical: true)
    }
}
struct DSSettingsRow<Accessory: View>: View {
    let title: String
    var detail: String? = nil
    var secondaryDetail: String? = nil
    var status: DSConnectionStatus? = nil
    var icon: DSIcon? = nil
    @ViewBuilder var accessory: Accessory
    var body: some View {
        HStack(spacing: DSSpace.s200) {
            VStack(alignment: .leading, spacing: DSSpace.s025) {
                if let status { DSStatusIndicator(status: status, title: title) }
                else {
                    HStack(spacing: DSSpace.s100) {
                        if let icon { DSIconView(icon: icon, size: DSSize.iconSm).foregroundStyle(DSColor.textSecondary.color) }
                        Text(title).dsText(.bodyStrong).foregroundStyle(DSColor.textPrimary.color)
                    }
                }
                if let detail { DSRowDescription(text: detail) }
                if let secondaryDetail {
                    Text(secondaryDetail).dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            accessory
        }.padding(.horizontal, DSSpace.s250).padding(.vertical, DSSpace.s200)
    }
}
struct DSSettingsPageHeader: View {
    let title: String
    var detail: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpace.s100) {
            Text(title).dsText(.title1).foregroundStyle(DSColor.textPrimary.color)
                .dsShellMeasurement("settings-page-title")
            if let detail { DSRowDescription(text: detail) }
        }
    }
}
struct DSCardContent<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpace.s150) { content }
            .padding(.horizontal, DSSpace.s250).padding(.vertical, DSSpace.s200)
    }
}
struct DSCardHeading: View {
    let title: String
    let detail: String
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpace.s025) {
            Text(title).dsText(.bodyStrong).foregroundStyle(DSColor.textPrimary.color)
            DSRowDescription(text: detail)
        }
    }
}
struct DSSetupError<Actions: View>: View {
    let error: String
    @ViewBuilder var actions: Actions
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpace.s100) {
            if !error.isEmpty { DSRowDescription(text: error) }
            actions
        }.padding(.horizontal, DSSpace.s250).padding(.bottom, DSSpace.s200)
    }
}
struct DSPopover<Content: View>: View {
    var padded = true
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpace.s025) { content }
            .padding(padded ? DSSpace.s075 : 0)
            .clipShape(RoundedRectangle(cornerRadius: DSRadius.popover))
            .background {
                // Keep the shadow independent of the scrolling native views;
                // shadowing their content requires a composite backing image.
                RoundedRectangle(cornerRadius: DSRadius.popover).fill(DSColor.glassSheet.color)
                    .shadow(color: DSColor.shadowPopover.color, radius: DSLayout.shadowRadius, y: DSLayout.shadowY)
            }
            .overlay(RoundedRectangle(cornerRadius: DSRadius.popover).strokeBorder(DSColor.borderTertiary.color, lineWidth: DSBorder.hairline))
            .environment(\.dsSurface, .glassSheet)
    }
}

/// Persistent database error, including when no cached notes are available.
struct DSErrorBanner: View {
    let title: String
    let detail: String
    var retry: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: DSSpace.s150) {
            DSIconView(icon: .statusAlert).foregroundStyle(DSColor.statusError.color)
                .padding(.top, DSSpace.s025)
            VStack(alignment: .leading, spacing: DSSpace.s050) {
                Text(title).dsText(.body).foregroundStyle(DSColor.textPrimary.color)
                DSRowDescription(text: detail)
            }.frame(maxWidth: .infinity, alignment: .leading)
            DSButton(title: "Try again", variant: .secondary, action: retry)
        }.padding(.horizontal, DSSpace.s200).padding(.vertical, DSSpace.s150)
            .frame(maxWidth: DSLayout.content, alignment: .leading)
            .background(DSColor.bgSurface.color, in: RoundedRectangle(cornerRadius: DSRadius.popover))
            .overlay(RoundedRectangle(cornerRadius: DSRadius.popover).strokeBorder(DSColor.borderSubtle.color, lineWidth: DSBorder.hairline))
            .environment(\.dsSurface, .bgSurface)
            // Arrives with a short fade; a new failure replays it.
            .dsArrive().id(title + detail)
    }
}
