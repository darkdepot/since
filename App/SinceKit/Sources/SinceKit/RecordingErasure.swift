import Foundation
import GRDB
import SinceMeetings

extension AppDatabase {
    // Keep a text-free receipt until the last standalone migration copy and WAL are clean.
    static func eraseRecordingHistory(_ recording: String, piece: String = "", at date: Date = Date(), trackSync: Bool? = nil, in db: Database) throws {
        if piece.isEmpty {
            try db.execute(sql: "DELETE FROM recordingPieces WHERE recordingID=?", arguments: [recording])
        } else {
            try db.execute(sql: "UPDATE recordingPieces SET state='erased' WHERE piece=?", arguments: [piece])
        }
        try eraseCutQuotes(recording, piece: piece, at: date, trackSync: trackSync, in: db)
        try eraseSavedSummaries(recording, in: db)
        try db.execute(sql: "INSERT OR IGNORE INTO recordingErasures VALUES (?,?)", arguments: [recording, piece])
    }

    private static func eraseSavedSummaries(_ recording: String, in db: Database) throws {
        // Only summaries from before an ancestor split can contain the deleted branch.
        // An undone split (merge) also brings in the summaries the second part saved before it.
        try db.execute(sql: """
            WITH RECURSIVE affected(id, lastEdit) AS (
                SELECT ?, coalesce(max(rowid),0) FROM recordingEdits
                UNION ALL SELECT CASE e.kind WHEN 'split' THEN e.source ELSE e.target END,e.rowid
                FROM recordingEdits e JOIN affected a
                  ON (e.kind='split' AND a.id=e.target) OR (e.kind='merge' AND a.id=e.source)
                WHERE e.rowid<=a.lastEdit
            )
            DELETE FROM recordingSummaries WHERE operation IN (
                SELECT e.operation FROM recordingEdits e JOIN affected a ON a.id=e.source AND e.rowid<=a.lastEdit
            )
            """, arguments: [recording])
    }

    func expireRecordingPieces(now: Date, store: MeetingStore? = nil, skipping: Set<UUID> = [],
                               showVoiceNames: Bool = false,
                               itemSyncEnabled: Bool = ItemSync.enabled) async throws {
        let trackSync = isItemSyncTrackingEnabled
        try await writer.write { db in
            let pieces = try Row.fetchAll(db, sql: """
                SELECT * FROM recordingPieces WHERE state='hidden' AND expiresAt<=?
                AND NOT EXISTS (SELECT 1 FROM recordingEditLocks)
                """, arguments: [now.timeIntervalSince1970])
            for piece in pieces {
                if let id = UUID(uuidString: piece["piece"]), skipping.contains(id) { continue }
                if piece["speech"] as Bool {
                    try Self.eraseRecordingHistory(piece["recordingID"], piece: piece["piece"], at: now, trackSync: trackSync, in: db)
                } else {
                    try Self.eraseCutQuotes(piece["recordingID"], piece: piece["piece"], at: now, trackSync: trackSync, in: db)
                    try db.execute(sql: "UPDATE recordingPieces SET state='erased' WHERE piece=?", arguments: [piece["piece"] as String])
                }
            }
        }
        try await finishRecordingErasures(using: store, now: now, showVoiceNames: showVoiceNames, itemSyncEnabled: itemSyncEnabled)
    }

    /// Returns `false` when at least one backup erasure is waiting for an incomplete transcript
    /// (not a failure; the caller retries silently without warning). Real errors still throw.
    @discardableResult
    func finishRecordingErasures(using store: MeetingStore? = nil, now: Date = Date(),
                                 showVoiceNames: Bool = false,
                                 itemSyncEnabled: Bool = ItemSync.enabled) async throws -> Bool {
        struct ErasureJob: Hashable, Sendable {
            let recordingID: String
            let piece: String
            let backupMeetings: Set<UUID>
        }
        let file = fileURL
        let (jobs, names) = try await writer.read { db -> ([ErasureJob], [UUID: String]) in
            let pending = try Row.fetchAll(db, sql: "SELECT recordingID,piece FROM recordingErasures")
            guard !pending.isEmpty else { return ([], [:]) }
            // Only live hidden pieces (expiresAt > now) must be preserved when rewriting older backups.
            // An already-expired piece still waiting for engine retry is not restorable.
            let hidden = Set(try String.fetchAll(db, sql: """
                SELECT DISTINCT recordingID FROM recordingPieces WHERE state='hidden' AND expiresAt>?
                """, arguments: [now.timeIntervalSince1970]))
            let splits = hidden.isEmpty ? [] : try Row.fetchAll(db, sql: """
                SELECT source,target FROM recordingEdits WHERE kind='split' ORDER BY rowid
                """)
            var result = [ErasureJob]()
            for row in pending {
                let recordingID: String = row["recordingID"]
                let piece: String = row["piece"]
                var affected = Set<UUID>()
                if !hidden.isEmpty {
                    var root = recordingID
                    for split in splits.reversed() where split["target"] as String == root { root = split["source"] }
                    var family = [root]
                    for split in splits where family.contains(split["source"]) { family.append(split["target"]) }
                    if family.contains(where: { hidden.contains($0) }) {
                        for id in family {
                            if try Int.fetchOne(db, sql: "SELECT 1 FROM notes WHERE plaudID=?", arguments: [RecordingNote.prefix + id]) != nil,
                               let uuid = UUID(uuidString: id) {
                                affected.insert(uuid)
                            }
                        }
                    }
                }
                result.append(ErasureJob(recordingID: recordingID, piece: piece, backupMeetings: affected))
            }
            return (result, try Self.recordingPeople(db).names)
        }
        guard !jobs.isEmpty else { return true }
        var backupData = [String: (baseUS: Int64, entries: [MeetingStore.BackupTranscriptEntry])]()
        var readyJobs = [ErasureJob]()
        var waitingMeetings = Set<UUID>()
        if let store {
            try await store.requireNoPendingSplit()
            for job in jobs {
                var jobWaiting = false
                for meeting in job.backupMeetings {
                    if waitingMeetings.contains(meeting) {
                        jobWaiting = true
                        continue
                    }
                    if backupData[meeting.uuidString] != nil { continue }
                    if let data = try await store.backupTranscriptEntries(meeting, now: now) {
                        backupData[meeting.uuidString] = data
                    } else {
                        waitingMeetings.insert(meeting)
                        jobWaiting = true
                    }
                }
                if !jobWaiting {
                    readyJobs.append(job)
                }
            }
        } else {
            readyJobs = jobs
        }
        if !readyJobs.isEmpty {
            try await writer.writeWithoutTransaction { [backupData, names, readyJobs] db in
                let active = Set(try Row.fetchAll(db, sql: "SELECT recordingID,piece FROM recordingErasures").map {
                    "\($0["recordingID"] as String)|\($0["piece"] as String)"
                })
                let stillReady = readyJobs.filter { active.contains("\($0.recordingID)|\($0.piece)") }
                guard !stillReady.isEmpty else { return }
                // FTS5 can retain old terms in segments after a logical delete.
                try Self.rebuildSearchIndex(in: db)
                try db.execute(sql: "INSERT INTO noteText_fts(noteText_fts) VALUES ('rebuild')")
                _ = try db.checkpoint(.truncate)
                if let file {
                    let folder = file.deletingLastPathComponent()
                    let prefix = file.lastPathComponent + ".before-"
                    var failure: Error?
                    for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                        where url.lastPathComponent.hasPrefix(prefix) && UUID(uuidString: String(url.lastPathComponent.suffix(36))) != nil {
                        do {
                            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                            guard attributes[.type] as? FileAttributeType == .typeRegular, attributes[.referenceCount] as? Int == 1
                            else { throw CocoaError(.fileWriteNoPermission) }
                            let copy = try DatabaseQueue(path: url.path)
                            try copy.writeWithoutTransaction { try $0.execute(sql: "PRAGMA secure_delete=ON") }
                            for job in stillReady {
                                try Self.cleanBackup(copy, recording: job.recordingID, piece: job.piece,
                                                     live: db, backupData: backupData, names: names,
                                                     showVoiceNames: showVoiceNames,
                                                     itemSyncEnabled: itemSyncEnabled)
                            }
                            try copy.write { backup in
                                if try backup.tableExists("noteBodies_fts") { try Self.rebuildSearchIndex(in: backup) }
                                if try backup.tableExists("noteText_fts") {
                                    try backup.execute(sql: "INSERT INTO noteText_fts(noteText_fts) VALUES ('rebuild')")
                                }
                            }
                            try copy.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }
                            try copy.close()
                        } catch { failure = error }
                    }
                    if let failure { throw failure }
                }
                for job in stillReady {
                    try db.execute(sql: "DELETE FROM recordingErasures WHERE recordingID=? AND piece=?",
                                   arguments: [job.recordingID, job.piece])
                }
            }
        }
        return waitingMeetings.isEmpty
    }

    private static func cleanBackup(_ copy: DatabaseQueue, recording: String, piece: String, live: Database,
                                    backupData: [String: (baseUS: Int64, entries: [MeetingStore.BackupTranscriptEntry])],
                                    names: [UUID: String], showVoiceNames: Bool,
                                    itemSyncEnabled: Bool = ItemSync.enabled) throws {
        // Walk splits missing from this generation backwards to find the old card.
        let known = try copy.read { db -> Set<String> in
            guard try db.tableExists("recordingEdits") else { return [] }
            return try String.fetchSet(db, sql: "SELECT operation FROM recordingEdits")
        }
        let edits = try Row.fetchAll(live, sql: "SELECT * FROM recordingEdits WHERE kind IN ('split','merge') ORDER BY rowid")
            .filter { !known.contains($0["operation"]) }
        let splits = edits.filter { $0["kind"] as String == "split" }
        var ancestor = recording
        for split in splits.reversed() where split["target"] as String == ancestor { ancestor = split["source"] }
        var descendants = [ancestor]
        for split in splits {
            if let index = descendants.firstIndex(of: split["source"]) {
                descendants.insert(split["target"], at: index + 1)
            }
        }
        // A part this copy still has as its own card was joined back into the family by an undone split.
        var joined = [String]()
        for merge in edits.reversed() where merge["kind"] as String == "merge"
            && (descendants + joined).contains(merge["source"] as String) {
            joined.append(merge["target"])
        }
        let knownPieces = try copy.read { db -> Set<String> in
            guard try db.tableExists("recordingPieces") else { return [] }
            return try String.fetchSet(db, sql: "SELECT piece FROM recordingPieces")
        }
        var surviving = [String]()
        var transcripts = [String]()
        for id in descendants {
            if let transcript = try String.fetchOne(live, sql: "SELECT transcript FROM notes WHERE plaudID=?",
                                                    arguments: [RecordingNote.prefix + id]) {
                surviving.append(id)
                if !transcript.isEmpty { transcripts.append(transcript) }
            }
        }
        // When any surviving part has a live hidden piece not yet recorded in this backup,
        // rebuild the backup transcript in source-timeline order with each turn's own speaker.
        let needsLivePieces = surviving.contains { id in
            backupData[id]?.entries.contains { entry in
                guard let pieceID = entry.piece?.uuidString else { return false }
                return !knownPieces.contains(pieceID)
            } == true
        }
        let rebuilt: String
        if needsLivePieces && surviving.allSatisfy({ backupData[$0] != nil }) {
            let baseUS = surviving.compactMap { backupData[$0]?.baseUS }.min() ?? 0
            let merged: [(partID: String, entry: MeetingStore.BackupTranscriptEntry)] = surviving.flatMap { id in
                (backupData[id]?.entries ?? []).compactMap { entry in
                    if let pieceID = entry.piece?.uuidString, knownPieces.contains(pieceID) { return nil }
                    return (partID: id, entry: entry)
                }
            }.sorted {
                if $0.entry.sourceStartUS != $1.entry.sourceStartUS { return $0.entry.sourceStartUS < $1.entry.sourceStartUS }
                return $0.entry.turn.span.startUS < $1.entry.turn.span.startUS
            }
            let homeAccount: String? = itemSyncEnabled ? (try Self.itemSyncHomeAccountHash(in: live)) : nil
            var contextByPart: [String: (names: [UUID: String], showVoiceNames: Bool, preserveEntryNames: Bool)] = [:]
            for partID in surviving {
                if !itemSyncEnabled {
                    contextByPart[partID] = (names, showVoiceNames, false)
                    continue
                }
                guard let partUUID = UUID(uuidString: partID) else {
                    contextByPart[partID] = ([:], false, true)
                    continue
                }
                let noteID = RecordingNote.id(partUUID)
                let sync = try Self.syncMeeting(noteID, in: live)
                if let homeAccount, !homeAccount.isEmpty,
                   let sync,
                   !sync.accountHash.isEmpty,
                   sync.accountHash == homeAccount {
                    // Confirmed home-account surviving part: keep standard home `people` resolution.
                    contextByPart[partID] = (names, showVoiceNames, false)
                } else {
                    // Foreign-account OR unknown-account surviving part: never substitute home `AppDatabase.people`
                    // names into the backup transcript; preserve names from the meeting's accepted metadata and
                    // recording entries themselves.
                    var meetingNames: [UUID: String] = [:]
                    if let acceptedPeople = sync?.lastAccepted?.people {
                        for person in acceptedPeople {
                            guard let uuid = UUID(uuidString: person.id) else { continue }
                            let display = person.name.isEmpty ? PersonEmail.visible(person.email) : person.name
                            if let display, !display.isEmpty { meetingNames[uuid] = display }
                        }
                    }
                    if let acceptedNames = sync?.lastAccepted?.peopleNames {
                        for (id, name) in acceptedNames where !name.isEmpty {
                            if let uuid = UUID(uuidString: id), meetingNames[uuid] == nil {
                                meetingNames[uuid] = name
                            }
                        }
                    }
                    contextByPart[partID] = (meetingNames, false, true)
                }
            }
            for item in merged {
                guard var ctx = contextByPart[item.partID], ctx.preserveEntryNames else { continue }
                if let participant = item.entry.participant,
                   let external = participant.externalID,
                   let uuid = UUID(uuidString: external),
                   !participant.name.isEmpty,
                   ctx.names[uuid] == nil {
                    ctx.names[uuid] = participant.name
                    contextByPart[item.partID] = ctx
                }
            }
            rebuilt = try merged.map { item in
                let ctx = contextByPart[item.partID] ?? ([:], false, true)
                let speaker = RecordingTranscript.speaker(for: item.entry.turn, participant: item.entry.participant,
                                                          voiceName: ctx.showVoiceNames ? item.entry.voiceName : nil,
                                                          names: ctx.names).1
                return try TranscriptFormat.line(speaker: speaker,
                                                 seconds: Double(max(0, item.entry.sourceStartUS - baseUS)) / 1_000_000,
                                                 text: item.entry.turn.text)
            }.joined(separator: "\n")
        } else {
            rebuilt = transcripts.joined(separator: "\n")
        }
        try copy.write { db in
            let hasEdits = try db.tableExists("recordingEdits")
            try Self.cleanBackupCutQuotes(db, recording: recording, piece: piece, descendants: descendants + joined, live: live)
            if hasEdits {
                try Self.eraseSavedSummaries(ancestor, in: db)
                if piece.isEmpty {
                    try db.execute(sql: "DELETE FROM recordingPieces WHERE recordingID=?", arguments: [recording])
                } else {
                    try db.execute(sql: "UPDATE recordingPieces SET state='erased' WHERE piece=?", arguments: [piece])
                }
            }
            // The joined parts' text lives on in the first card's rebuilt transcript.
            for (id, transcript) in [(ancestor, rebuilt)] + joined.map({ ($0, "") }) {
                guard let part = UUID(uuidString: id) else { throw CardReadError.notFound }
                let card = RecordingNote.id(part)
                guard try Int.fetchOne(db, sql: "SELECT 1 FROM notes WHERE id=?", arguments: [card.uuidString]) != nil else { continue }
                if hasEdits {
                    if id != ancestor { try Self.eraseSavedSummaries(id, in: db) }
                    try db.execute(sql: "DELETE FROM recordingEditLocks WHERE cardID=?", arguments: [card.uuidString])
                    if !piece.isEmpty, knownPieces.contains(piece) {
                        // This copy already hid the piece. Any visible summary was written later.
                        continue
                    }
                }
                try db.execute(sql: "DELETE FROM noteSummaries WHERE id=?", arguments: [card.uuidString])
                if piece.isEmpty && recording == ancestor {
                    try CardTextTransaction(database: db, tables: NotesModel.cardTables).erase(card)
                    try db.execute(sql: "DELETE FROM noteMeetings WHERE noteID=?", arguments: [card.uuidString])
                }
                if surviving.isEmpty {
                    try db.execute(sql: "DELETE FROM notes WHERE id=?", arguments: [card.uuidString])
                } else {
                    try db.execute(sql: "UPDATE notes SET transcript=?,transcriptSHA256=? WHERE id=?",
                                   arguments: [transcript, Self.hash(transcript), card.uuidString])
                }
            }
        }
    }
}
