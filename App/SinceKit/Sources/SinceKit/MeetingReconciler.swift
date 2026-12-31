import Foundation

public struct ReconcileContext: Sendable {
    public let now: Date
    public let timeZone: TimeZone
    public let firstLaunch: Date
    public let lastReconcile: Date?
    public var startup: Bool
    public let disabledIDs: Set<String>
}

/// IO runs on this actor; current DB state is applied atomically after all calendar reads succeed.
/// Overlapping requests join one runner and leave one latest follow-up pass.
public actor MeetingReconciler {
    private let source: any CalendarSource
    private let database: AppDatabase
    private var running = false
    private var pending: ReconcileContext?
    private var waiters: [CheckedContinuation<Date?, Error>] = []
    public init(source: any CalendarSource, database: AppDatabase) { self.source = source; self.database = database }
    public func reconcile(_ context: ReconcileContext) async throws -> Date? {
        var next = context
        next.startup = context.startup || pending?.startup == true
        pending = next
        if running { return try await withCheckedThrowingContinuation { waiters.append($0) } }
        running = true
        var completed: Date?
        var failure: Error?
        repeat {
            guard let request = pending else { break }
            pending = nil
            do { if try await pass(request) { completed = request.now }; failure = nil }
            catch { failure = (error is CancellationError || Task.isCancelled) ? CancellationError() : error }
        } while pending != nil && !Task.isCancelled
        running = false
        let result: Result<Date?, Error> = failure.map(Result.failure) ?? .success(completed)
        let joined = waiters; waiters = []
        joined.forEach { $0.resume(with: result) }
        return try result.get()
    }
    private func pass(_ context: ReconcileContext) async throws -> Bool {
        try Task.checkCancellation()
        guard await source.accessStatus() == .fullAccess else {
            try Task.checkCancellation()
            return false
        }
        let calendars = try await source.calendars()
        let available = Set(calendars.map(\.id))
        let enabled = available.subtracting(context.disabledIDs)
        let interval = MeetingRules.readInterval(now: context.now, firstLaunch: context.firstLaunch, lastReconcile: context.lastReconcile, startup: context.startup, timeZone: context.timeZone)
        let events = try await source.events(in: interval, calendarIDs: available)
        let found = Set(events.map(\.meetingID))
        let state = try database.meetingSnapshot()
        var lookups: [String: [CalendarEvent]] = [:]
        for meeting in state.meetings where meeting.occurrenceStart.isEmpty && !found.contains(meeting.id) && available.contains(meeting.calendarID) && MeetingRules.canDelete(meeting, now: context.now) {
            if lookups[meeting.calendarItemExternalID] == nil { lookups[meeting.calendarItemExternalID] = try await source.calendarItems(withExternalIdentifier: meeting.calendarItemExternalID) }
        }
        guard await source.accessStatus() == .fullAccess else {
            try Task.checkCancellation()
            return false
        }
        let stillAvailable = Set(try await source.calendars().map(\.id)).intersection(available)
        try Task.checkCancellation()
        try await database.reconcile(ReconcileInput(events: events, lookups: lookups, availableIDs: stillAvailable, enabledIDs: enabled.intersection(stillAvailable), interval: MeetingRules.matchingInterval(now: context.now, timeZone: context.timeZone), now: context.now, firstDay: MeetingRules.calendar(context.timeZone).startOfDay(for: context.firstLaunch)))
        return true
    }
    public func linkImported(noteID: UUID, start: Date, timeZone: TimeZone, disabledIDs: Set<String>) async throws {
        guard await source.accessStatus() == .fullAccess else { return }
        let available = Set(try await source.calendars().map(\.id))
        let enabled = available.subtracting(disabledIDs)
        let events = try await source.events(in: MeetingRules.nearbyDay(start, timeZone: timeZone), calendarIDs: enabled)
        guard await source.accessStatus() == .fullAccess else { return }
        let stillEnabled = Set(try await source.calendars().map(\.id)).intersection(enabled)
        try await database.autoLinkImported(noteID: noteID, events: events, enabledIDs: stillEnabled)
    }
    /// Use the tap time, including just-ended events and events across midnight.
    func recordingMeeting(at date: Date, timeZone: TimeZone, disabledIDs: Set<String>) async -> CalendarMeeting? {
        guard let events = try? await chooseMeetings(around: date, timeZone: timeZone, disabledIDs: disabledIDs) else {
            return nil
        }
        // The participant list excludes the owner and resources such as rooms.
        // A recording belongs to a meeting from 5 minutes before its start to 15 after.
        let match = events.filter {
            !$0.participants.isEmpty && (-5 * 60...15 * 60).contains(date.timeIntervalSince($0.start))
        }.min {
            let lhs = abs($0.start.timeIntervalSince(date)), rhs = abs($1.start.timeIntervalSince(date))
            return lhs == rhs ? $0.start < $1.start : lhs < rhs
        }
        return match.map(CalendarMeeting.init(event:))
    }

    func splitMeetings(around date: Date, timeZone: TimeZone, disabledIDs: Set<String>) async -> [CalendarEvent]? {
        guard await source.accessStatus() == .fullAccess else { return nil }
        do {
            let enabled = Set(try await source.calendars().map(\.id)).subtracting(disabledIDs)
            let events = try await source.events(in: MeetingRules.nearbyDay(date, timeZone: timeZone), calendarIDs: enabled)
            guard await source.accessStatus() == .fullAccess else { return nil }
            let stillEnabled = Set(try await source.calendars().map(\.id)).intersection(enabled)
            return MeetingRules.candidates(events, enabledIDs: stillEnabled)
        } catch {
            return nil
        }
    }

    public func chooseMeetings(around date: Date, timeZone: TimeZone, disabledIDs: Set<String>) async throws -> [CalendarEvent] {
        guard await source.accessStatus() == .fullAccess else { return [] }
        let enabled = Set(try await source.calendars().map(\.id)).subtracting(disabledIDs)
        let events = try await source.events(in: MeetingRules.nearbyDay(date, timeZone: timeZone), calendarIDs: enabled)
        guard await source.accessStatus() == .fullAccess else { return [] }
        let stillEnabled = Set(try await source.calendars().map(\.id)).intersection(enabled)
        return MeetingRules.pickerEvents(events, around: date, enabledIDs: stillEnabled, timeZone: timeZone)
    }
}
