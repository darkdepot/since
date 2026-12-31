import Foundation
import EventKit

/// EventKit is confined to this actor. Synchronous calendar/event enumeration never runs on the UI actor.
public actor EventKitCalendarSource: CalendarSource {
    /// Created on first use inside the actor, not on the main thread at launch.
    private lazy var store = EKEventStore()
    public init() {}
    public func accessStatus() -> CalendarAccess {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .notDetermined: .notDetermined
        case .fullAccess: .fullAccess
        case .writeOnly: .writeOnly
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .restricted
        }
    }
    public func requestAccess() async throws { _ = try await store.requestFullAccessToEvents() }
    public func calendars() throws -> [SourceCalendar] {
        guard accessStatus() == .fullAccess else { return [] }
        return store.calendars(for: .event).map {
            .init(id: $0.calendarIdentifier, title: $0.title, account: $0.source.title, accountID: $0.source.sourceIdentifier,
                  allDayOnly: $0.type == .birthday || $0.type == .subscription)
        }
    }
    public func events(in interval: DateInterval, calendarIDs: Set<String>) throws -> [CalendarEvent] {
        guard accessStatus() == .fullAccess, !calendarIDs.isEmpty else { return [] }
        let calendars = store.calendars(for: .event).filter { calendarIDs.contains($0.calendarIdentifier) }
        guard !calendars.isEmpty else { return [] }
        let predicate = store.predicateForEvents(withStart: interval.start, end: interval.end, calendars: calendars)
        return store.events(matching: predicate).compactMap(Self.convert)
    }
    public func calendarItems(withExternalIdentifier identifier: String) throws -> [CalendarEvent] {
        guard accessStatus() == .fullAccess else { return [] }
        return store.calendarItems(withExternalIdentifier: identifier).compactMap { ($0 as? EKEvent).flatMap(Self.convert) }
    }
    private static func convert(_ event: EKEvent) -> CalendarEvent? {
            guard let externalID = event.calendarItemExternalIdentifier, !externalID.isEmpty,
                  let start = event.startDate, let end = event.endDate, let calendar = event.calendar else { return nil }
            let recurring = event.hasRecurrenceRules || event.isDetached
            let people = participants(event)
            return CalendarEvent(calendarItemExternalID: externalID,
                occurrenceStart: recurring ? event.occurrenceDate : nil,
                calendarID: calendar.calendarIdentifier, calendarTitle: calendar.title,
                title: event.title ?? "Untitled meeting", start: start, end: end,
                isAllDay: event.isAllDay,
                isDeclined: event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } ?? false,
                hasRecurrenceRules: event.hasRecurrenceRules, isDetached: event.isDetached,
                attendees: CalendarEvent.stableAttendees((event.attendees ?? []).filter { !$0.isCurrentUser }.compactMap(\.name)),
                participants: people.participants, ownerEmails: people.owner, ownerName: people.ownerName)
    }
    /// Only `mailto:` people; the organizer joins when absent from the guest list.
    /// Rooms, resources and groups are skipped by type and by Google's domains.
    private static func participants(_ event: EKEvent) -> (participants: [CalendarParticipant], owner: [String], ownerName: String) {
        func email(_ participant: EKParticipant) -> String? {
            guard participant.url.scheme?.lowercased() == "mailto" else { return nil }
            let value = PersonEmail.normalize(participant.url.absoluteString)
            return PersonEmail.isValid(value) ? value : nil
        }
        let organizer = event.organizer.flatMap(email)
        var owner: [String] = [], ownerName = "", result: [CalendarParticipant] = [], seen = Set<String>()
        for participant in (event.attendees ?? []) + [event.organizer].compactMap({ $0 }) {
            guard let address = email(participant) else { continue }
            if participant.isCurrentUser {
                owner.append(address)
                if ownerName.isEmpty, let name = participant.name, PersonEmail.normalize(name) != address { ownerName = name }
                continue
            }
            guard participant.participantType == .person || participant.participantType == .unknown,
                  PersonEmail.isPerson(address), seen.insert(address).inserted else { continue }
            result.append(CalendarParticipant(email: address, name: participant.name ?? "",
                                              declined: participant.participantStatus == .declined,
                                              organizer: address == organizer))
        }
        return (result, owner, ownerName)
    }
    public func changes() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let center = NotificationCenter.default
            let token = center.addObserver(forName: .EKEventStoreChanged, object: store, queue: nil) { _ in continuation.yield(()) }
            continuation.onTermination = { _ in center.removeObserver(token) }
        }
    }
}
