import Foundation

// Injected-model views and the component gallery never instantiate a system service.
private struct PreviewCalendarSource: CalendarSource {
    func accessStatus() async -> CalendarAccess { .notDetermined }
    func requestAccess() async throws {}
    func calendars() async throws -> [SourceCalendar] { [] }
    func events(in interval: DateInterval, calendarIDs: Set<String>) async throws -> [CalendarEvent] { [] }
    func calendarItems(withExternalIdentifier identifier: String) async throws -> [CalendarEvent] { [] }
    func changes() async -> AsyncStream<Void> { AsyncStream { $0.finish() } }
}
@MainActor private struct PreviewLoginController: LoginItemController {
    var status: LoginItemStatus { .disabled }
    func setEnabled(_ enabled: Bool) async throws {}
}
@MainActor private final class PreviewCalendarClock: CalendarClock {
    let timeZone: TimeZone
    init(timeZone: TimeZone) { self.timeZone = timeZone }
    var now: Date { Date() }
    func updates() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
}
extension CalendarModel {
    @MainActor static func preview(timeZone: TimeZone = .autoupdatingCurrent) -> CalendarModel {
        CalendarModel(source: PreviewCalendarSource(), preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                      clock: PreviewCalendarClock(timeZone: timeZone), loaded: true)
    }
}
extension GeneralSettingsModel {
    @MainActor static func preview() -> GeneralSettingsModel {
        GeneralSettingsModel(defaults: UserDefaults(suiteName: UUID().uuidString)!, login: PreviewLoginController())
    }
}
