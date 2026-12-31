import SwiftUI

struct MeetingReminderPlate: View {
    private typealias Metrics = DSRecordingMetrics
    let event: CalendarEvent
    let timeZone: TimeZone
    let timeFormat: TimeFormat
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
        HStack(spacing: DSSpace.s150) {
            DSCalendarBar(color: .forIdentifier(event.calendarID))
                .frame(height: recordingTitle == nil ? DSSize.controlMd : Metrics.recordingStripe)
            Button(action: open) {
                VStack(alignment: .leading, spacing: .zero) {
                    Text(event.title).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color)
                    Text(timeRange).dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
                    if let recordingTitle {
                        HStack(spacing: DSSpace.s075) {
                            Circle().fill(DSColor.statusError.color)
                                .frame(width: DSSize.statusDot, height: DSSize.statusDot)
                            HStack(spacing: .zero) {
                                Text(recordingTitle).allowsTightening(true).minimumScaleFactor(0.9)
                                Text(" is recording").fixedSize()
                            }.dsText(.caption).foregroundStyle(DSColor.textTertiary.color)
                        }.padding(.top, DSSpace.s025)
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
