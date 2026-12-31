import SwiftUI

struct GeneralScreen: View {
    @ObservedObject var model: GeneralSettingsModel
    /// The background sources' status with the last error and Try again.
    var sync: DSSyncSources? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpace.s300) {
            DSSettingsPageHeader(title: "General")
            DSSettingsCard {
                DSSettingsRow(title: "Open at login", detail: "Since starts with your Mac and syncs in the background.") {
                    DSToggle(label: "Open at login", isOn: Binding(get: { model.loginIsOn }, set: { value in
                        Task { await model.setLoginEnabled(value) }
                    })).disabled(model.changingLogin)
                }
                if let detail = model.loginDetail {
                    DSRowDescription(text: detail).padding(.horizontal, DSSpace.s250).padding(.bottom, DSSpace.s200)
                }
                if model.iCloudSyncAvailable {
                    DSCardDivider()
                    DSSettingsRow(title: "Sync with iCloud", detail: model.iCloudSyncDetail) {
                        DSToggle(label: "Sync with iCloud", isOn: $model.iCloudSyncEnabled)
                    }
                }
                DSCardDivider()
                DSSettingsRow(title: "Appearance") { DSAppearanceControl(selection: $model.appearance) }
                DSCardDivider()
                DSSettingsRow(title: "Time zone", detail: model.timeZoneDetail) {
                    DSSelectValue(selection: $model.timeZoneIdentifier, options: model.timeZoneOptions,
                                    label: "Time zone", menuWidth: DSSelectMetrics.timeZoneWidth)
                }
                DSCardDivider()
                DSSettingsRow(title: "Time format") {
                    DSSelectValue(selection: Binding(get: { model.timeFormat.rawValue }, set: {
                        if let value = TimeFormat(rawValue: $0) { model.timeFormat = value }
                    }), options: TimeFormat.allCases.map { .init(id: $0.rawValue, title: $0.rawValue) }, label: "Time format")
                }
            }
            if let sync { DSSyncStatusCard(sources: sync) }
        }.padding(.top, DSSettingsMetrics.top - DSLayout.pageTop)
            .onAppear { model.refreshTimeZoneOptions() }
    }
}
struct CalendarsScreen: View {
    @Bindable var model: CalendarModel
    /// A Space picker on each enabled calendar.
    var spaces: SpacesModel? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpace.s300) {
            DSSettingsPageHeader(title: "Calendars", detail: "Since uses the calendars from the Calendar app on this Mac. To add another Google account, open System Settings › Internet Accounts.")
            if let spaces { CalendarSpacesNote(spaces: spaces).padding(.top, -DSSpace.s200) }
            switch model.homeState {
            case .loading: EmptyView()
            case .connect:
                DSSettingsCard {
                    DSCalendarSetupRow(access: model.access, busy: model.requesting,
                        allow: { Task { await model.requestAccess() } }, openSettings: DSCalendarActions.openSettings)
                }
            case .denied:
                DSAlertCard(action: DSCalendarActions.openSettings)
            case .failed(let error):
                DSAlertCard(title: "Cannot read calendars", detail: error, button: "Try again") { Task { await model.refresh() } }
            case .upcoming:
                ForEach(model.accounts) { account in
                    DSSettingsCard {
                        Text(account.title).dsText(.captionStrong).foregroundStyle(DSColor.textSecondary.color)
                            .padding(.horizontal, DSSpace.s250).padding(.top, DSSettingsMetrics.accountTop).padding(.bottom, DSSpace.s100)
                        let calendars = model.calendars.filter { $0.accountID == account.id }
                        ForEach(calendars) { calendar in
                                DSCardDivider()
                                DSCalendarSettingsRow(calendar: calendar, enabled: Binding(get: { model.isEnabled(calendar.id) }, set: { value in
                                    Task { await model.setEnabled(value, id: calendar.id) }
                                })) {
                                    if let spaces, model.isEnabled(calendar.id), !calendar.allDayOnly { CalendarSpaceChoice(spaces: spaces, calendar: calendar) }
                                }
                                if let spaces { CalendarSpaceError(spaces: spaces, calendar: calendar) }
                        }
                    }
                }
                if model.calendars.isEmpty {
                    DSEmptyState(title: "No calendars found", detail: "Add an account in the Calendar app on this Mac.", icon: .objectCalendar)
                }
            }
            if model.access == .notDetermined, let error = model.error { DSRowDescription(text: error) }
        }.padding(.top, DSSettingsMetrics.top - DSLayout.pageTop)
    }
}
/// «Give a calendar a space…» under the page detail, once the owner has spaces.
private struct CalendarSpacesNote: View {
    let spaces: SpacesModel
    var body: some View {
        if spaces.hasSpaces {
            Text("Give a calendar a space and its meetings go straight there instead of Inbox.")
                .dsText(.footnote).foregroundStyle(DSColor.textSecondary.color).fixedSize(horizontal: false, vertical: true)
        }
    }
}
/// One calendar's Space picker; reads the Spaces model in its own body.
private struct CalendarSpaceChoice: View {
    let spaces: SpacesModel
    let calendar: SourceCalendar
    var body: some View {
        if spaces.hasSpaces {
            DSSpaceSelect(spaces: spaces.spaces, selected: spaces.space(forCalendar: calendar.id), calendar: calendar.title) {
                spaces.setSpace($0, forCalendar: calendar.id)
            }
        }
    }
}
/// Why this calendar's space was not saved, under its row.
private struct CalendarSpaceError: View {
    let spaces: SpacesModel
    let calendar: SourceCalendar
    var body: some View {
        DSInlineError(message: spaces.error(for: .calendar(calendar.id)), style: .caption)
            .padding(.horizontal, DSSpace.s200).padding(.bottom, DSSpace.s100)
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
        DSUpcomingSection {
            switch model.homeState {
            case .loading: EmptyView()
            case .connect:
                DSCalendarSetupRow(access: model.access, busy: model.requesting,
                    allow: { Task { await model.requestAccess() } }, openSettings: DSCalendarActions.openSettings)
                if let error = model.error {
                    DSRowDescription(text: error)
                        .padding(.horizontal, DSSpace.s250).padding(.bottom, DSSpace.s200)
                }
            case .denied:
                DSCalendarRecoveryRow(action: DSCalendarActions.openSettings)
            case .failed(let error):
                DSCalendarRecoveryRow(title: "Cannot read calendars", detail: error, button: "Try again") { Task { await model.refresh() } }
            case .upcoming(let days):
                if days.isEmpty {
                    DSUpcomingEmptyRow()
                } else {
                    DSUpcomingDays(days: days, now: model.displayNow, timeZone: model.displayTimeZone, timeFormat: model.timeFormat, open: open, record: record)
                }
            }
        }
    }
}
