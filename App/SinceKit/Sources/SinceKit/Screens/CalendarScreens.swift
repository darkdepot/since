import SwiftUI

struct GeneralScreen: View {
    @ObservedObject var model: GeneralSettingsModel
    /// The background sources' status with the last error and Try again.
    var sync: MeetSyncSources? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s300) {
            MeetSettingsPageHeader(title: "General")
            MeetSettingsCard {
                MeetSettingsRow(title: "Open at login", detail: "Since starts with your Mac and syncs in the background.") {
                    MeetToggle(label: "Open at login", isOn: Binding(get: { model.loginIsOn }, set: { value in
                        Task { await model.setLoginEnabled(value) }
                    })).disabled(model.changingLogin)
                }
                if let detail = model.loginDetail {
                    MeetRowDescription(text: detail).padding(.horizontal, MeetSpace.s250).padding(.bottom, MeetSpace.s200)
                }
                if model.iCloudSyncAvailable {
                    MeetCardDivider()
                    MeetSettingsRow(title: "Sync with iCloud", detail: model.iCloudSyncDetail) {
                        MeetToggle(label: "Sync with iCloud", isOn: $model.iCloudSyncEnabled)
                    }
                }
                MeetCardDivider()
                MeetSettingsRow(title: "Appearance") { MeetAppearanceControl(selection: $model.appearance) }
                MeetCardDivider()
                MeetSettingsRow(title: "Time zone", detail: model.timeZoneDetail) {
                    MeetSelectValue(selection: $model.timeZoneIdentifier, options: model.timeZoneOptions,
                                    label: "Time zone", menuWidth: MeetSelectMetrics.timeZoneWidth)
                }
                MeetCardDivider()
                MeetSettingsRow(title: "Time format") {
                    MeetSelectValue(selection: Binding(get: { model.timeFormat.rawValue }, set: {
                        if let value = MeetTimeFormat(rawValue: $0) { model.timeFormat = value }
                    }), options: MeetTimeFormat.allCases.map { .init(id: $0.rawValue, title: $0.rawValue) }, label: "Time format")
                }
            }
            if let sync { MeetSyncStatusCard(sources: sync) }
        }.padding(.top, MeetSettingsMetrics.top - MeetLayout.pageTop)
            .onAppear { model.refreshTimeZoneOptions() }
    }
}
struct CalendarsScreen: View {
    @Bindable var model: CalendarModel
    /// A Space picker on each enabled calendar.
    var spaces: SpacesModel? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s300) {
            MeetSettingsPageHeader(title: "Calendars", detail: "Since uses the calendars from the Calendar app on this Mac. To add another Google account, open System Settings › Internet Accounts.")
            if let spaces { CalendarSpacesNote(spaces: spaces).padding(.top, -MeetSpace.s200) }
            switch model.homeState {
            case .loading: EmptyView()
            case .connect:
                MeetSettingsCard {
                    MeetCalendarSetupRow(access: model.access, busy: model.requesting,
                        allow: { Task { await model.requestAccess() } }, openSettings: MeetCalendarActions.openSettings)
                }
            case .denied:
                MeetAlertCard(action: MeetCalendarActions.openSettings)
            case .failed(let error):
                MeetAlertCard(title: "Cannot read calendars", detail: error, button: "Try again") { Task { await model.refresh() } }
            case .upcoming:
                ForEach(model.accounts) { account in
                    MeetSettingsCard {
                        Text(account.title).meetText(.captionStrong).foregroundStyle(MeetColor.textSecondary.color)
                            .padding(.horizontal, MeetSpace.s250).padding(.top, MeetSettingsMetrics.accountTop).padding(.bottom, MeetSpace.s100)
                        let calendars = model.calendars.filter { $0.accountID == account.id }
                        ForEach(calendars) { calendar in
                                MeetCardDivider()
                                MeetCalendarSettingsRow(calendar: calendar, enabled: Binding(get: { model.isEnabled(calendar.id) }, set: { value in
                                    Task { await model.setEnabled(value, id: calendar.id) }
                                })) {
                                    if let spaces, model.isEnabled(calendar.id), !calendar.allDayOnly { CalendarSpaceChoice(spaces: spaces, calendar: calendar) }
                                }
                                if let spaces { CalendarSpaceError(spaces: spaces, calendar: calendar) }
                        }
                    }
                }
                if model.calendars.isEmpty {
                    MeetEmptyState(title: "No calendars found", detail: "Add an account in the Calendar app on this Mac.", icon: .objectCalendar)
                }
            }
            if model.access == .notDetermined, let error = model.error { MeetRowDescription(text: error) }
        }.padding(.top, MeetSettingsMetrics.top - MeetLayout.pageTop)
    }
}
/// «Give a calendar a space…» under the page detail, once the owner has spaces.
private struct CalendarSpacesNote: View {
    let spaces: SpacesModel
    var body: some View {
        if spaces.hasSpaces {
            Text("Give a calendar a space and its meetings go straight there instead of Inbox.")
                .meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color).fixedSize(horizontal: false, vertical: true)
        }
    }
}
/// One calendar's Space picker; reads the Spaces model in its own body.
private struct CalendarSpaceChoice: View {
    let spaces: SpacesModel
    let calendar: MeetCalendar
    var body: some View {
        if spaces.hasSpaces {
            MeetSpaceSelect(spaces: spaces.spaces, selected: spaces.space(forCalendar: calendar.id), calendar: calendar.title) {
                spaces.setSpace($0, forCalendar: calendar.id)
            }
        }
    }
}
/// Why this calendar's space was not saved, under its row.
private struct CalendarSpaceError: View {
    let spaces: SpacesModel
    let calendar: MeetCalendar
    var body: some View {
        MeetInlineError(message: spaces.error(for: .calendar(calendar.id)), style: .caption)
            .padding(.horizontal, MeetSpace.s200).padding(.bottom, MeetSpace.s100)
    }
}
struct CalendarHomeBlock: View {
    @Bindable var model: CalendarModel
    /// Opens an upcoming meeting's card.
    var open: ((CalendarEvent) -> Void)? = nil
    var record: ((CalendarEvent) -> Void)? = nil
    var body: some View {
        if model.homeState != .loading { section }
    }
    private var section: some View {
        MeetUpcomingSection {
            switch model.homeState {
            case .loading: EmptyView()
            case .connect:
                MeetCalendarSetupRow(access: model.access, busy: model.requesting,
                    allow: { Task { await model.requestAccess() } }, openSettings: MeetCalendarActions.openSettings)
                if let error = model.error {
                    MeetRowDescription(text: error)
                        .padding(.horizontal, MeetSpace.s250).padding(.bottom, MeetSpace.s200)
                }
            case .denied:
                MeetCalendarRecoveryRow(action: MeetCalendarActions.openSettings)
            case .failed(let error):
                MeetCalendarRecoveryRow(title: "Cannot read calendars", detail: error, button: "Try again") { Task { await model.refresh() } }
            case .upcoming(let days):
                if days.isEmpty {
                    MeetUpcomingEmptyRow()
                } else {
                    MeetUpcomingDays(days: days, now: model.displayNow, timeZone: model.displayTimeZone, timeFormat: model.timeFormat, open: open, record: record)
                }
            }
        }
    }
}
