import Foundation

/// One length format for every screen (`N6`): «45 s», «36 min», «1 h», «1 h 50 min».
enum DurationFormat {
    static func text(_ seconds: Double) -> String {
        if seconds < 59.5 { return "\(max(1, Int(seconds.rounded()))) s" }
        let minutes = Int((seconds + 30) / 60)
        guard minutes >= 60 else { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }

    static func text(microseconds: Int64) -> String { text(Double(microseconds) / 1_000_000) }
}

public struct CalendarMeeting: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let calendarItemExternalID: String
    public let occurrenceStart: String
    public let calendarID: String
    public let calendarTitle: String
    public let title: String
    public let start: String
    public let end: String
    public let attendees: [String]
    /// Calendar invitees when this value comes from an event with participants;
    /// nil for rows read from the database. Saving a non-nil list rebuilds the
    /// meeting's `meetingPeople` (people are read with `meetingParticipants`).
    public let participants: [CalendarParticipant]?
    /// Parsed once: the feed, People counts and Promises sort and filter by them.
    public let date: Date
    public let endDate: Date
    public init(event: CalendarEvent) {
        calendarItemExternalID = event.calendarItemExternalID
        occurrenceStart = (event.hasRecurrenceRules || event.isDetached) ? event.occurrenceStart.map(AppDatabase.timestamp) ?? "" : ""
        id = AppDatabase.noteID(for: calendarItemExternalID + "|" + occurrenceStart)
        calendarID = event.calendarID; calendarTitle = event.calendarTitle; title = event.title
        start = AppDatabase.timestamp(event.start); end = AppDatabase.timestamp(event.end)
        attendees = event.attendees.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        participants = event.participants.isEmpty ? nil : event.participants
        // From the stored text, as for a database row, so equal meetings stay equal.
        date = PlaudTime.parseUTC(start) ?? .distantPast; endDate = PlaudTime.parseUTC(end) ?? .distantPast
    }
    init(id: UUID, calendarItemExternalID: String, occurrenceStart: String, calendarID: String,
         calendarTitle: String, title: String, start: String, end: String, attendees: [String],
         participants: [CalendarParticipant]? = nil) {
        self.id = id; self.calendarItemExternalID = calendarItemExternalID; self.occurrenceStart = occurrenceStart
        self.calendarID = calendarID; self.calendarTitle = calendarTitle; self.title = title
        self.start = start; self.end = end; self.attendees = attendees; self.participants = participants
        date = PlaudTime.parseUTC(start) ?? .distantPast; endDate = PlaudTime.parseUTC(end) ?? .distantPast
    }
}
public enum MeetingLink: String, Sendable { case auto, manual }
public struct NoteMeeting: Equatable, Sendable {
    public let noteID: UUID
    public let meetingID: UUID
    public let link: MeetingLink
}
public struct MeetingSnapshot: Equatable, Sendable {
    public var notes: [NoteRow]
    public var meetings: [CalendarMeeting]
    public var links: [NoteMeeting]
    public var profiles: [UUID: NoteProfile] = [:]
    public var titles: [UUID: String] = [:]
    /// A returned Notes page may coexist with a linked PLAUD card.
    var linkedCalendarPages: Set<UUID> = []
}
public struct NoteFeedItem: Identifiable, Equatable, Sendable {
    public var id: UUID { recording?.id ?? meeting!.id }
    public let recording: NoteRow?
    public let meeting: CalendarMeeting?
    /// A Plaud recording of a calendar meeting that also has a local recording.
    /// Hidden from lists and counts, while still reachable by exact id, search, promises and the meeting page.
    public let isSecondaryRecording: Bool
    private let profile: NoteProfile?
    private let meetingProfile: NoteProfile?
    private let manualTitle: String?
    public var title: String { recording?.manualTitle ?? manualTitle.flatMap { $0.isEmpty ? nil : $0 } ?? meeting?.title ?? recording?.plaudTitle ?? "" }
    public var description: String? { profile?.description }
    public var icon: String? { profile?.icon }
    public var attendees: [String] { meeting?.attendees ?? [] }
    public var tileColor: NoteTileColor { (meeting != nil ? meetingProfile : profile)?.tileColor ?? .gray }
    public var start: String { meeting?.start ?? recording!.start }
    public var date: Date { meeting?.date ?? recording?.date ?? .distantPast }
    public var endDate: Date { meeting?.endDate ?? date.addingTimeInterval(Double(recording?.durationSeconds ?? 0)) }
    public var isEmpty: Bool { recording == nil }
    /// Several recordings auto-linked to one meeting are one row each with the same
    /// title and time; each such row says how long its recording is («1 h», «7 h 1 min»).
    /// Card id -> that text, for the cards of `cards` that share their meeting with another.
    static func recordingDetails(_ cards: [NoteFeedItem]) -> [UUID: String] {
        var counts: [UUID: Int] = [:]
        for card in cards where card.recording != nil && !card.isSecondaryRecording { if let meeting = card.meeting?.id { counts[meeting, default: 0] += 1 } }
        guard counts.values.contains(where: { $0 > 1 }) else { return [:] }
        var result: [UUID: String] = [:]
        for card in cards where !card.isSecondaryRecording {
            guard let recording = card.recording, let meeting = card.meeting?.id, (counts[meeting] ?? 0) > 1 else { continue }
            result[card.id] = length(recording.durationSeconds)
        }
        return result
    }
    static func length(_ seconds: Int) -> String { DurationFormat.text(Double(seconds)) }
    init(recording: NoteRow?, meeting: CalendarMeeting?, profile: NoteProfile? = nil,
         meetingProfile: NoteProfile? = nil, manualTitle: String? = nil, isSecondaryRecording: Bool = false) {
        precondition(recording != nil || meeting != nil)
        self.recording = recording; self.meeting = meeting; self.isSecondaryRecording = isSecondaryRecording
        self.profile = profile; self.meetingProfile = meetingProfile; self.manualTitle = manualTitle
    }
}
public enum MeetingRules {
    public static let reconcileDays = 14
    public static let paddingDays = 1
    /// Recording start relative to meeting start. Both boundaries are inclusive.
    public static let autoWindow: ClosedRange<TimeInterval> = (-10 * 60)...(25 * 60)
    static func calendar(_ zone: TimeZone) -> Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = zone; return c }
    public static func nearbyDay(_ date: Date, timeZone: TimeZone) -> DateInterval {
        let c = calendar(timeZone); let day = c.startOfDay(for: date)
        return DateInterval(start: c.date(byAdding: .day, value: -1, to: day)!, end: c.date(byAdding: .day, value: 2, to: day)!)
    }
    public static func matchingInterval(now: Date, timeZone: TimeZone) -> DateInterval {
        let c = calendar(timeZone)
        let today = c.startOfDay(for: now)
        return DateInterval(start: c.date(byAdding: .day, value: -reconcileDays, to: today)!, end: c.date(byAdding: .day, value: reconcileDays, to: today)!)
    }
    public static func readInterval(now: Date, firstLaunch: Date, lastReconcile: Date?, startup: Bool, timeZone: TimeZone) -> DateInterval {
        let c = calendar(timeZone); let today = c.startOfDay(for: now)
        var start = c.date(byAdding: .day, value: -reconcileDays - paddingDays, to: today)!
        if startup, let lastReconcile {
            start = min(start, max(c.startOfDay(for: firstLaunch), c.startOfDay(for: lastReconcile)))
        }
        return DateInterval(start: start, end: c.date(byAdding: .day, value: reconcileDays + paddingDays, to: today)!)
    }
    public static func canDelete(_ meeting: CalendarMeeting, now: Date) -> Bool {
        meeting.date > now.addingTimeInterval(-Double(reconcileDays) * 86_400) && meeting.date < now.addingTimeInterval(Double(reconcileDays) * 86_400)
    }
    /// Prefer an eligible enabled copy; retain other copies for existence/deletion checks.
    /// Calendar ID breaks ties, independently of source enumeration order.
    public static func representatives(_ events: [CalendarEvent], enabledIDs: Set<String>) -> [UUID: CalendarEvent] {
        var result: [UUID: CalendarEvent] = [:]
        let sorted = events.sorted {
            let a = enabledIDs.contains($0.calendarID), b = enabledIDs.contains($1.calendarID)
            let candidateA = a && $0.isMeeting, candidateB = b && $1.isMeeting
            if candidateA != candidateB { return candidateA }
            if a != b { return a }
            if $0.calendarID != $1.calendarID { return $0.calendarID < $1.calendarID }
            return $0.start < $1.start
        }
        for event in sorted {
            let id = event.meetingID
            if result[id] == nil { result[id] = event }
        }
        return result
    }
    public static func candidates(_ events: [CalendarEvent], enabledIDs: Set<String>) -> [CalendarEvent] {
        representatives(events, enabledIDs: enabledIDs).values.filter { $0.isMeeting && enabledIDs.contains($0.calendarID) }
    }
    public static func automaticMeeting(recordingStart: Date, events: [CalendarEvent], enabledIDs: Set<String>) -> CalendarEvent? {
        automaticMeeting(recordingStart: recordingStart, candidates: candidates(events, enabledIDs: enabledIDs))
    }
    static func automaticMeeting(recordingStart: Date, candidates: [CalendarEvent]) -> CalendarEvent? {
        let matches = candidates.filter { autoWindow.contains(recordingStart.timeIntervalSince($0.start)) }
        return matches.count == 1 ? matches[0] : nil
    }
    public static func pickerEvents(_ events: [CalendarEvent], around date: Date, enabledIDs: Set<String>, timeZone: TimeZone, query: String = "") -> [CalendarEvent] {
        let interval = nearbyDay(date, timeZone: timeZone)
        return candidates(events, enabledIDs: enabledIDs).filter { $0.start >= interval.start && $0.start < interval.end && matches($0.title, query) }.sorted {
            let a = abs($0.start.timeIntervalSince(date)), b = abs($1.start.timeIntervalSince(date))
            return a == b ? $0.meetingID.uuidString < $1.meetingID.uuidString : a < b
        }
    }
    static func matches(_ title: String, _ query: String) -> Bool { title.localizedStandardContains(query.trimmingCharacters(in: .whitespacesAndNewlines)) || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    public static func feed(_ snapshot: MeetingSnapshot, disabledIDs: Set<String>, firstLaunch: Date, now: Date, timeZone: TimeZone) -> [NoteFeedItem] {
        feed(cards: MeetingCardResolver(snapshot: snapshot).cards, disabledIDs: disabledIDs, firstLaunch: firstLaunch, now: now, timeZone: timeZone)
    }
    /// The shared feed filter: the Meetings feed, the Inbox, space pages, People and
    /// Companies counts and every MCP list use it. Every recording; a calendar-only meeting of
    /// an enabled calendar once it has ended, from the first launch day (nil: no lower bound,
    /// a helper that cannot read the app's settings).
    static func feed(cards: [NoteFeedItem], disabledIDs: Set<String>, firstLaunch: Date?, now: Date, timeZone: TimeZone) -> [NoteFeedItem] {
        let firstDay = firstLaunch.map { calendar(timeZone).startOfDay(for: $0) }
        return cards.filter { card in
            if card.isSecondaryRecording { return false }
            if card.recording != nil { return true }
            guard let meeting = card.meeting else { return false }
            return !disabledIDs.contains(meeting.calendarID) && meeting.endDate <= now && (firstDay.map { meeting.date >= $0 } ?? true)
        }
    }
}

/// Pure reconciliation policy. The database owns only atomic application and changed-column writes.
enum MeetingReconciliation {
    static func apply(_ state: MeetingSnapshot, _ input: ReconcileInput) -> MeetingSnapshot {
        let manual = Set(state.links.filter { $0.link == .manual }.map(\.meetingID))
        let local = Set(state.notes.filter { $0.recordingID != nil }.map(\.id))
        let protected = Set(state.links.filter { local.contains($0.noteID) }.map(\.meetingID))
        let original = Dictionary(uniqueKeysWithValues: state.meetings.map { ($0.id, $0) })
        var meetings = original
        var links = Dictionary(uniqueKeysWithValues: state.links.map { ($0.noteID, $0) })
        let manuallyLinkedNotes = Set(state.links.filter { $0.link == .manual }.map(\.noteID))
        let found = MeetingRules.representatives(input.events, enabledIDs: input.enabledIDs)
        var events = found
        var deleted = Set<UUID>()
        for meeting in state.meetings {
            let event = found[meeting.id] ?? input.lookups[meeting.calendarItemExternalID].flatMap { copies in
                MeetingRules.representatives(copies.filter { CalendarMeeting(event: $0).id == meeting.id }, enabledIDs: input.enabledIDs)[meeting.id]
            }
            if let event {
                events[meeting.id] = event
                if !event.isMeeting && MeetingRules.canDelete(meeting, now: input.now) && !manual.contains(meeting.id) && input.availableIDs.contains(meeting.calendarID) {
                    deleted.insert(meeting.id)
                } else { meetings[meeting.id] = CalendarMeeting(event: event) }
            } else if MeetingRules.canDelete(meeting, now: input.now), input.availableIDs.contains(meeting.calendarID) {
                if !meeting.occurrenceStart.isEmpty {
                    if !manual.contains(meeting.id) { deleted.insert(meeting.id) }
                } else if input.lookups[meeting.calendarItemExternalID] != nil { deleted.insert(meeting.id) }
            }
        }
        for (id, event) in found where original[id] == nil && event.isMeeting && input.enabledIDs.contains(event.calendarID) && event.end <= input.now && event.start >= input.firstDay {
            meetings[id] = CalendarMeeting(event: event)
        }
        deleted.subtract(protected)
        for id in deleted { meetings[id] = nil }
        links = links.filter { !deleted.contains($0.value.meetingID) }
        let candidates = MeetingRules.candidates(Array(events.values), enabledIDs: input.enabledIDs)
        for note in state.notes where note.date >= input.interval.start && note.date < input.interval.end {
            if local.contains(note.id) || manuallyLinkedNotes.contains(note.id) { continue }
            let old = links[note.id]
            if let old {
                if old.link == .manual { continue }
                if let meeting = original[old.meetingID], !input.availableIDs.contains(meeting.calendarID) { continue }
            }
            if let event = MeetingRules.automaticMeeting(recordingStart: note.date, candidates: candidates) {
                let meeting = CalendarMeeting(event: event)
                meetings[meeting.id] = meeting
                links[note.id] = NoteMeeting(noteID: note.id, meetingID: meeting.id, link: .auto)
            } else { links[note.id] = nil }
        }
        return MeetingSnapshot(notes: state.notes, meetings: meetings.values.sorted { $0.id.uuidString < $1.id.uuidString },
                               links: links.values.sorted { $0.noteID.uuidString < $1.noteID.uuidString },
                               profiles: state.profiles, titles: state.titles, linkedCalendarPages: state.linkedCalendarPages)
    }
}

extension CalendarEvent {
    var meetingID: UUID {
        let occurrence = (hasRecurrenceRules || isDetached) ? occurrenceStart.map(AppDatabase.timestamp) ?? "" : ""
        return AppDatabase.noteID(for: calendarItemExternalID + "|" + occurrence)
    }
}
