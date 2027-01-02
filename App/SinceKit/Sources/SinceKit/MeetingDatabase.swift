import Foundation
import GRDB
import os

/// One database state with its cards (newest first) and their indexes.
struct ResolvedMeetings: Sendable {
    let snapshot: MeetingSnapshot
    let cards: [MeetingCard]
    let cardsByID: [UUID: MeetingCard]
    /// Stored meeting id -> the title its card shows (calendar rows in Coming up).
    let titlesByMeeting: [UUID: String]
    /// Meeting id -> the one card that shows it (a recording's card has the recording id);
    /// meetings with several recordings are left out, as `MeetingCardResolver` finds them ambiguous.
    let cardsByMeeting: [UUID: MeetingCard]
    /// Meeting id -> all recordings linked to that calendar meeting, own recordings first.
    let recordingsByMeeting: [UUID: [MeetingCard]]
    init(snapshot: MeetingSnapshot) {
        self.snapshot = snapshot
        cards = MeetingCardResolver(snapshot: snapshot).cards
        // A recording and its meeting can share no id; the first card for an id wins.
        cardsByID = Dictionary(cards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var byMeeting: [UUID: MeetingCard?] = [:]
        var byMeetingRecordings: [UUID: [MeetingCard]] = [:]
        for card in cards {
            if let meeting = card.meeting?.id {
                byMeeting[meeting] = byMeeting[meeting] == nil ? .some(card) : .some(nil)
                if card.recording != nil { byMeetingRecordings[meeting, default: []].append(card) }
            }
        }
        cardsByMeeting = byMeeting.compactMapValues { $0 }
        recordingsByMeeting = byMeetingRecordings.mapValues { list in
            list.sorted { a, b in
                let ownA = a.recording?.recordingID != nil, ownB = b.recording?.recordingID != nil
                if ownA != ownB { return ownA }
                let dateA = a.recording?.date ?? a.date, dateB = b.recording?.date ?? b.date
                return dateA == dateB ? a.id.uuidString < b.id.uuidString : dateA < dateB
            }
        }
        var titles = snapshot.titles.filter { !$0.value.isEmpty }
        var firstLink: [UUID: UUID] = [:]
        let stored = Set(snapshot.meetings.map(\.id))
        for link in snapshot.links where stored.contains(link.meetingID) && firstLink[link.meetingID] == nil { firstLink[link.meetingID] = link.noteID }
        // Keep the first PLAUD link unless this meeting has a local recording.
        for card in cards {
            guard let recording = card.recording, recording.recordingID != nil, let meeting = card.meeting?.id else { continue }
            if let previous = firstLink[meeting], let old = cardsByID[previous]?.recording,
               old.recordingID != nil, old.date >= recording.date { continue }
            firstLink[meeting] = recording.id
        }
        for (meeting, note) in firstLink where !snapshot.linkedCalendarPages.contains(meeting) {
            if let card = cardsByID[note], card.recording?.id == note { titles[meeting] = card.title }
        }
        titlesByMeeting = titles
    }
    static let empty = ResolvedMeetings(snapshot: MeetingSnapshot(notes: [], meetings: [], links: []))
}

struct ReconcileInput: Sendable {
    let events: [CalendarEvent]
    let lookups: [String: [CalendarEvent]]
    let availableIDs: Set<String>
    let enabledIDs: Set<String>
    let interval: DateInterval
    let now: Date
    let firstDay: Date
}

extension AppDatabase {
    public func meetingSnapshot() throws -> MeetingSnapshot { try writer.read(Self.fetchMeetingSnapshot) }
    @MainActor public func observeMeetingSnapshot(onError: @escaping @MainActor @Sendable (Error) -> Void,
        onChange: @escaping @MainActor @Sendable (MeetingSnapshot) -> Void) -> AnyDatabaseCancellable {
        ObservedRegion.observation(ObservedRegion.cards, fetch: Self.fetchMeetingSnapshot).removeDuplicates()
            .start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
    /// The feed's observation: cards are resolved and sorted on GRDB's background
    /// queue (`map`), so a database change costs the main actor only the delivery.
    /// The first value too is fetched off the main thread.
    @MainActor func observeResolvedMeetings(onError: @escaping @MainActor @Sendable (Error) -> Void,
        onChange: @escaping @MainActor @Sendable (ResolvedMeetings) -> Void) -> AnyDatabaseCancellable {
        ObservedRegion.observation(ObservedRegion.cards, fetch: Self.fetchMeetingSnapshot).removeDuplicates().map { ResolvedMeetings(snapshot: $0) }
            .startOffMain(in: self, onError: onError, onChange: onChange)
    }
    static func fetchMeetingSnapshot(_ db: Database) throws -> MeetingSnapshot {
        try fetchMeetingSnapshot(db, matching: nil)
    }
    /// Restrict candidate loading for UUID resolution; the shared resolver still
    /// owns recording priority, secondary classification, calendar aliases and ambiguity rules.
    static func fetchMeetingSnapshot(_ db: Database, matching id: UUID?) throws -> MeetingSnapshot {
        guard let id else { return try snapshot(db, meetings: "", links: "", notes: "", []) }
        return try snapshot(db,
                            meetings: " WHERE id = ?1 OR id IN (SELECT meetingID FROM noteMeetings WHERE noteID = ?1)",
                            links: " WHERE noteID = ?1 OR meetingID = ?1 OR meetingID IN (SELECT meetingID FROM noteMeetings WHERE noteID = ?1)",
                            notes: " AND notes.id IN (SELECT ?1 UNION SELECT noteID FROM noteMeetings WHERE meetingID = ?1 OR meetingID IN (SELECT meetingID FROM noteMeetings WHERE noteID = ?1))",
                            [id.uuidString])
    }
    /// Load these cards together with sibling recordings of their calendar meetings so
    /// secondary-recording classification matches the full snapshot.
    static func fetchMeetingSnapshot(_ db: Database, matching ids: Set<UUID>) throws -> MeetingSnapshot {
        guard !ids.isEmpty else { return MeetingSnapshot(notes: [], meetings: [], links: []) }
        if ids.count == 1, let only = ids.first { return try fetchMeetingSnapshot(db, matching: only) }
        let encoded = String(decoding: try JSONEncoder().encode(ids.map(\.uuidString).sorted()), as: UTF8.self)
        return try snapshot(db,
                            meetings: " WHERE id IN (SELECT value FROM json_each(?1)) OR id IN (SELECT meetingID FROM noteMeetings WHERE noteID IN (SELECT value FROM json_each(?1)))",
                            links: " WHERE noteID IN (SELECT value FROM json_each(?1)) OR meetingID IN (SELECT value FROM json_each(?1)) OR meetingID IN (SELECT meetingID FROM noteMeetings WHERE noteID IN (SELECT value FROM json_each(?1)))",
                            notes: " AND notes.id IN (SELECT value FROM json_each(?1) UNION SELECT noteID FROM noteMeetings WHERE meetingID IN (SELECT value FROM json_each(?1)) OR meetingID IN (SELECT meetingID FROM noteMeetings WHERE noteID IN (SELECT value FROM json_each(?1))))",
                            [encoded])
    }
    /// Only these meetings and the recordings linked to them: a person page reads its own
    /// cards without resolving the whole history.
    static func fetchMeetingSnapshot(_ db: Database, meetings ids: Set<UUID>) throws -> MeetingSnapshot {
        guard !ids.isEmpty else { return MeetingSnapshot(notes: [], meetings: [], links: []) }
        let list = "(" + databaseQuestionMarks(count: ids.count) + ")"
        return try snapshot(db, meetings: " WHERE id IN \(list)", links: " WHERE meetingID IN \(list)",
                            notes: " AND notes.id IN (SELECT noteID FROM noteMeetings WHERE meetingID IN \(list))", ids.map(\.uuidString))
    }
    /// Each filter takes `values` once, in order.
    private static func snapshot(_ db: Database, meetings meetingFilter: String, links linkFilter: String, notes noteFilter: String,
                                 _ values: [String]) throws -> MeetingSnapshot {
        let arguments = StatementArguments(values)
        let meetings = try Row.fetchAll(db, sql: "SELECT id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees FROM meetings\(meetingFilter) ORDER BY id", arguments: arguments).compactMap { row -> CalendarMeeting? in
            guard let id = UUID(uuidString: row["id"]) else { return nil }
            let text: String = row["attendees"]
            return CalendarMeeting(id: id, calendarItemExternalID: row["calendarItemExternalID"], occurrenceStart: row["occurrenceStart"], calendarID: row["calendarID"], calendarTitle: row["calendarTitle"], title: row["title"], start: row["start"], end: row["end"], attendees: (try? JSONDecoder().decode([String].self, from: Data(text.utf8))) ?? [])
        }
        let links = try Row.fetchAll(db, sql: "SELECT noteID, meetingID, link FROM noteMeetings\(linkFilter) ORDER BY rowid", arguments: arguments).compactMap { row -> NoteMeeting? in
            guard let note = UUID(uuidString: row["noteID"]), let meeting = UUID(uuidString: row["meetingID"]), let link = MeetingLink(rawValue: row["link"]) else { return nil }
            return NoteMeeting(noteID: note, meetingID: meeting, link: link)
        }
        let notes = try fetchNoteSummaries(db, filter: noteFilter, arguments: arguments)
        let ids = notes.map(\.id) + meetings.map(\.id)
        let pages = try Row.fetchAll(db, sql: """
            SELECT id, body FROM noteBodies WHERE id IN (SELECT meetingID FROM noteMeetings\(linkFilter))
            AND id NOT IN (SELECT id FROM notes)
            """, arguments: arguments).compactMap { row -> UUID? in
                let body: String = row["body"]
                guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return UUID(uuidString: row["id"])
            }
        return MeetingSnapshot(notes: notes, meetings: meetings, links: links,
                               profiles: try profiles(for: ids, in: db), titles: try titles(for: ids, in: db),
                               linkedCalendarPages: Set(pages))
    }
    /// Materialization and link replacement are indivisible. A concurrently deleted recording cannot leave a link.
    @MainActor public func link(noteID: UUID, to event: CalendarEvent, kind: MeetingLink = .manual) async throws {
        let syncDirty = OSAllocatedUnfairLock(initialState: false)
        try await notesModel.changeCards { db, texts in
            guard try Self.noteExists(noteID, db) else { return }
            let meeting = CalendarMeeting(event: event)
            if try Self.store(meeting, in: db, profileColor: self.profileColor(), syncClock: self.syncClock) {
                syncDirty.withLock { $0 = true }
            }
            if try Self.store(NoteMeeting(noteID: noteID, meetingID: meeting.id, link: kind), in: db, texts: texts, syncClock: self.syncClock) {
                syncDirty.withLock { $0 = true }
            }
        }
        if syncDirty.withLock({ $0 }) { notifySyncDirty() }
    }
    /// A calendar meeting (upcoming, ongoing or past) gets its `meetings` row
    /// when its card is first opened, as `link` stores it: the id is deterministic
    /// (uuid v5 of the external id and the occurrence start), so reopening and a later
    /// `reconcile` update the same row. Moves no card text. Returns the card id: a
    /// meeting a recording already occupies opens the recording's card.
    @discardableResult public func openMeeting(_ event: CalendarEvent) throws -> UUID {
        try openMeeting(CalendarMeeting(event: event))
    }
    @discardableResult public func openMeeting(_ meeting: CalendarMeeting) throws -> UUID {
        let color = profileColor()
        return try writer.write { db in
            try Self.store(meeting, in: db, profileColor: color)
            // Calendar navigation has a preferred recording. Explicit recording
            // ids and ambiguous agent writes retain the resolver's normal rules.
            let snapshot = try Self.fetchMeetingSnapshot(db, matching: meeting.id)
            if let own = snapshot.notes.first(where: { $0.recordingID != nil }) { return own.id }
            return try MeetingCardResolver(snapshot: snapshot).resolve(meeting.id.uuidString).id
        }
    }
    @MainActor public func attach(noteID: UUID, to meetingID: UUID) async throws {
        let syncDirty = OSAllocatedUnfairLock(initialState: false)
        try await notesModel.changeCards { db, texts in
            guard try Self.noteExists(noteID, db), try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM meetings WHERE id = ?)", arguments: [meetingID.uuidString]) == true else { return }
            if try Self.store(NoteMeeting(noteID: noteID, meetingID: meetingID, link: .manual), in: db, texts: texts, syncClock: self.syncClock) {
                syncDirty.withLock { $0 = true }
            }
        }
        if syncDirty.withLock({ $0 }) { notifySyncDirty() }
    }

    struct SplitCalendarContext: Sendable {
        var disabledCalendarIDs: Set<String> = []
        /// Enabled calendar candidates around the split boundary when EventKit was readable;
        /// nil falls back to stored `meetings` rows.
        var liveEvents: [CalendarEvent]? = nil
    }

    static let splitMeetingWindow: TimeInterval = 15 * 60

    /// Returns the unique calendar meeting starting within 15 minutes of `boundary`
    /// only when it already has a stored calendar row in `meetings`, no card content
    /// in `texts`, and no attached or pending recording.
    static func emptySplitMeeting(around boundary: Date, calendar: SplitCalendarContext = .init(),
                                  in db: Database, texts: CardTextTransaction) throws -> UUID? {
        let candidate: UUID?
        if let liveEvents = calendar.liveEvents {
            let enabled = liveEvents.filter { $0.isMeeting && !calendar.disabledCalendarIDs.contains($0.calendarID) }
            var seen = Set<UUID>()
            var matches: [UUID] = []
            for event in enabled {
                let id = event.meetingID
                guard seen.insert(id).inserted else { continue }
                if abs(event.start.timeIntervalSince(boundary)) <= splitMeetingWindow {
                    matches.append(id)
                }
            }
            candidate = matches.count == 1 ? matches[0] : nil
        } else {
            let rows = try Row.fetchAll(db, sql: "SELECT id, calendarItemExternalID, calendarID, start, end FROM meetings")
            var matches: [UUID] = []
            for row in rows {
                guard let id = UUID(uuidString: row["id"]),
                      let start = PlaudTime.parseUTC(row["start"]),
                      let end = PlaudTime.parseUTC(row["end"]), end > start else { continue }
                let externalID: String = row["calendarItemExternalID"]
                let calendarID: String = row["calendarID"]
                guard !externalID.isEmpty, !calendarID.isEmpty,
                      !calendar.disabledCalendarIDs.contains(calendarID) else { continue }
                if abs(start.timeIntervalSince(boundary)) <= splitMeetingWindow {
                    matches.append(id)
                }
            }
            candidate = matches.count == 1 ? matches[0] : nil
        }
        guard let meetingID = candidate else { return nil }
        guard try hasCalendarRow(meetingID, in: db) else { return nil }
        guard try !hasRecording(forMeeting: meetingID, in: db) else { return nil }
        guard try !texts.hasText(meetingID) else { return nil }
        return meetingID
    }

    private static func hasCalendarRow(_ meetingID: UUID, in db: Database) throws -> Bool {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT calendarItemExternalID, calendarID, start, end FROM meetings WHERE id = ?
            """, arguments: [meetingID.uuidString]) else { return false }
        let externalID: String = row["calendarItemExternalID"]
        let calendarID: String = row["calendarID"]
        guard !externalID.isEmpty, !calendarID.isEmpty else { return false }
        guard let start = PlaudTime.parseUTC(row["start"]), let end = PlaudTime.parseUTC(row["end"]), end > start else { return false }
        return true
    }

    private static func hasRecording(forMeeting meetingID: UUID, in db: Database) throws -> Bool {
        let id = meetingID.uuidString
        let linked = try Bool.fetchOne(db, sql: """
            SELECT EXISTS(
                SELECT 1 FROM noteMeetings l JOIN notes n ON n.id = l.noteID
                WHERE l.meetingID = ? AND n.plaudID <> '' AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
            )
            """, arguments: [id]) ?? false
        if linked { return true }
        return try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM recordingIntents WHERE meetingID = ?)", arguments: [id]) ?? false
    }
    @MainActor func autoLinkImported(noteID: UUID, events: [CalendarEvent], enabledIDs: Set<String>) async throws {
        try await notesModel.changeCards { db, texts in
            let snapshot = try Self.fetchMeetingSnapshot(db)
            guard !snapshot.links.contains(where: { $0.noteID == noteID }),
                  let note = snapshot.notes.first(where: { $0.id == noteID }), note.recordingID == nil,
                  let event = MeetingRules.automaticMeeting(recordingStart: note.date, events: events, enabledIDs: enabledIDs) else { return }
            let meeting = CalendarMeeting(event: event)
            try Self.store(meeting, in: db, profileColor: self.profileColor())
            try Self.store(NoteMeeting(noteID: noteID, meetingID: meeting.id, link: .auto), in: db, texts: texts)
        }
    }
    static func noteExists(_ id: UUID, _ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM notes WHERE id = ? AND plaudID <> '' AND plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs))", arguments: [id.uuidString]) ?? false
    }
    /// Re-read current links inside the transaction: a manual choice made during EventKit IO wins.
    /// The usual pass (EventKit change, timer) moves no card text and deletes no card:
    /// it is a plain write that never blocks the editor. A pass that would move texts
    /// or delete a meeting rolls back and runs again through `changeCards`, which
    /// flushes the editor first and follows the moved card.
    @MainActor func reconcile(_ input: ReconcileInput) async throws {
        let tables = notesModel.registeredTables, color = profileColor, clock = syncClock
        let syncDirty = OSAllocatedUnfairLock(initialState: false)
        do {
            let dirty = try await writer.write { db in
                let trackSync = try self.resolveItemSyncTracking(in: db)
                return try Self.applyReconcile(
                    input,
                    in: db,
                    texts: CardTextTransaction(database: db, tables: tables, refusesTextChanges: true),
                    profileColor: color,
                    syncClock: clock,
                    syncTracking: trackSync
                )
            }
            if dirty { syncDirty.withLock { $0 = true } }
        } catch is CardTextTransaction.NeedsEditorBoundary {
            try await notesModel.changeCards { db, texts in
                let trackSync = try self.resolveItemSyncTracking(in: db)
                if try Self.applyReconcile(input, in: db, texts: texts, profileColor: color, syncClock: clock, syncTracking: trackSync) {
                    syncDirty.withLock { $0 = true }
                }
            }
        }
        if syncDirty.withLock({ $0 }) { notifySyncDirty() }
    }
    @discardableResult
    private static func applyReconcile(_ input: ReconcileInput, in db: Database, texts: CardTextTransaction,
                                       profileColor: @Sendable () -> NoteTileColor,
                                       syncClock: @Sendable () -> Date,
                                       syncTracking: Bool = false) throws -> Bool {
        var syncDirty = false
        let state = try fetchMeetingSnapshot(db)
        var next = MeetingReconciliation.apply(state, input)
        let pending = try String.fetchSet(db, sql: "SELECT meetingID FROM recordingIntents WHERE meetingID IS NOT NULL")
        let missing = Set(state.meetings.map(\.id)).subtracting(next.meetings.map(\.id))
        next.meetings += state.meetings.filter { missing.contains($0.id) && pending.contains($0.id.uuidString) }
        // People first: the owner's addresses must be known before any link is written.
        if try reconcilePeople(input.events, enabledIDs: input.enabledIDs, at: syncClock(), syncTracking: syncTracking, in: db) {
            syncDirty = true
        }
        let owner = try ownerEmails(in: db)
        let meetings = Set(next.meetings.map(\.id)), notes = Set(next.links.map(\.noteID))
        for link in state.links where !notes.contains(link.noteID) {
            try db.execute(sql: "DELETE FROM noteMeetings WHERE noteID = ?", arguments: [link.noteID.uuidString])
            if try markOwnSyncMeetingDirty(link.noteID, at: syncClock(), in: db) {
                syncDirty = true
            }
        }
        for meeting in state.meetings where !meetings.contains(meeting.id) {
            if try texts.hasText(meeting.id) { continue }
            // Unsaved first Notes on this card live only in the editor until a flush.
            try texts.requireEditorBoundary()
            try db.execute(sql: "DELETE FROM meetings WHERE id = ?", arguments: [meeting.id.uuidString])
        }
        for meeting in next.meetings {
            if try store(meeting, in: db, profileColor: profileColor(), owner: owner, syncClock: syncClock, syncTracking: syncTracking) {
                syncDirty = true
            }
        }
        for link in next.links {
            if try store(link, in: db, texts: texts, syncClock: syncClock) {
                syncDirty = true
            }
        }
        // Automatic space placement runs inside `store` (meeting rows) and `store(link)` (a recording joins a meeting).
        return syncDirty
    }
    /// `owner`: the owner's addresses when the caller already read them in this transaction.
    /// Every path that stores a meeting (reconcile, open, link, Plaud auto-link, agent writes on
    /// live events) gives a new meeting, or one whose invitees changed, an automatic space;
    /// a card that already has a row keeps it.
    @discardableResult
    static func store(_ meeting: CalendarMeeting, in db: Database, profileColor: NoteTileColor,
                      owner: Set<String>? = nil, syncClock: @Sendable () -> Date = { Date() },
                      syncTracking: Bool? = nil) throws -> Bool {
        let attendees = String(decoding: try JSONEncoder().encode(meeting.attendees), as: UTF8.self)
        let values: [(String, DatabaseValue)] = [("calendarItemExternalID", meeting.calendarItemExternalID.databaseValue), ("occurrenceStart", meeting.occurrenceStart.databaseValue), ("calendarID", meeting.calendarID.databaseValue), ("calendarTitle", meeting.calendarTitle.databaseValue), ("title", meeting.title.databaseValue), ("start", meeting.start.databaseValue), ("end", meeting.end.databaseValue), ("attendees", attendees.databaseValue)]
        let changed = try upsert(table: "meetings", key: "id", id: meeting.id, values: values, in: db)
        var syncDirty = false
        if !changed.inserted && !changed.columns.isEmpty {
            if try markOwnSyncMeetingsDirty(forMeeting: meeting.id, at: syncClock(), in: db) {
                syncDirty = true
            }
        }
        try ensureProfile(meeting.id, color: profileColor, in: db)
        // Every path that stores a meeting from an event (reconcile, manual and
        // automatic links, agent writes on live events) rebuilds its people.
        if let participants = meeting.participants,
           try storeMeetingPeople(meeting.id, participants, at: syncClock(), owner: owner, syncTracking: syncTracking, in: db) {
            syncDirty = true
        }
        if changed.inserted || changed.columns.contains("attendees") || changed.columns.contains("calendarID") {
            try SpacePlacement.place(meetingID: meeting.id, at: Date(), in: db)
        }
        return syncDirty
    }
    @discardableResult
    static func store(_ link: NoteMeeting, in db: Database, texts: CardTextTransaction,
                      syncClock: @Sendable () -> Date = { Date() }) throws -> Bool {
        let previousRow = try Row.fetchOne(db, sql: "SELECT meetingID, link FROM noteMeetings WHERE noteID = ?", arguments: [link.noteID.uuidString])
        let previous: String? = previousRow?["meetingID"]
        let previousLink: String? = previousRow?["link"]
        // Coming up uses the first PLAUD link unless a local recording exists. Insertion order
        // retains that order without changing the schema. A changed relationship
        // rejoins at the end; refreshing the same link keeps its position.
        if let previous, previous != link.meetingID.uuidString {
            try db.execute(sql: "DELETE FROM noteMeetings WHERE noteID = ?", arguments: [link.noteID.uuidString])
        }
        try upsert(table: "noteMeetings", key: "noteID", id: link.noteID, values: [("meetingID", link.meetingID.uuidString.databaseValue), ("link", link.link.rawValue.databaseValue)], in: db)
        if previous != link.meetingID.uuidString {
            try texts.move(from: link.meetingID, to: link.noteID)
            // A recording without a space that joins a meeting gets an automatic space.
            try SpacePlacement.place(meetingID: link.meetingID, at: Date(), in: db)
        }
        if previous != link.meetingID.uuidString || previousLink != link.link.rawValue {
            return try markOwnSyncMeetingDirty(link.noteID, at: syncClock(), in: db)
        }
        return false
    }
    /// Whether the row was new, and which columns an existing row changed.
    @discardableResult
    private static func upsert(table: String, key: String, id: UUID, values: [(String, DatabaseValue)], in db: Database) throws -> (inserted: Bool, columns: Set<String>) {
        if let old = try Row.fetchOne(db, sql: "SELECT * FROM \(table) WHERE \(key) = ?", arguments: [id.uuidString]) {
            let changed = values.filter { old[$0.0] as DatabaseValue != $0.1 }
            if !changed.isEmpty { try db.execute(sql: "UPDATE \(table) SET " + changed.map { "\($0.0) = ?" }.joined(separator: ", ") + " WHERE \(key) = ?", arguments: StatementArguments(changed.map(\.1) + [id.uuidString.databaseValue])) }
            return (false, Set(changed.map(\.0)))
        } else {
            try db.execute(sql: "INSERT INTO \(table) (\(key), " + values.map(\.0).joined(separator: ", ") + ") VALUES (" + Array(repeating: "?", count: values.count + 1).joined(separator: ", ") + ")", arguments: StatementArguments([id.uuidString.databaseValue] + values.map(\.1)))
            return (true, [])
        }
    }
}
