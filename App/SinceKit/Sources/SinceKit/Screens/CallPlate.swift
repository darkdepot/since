import SwiftUI

struct CallPlate: View {
    private typealias Metrics = DSRecordingMetrics

    enum Action {
        case hint(record: () -> Void, dismiss: () -> Void)
        case question(UUID)
    }

    let controller: MeetingRecording
    let title: String
    let calendarID: String?
    let action: Action

    private var asking: Bool {
        if case .question = action { return true }
        return false
    }

    private var countdown: Bool {
        asking && controller.settings.preferences.stopAutomatically
    }

    private var subtitle: String {
        switch action {
        case .hint: return "Call in progress"
        case .question: return "Call ended"
        }
    }

    var stripe: DSColor {
        calendarID.map { CalendarTone.forIdentifier($0).token } ?? .borderStrong
    }

    var body: some View {
        HStack(spacing: DSSpace.s150) {
            RoundedRectangle(cornerRadius: DSRadius.xs)
                .fill(stripe.color)
                .frame(width: DSCalendarMetrics.barWidth, height: countdown ? Metrics.questionStripe : DSSize.controlMd)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: .zero) {
                Text(title).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color)
                Text(subtitle)
                    .dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
                if countdown {
                    Text("Stopping in \(controller.secondsRemaining) s")
                        .dsText(.caption).foregroundStyle(DSColor.textTertiary.color)
                }
            }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            actions
        }
        .padding(.leading, Metrics.reminderLeading)
        .padding(.trailing, Metrics.reminderTrailing)
        .frame(width: Metrics.reminderWidth, height: countdown ? Metrics.questionHeight : Metrics.reminderHeight)
    }

    private var actions: some View {
        HStack(spacing: DSSpace.s075) {
            switch action {
            case .hint(let record, let dismiss):
                PlateRecordCapsule(canRecord: controller.canRequestRecording, record: record, dismiss: dismiss)
            case .question(let id):
                Button { controller.keepRecording(id) } label: {
                    Text("Keep").dsText(.footnoteStrong)
                        .frame(width: Metrics.keepWidth, height: DSSize.controlSm)
                        .foregroundStyle(DSColor.textPrimary.color)
                        .background(DSColor.bgActive.color, in: Capsule())
                        .contentShape(Capsule())
                }
                primary("Stop", width: Metrics.stopWidth) {
                    Task { await controller.stop(answering: id) }
                }
            }
        }
        .disabled(controller.busy)
        .buttonStyle(.plain)
        .fixedSize()
    }

    private func primary(_ label: String, width: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: DSSpace.s100) {
                RoundedRectangle(cornerRadius: DSSpace.s025)
                    .frame(width: DSSpace.s100, height: DSSpace.s100)
                Text(label).dsText(.footnoteStrong)
            }
            .frame(width: width, height: DSSize.controlSm)
            .foregroundStyle(DSColor.textPrimary.color)
            .background(DSColor.glassSheet.color, in: Capsule())
            .environment(\.colorScheme, .dark)
            .contentShape(Capsule())
        }
    }
}

/// Record and a cross in one capsule, shared by the meeting and call plates.
struct PlateRecordCapsule: View {
    var title = "Record"
    var width = DSRecordingMetrics.recordWidth
    let canRecord: Bool
    let record: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: .zero) {
            Button(action: record) {
                HStack(spacing: DSSpace.s100) {
                    Circle().frame(width: DSSpace.s100, height: DSSpace.s100)
                    Text(title).dsText(.footnoteStrong)
                }
                .frame(width: width, height: DSSize.controlSm)
                .contentShape(Rectangle())
            }.disabled(!canRecord)
            Rectangle().frame(width: DSBorder.thin, height: DSSize.controlSm)
            Button(action: dismiss) {
                DSIconView(icon: .actionClose, size: DSSize.iconSm)
                    .frame(width: DSSize.controlSm, height: DSSize.controlSm)
                    .contentShape(Rectangle())
            }.accessibilityLabel("Dismiss")
        }
        .buttonStyle(.plain)
        .foregroundStyle(DSColor.textPrimary.color)
        .background(DSColor.glassSheet.color, in: Capsule())
        .environment(\.colorScheme, .dark)
        .fixedSize()
    }
}
