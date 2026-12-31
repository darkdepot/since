import SwiftUI

struct CallPlate: View {
    private typealias Metrics = MeetRecordingMetrics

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

    var stripe: MeetColor {
        calendarID.map { CalendarTone.forIdentifier($0).token } ?? .borderStrong
    }

    var body: some View {
        HStack(spacing: MeetSpace.s150) {
            RoundedRectangle(cornerRadius: MeetRadius.xs)
                .fill(stripe.color)
                .frame(width: MeetCalendarMetrics.barWidth, height: countdown ? Metrics.questionStripe : MeetSize.controlMd)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: .zero) {
                Text(title).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color)
                Text(subtitle)
                    .meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
                if countdown {
                    Text("Stopping in \(controller.secondsRemaining) s")
                        .meetText(.caption).foregroundStyle(MeetColor.textTertiary.color)
                }
            }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            actions
        }
        .padding(.leading, Metrics.reminderLeading)
        .padding(.trailing, Metrics.reminderTrailing)
        .frame(width: Metrics.reminderWidth, height: countdown ? Metrics.questionHeight : Metrics.reminderHeight)
    }

    private var actions: some View {
        HStack(spacing: MeetSpace.s075) {
            switch action {
            case .hint(let record, let dismiss):
                PlateRecordCapsule(canRecord: controller.canRequestRecording, record: record, dismiss: dismiss)
            case .question(let id):
                Button { controller.keepRecording(id) } label: {
                    Text("Keep").meetText(.footnoteStrong)
                        .frame(width: Metrics.keepWidth, height: MeetSize.controlSm)
                        .foregroundStyle(MeetColor.textPrimary.color)
                        .background(MeetColor.bgActive.color, in: Capsule())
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
            HStack(spacing: MeetSpace.s100) {
                RoundedRectangle(cornerRadius: MeetSpace.s025)
                    .frame(width: MeetSpace.s100, height: MeetSpace.s100)
                Text(label).meetText(.footnoteStrong)
            }
            .frame(width: width, height: MeetSize.controlSm)
            .foregroundStyle(MeetColor.textPrimary.color)
            .background(MeetColor.glassSheet.color, in: Capsule())
            .environment(\.colorScheme, .dark)
            .contentShape(Capsule())
        }
    }
}

/// Record and a cross in one capsule, shared by the meeting and call plates.
struct PlateRecordCapsule: View {
    var title = "Record"
    var width = MeetRecordingMetrics.recordWidth
    let canRecord: Bool
    let record: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: .zero) {
            Button(action: record) {
                HStack(spacing: MeetSpace.s100) {
                    Circle().frame(width: MeetSpace.s100, height: MeetSpace.s100)
                    Text(title).meetText(.footnoteStrong)
                }
                .frame(width: width, height: MeetSize.controlSm)
                .contentShape(Rectangle())
            }.disabled(!canRecord)
            Rectangle().frame(width: MeetBorder.thin, height: MeetSize.controlSm)
            Button(action: dismiss) {
                MeetIconView(icon: .actionClose, size: MeetSize.iconSm)
                    .frame(width: MeetSize.controlSm, height: MeetSize.controlSm)
                    .contentShape(Rectangle())
            }.accessibilityLabel("Dismiss")
        }
        .buttonStyle(.plain)
        .foregroundStyle(MeetColor.textPrimary.color)
        .background(MeetColor.glassSheet.color, in: Capsule())
        .environment(\.colorScheme, .dark)
        .fixedSize()
    }
}
