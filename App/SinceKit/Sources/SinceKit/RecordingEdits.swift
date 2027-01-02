import Foundation
import GRDB
import os
import SinceMeetings

extension AppDatabase {
    static let editInProgress = "This recording is being edited. Try again in a moment."
    /// The trim window's boundary was chosen on an earlier version of the recording.
    static let recordingChanged = "The recording changed. Choose the place again."

    static func registerRecordingEdits(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v25-recording-edits") { db in
            try db.execute(sql: """
                CREATE TABLE recordingEditLocks (
                    cardID TEXT PRIMARY KEY NOT NULL, operation TEXT NOT NULL, startUS INTEGER NOT NULL
                ) STRICT;
                CREATE TABLE recordingEdits (
                    operation TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, source TEXT NOT NULL,
                    target TEXT NOT NULL, cutUS INTEGER NOT NULL, people BLOB NOT NULL
                ) STRICT;
                CREATE TABLE recordingSummaries (
                    operation TEXT NOT NULL REFERENCES recordingEdits(operation), recordingID TEXT NOT NULL,
                    body TEXT NOT NULL, writtenAt TEXT NOT NULL, PRIMARY KEY(operation, recordingID)
                ) STRICT;
                CREATE TABLE recordingPieces (
                    piece TEXT PRIMARY KEY NOT NULL, recordingID TEXT NOT NULL, expiresAt REAL NOT NULL,
                    speech INTEGER NOT NULL, state TEXT NOT NULL CHECK(state IN ('hidden','returned','erased'))
                ) STRICT;
                CREATE TABLE recordingErasures (
                    recordingID TEXT NOT NULL, piece TEXT NOT NULL, PRIMARY KEY(recordingID, piece)
                ) STRICT;
                """)
            // App and agent writes use different paths. Enforce the same boundary at the writer.
            let cards = [
                "notes": "id", "noteTitles": "id", "noteSummaries": "id", "noteBodies": "id",
                "noteProfiles": "id", "noteLinks": "cardID", "noteMeetings": "noteID",
                "cardSpaces": "cardID", "cardSpaceProposals": "cardID", "documentMeetings": "cardID",
                "promises": "cardID", "promiseEvents": "cardID",
                "documents": "id", "promiseComments": "promiseID", "promiseLinks": "promiseID"
            ]
            for (table, column) in cards {
                for action in ["INSERT", "UPDATE", "DELETE"] {
                    let rows = action == "UPDATE" ? ["OLD", "NEW"] : [action == "DELETE" ? "OLD" : "NEW"]
                    let keys = rows.map { "\($0).\(column)" }.joined(separator: ",")
                    let ids: String
                    switch table {
                    case "documents": ids = "SELECT cardID FROM documentMeetings WHERE documentID IN (\(keys))"
                    case "promiseComments", "promiseLinks": ids = "SELECT cardID FROM promises WHERE id IN (\(keys))"
                    default: ids = keys
                    }
                    try db.execute(sql: """
                        CREATE TRIGGER lock_\(table)_\(action) BEFORE \(action) ON \(table)
                        WHEN EXISTS (SELECT 1 FROM recordingEditLocks WHERE cardID IN (\(ids)))
                        BEGIN SELECT RAISE(ABORT, '\(editInProgress)'); END
                        """)
                }
            }
        }
    }

    static func editLocked(_ card: UUID, in db: Database) throws -> Bool {
        try Int.fetchOne(db, sql: "SELECT 1 FROM recordingEditLocks WHERE cardID=?", arguments: [card.uuidString]) != nil
    }

    func editLocked(_ card: UUID) throws -> Bool {
        try writer.read { try Self.editLocked(card, in: $0) }
    }

    /// `revision`: the version a boundary was chosen on; checked in the same transaction, before the first write.
    @MainActor func markRecordingEdit(_ op: UUID, source: UUID, second: UUID?, startUS: Int64 = 0, revision: Int64? = nil) async throws {
        try await notesModel.changeCards { db, _ in
            let card = RecordingNote.id(source)
            guard try Self.noteExists(card, db), try !Self.isDeleted(RecordingNote.source(source), in: db)
            else { throw CardReadError.notFound }
            guard try Int.fetchOne(db, sql: "SELECT 1 FROM recordingEditLocks") == nil
            else { throw CardReadError.invalid(Self.editInProgress) }
            if let revision, try Self.recordingRevision(source, in: db) != revision {
                throw CardReadError.invalid(Self.recordingChanged)
            }
            if let second, try Self.noteExists(RecordingNote.id(second), db) { throw CardReadError.invalid(Self.editInProgress) }
            // A continuation still being recorded or joined would land on a recording that moved under it.
            do { try Self.checkCanDeleteRecording(card, in: db) }
            catch MeetingAudioError.recordingInProgress { throw CardReadError.invalid(MeetingRecording.processingReason) }
            for id in [source, second].compactMap({ $0 }) {
                try db.execute(sql: "INSERT INTO recordingEditLocks VALUES (?,?,?)",
                               arguments: [RecordingNote.id(id).uuidString, op.uuidString, startUS])
            }
        }
    }

    /// Undo split locks both existing cards; the second one disappears when Since commits.
    @MainActor func markRecordingMerge(_ op: UUID, first: UUID, second: UUID, startUS: Int64) async throws {
        try await notesModel.changeCards { db, _ in
            guard try Int.fetchOne(db, sql: "SELECT 1 FROM recordingEditLocks") == nil
            else { throw CardReadError.invalid(Self.editInProgress) }
            switch try Self.splitUndo(for: first, in: db) {
            case .available(let a, let b, _) where a == first && b == second: break
            case .unavailable(let reason): throw CardReadError.invalid(reason)
            default: throw CardReadError.notFound
            }
            // A continuation being recorded joins one part on Stop; the undo would delete its target.
            for id in [first, second] {
                do { try Self.checkCanDeleteRecording(RecordingNote.id(id), in: db) }
                catch MeetingAudioError.recordingInProgress { throw CardReadError.invalid(MeetingRecording.processingReason) }
            }
            for id in [first, second] {
                try db.execute(sql: "INSERT INTO recordingEditLocks VALUES (?,?,?)",
                               arguments: [RecordingNote.id(id).uuidString, op.uuidString, startUS])
            }
        }
    }

    func clearRecordingEdit(_ op: UUID) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM recordingEditLocks WHERE operation=?", arguments: [op.uuidString])
        }
    }

    static func recordingRevision(_ id: UUID, in db: Database) throws -> Int64 {
        try Int64.fetchOne(db, sql: "SELECT max(rowid) FROM recordingEdits WHERE source=? OR target=?",
                           arguments: [id.uuidString, id.uuidString]) ?? 0
    }
}

extension AppDatabase {
    static let undoLaterSplitFirst = "Undo the later split first"
    static let splitPartDeleted = "A part was deleted"
    static let splitPartProcessedAgain = "A part was recorded or processed again after the split"

    enum SplitUndo: Equatable {
        /// `people` maps the first part's person IDs to the second's, as stored by the split.
        case available(first: UUID, second: UUID, people: [String: String])
        case unavailable(String)
        case notSplit
    }

    /// The latest split that produced or divided this card, undone from the end of the chain.
    /// Without a trash (O2) a deleted part of that split or of any later one makes the split final.
    static func splitUndo(for id: UUID, in db: Database) throws -> SplitUndo {
        let splits = try Row.fetchAll(db, sql: """
            SELECT e.rowid, e.source, e.target, e.people FROM recordingEdits e
            WHERE e.kind='split' AND NOT EXISTS (SELECT 1 FROM recordingEdits m WHERE m.kind='merge' AND m.target=e.target)
            ORDER BY e.rowid
            """)
        let key = id.uuidString
        guard let split = splits.last(where: { $0["source"] == key || $0["target"] == key }),
              let first = UUID(uuidString: split["source"]), let second = UUID(uuidString: split["target"])
        else { return .notSplit }
        var family: Set<String> = [split["source"], split["target"]]
        var later = 0
        for row in splits where row["rowid"] as Int64 > split["rowid"] as Int64 && family.contains(row["source"]) {
            family.insert(row["target"])
            later += 1
        }
        for raw in family {
            guard let part = UUID(uuidString: raw), try noteExists(RecordingNote.id(part), db),
                  try !isDeleted(RecordingNote.source(part), in: db) else { return .unavailable(splitPartDeleted) }
        }
        guard later == 0 else { return .unavailable(undoLaterSplitFirst) }
        let people = try JSONDecoder().decode([String: String].self, from: split["people"] as Data)
        return .available(first: first, second: second, people: people)
    }

    func splitUndo(for id: UUID) async throws -> SplitUndo {
        try await writer.read { try Self.splitUndo(for: id, in: $0) }
    }

    static func hasRecordingEdit(_ db: Database) throws -> Bool {
        try Int.fetchOne(db, sql: "SELECT 1 FROM recordingEditLocks") != nil
    }

    func committedRecordingEdit(_ op: UUID) async throws -> Bool {
        try await writer.read { db in
            try Int.fetchOne(db, sql: "SELECT 1 FROM recordingEdits WHERE operation=?", arguments: [op.uuidString]) != nil
        }
    }

    /// Reuse the same projection as reconciliation, including Since's current speaker names.
    @MainActor func applyRecordingEdit(_ edit: PendingSplit, in store: MeetingStore,
                                       calendar: (@MainActor (Date) async -> SplitCalendarContext)? = nil,
                                       showVoiceNames: Bool = false,
                                       receivedMeetingEditsEnabled: Bool = ItemSync.enabled,
                                       itemSyncEnabled: Bool = ItemSync.enabled) async throws {
        if try await committedRecordingEdit(edit.operation) { return }
        let localNames = try await writer.read { try Self.recordingPeople($0).names }
        let source = edit.source, second = edit.kind == .split ? edit.meetingID : nil
        let merged = edit.kind == .merge ? edit.meetingID : nil
        let position = try await store.recordingEditPosition(source)
        let ids = [source, second].compactMap { $0 }
        var projections: [(UUID, String, Int)] = []
        var secondStartUS: Int64?
        for id in ids {
            let recording = id == source ? position : try await store.recordingEditPosition(id)
            if id == second { secondStartUS = recording.startUS }
            let run = try await store.analysisRun(for: id)
            guard run.status == .complete else { throw CardReadError.notFound }
            let review = try await store.review(run.key)
            let ctx = try await writer.read { db in
                try Self.transcriptPeopleContext(
                    for: RecordingNote.id(source),
                    review: review,
                    localNames: localNames,
                    showVoiceNames: showVoiceNames,
                    itemSyncEnabled: itemSyncEnabled,
                    in: db
                )
            }
            let text = try await RecordingTranscript(review: review, names: ctx.names, showVoiceNames: ctx.showVoiceNames).text()
            projections.append((id, text, Int(recording.durationUS / 1_000_000)))
        }
        // A piece can expire while the app is closed with the engine awaiting our decision.
        let pieces = try await store.cutPieces(second ?? source, now: .distantPast)
        try await migratePromiseQuoteSources(using: store, recordingID: source, original: true)
        if let merged {
            // The engine keeps the second part's rows readable until Since decides.
            try await migratePromiseQuoteSources(using: store, recordingID: merged, original: false)
        }
        let quotePlan = try await prepareQuoteEditPlan(for: edit, pieces: pieces, in: store)
        let gapPlan = try await prepareGapEditPlan(for: edit, pieces: second == nil ? [] : pieces, in: store)
        let calendarContext: SplitCalendarContext
        if second != nil, let secondStartUS, let calendar, !gapPlan.unknownPause {
            let splitDate: Date? = try await writer.read { db in
                guard let row = try Row.fetchOne(db, sql: """
                    SELECT notes.start, l.startUS FROM recordingEditLocks l JOIN notes ON notes.id=l.cardID
                    WHERE l.operation=? AND l.cardID=? AND notes.plaudID=?
                    """, arguments: [edit.operation.uuidString, RecordingNote.id(source).uuidString, RecordingNote.source(source)]),
                      let start = PlaudTime.parseUTC(row["start"]) else { return nil }
                let delta = secondStartUS - (row["startUS"] as Int64)
                return start.addingTimeInterval(Double(delta + gapPlan.gapsUS(from: row["startUS"], to: secondStartUS)) / 1_000_000)
            }
            calendarContext = if let splitDate { await calendar(splitDate) } else { SplitCalendarContext() }
        } else {
            calendarContext = SplitCalendarContext()
        }
        let syncDirty = OSAllocatedUnfairLock(initialState: false)
        try await notesModel.changeCards(deferringFlushForLockedOperation: edit.operation) { [projections, secondStartUS, calendarContext, quotePlan, gapPlan, merged] db, texts in
            let op = edit.operation.uuidString, id = source.uuidString
            let card = RecordingNote.id(source)
            if try Int.fetchOne(db, sql: "SELECT 1 FROM recordingEdits WHERE operation=?", arguments: [op]) != nil { return }
            guard let row = try Row.fetchOne(db, sql: """
                SELECT notes.start, l.startUS FROM recordingEditLocks l JOIN notes ON notes.id=l.cardID
                WHERE l.operation=? AND l.cardID=? AND notes.plaudID=?
                """, arguments: [op, card.uuidString, RecordingNote.source(source)]),
                  let start = PlaudTime.parseUTC(row["start"]) else { throw CardReadError.notFound }
            // Other connections can only see the unlock together with all updated cards.
            try db.execute(sql: "DELETE FROM recordingEditLocks WHERE operation=?", arguments: [op])
            guard db.changesCount == ids.count + (merged == nil ? 0 : 1) else { throw CardReadError.notFound }
            try texts.saveLockedDraft()
            try db.execute(sql: "INSERT INTO recordingEdits VALUES (?,?,?,?,?,?)",
                           arguments: [op, edit.kind.rawValue, id, edit.meetingID.uuidString, edit.cutUS,
                                       try JSONEncoder().encode(edit.people)])
            let editNow = self.syncClock()
            let sourceSync = try Self.syncMeeting(card, in: db)
            if let second, let secondStartUS {
                let next = RecordingNote.id(second)
                // Use the engine's source-timeline start for the second half so a split after
                // partial restoration (disjoint ranges) still lands on the true wall-clock offset.
                // «Continue» gaps before the boundary add the time nothing was recorded.
                let lockStartUS: Int64 = row["startUS"]
                let delta = secondStartUS - lockStartUS + gapPlan.gapsUS(from: lockStartUS, to: secondStartUS)
                let date = start.addingTimeInterval(Double(delta) / 1_000_000)
                let secondStartStamp = Self.timestamp(date)
                try db.execute(sql: "INSERT INTO notes(id,plaudID,title,start) VALUES (?,?,?,?)",
                               arguments: [next.uuidString, RecordingNote.source(second), RecordingNote.callTitle(nil), secondStartStamp])
                try Self.ensureProfile(next, color: self.profileColor(), in: db)
                try Self.applyGapEditPlan(gapPlan, in: db)
                // A pause without stored gaps leaves the second part without an event.
                if !gapPlan.unknownPause,
                   let meetingID = try Self.emptySplitMeeting(around: date, calendar: calendarContext, in: db, texts: texts) {
                    try Self.store(NoteMeeting(noteID: next, meetingID: meetingID, link: .auto), in: db, texts: texts)
                }
                for piece in pieces {
                    try db.execute(sql: "UPDATE recordingPieces SET recordingID=? WHERE piece=?",
                                   arguments: [second.uuidString, piece.id.uuidString])
                }
                for recording in ids { try Self.hideSummary(recording, operation: op, in: db) }
                // Preserve the source meeting's account binding and archive flag so a split child
                // created under another iCloud account can never leak into the archive queue (AC9),
                // and coalesce/upload own split parts via the dirty re-upload path.
                if let sourceSync, !sourceSync.accountHash.isEmpty {
                    let allowSync = sourceSync.origin == .own || (receivedMeetingEditsEnabled && sourceSync.origin == .received)
                    let childMinReader = sourceSync.origin == .received
                        ? SyncMeetingFormat.receivedEditMinReader
                        : max(SyncMeetingFormat.legacy, sourceSync.minReader)
                    try Self.enqueueOwnSyncMeeting(
                        noteID: next,
                        accountHash: sourceSync.accountHash,
                        sortTime: secondStartStamp,
                        now: editNow,
                        dirtyAt: allowSync ? Self.timestamp(editNow) : nil,
                        archive: sourceSync.origin == .received ? false : sourceSync.archive,
                        minReader: childMinReader,
                        in: db
                    )
                    if allowSync {
                        syncDirty.withLock { $0 = true }
                    }
                }
            } else {
                let lockStartUS: Int64 = row["startUS"]
                let delta = position.startUS - lockStartUS + gapPlan.gapsUS(from: lockStartUS, to: position.startUS)
                // Before a merged second card goes, its gaps move to the joined first part.
                try Self.applyGapEditPlan(gapPlan, in: db)
                if delta != 0 {
                    let date = start.addingTimeInterval(Double(delta) / 1_000_000)
                    try db.execute(sql: "UPDATE notes SET start=? WHERE id=?", arguments: [Self.timestamp(date), card.uuidString])
                }
                if let merged {
                    if try Self.mergeCards(source, merged, now: editNow,
                                           receivedMeetingEditsEnabled: receivedMeetingEditsEnabled,
                                           in: db, texts: texts) {
                        syncDirty.withLock { $0 = true }
                    }
                } else if edit.kind == .restore {
                    try db.execute(sql: "UPDATE recordingPieces SET state='returned' WHERE piece=? AND recordingID=? AND state='hidden'",
                                   arguments: [edit.meetingID.uuidString, id])
                    guard db.changesCount == 1 else { throw CardReadError.notFound }
                    try Self.restoreSummary(source, in: db)
                } else {
                    guard let piece = pieces.first(where: { $0.id == edit.meetingID }) else { throw CardReadError.notFound }
                    try db.execute(sql: "INSERT INTO recordingPieces VALUES (?,?,?,?,'hidden')",
                                   arguments: [piece.id.uuidString, id, piece.expiresAt.timeIntervalSince1970, piece.hasSpeech])
                    if piece.hasSpeech { try Self.hideSummary(source, operation: op, in: db) }
                }
            }
            for (recording, text, seconds) in projections {
                try db.execute(sql: """
                    UPDATE notes SET transcriptStatus='ready', durationSeconds=?, transcript=?, transcriptSHA256=? WHERE id=?
                    """, arguments: [seconds, text, Self.hash(text), RecordingNote.id(recording).uuidString])
            }
            try Self.applyQuoteEditPlan(quotePlan, at: editNow, trackSync: self.isItemSyncTrackingEnabled, in: db)
            if try Self.markSyncMeetingDirty(card, at: editNow, includeReceived: receivedMeetingEditsEnabled, in: db) {
                syncDirty.withLock { $0 = true }
            }
        }
        if syncDirty.withLock({ $0 }) { notifySyncDirty() }
    }

    /// An explicit merge, not a deletion, which would erase the second card's texts first.
    /// Returns `true` when an already-uploaded second part was marked for tombstone retirement (U9).
    @discardableResult
    private static func mergeCards(_ first: UUID, _ second: UUID, now: Date,
                                   receivedMeetingEditsEnabled: Bool,
                                   in db: Database, texts: CardTextTransaction) throws -> Bool {
        let card = RecordingNote.id(first), other = RecordingNote.id(second)
        let freshSummary = try summary(card, in: db) != nil || summary(other, in: db) != nil
        try texts.moveOwnerNotes(from: other, to: card)
        try CardTextTable.links.move(db, other, card)
        try CardTextTable.documents.move(db, other, card)
        try CardTextTable.promises.move(db, other, card)
        // A summary written after the split is kept. Title, profile and space stay the first card's.
        if freshSummary { try CardTextTable.summaries.move(db, other, card) }
        try texts.erase(other)
        // Only the second card's calendar link goes; the event and the first card's link stay.
        let queuedRetirement = try Self.markSplitPartRetired(
            other,
            stamp: Self.timestamp(now),
            receivedMeetingEditsEnabled: receivedMeetingEditsEnabled,
            in: db
        )
        try db.execute(sql: "DELETE FROM noteMeetings WHERE noteID=?", arguments: [other.uuidString])
        try db.execute(sql: "DELETE FROM notes WHERE id=?", arguments: [other.uuidString])
        try db.execute(sql: "UPDATE recordingPieces SET recordingID=? WHERE recordingID=?",
                       arguments: [first.uuidString, second.uuidString])
        // Summaries the second part hid go with its pieces, so returning its speech brings them back.
        // Only the undone split can hide a summary of both parts; its second card was empty then.
        try db.execute(sql: """
            UPDATE OR IGNORE recordingSummaries SET recordingID=? WHERE recordingID=?;
            DELETE FROM recordingSummaries WHERE recordingID=?;
            """, arguments: [first.uuidString, second.uuidString, second.uuidString])
        if !freshSummary { try restoreSummary(first, in: db) }
        return queuedRetirement
    }

    private static func hideSummary(_ id: UUID, operation: String, in db: Database) throws {
        let card = RecordingNote.id(id).uuidString
        try db.execute(sql: """
            INSERT INTO recordingSummaries SELECT ?,?,body,writtenAt FROM noteSummaries WHERE id=?;
            DELETE FROM noteSummaries WHERE id=?;
            """, arguments: [operation, id.uuidString, card, card])
    }

    private static func restoreSummary(_ id: UUID, in db: Database) throws {
        // Expiring a speech piece already deletes all prior saved summaries via eraseSavedSummaries.
        // An undone split returns the summary it hid from the whole recording.
        // Only still-hidden speech pieces block restoring a surviving summary; a new summary written
        // and later trimmed after an earlier expiry can still return once its own speech is back.
        try db.execute(sql: """
            INSERT OR IGNORE INTO noteSummaries(id,body,writtenAt)
            SELECT :card,s.body,s.writtenAt FROM recordingSummaries s JOIN recordingEdits e USING(operation)
            WHERE s.recordingID=:id AND (e.kind IN ('before','after') OR (e.kind='split' AND e.source=:id
                AND EXISTS (SELECT 1 FROM recordingEdits m WHERE m.kind='merge' AND m.target=e.target)))
              AND NOT EXISTS (SELECT 1 FROM recordingPieces WHERE recordingID=:id AND speech=1 AND state='hidden')
              AND NOT EXISTS (SELECT 1 FROM recordingEdits l WHERE l.kind='split' AND l.source=:id AND l.rowid>e.rowid
                AND NOT EXISTS (SELECT 1 FROM recordingEdits m WHERE m.kind='merge' AND m.target=l.target))
            ORDER BY e.rowid DESC LIMIT 1
            """, arguments: ["card": RecordingNote.id(id).uuidString, "id": id.uuidString])
    }
}
