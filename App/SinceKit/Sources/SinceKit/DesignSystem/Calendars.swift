import SwiftUI
import AppKit

extension CalendarTone {
    var token: MeetColor {
        switch self { case .cyan: .calendarCyan; case .green: .calendarGreen; case .purple: .calendarPurple; case .blue: .calendarBlue }
    }
}
struct MeetCalendarBar: View {
    let color: CalendarTone
    var body: some View {
        RoundedRectangle(cornerRadius: MeetRadius.xs).fill(color.token.color)
            .frame(width: MeetCalendarMetrics.barWidth).accessibilityHidden(true)
    }
}
struct MeetUpcomingMeetingRow: View {
    let event: CalendarEvent
    let timeZone: TimeZone
    var timeFormat: MeetTimeFormat = .twentyFourHour
    /// Opens the meeting's card. The whole row is the button; there is no
    /// button inside it. Person avatars are their own buttons beside it, as in feed rows.
    var open: ((CalendarEvent) -> Void)? = nil
    var startingSoon = false
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.meetPreviewState) private var preview
    @Environment(\.meetParticipantLink) private var link
    var timeRange: String { "\(formatted(event.start)) – \(formatted(event.end))" }
    var body: some View {
        let avatars = link?.avatars(card: event.meetingID, names: event.attendees) ?? (names: event.attendees, people: [])
        if let open {
            let hovered = hover || preview == .hover, focused = focus || preview == .focus
            let personLink = avatars.people.contains { $0 != nil } ? link : nil
            Button { open(event) } label: {
                content(names: avatars.names, people: avatars.people, liveStack: personLink == nil)
                    .padding(.horizontal, MeetSpace.s150).padding(.vertical, MeetSpace.s050)
                    .background(hovered ? MeetColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.card))
                    .contentShape(RoundedRectangle(cornerRadius: MeetRadius.card))
                    .meetFocus(focused, radius: MeetRadius.card)
                    .padding(.horizontal, -MeetSpace.s150).padding(.vertical, -MeetSpace.s050)
            }.buttonStyle(.plain).focused($focus).focusEffectDisabled()
                .accessibilityLabel(MeetNoteRow.spokenLabel(title: event.title, time: timeRange))
                .overlay(alignment: .trailing) {
                    if let personLink {
                        MeetAvatarStack(names: avatars.names, compact: true, ringColor: .bgSurface, people: avatars.people, open: personLink.open)
                    }
                }
                .meetHover($hover)
                .meetShellMeasurement("coming-up-event-\(event.id)")
        } else {
            content(names: avatars.names, people: avatars.people, liveStack: true)
                .meetShellMeasurement("coming-up-event-\(event.id)")
        }
    }
    /// `liveStack` false keeps only the stack's layout slot (the live stack is drawn over the row button).
    @ViewBuilder private func content(names: [String], people: [Person?], liveStack: Bool) -> some View {
        HStack(spacing: MeetSpace.s150) {
            MeetCalendarBar(color: .forIdentifier(event.calendarID))
            VStack(alignment: .leading, spacing: .zero) {
                Text(event.title).meetText(.bodyStrong).foregroundStyle(MeetColor.textPrimary.color)
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    .meetShellMeasurement("coming-up-title-\(event.id)")
                Text(startingSoon ? "Starting soon · " + timeRange : timeRange)
                    .meetText(.captionTabular).foregroundStyle(startingSoon ? MeetColor.textAccent.color : MeetColor.textSecondary.color)
                    .meetShellMeasurement("coming-up-time-\(event.id)")
            }
            if !names.isEmpty {
                if liveStack {
                    MeetAvatarStack(names: names, compact: true, ringColor: .bgSurface, people: people, open: link?.open)
                } else {
                    MeetAvatarStack(names: names, compact: true, ringColor: .bgSurface, people: people, measurePrefix: "slot-").hidden()
                }
            }
        }.frame(minHeight: MeetCalendarMetrics.meetingMinimumHeight)
            .fixedSize(horizontal: false, vertical: true)
    }
    private func formatted(_ date: Date) -> String {
        timeFormat.formatter("HH:mm", timeZone: timeZone).string(from: date)
    }
}
/// Home states share one section heading and one surface.
struct MeetUpcomingSection<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: MeetLayout.sectionHeadingGap) {
            Text("Coming up").meetText(.title2).foregroundStyle(MeetColor.textPrimary.color)
                .meetShellMeasurement("coming-up-heading")
            MeetSettingsCard { content }.meetShellMeasurement("coming-up-card")
        }
    }
}
struct MeetUpcomingDays: View {
    let days: [UpcomingDay]
    let now: Date
    let timeZone: TimeZone
    var timeFormat: MeetTimeFormat = .twentyFourHour
    var open: ((CalendarEvent) -> Void)? = nil
    var record: ((CalendarEvent) -> Void)? = nil
    var body: some View {
        ForEach(days) { day in
            if day.id != days.first?.id {
                MeetCardDivider().meetShellMeasurement("coming-up-divider-\(day.id)")
            }
            MeetUpcomingDayRow(day: day, now: now, timeZone: timeZone, timeFormat: timeFormat, open: open,
                               record: day.id == days.first?.id ? record : nil)
        }
    }
}
struct MeetUpcomingDayRow: View {
    let day: UpcomingDay
    let now: Date
    let timeZone: TimeZone
    var timeFormat: MeetTimeFormat = .twentyFourHour
    var open: ((CalendarEvent) -> Void)? = nil
    var record: ((CalendarEvent) -> Void)? = nil
    var body: some View {
        HStack(alignment: .top, spacing: MeetSpace.s250) {
            HStack(alignment: .top, spacing: MeetSpace.s125) {
                Text(formatted("d")).meetText(.numeral).foregroundStyle(MeetColor.textPrimary.color)
                    .frame(width: MeetCalendarMetrics.dayNumberWidth, alignment: .leading)
                    .meetShellMeasurement("coming-up-number-\(day.id)")
                VStack(alignment: .leading, spacing: MeetSpace.s025) {
                    HStack(spacing: MeetSpace.s075) {
                        Text(formatted("MMMM")).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color)
                            .meetShellMeasurement("coming-up-month-\(day.id)")
                        if isToday {
                            Circle().fill(MeetColor.accentDefault.color).frame(width: MeetSize.statusDot, height: MeetSize.statusDot)
                                .accessibilityElement().accessibilityLabel("Today")
                                .meetShellMeasurement("coming-up-today-\(day.id)")
                        }
                    }
                    Text(formatted("EEE")).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
                        .meetShellMeasurement("coming-up-weekday-\(day.id)")
                }
            }.frame(width: MeetCalendarMetrics.dayWidth, alignment: .leading)
                .meetShellMeasurement("coming-up-date-\(day.id)")
            VStack(alignment: .leading, spacing: MeetCalendarMetrics.meetingGap) {
                ForEach(day.events) { event in
                    if let record, event.id == day.events.first?.id {
                        HStack(spacing: MeetSpace.s150) {
                            MeetUpcomingMeetingRow(event: event, timeZone: timeZone, timeFormat: timeFormat, open: open,
                                                   startingSoon: event.start > now && event.start.timeIntervalSince(now) <= 900)
                            MeetButton(title: "Record", size: .sm, icon: .objectMic, iconSize: MeetSize.iconSm) {
                                record(event)
                            }.fixedSize().meetShellMeasurement("upcoming-record")
                        }
                        .background(MeetColor.bgHover.color, in: RoundedRectangle(cornerRadius: MeetRadius.card))
                    } else {
                        MeetUpcomingMeetingRow(event: event, timeZone: timeZone, timeFormat: timeFormat, open: open)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
                .meetShellMeasurement("coming-up-meetings-\(day.id)")
        }.padding(.horizontal, MeetSpace.s250).padding(.vertical, MeetCalendarMetrics.dayVerticalInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .meetShellMeasurement("coming-up-day-\(day.id)")
    }
    private var isToday: Bool {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        return calendar.isDate(day.date, inSameDayAs: now)
    }
    private func formatted(_ format: String) -> String {
        timeFormat.formatter(format, timeZone: timeZone).string(from: day.date)
    }
}
struct MeetUpcomingEmptyRow: View {
    var body: some View {
        HStack(spacing: MeetSpace.s150) {
            MeetIconView(icon: .objectCalendar, size: MeetSize.iconMd).foregroundStyle(MeetColor.textTertiary.color)
                .meetShellMeasurement("coming-up-empty-icon")
            Text("No upcoming meetings").meetText(.body).foregroundStyle(MeetColor.textSecondary.color)
                .meetShellMeasurement("coming-up-empty-text")
        }.frame(maxWidth: .infinity, alignment: .leading).padding(MeetSpace.s250)
            .meetShellMeasurement("coming-up-empty")
    }
}
/// Calendar connection and Home recovery use the same tile/heading/accessory layout.
struct MeetCalendarConnectionRow<Accessory: View>: View {
    let title: String
    let detail: String
    var icon: MeetIcon = .objectCalendar
    @ViewBuilder var accessory: Accessory
    var body: some View {
        HStack(spacing: MeetSpace.s200) {
            MeetIconView(icon: icon, size: MeetSize.iconMd).foregroundStyle(MeetColor.textBody.color)
                .frame(width: MeetSize.calendarTile, height: MeetSize.calendarTile)
                .background(MeetColor.bgHover.color, in: RoundedRectangle(cornerRadius: MeetRadius.item))
                .meetShellMeasurement("calendar-connection-tile")
            VStack(alignment: .leading, spacing: MeetSpace.s025) {
                Text(title).meetText(.bodyStrong).foregroundStyle(MeetColor.textPrimary.color)
                MeetRowDescription(text: detail)
            }.frame(maxWidth: .infinity, alignment: .leading)
                .meetShellMeasurement("calendar-connection-text")
            accessory.meetShellMeasurement("calendar-connection-accessory")
        }.padding(.horizontal, MeetSpace.s250).padding(.vertical, MeetSpace.s200)
            .meetShellMeasurement("calendar-connection-row")
    }
}
struct MeetCalendarRecoveryRow: View {
    var title = "Calendar access is off"
    var detail = "Allow Since to read your calendars in System Settings to see upcoming meetings."
    var button = "Open System Settings"
    var action: () -> Void
    var body: some View {
        MeetCalendarConnectionRow(title: title, detail: detail, icon: .statusAlert) {
            MeetButton(title: button, variant: .secondary, size: .md, action: action)
        }
    }
}
struct MeetAlertCard: View {
    var title = "Calendar access is off"
    var detail = "Allow Since to read your calendars in System Settings to see upcoming meetings."
    var button = "Open System Settings"
    var action: () -> Void
    var body: some View {
        MeetSettingsCard {
            MeetSettingsRow(title: title, detail: detail, icon: .statusAlert) {
                MeetButton(title: button, variant: .secondary, action: action)
            }
        }
    }
}
struct MeetCalendarSetupRow: View {
    let access: CalendarAccess
    var busy = false
    var allow: () -> Void
    var openSettings: () -> Void
    var body: some View {
        MeetCalendarConnectionRow(title: "Connect your calendar", detail: "See upcoming meetings and match recordings to them.") {
            if access == .fullAccess {
                MeetIconView(icon: .check).foregroundStyle(MeetColor.statusSuccess.color)
                    .accessibilityLabel("Calendar connected")
            } else {
                MeetButton(title: access == .notDetermined ? "Allow access" : "Open System Settings",
                    variant: access == .notDetermined ? .primary : .secondary, size: .md,
                    action: access == .notDetermined ? allow : openSettings).disabled(busy)
            }
        }
    }
}
struct MeetCalendarSettingsRow<Accessory: View>: View {
    let calendar: MeetCalendar
    @Binding var enabled: Bool
    @ViewBuilder var accessory: Accessory
    var body: some View {
        HStack(spacing: MeetSpace.s150) {
            RoundedRectangle(cornerRadius: MeetSettingsMetrics.calendarSquareRadius)
                .fill(enabled ? calendar.color.token.color : .clear)
                .overlay(RoundedRectangle(cornerRadius: MeetSettingsMetrics.calendarSquareRadius)
                    .strokeBorder((enabled ? calendar.color.token : .textTertiary).color, lineWidth: MeetBorder.focus))
                .frame(width: MeetSettingsMetrics.calendarSquare, height: MeetSettingsMetrics.calendarSquare)
            Text(calendar.title).meetText(.body).foregroundStyle((enabled ? MeetColor.textPrimary : .textTertiary).color)
                .frame(maxWidth: .infinity, alignment: .leading)
            accessory
            MeetToggle(label: calendar.title, isOn: $enabled)
        }.padding(.horizontal, MeetSpace.s250).padding(.vertical, MeetSpace.s150)
    }
}
extension MeetCalendarSettingsRow where Accessory == EmptyView {
    init(calendar: MeetCalendar, enabled: Binding<Bool>) { self.init(calendar: calendar, enabled: enabled) { EmptyView() } }
}
/// The whole visible segment clicks; hover fills bg/hover, the chosen one bg/active (as `MeetTab`).
struct MeetAppearanceControl: View {
    @Binding var selection: MeetAppearance
    @State private var hovered: MeetAppearance?
    @Environment(\.meetPreviewState) private var preview
    var body: some View {
        HStack(spacing: MeetSpace.s025) {
            ForEach(MeetAppearance.allCases) { value in
                let shape = RoundedRectangle(cornerRadius: MeetSettingsMetrics.appearanceButtonRadius)
                Button { selection = value } label: {
                    Text(value.rawValue).meetText(.footnote).foregroundStyle(MeetColor.textPrimary.color)
                        .padding(.horizontal, MeetSpace.s150).frame(height: MeetSize.controlSm)
                        .background(selection == value ? MeetColor.bgActive.color : hovered == value || preview == .hover ? MeetColor.bgHover.color : .clear, in: shape)
                        .contentShape(shape)
                }.buttonStyle(.plain).onHover { hovered = $0 ? value : hovered == value ? nil : hovered }.accessibilityAddTraits(selection == value ? .isSelected : [])
                    .meetShellMeasurement("appearance-" + value.rawValue.lowercased())
            }
        }.padding(MeetSpace.s025).frame(height: MeetSize.controlMd)
            .background(MeetColor.bgMain.color, in: RoundedRectangle(cornerRadius: MeetSettingsMetrics.appearanceRadius))
            .accessibilityElement(children: .contain).accessibilityLabel("Appearance")
    }
}

enum MeetCalendarActions {
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!
    static func openSettings() { NSWorkspace.shared.open(settingsURL) }
}
