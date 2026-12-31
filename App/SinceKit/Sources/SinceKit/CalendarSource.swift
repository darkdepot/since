import Foundation
import CryptoKit

public enum CalendarAccess: Sendable, CaseIterable {
    case notDetermined, fullAccess, denied, restricted, writeOnly
}

public enum CalendarTone: String, Sendable, CaseIterable {
    case cyan, green, purple, blue
    public static func forIdentifier(_ identifier: String) -> Self {
        let digest = SHA256.hash(data: Data(identifier.utf8))
        return allCases[Int(Array(digest)[0]) % allCases.count]
    }
}

public struct SourceCalendar: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let account: String
    public let accountID: String
    /// Birthdays and subscribed feeds such as Holidays: all-day dates, never meetings, so they
    /// get no Space.
    public let allDayOnly: Bool
    public var color: CalendarTone { .forIdentifier(id) }
    public init(id: String, title: String, account: String, accountID: String? = nil, allDayOnly: Bool = false) {
        self.id = id; self.title = title; self.account = account; self.accountID = accountID ?? account; self.allDayOnly = allDayOnly
    }
}

public struct CalendarAccount: Identifiable, Equatable {
    public let id: String
    public let title: String
}

/// A recurring occurrence keeps its original occurrence date when moved.
public struct CalendarEvent: Equatable, Sendable, Identifiable {
    public struct Identity: Hashable, Sendable {
        public let calendarItemExternalID: String
        public let occurrenceStart: Date?
    }
    public let calendarItemExternalID: String
    public let occurrenceStart: Date?
    public let calendarID: String
    public let calendarTitle: String
    public let title: String
    public let start: Date
    public let end: Date
    public let isAllDay: Bool
    public let isDeclined: Bool
    public let hasRecurrenceRules: Bool
    public let isDetached: Bool
    public let attendees: [String]
    /// Invitees with an email, organizer included, owner excluded.
    public let participants: [CalendarParticipant]
    /// The owner's addresses seen on this event (`isCurrentUser` attendee or organizer).
    public let ownerEmails: [String]
    /// The owner's own name on this event ("" when EventKit has none): a run-time profile default.
    public let ownerName: String
    public var id: Identity { .init(calendarItemExternalID: calendarItemExternalID, occurrenceStart: occurrenceStart) }
    func withTitle(_ title: String) -> CalendarEvent {
        CalendarEvent(calendarItemExternalID: calendarItemExternalID, occurrenceStart: occurrenceStart,
            calendarID: calendarID, calendarTitle: calendarTitle, title: title, start: start, end: end,
            isAllDay: isAllDay, isDeclined: isDeclined, hasRecurrenceRules: hasRecurrenceRules,
            isDetached: isDetached, attendees: attendees, participants: participants, ownerEmails: ownerEmails, ownerName: ownerName)
    }
    public var isMeeting: Bool { !isAllDay && !isDeclined && end > start }
    /// Guest names without blanks, by name: EventKit returns guests in a different order
    /// on each read, which reshuffled feed avatars and rewrote stored meetings.
    static func stableAttendees(_ names: [String]) -> [String] {
        names.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.sorted {
            let order = $0.localizedCaseInsensitiveCompare($1)
            return order == .orderedSame ? $0 < $1 : order == .orderedAscending
        }
    }
    public init(calendarItemExternalID: String, occurrenceStart: Date? = nil, calendarID: String,
                calendarTitle: String = "", title: String, start: Date, end: Date,
                isAllDay: Bool = false, isDeclined: Bool = false, hasRecurrenceRules: Bool = false,
                isDetached: Bool = false, attendees: [String] = [], participants: [CalendarParticipant] = [],
                ownerEmails: [String] = [], ownerName: String = "") {
        self.calendarItemExternalID = calendarItemExternalID; self.occurrenceStart = occurrenceStart
        self.calendarID = calendarID; self.calendarTitle = calendarTitle; self.title = title
        self.start = start; self.end = end; self.isAllDay = isAllDay; self.isDeclined = isDeclined
        self.hasRecurrenceRules = hasRecurrenceRules; self.isDetached = isDetached; self.attendees = attendees
        self.participants = participants; self.ownerEmails = ownerEmails.map(PersonEmail.normalize)
        self.ownerName = ownerName
    }
}

/// One invitee with an email address (EventKit `mailto:`). The owner, rooms,
/// resources and groups are never participants: their emails are not people.
public struct CalendarParticipant: Equatable, Hashable, Sendable {
    /// Normalized: trimmed, lowercase, without `mailto:` and its `?parameters`.
    public let email: String
    /// A real calendar name or "": EventKit repeats the address when a name is missing.
    public let name: String
    public let declined: Bool
    public let organizer: Bool
    public init(email: String, name: String = "", declined: Bool = false, organizer: Bool = false) {
        self.email = PersonEmail.normalize(email)
        self.name = PersonEmail.calendarName(name, email: self.email)
        self.declined = declined; self.organizer = organizer
    }
}

/// Read-only boundary. Events are limited to the supplied enabled calendar IDs and interval.
/// Errors propagate to the UI; no caller needs EventKit or access to the owner's calendars.
public protocol CalendarSource: Sendable {
    func accessStatus() async -> CalendarAccess
    func requestAccess() async throws
    func calendars() async throws -> [SourceCalendar]
    func events(in interval: DateInterval, calendarIDs: Set<String>) async throws -> [CalendarEvent]
    func calendarItems(withExternalIdentifier identifier: String) async throws -> [CalendarEvent]
    func changes() async -> AsyncStream<Void>
}

public struct UpcomingDay: Identifiable, Equatable, Sendable {
    public var id: Date { date }
    public let date: Date
    public let events: [CalendarEvent]
}

public enum UpcomingMeetings {
    public static let windowDays = 14
    public static func interval(now: Date, timeZone: TimeZone) -> DateInterval {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        let start = calendar.startOfDay(for: now)
        return DateInterval(start: start, end: calendar.date(byAdding: .day, value: windowDays, to: start)!)
    }
    public static func days(events: [CalendarEvent], enabledIDs: Set<String>, now: Date, timeZone: TimeZone) -> [UpcomingDay] {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        let window = interval(now: now, timeZone: timeZone)
        var seen = Set<CalendarEvent.Identity>()
        // Stable representative from enabled calendars, independent of EventKit enumeration order.
        let meetings = events.sorted { $0.calendarID < $1.calendarID }.filter {
            enabledIDs.contains($0.calendarID) && $0.isMeeting && $0.end > now &&
                $0.start < window.end && $0.end > window.start && seen.insert($0.id).inserted
        }
        let grouped = Dictionary(grouping: meetings) { calendar.startOfDay(for: max($0.start, window.start)) }
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.startOfDay(for: calendar.date(byAdding: .day, value: 1, to: today)!)
        let dates = [today, tomorrow].filter { grouped[$0] != nil }
        return dates.map { day in
            UpcomingDay(date: day, events: grouped[day, default: []].sorted {
                if $0.start != $1.start { return $0.start < $1.start }
                return $0.calendarItemExternalID < $1.calendarItemExternalID
            })
        }
    }
}
