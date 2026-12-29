import Foundation
import GRDB

public enum MeetReadError: LocalizedError {
    case openMeet, updateDatabase, updateHelper
    case invalid(String), notFound, ambiguous([MeetingCard])

    /// The agent error code; nil keeps `request_failed` (database/helper state).
    public var code: String? {
        switch self {
        case .notFound: return "meeting_not_found"
        case .invalid: return "invalid_request"
        case .ambiguous: return "ambiguous"
        case .openMeet, .updateDatabase: return "open_since"
        case .updateHelper: return "version_mismatch"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .openMeet: return "Since has no database yet. Open Since once to create it."
        case .updateDatabase: return "The Since database is older than this helper. Open Since: it updates the database."
        case .updateHelper: return "The database was made by a newer Since. Update the helper: restart it after updating Since."
        case .invalid(let message): return message
        case .notFound: return "Meeting not found. Find it with list_meetings and pass its id; a title must match the meeting title exactly (case-insensitive)."
        case .ambiguous(let cards):
            // Candidates on one day (several recordings of one event) differ only by id.
            let days = Set(cards.map { ($0.meeting?.start ?? $0.start).prefix(10) })
            let hint = days.count < cards.count ? "Pass one of these ids" : "Pass one of these ids, or the title with date (YYYY-MM-DD)"
            return "\(cards.count) meetings match. \(hint): " + cards.map {
                "\($0.id.uuidString), \($0.start), \($0.title)"
            }.joined(separator: "; ")
        }
    }
}

/// The feed, editor and tools share one card identity/title model, without MainActor.
public typealias MeetingCard = NoteFeedItem

extension MeetingSnapshot {
    func calendarCard(_ meeting: MeetMeeting) -> MeetingCard {
        let profile = profiles[meeting.id]
        return MeetingCard(recording: nil, meeting: meeting, profile: profile,
                           meetingProfile: profile, manualTitle: titles[meeting.id])
    }
}

/// A calendar page can still be open after it disappears from the list of cards.
/// Read it by its own ID inside the write transaction, without following aliases.
enum MeetingWriteTarget: Sendable {
    case reference(String)
    case calendarPage(UUID)

    func resolve(in db: Database, timeZone: TimeZone = .current) throws -> MeetingCard {
        switch self {
        case .reference(let value):
            return try MeetingCardResolver.resolve(value, timeZone: timeZone, in: db)
        case .calendarPage(let id):
            let snapshot = try MeetDatabase.fetchMeetingSnapshot(db, matching: id)
            guard let meeting = snapshot.meetings.first(where: { $0.id == id }) else { throw MeetReadError.notFound }
            return snapshot.calendarCard(meeting)
        }
    }
}

public struct MeetingCardResolver: Sendable {
    public let cards: [MeetingCard]

    /// Resolve a UUID in the caller's transaction without loading calendar history.
    static func resolve(_ id: UUID, in database: Database, recordingsOnly: Bool = false) throws -> MeetingCard {
        try Self(snapshot: MeetDatabase.fetchMeetingSnapshot(database, matching: id)).resolve(id.uuidString, recordingsOnly: recordingsOnly)
    }
    /// One reference in the caller's transaction: a UUID loads only its own rows;
    /// a title loads every card once (titles match across the whole history).
    static func resolve(_ reference: String, date: String? = nil, timeZone: TimeZone, recordingsOnly: Bool = false,
                        in database: Database) throws -> MeetingCard {
        try requireReference(reference)
        if let id = UUID(uuidString: reference) { return try resolve(id, in: database, recordingsOnly: recordingsOnly) }
        return try Self(snapshot: MeetDatabase.fetchMeetingSnapshot(database))
            .resolve(reference, date: date, timeZone: timeZone, recordingsOnly: recordingsOnly)
    }
    /// A linked meeting has its own card only if it retained nonblank Notes.
    static func card(_ id: UUID, in database: Database) throws -> MeetingCard? {
        try Self(snapshot: MeetDatabase.fetchMeetingSnapshot(database, matching: id)).cards.first { $0.id == id }
    }
    /// Card id -> card for only these ids; same entries as the full index has for them.
    static func cards(_ ids: some Sequence<UUID>, in database: Database) throws -> [UUID: MeetingCard] {
        let wanted = Set(ids)
        guard !wanted.isEmpty else { return [:] }
        let snapshot = try MeetDatabase.fetchMeetingSnapshot(database, matching: wanted)
        var result: [UUID: MeetingCard] = [:]
        for card in Self(snapshot: snapshot).cards where wanted.contains(card.id) {
            result[card.id] = card
        }
        return result
    }

    public init(snapshot: MeetingSnapshot) {
        let meetings = Dictionary(uniqueKeysWithValues: snapshot.meetings.map { ($0.id, $0) })
        let links = Dictionary(uniqueKeysWithValues: snapshot.links.map { ($0.noteID, $0.meetingID) })
        let occupied = Set(snapshot.notes.compactMap { links[$0.id] }).subtracting(snapshot.linkedCalendarPages)
        let meetingsWithOwnRecording = Set(snapshot.notes.compactMap { note -> UUID? in
            guard note.recordingID != nil, let meetingID = links[note.id], meetings[meetingID] != nil else { return nil }
            return meetingID
        })
        cards = (snapshot.notes.map { note in
            let meeting = links[note.id].flatMap { meetings[$0] }
            let isSecondary = note.recordingID == nil && meeting.map { meetingsWithOwnRecording.contains($0.id) } == true
            return MeetingCard(recording: note, meeting: meeting, profile: snapshot.profiles[note.id],
                               meetingProfile: meeting.flatMap { snapshot.profiles[$0.id] },
                               isSecondaryRecording: isSecondary)
        } + snapshot.meetings.filter { !occupied.contains($0.id) }.map(snapshot.calendarCard))
            .sorted { $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date > $1.date }
    }

    public func resolve(_ reference: String, date: String? = nil, timeZone: TimeZone = .current,
                        recordingsOnly: Bool = false) throws -> MeetingCard {
        // Filter before matching titles so unsupported cards cannot cause ambiguity
        // or disclose calendar-only metadata in T1 tool errors.
        try Self.requireReference(reference)
        let candidates = recordingsOnly ? cards.filter { $0.recording != nil } : cards
        if let id = UUID(uuidString: reference) {
            if let note = candidates.first(where: { $0.recording?.id == id }) { return note }
            if let calendar = candidates.first(where: { $0.id == id }) { return calendar }
            let matches = candidates.filter { $0.meeting?.id == id }
            return try unique(matches)
        }
        let day = try date.map { try MeetingDay($0, timeZone: timeZone) }
        let matches = candidates.filter { card in
            card.title.compare(reference, options: [.caseInsensitive]) == .orderedSame
                && (day.map { $0.contains(card.date) } ?? true)
        }
        return try unique(matches)
    }

    /// A blank reference is a malformed request, not a missing meeting (checked before any scan).
    static func requireReference(_ reference: String) throws {
        guard !reference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MeetReadError.invalid("meeting is blank. Pass a meeting id from list_meetings or its exact title.")
        }
    }

    private func unique(_ matches: [MeetingCard]) throws -> MeetingCard {
        guard !matches.isEmpty else { throw MeetReadError.notFound }
        guard matches.count == 1 else { throw MeetReadError.ambiguous(matches) }
        return matches[0]
    }
}

/// Exact local calendar day, shared by human title references and agent date ranges.
struct MeetingDay {
    let start: Date
    let end: Date
    init(_ value: String, timeZone: TimeZone, field: String = "date") throws {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard value.count == 10, let date = formatter.date(from: value), formatter.string(from: date) == value else {
            throw MeetReadError.invalid("Pass \(field) as a date in the form YYYY-MM-DD.")
        }
        start = date
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        end = calendar.date(byAdding: .day, value: 1, to: date)!
    }
    func contains(_ date: Date) -> Bool { date >= start && date < end }
}
