import SwiftUI

struct MeetingReminderPlate: View {
    private typealias Metrics = MeetRecordingMetrics
    let event: CalendarEvent
    let timeZone: TimeZone
    let timeFormat: MeetTimeFormat
    let recordingTitle: String?
    let canRecord: Bool
    let record: () -> Void
    let open: () -> Void
    let dismiss: () -> Void

    private var timeRange: String {
        let formatter = timeFormat.formatter("HH:mm", timeZone: timeZone)
        return "\(formatter.string(from: event.start)) – \(formatter.string(from: event.end))"
    }

    var body: some View {
        HStack(spacing: MeetSpace.s150) {
            MeetCalendarBar(color: .forIdentifier(event.calendarID))
                .frame(height: recordingTitle == nil ? MeetSize.controlMd : Metrics.recordingStripe)
            Button(action: open) {
                VStack(alignment: .leading, spacing: .zero) {
                    Text(event.title).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color)
                    Text(timeRange).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
                    if let recordingTitle {
                        HStack(spacing: MeetSpace.s075) {
                            Circle().fill(MeetColor.statusError.color)
                                .frame(width: MeetSize.statusDot, height: MeetSize.statusDot)
                            HStack(spacing: .zero) {
                                Text(recordingTitle).allowsTightening(true).minimumScaleFactor(0.9)
                                Text(" is recording").fixedSize()
                            }.meetText(.caption).foregroundStyle(MeetColor.textTertiary.color)
                        }.padding(.top, MeetSpace.s025)
                    }
                }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint("Opens in Since")
            PlateRecordCapsule(title: recordingTitle == nil ? "Record" : "Stop and record",
                               width: recordingTitle == nil ? Metrics.recordWidth : Metrics.stopAndRecordWidth,
                               canRecord: canRecord, record: record, dismiss: dismiss)
        }
        .padding(.leading, Metrics.reminderLeading)
        .padding(.trailing, Metrics.reminderTrailing)
        .frame(width: recordingTitle == nil ? Metrics.reminderWidth : Metrics.switchWidth,
               height: recordingTitle == nil ? Metrics.reminderHeight : Metrics.switchHeight)
    }
}
