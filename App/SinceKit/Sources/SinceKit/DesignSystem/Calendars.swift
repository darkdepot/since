import SwiftUI
import AppKit

extension CalendarTone {
    var token: DSColor {
        switch self { case .cyan: .calendarCyan; case .green: .calendarGreen; case .purple: .calendarPurple; case .blue: .calendarBlue }
    }
}
struct DSCalendarBar: View {
    let color: CalendarTone
    var body: some View {
        RoundedRectangle(cornerRadius: DSRadius.xs).fill(color.token.color)
            .frame(width: DSCalendarMetrics.barWidth).accessibilityHidden(true)
    }
}
struct DSUpcomingMeetingRow: View {
    let event: CalendarEvent
    let timeZone: TimeZone
    var timeFormat: TimeFormat = .twentyFourHour
    /// Opens the meeting's card. The whole row is the button; there is no
    /// button inside it. Person avatars are their own buttons beside it, as in feed rows.
    var open: ((CalendarEvent) -> Void)? = nil
    var startingSoon = false
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.dsPreviewState) private var preview
    @Environment(\.dsParticipantLink) private var link
    var timeRange: String { "\(formatted(event.start)) – \(formatted(event.end))" }
    var body: some View {
        let avatars = link?.avatars(card: event.meetingID, names: event.attendees) ?? (names: event.attendees, people: [])
        if let open {
            let hovered = hover || preview == .hover, focused = focus || preview == .focus
            let personLink = avatars.people.contains { $0 != nil } ? link : nil
            Button { open(event) } label: {
                content(names: avatars.names, people: avatars.people, liveStack: personLink == nil)
                    .padding(.horizontal, DSSpace.s150).padding(.vertical, DSSpace.s050)
                    .background(hovered ? DSColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.card))
                    .contentShape(RoundedRectangle(cornerRadius: DSRadius.card))
                    .dsFocus(focused, radius: DSRadius.card)
                    .padding(.horizontal, -DSSpace.s150).padding(.vertical, -DSSpace.s050)
            }.buttonStyle(.plain).focused($focus).focusEffectDisabled()
                .accessibilityLabel(DSNoteRow.spokenLabel(title: event.title, time: timeRange))
                .overlay(alignment: .trailing) {
                    if let personLink {
                        DSAvatarStack(names: avatars.names, compact: true, ringColor: .bgSurface, people: avatars.people, open: personLink.open)
                    }
                }
                .dsHover($hover)
                .dsShellMeasurement("coming-up-event-\(event.id)")
        } else {
            content(names: avatars.names, people: avatars.people, liveStack: true)
                .dsShellMeasurement("coming-up-event-\(event.id)")
        }
    }
    /// `liveStack` false keeps only the stack's layout slot (the live stack is drawn over the row button).
    @ViewBuilder private func content(names: [String], people: [Person?], liveStack: Bool) -> some View {
        HStack(spacing: DSSpace.s150) {
            DSCalendarBar(color: .forIdentifier(event.calendarID))
            VStack(alignment: .leading, spacing: .zero) {
                Text(event.title).dsText(.bodyStrong).foregroundStyle(DSColor.textPrimary.color)
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    .dsShellMeasurement("coming-up-title-\(event.id)")
                Text(startingSoon ? "Starting soon · " + timeRange : timeRange)
                    .dsText(.captionTabular).foregroundStyle(startingSoon ? DSColor.textAccent.color : DSColor.textSecondary.color)
                    .dsShellMeasurement("coming-up-time-\(event.id)")
            }
            if !names.isEmpty {
                if liveStack {
                    DSAvatarStack(names: names, compact: true, ringColor: .bgSurface, people: people, open: link?.open)
                } else {
                    DSAvatarStack(names: names, compact: true, ringColor: .bgSurface, people: people, measurePrefix: "slot-").hidden()
                }
            }
        }.frame(minHeight: DSCalendarMetrics.meetingMinimumHeight)
            .fixedSize(horizontal: false, vertical: true)
    }
    private func formatted(_ date: Date) -> String {
        timeFormat.formatter("HH:mm", timeZone: timeZone).string(from: date)
    }
}
/// Home states share one section heading and one surface.
struct DSUpcomingSection<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: DSLayout.sectionHeadingGap) {
            Text("Coming up").dsText(.title2).foregroundStyle(DSColor.textPrimary.color)
                .dsShellMeasurement("coming-up-heading")
            DSSettingsCard { content }.dsShellMeasurement("coming-up-card")
        }
    }
}
struct DSUpcomingDays: View {
    let days: [UpcomingDay]
    let now: Date
    let timeZone: TimeZone
    var timeFormat: TimeFormat = .twentyFourHour
    var open: ((CalendarEvent) -> Void)? = nil
    var record: ((CalendarEvent) -> Void)? = nil
    var body: some View {
        ForEach(days) { day in
            if day.id != days.first?.id {
                DSCardDivider().dsShellMeasurement("coming-up-divider-\(day.id)")
            }
            DSUpcomingDayRow(day: day, now: now, timeZone: timeZone, timeFormat: timeFormat, open: open,
                               record: day.id == days.first?.id ? record : nil)
        }
    }
}
struct DSUpcomingDayRow: View {
    let day: UpcomingDay
    let now: Date
    let timeZone: TimeZone
    var timeFormat: TimeFormat = .twentyFourHour
    var open: ((CalendarEvent) -> Void)? = nil
    var record: ((CalendarEvent) -> Void)? = nil
    var body: some View {
        HStack(alignment: .top, spacing: DSSpace.s250) {
            HStack(alignment: .top, spacing: DSSpace.s125) {
                Text(formatted("d")).dsText(.numeral).foregroundStyle(DSColor.textPrimary.color)
                    .frame(width: DSCalendarMetrics.dayNumberWidth, alignment: .leading)
                    .dsShellMeasurement("coming-up-number-\(day.id)")
                VStack(alignment: .leading, spacing: DSSpace.s025) {
                    HStack(spacing: DSSpace.s075) {
                        Text(formatted("MMMM")).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color)
                            .dsShellMeasurement("coming-up-month-\(day.id)")
                        if isToday {
                            Circle().fill(DSColor.accentDefault.color).frame(width: DSSize.statusDot, height: DSSize.statusDot)
                                .accessibilityElement().accessibilityLabel("Today")
                                .dsShellMeasurement("coming-up-today-\(day.id)")
                        }
                    }
                    Text(formatted("EEE")).dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
                        .dsShellMeasurement("coming-up-weekday-\(day.id)")
                }
            }.frame(width: DSCalendarMetrics.dayWidth, alignment: .leading)
                .dsShellMeasurement("coming-up-date-\(day.id)")
            VStack(alignment: .leading, spacing: DSCalendarMetrics.meetingGap) {
                ForEach(day.events) { event in
                    if let record, event.id == day.events.first?.id {
                        HStack(spacing: DSSpace.s150) {
                            DSUpcomingMeetingRow(event: event, timeZone: timeZone, timeFormat: timeFormat, open: open,
                                                   startingSoon: event.start > now && event.start.timeIntervalSince(now) <= 900)
                            DSButton(title: "Record", size: .sm, icon: .objectMic, iconSize: DSSize.iconSm) {
                                record(event)
                            }.fixedSize().dsShellMeasurement("upcoming-record")
                        }
                        .background(DSColor.bgHover.color, in: RoundedRectangle(cornerRadius: DSRadius.card))
                    } else {
                        DSUpcomingMeetingRow(event: event, timeZone: timeZone, timeFormat: timeFormat, open: open)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
                .dsShellMeasurement("coming-up-meetings-\(day.id)")
        }.padding(.horizontal, DSSpace.s250).padding(.vertical, DSCalendarMetrics.dayVerticalInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .dsShellMeasurement("coming-up-day-\(day.id)")
    }
    private var isToday: Bool {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        return calendar.isDate(day.date, inSameDayAs: now)
    }
    private func formatted(_ format: String) -> String {
        timeFormat.formatter(format, timeZone: timeZone).string(from: day.date)
    }
}
struct DSUpcomingEmptyRow: View {
    var body: some View {
        HStack(spacing: DSSpace.s150) {
            DSIconView(icon: .objectCalendar, size: DSSize.iconMd).foregroundStyle(DSColor.textTertiary.color)
                .dsShellMeasurement("coming-up-empty-icon")
            Text("No upcoming meetings").dsText(.body).foregroundStyle(DSColor.textSecondary.color)
                .dsShellMeasurement("coming-up-empty-text")
        }.frame(maxWidth: .infinity, alignment: .leading).padding(DSSpace.s250)
            .dsShellMeasurement("coming-up-empty")
    }
}
/// Calendar connection and Home recovery use the same tile/heading/accessory layout.
struct DSCalendarConnectionRow<Accessory: View>: View {
    let title: String
    let detail: String
    var icon: DSIcon = .objectCalendar
    @ViewBuilder var accessory: Accessory
    var body: some View {
        HStack(spacing: DSSpace.s200) {
            DSIconView(icon: icon, size: DSSize.iconMd).foregroundStyle(DSColor.textBody.color)
                .frame(width: DSSize.calendarTile, height: DSSize.calendarTile)
                .background(DSColor.bgHover.color, in: RoundedRectangle(cornerRadius: DSRadius.item))
                .dsShellMeasurement("calendar-connection-tile")
            VStack(alignment: .leading, spacing: DSSpace.s025) {
                Text(title).dsText(.bodyStrong).foregroundStyle(DSColor.textPrimary.color)
                DSRowDescription(text: detail)
            }.frame(maxWidth: .infinity, alignment: .leading)
                .dsShellMeasurement("calendar-connection-text")
            accessory.dsShellMeasurement("calendar-connection-accessory")
        }.padding(.horizontal, DSSpace.s250).padding(.vertical, DSSpace.s200)
            .dsShellMeasurement("calendar-connection-row")
    }
}
struct DSCalendarRecoveryRow: View {
    var title = "Calendar access is off"
    var detail = "Allow Since to read your calendars in System Settings to see upcoming meetings."
    var button = "Open System Settings"
    var action: () -> Void
    var body: some View {
        DSCalendarConnectionRow(title: title, detail: detail, icon: .statusAlert) {
            DSButton(title: button, variant: .secondary, size: .md, action: action)
        }
    }
}
struct DSAlertCard: View {
    var title = "Calendar access is off"
    var detail = "Allow Since to read your calendars in System Settings to see upcoming meetings."
    var button = "Open System Settings"
    var action: () -> Void
    var body: some View {
        DSSettingsCard {
            DSSettingsRow(title: title, detail: detail, icon: .statusAlert) {
                DSButton(title: button, variant: .secondary, action: action)
            }
        }
    }
}
struct DSCalendarSetupRow: View {
    let access: CalendarAccess
    var busy = false
    var allow: () -> Void
    var openSettings: () -> Void
    var body: some View {
        DSCalendarConnectionRow(title: "Connect your calendar", detail: "See upcoming meetings and match recordings to them.") {
            if access == .fullAccess {
                DSIconView(icon: .check).foregroundStyle(DSColor.statusSuccess.color)
                    .accessibilityLabel("Calendar connected")
            } else {
                DSButton(title: access == .notDetermined ? "Allow access" : "Open System Settings",
                    variant: access == .notDetermined ? .primary : .secondary, size: .md,
                    action: access == .notDetermined ? allow : openSettings).disabled(busy)
            }
        }
    }
}
struct DSCalendarSettingsRow<Accessory: View>: View {
    let calendar: SourceCalendar
    @Binding var enabled: Bool
    @ViewBuilder var accessory: Accessory
    var body: some View {
        HStack(spacing: DSSpace.s150) {
            RoundedRectangle(cornerRadius: DSSettingsMetrics.calendarSquareRadius)
                .fill(enabled ? calendar.color.token.color : .clear)
                .overlay(RoundedRectangle(cornerRadius: DSSettingsMetrics.calendarSquareRadius)
                    .strokeBorder((enabled ? calendar.color.token : .textTertiary).color, lineWidth: DSBorder.focus))
                .frame(width: DSSettingsMetrics.calendarSquare, height: DSSettingsMetrics.calendarSquare)
            Text(calendar.title).dsText(.body).foregroundStyle((enabled ? DSColor.textPrimary : .textTertiary).color)
                .frame(maxWidth: .infinity, alignment: .leading)
            accessory
            DSToggle(label: calendar.title, isOn: $enabled)
        }.padding(.horizontal, DSSpace.s250).padding(.vertical, DSSpace.s150)
    }
}
extension DSCalendarSettingsRow where Accessory == EmptyView {
    init(calendar: SourceCalendar, enabled: Binding<Bool>) { self.init(calendar: calendar, enabled: enabled) { EmptyView() } }
}
/// The whole visible segment clicks; hover fills bg/hover, the chosen one bg/active (as `MeetTab`).
struct DSAppearanceControl: View {
    @Binding var selection: AppAppearance
    @State private var hovered: AppAppearance?
    @Environment(\.dsPreviewState) private var preview
    var body: some View {
        HStack(spacing: DSSpace.s025) {
            ForEach(AppAppearance.allCases) { value in
                let shape = RoundedRectangle(cornerRadius: DSSettingsMetrics.appearanceButtonRadius)
                Button { selection = value } label: {
                    Text(value.rawValue).dsText(.footnote).foregroundStyle(DSColor.textPrimary.color)
                        .padding(.horizontal, DSSpace.s150).frame(height: DSSize.controlSm)
                        .background(selection == value ? DSColor.bgActive.color : hovered == value || preview == .hover ? DSColor.bgHover.color : .clear, in: shape)
                        .contentShape(shape)
                }.buttonStyle(.plain).onHover { hovered = $0 ? value : hovered == value ? nil : hovered }.accessibilityAddTraits(selection == value ? .isSelected : [])
                    .dsShellMeasurement("appearance-" + value.rawValue.lowercased())
            }
        }.padding(DSSpace.s025).frame(height: DSSize.controlMd)
            .background(DSColor.bgMain.color, in: RoundedRectangle(cornerRadius: DSSettingsMetrics.appearanceRadius))
            .accessibilityElement(children: .contain).accessibilityLabel("Appearance")
    }
}

enum DSCalendarActions {
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!
    static func openSettings() { NSWorkspace.shared.open(settingsURL) }
}
