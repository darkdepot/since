import Foundation
import GRDB
import SinceCore

extension MeetingStore {
    /// Undoes a split: appends `second` after the end of `first` with the restore operation,
    /// treating the whole second meeting as one returned piece. `people` is the split's map from
    /// first's person IDs to second's. The caller excludes both IDs until it resolves the Since transaction.
    public func mergeRecording(_ first: UUID, _ second: UUID, people: [String: String], operation: UUID,
                               now: Date = Date(), editedAt: Int64? = nil, writer: String? = nil) async throws -> PendingSplit {
        await closePlayback(for: first)
        await closePlayback(for: second)
        return try await Self.io {
            guard let lease = disk.duplicateLease() else { throw MeetingAudioError.closed }
            defer { try? lease.close() }
            try? disk.retryDoneSplitCleanup()
            let stage = disk.staging(first, operation)
            let plan = try disk.db.write { db -> (files: [MeetingDatabase.RestoredPart],
                                                  packed: [Channel: MeetingDatabase.RestorePackedPlan]) in
                guard try !MeetingDatabase.hasConflictingJournal(db, meetings: [first.uuidString, second.uuidString]) else {
                    throw MeetingAudioError.busy
                }
                let merge = try MeetingDatabase.mergePlan(db, first, second, people: people)
                guard let outcome = try String.fetchOne(db, sql: "SELECT outcome FROM meetings WHERE id=?",
                                                        arguments: [first.uuidString]) else { throw MeetingAudioError.missingMeeting }
                // Name every file on the joined rows, then leave the catalog untouched until the links exist.
                var files: [MeetingDatabase.RestoredPart] = []
                var packed: [Channel: MeetingDatabase.RestorePackedPlan] = [:]
                try db.inSavepoint {
                    let joined = try disk.mergeAudio(db, merge, now: now)
                    files = joined.files
                    packed = try disk.prepareRestorePacked(db, source: first, piece: second,
                                                           secondMeeting: second, slices: joined.slices, files: files)
                    return .rollback
                }
                let names = files.filter { packed[$0.channel] == nil }.map {
                    "stage-\(operation.uuidString)/\($0.channel.rawValue)/\($0.name)"
                } + packed.keys.sorted(by: { $0.rawValue < $1.rawValue }).map {
                    "stage-\(operation.uuidString)/\($0.rawValue).m4a"
                }
                try db.execute(sql: """
                    INSERT INTO splitJournal(id,source,target,cutUS,outcome,files,state,kind)
                    VALUES (?,?,?,?,?,?,'prepared','merge')
                    """, arguments: [operation.uuidString, first.uuidString, second.uuidString, merge.firstDuration,
                                     outcome, try JSONEncoder().encode(names)])
                return (files, packed)
            }
            do {
                // Unlike a split, a failed undo cleans its journal row at once, so the owner can retry.
                try disk.probe(.mic, .splitPrepared)
                let encodedPacked = try disk.stageRestoredAudio(
                    files: plan.files, packed: plan.packed, stage: stage, meeting: first
                )
                try disk.probe(.mic, .splitStaged)
                return try disk.db.write { db in
                    let merge = try MeetingDatabase.mergePlan(db, first, second, people: people)
                    let voices = try MeetingDatabase.mergeVoiceStates(db, merge)
                    try MeetingDatabase.saveSplitRows(db, first)
                    let joined = try disk.mergeAudio(db, merge, now: now)
                    guard joined.files.map(\.key) == plan.files.map(\.key) else { throw MeetingAudioError.busy }
                    try Self.restoreRows(db, first, second, joined.slices, joined.files)
                    try MeetingDatabase.erasePieceRows(db, second.uuidString)
                    try MeetingDatabase.saveRestoredPackedRows(db, meeting: first, encoded: encodedPacked)
                    try MeetingDatabase.recordTimelineEdit(
                        db, meeting: first, operation: operation,
                        editedAt: editedAt, writer: writer, now: now
                    )
                    let pins = try MeetingDatabase.mergeVoices(db, merge, voices)
                    try MeetingDatabase.moveMergedPieces(db, merge)
                    let runs = Dictionary(uniqueKeysWithValues: merge.runs.map { ($0.second, $0.first) })
                    // A merge has no unreadable files; that column keeps the piece pins a rejection removes.
                    try db.execute(sql: "UPDATE splitJournal SET people=?,runMap=?,unreadable=?,state=? WHERE id=?",
                                   arguments: [try JSONEncoder().encode(merge.people), try JSONEncoder().encode(runs),
                                               try JSONEncoder().encode(pins), MeetingDatabase.pendingAppSplitState, operation.uuidString])
                    return PendingSplit(kind: .merge, operation: operation, source: first, meetingID: second,
                                        cutUS: merge.firstDuration, people: merge.people, appRejected: false)
                }
            } catch {
                try disk.db.writeWithoutTransaction {
                    try disk.cleanSplit($0)
                    try? disk.scheduleExpiry($0)
                }
                throw error
            }
        }
    }
}

extension MeetingStore {
    /// A part recorded on (a joined continuation) or reprocessed after the split has a new diarization:
    /// its voice numbers no longer match the other part's, so joining them would mix up names.
    public func partProcessedAgainSinceSplit(_ first: UUID, _ second: UUID) async throws -> Bool {
        try await Self.io {
            try disk.db.read { db in try MeetingDatabase.pairRuns(db, first, second) == nil }
        }
    }
}

extension MeetingDatabase.RestoredPart {
    var key: String { "\(channel.rawValue)/\(name)/\(original.sha256)" }
}

extension MeetingDatabase {
    struct MergePlan {
        let first: UUID
        let second: UUID
        /// Second's run IDs with their counterparts in first, in creation order.
        let runs: [(second: String, first: String)]
        /// Second's person IDs mapped to first's. A person who differs keeps its own ID and moves.
        let people: [String: String]
        /// Remapped monotonic IDs preserving the original order of second's assignments and rejections.
        let secondIDs: [Int64: Int64]
        let firstDuration: Int64
    }

    static func mergePlan(_ db: Database, _ first: UUID, _ second: UUID, people split: [String: String]) throws -> MergePlan {
        let a = first.uuidString, b = second.uuidString
        var durations: [Int64] = []
        for id in [a, b] {
            guard let duration = try Int64.fetchOne(db, sql: """
                SELECT \(ReviewMetrics.durationSQL) FROM meetingNumbers n
                JOIN meetings m ON m.id=n.meeting JOIN visibleRuns r ON r.meeting=n.meeting
                WHERE n.meeting=? AND m.outcome!='recording' AND r.status='complete'
                AND NOT EXISTS (SELECT 1 FROM runs WHERE meeting=n.meeting AND status IN ('running','queued'))
                AND NOT EXISTS (SELECT 1 FROM voiceReferences WHERE meeting=n.meeting)
                AND NOT EXISTS (SELECT 1 FROM syntheticVoiceMeetings WHERE meeting=n.meeting)
                """, arguments: [id]), duration > 0 else { throw MeetingAudioError.invalidRange }
            durations.append(duration)
        }
        // The second part must still lie after the first on the original clock.
        let left = try ranges(db, first), right = try ranges(db, second)
        guard let last = left.last, let next = right.first, last.endUS <= next.startUS,
              Set((left + right).map(\.origin)).count == 1 else { throw MeetingAudioError.invalidRange }
        guard let runs = try pairRuns(db, first, second) else { throw MeetingAudioError.invalidRange }
        let original = Dictionary(split.map { ($0.value, $0.key) }, uniquingKeysWith: { lhs, _ in lhs })
        let firstPeople = Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: """
            SELECT id,name,externalID FROM people WHERE meeting=?
            """, arguments: [a]).map { ($0["id"] as String, $0) })
        var people: [String: String] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id,name,externalID FROM people WHERE meeting=?", arguments: [b]) {
            let id: String = row["id"]
            // Keep a person apart when the parts no longer name them the same way.
            if let counterpart = original[id], let match = firstPeople[counterpart],
               match["name"] as String == row["name"] as String,
               match["externalID"] as String? == row["externalID"] as String? {
                people[id] = counterpart
            } else {
                people[id] = id
            }
        }
        var oldIDs = Set<Int64>()
        for (from, _) in runs {
            oldIDs.formUnion(try Int64.fetchAll(db, sql: "SELECT id FROM assignments WHERE run=?", arguments: [from]))
            oldIDs.formUnion(try Int64.fetchAll(db, sql: "SELECT id FROM voiceRejections WHERE run=?", arguments: [from]))
        }
        guard let baseID = try Int64.fetchOne(db, sql: "SELECT \(MeetingStore.nextAssignment)") else {
            throw MeetingAudioError.invalidAssignment
        }
        let secondIDs = Dictionary(uniqueKeysWithValues: oldIDs.sorted().enumerated().map {
            ($0.element, baseID + Int64($0.offset))
        })
        return MergePlan(first: first, second: second, runs: runs, people: people, secondIDs: secondIDs, firstDuration: durations[0])
    }

    /// Every run was copied by the split. A continuation or reprocessing of either part afterwards breaks the pairing.
    static func pairRuns(_ db: Database, _ first: UUID, _ second: UUID) throws -> [(second: String, first: String)]? {
        let firstRuns = try Row.fetchAll(db, sql: "SELECT * FROM runs WHERE meeting=? ORDER BY rowid", arguments: [first.uuidString])
        let secondRuns = try Row.fetchAll(db, sql: "SELECT * FROM runs WHERE meeting=? ORDER BY rowid", arguments: [second.uuidString])
        guard firstRuns.count == secondRuns.count else { return nil }
        var runs: [(second: String, first: String)] = []
        var mapped: [String: String] = [:]
        for (x, y) in zip(firstRuns, secondRuns) {
            for column in ["stoppedAt", "kind", "mode", "status", "publication", "echo"]
                where x[column] as DatabaseValue != y[column] as DatabaseValue {
                return nil
            }
            var base: String?
            if let id = y["baseRun"] as String? {
                guard let run = mapped[id] else { return nil }
                base = run
            }
            guard base == x["baseRun"] as String? else { return nil }
            mapped[y["id"]] = x["id"]
            runs.append((y["id"], x["id"]))
        }
        return runs
    }

    /// Present the second meeting as a piece of the first, positioned on the original clock.
    func mergeAudio(_ db: Database, _ merge: MergePlan, now: Date) throws -> (slices: [RestoreSlice], files: [RestoredPart]) {
        try Self.absorb(db, merge, now: now)
        let slices = try Self.restoreOrder(db, merge.first, merge.second, now)
        let files = try restoreAudio(db, try snapshot(merge.first, in: db), merge.second, slices, hidden: folder(merge.second))
        return (slices, files)
    }

    private static func absorb(_ db: Database, _ merge: MergePlan, now: Date) throws {
        let a = merge.first.uuidString, b = merge.second.uuidString
        try db.execute(sql: "INSERT INTO cutPieces VALUES (?,?,?)", arguments: [b, a, now.timeIntervalSince1970 + 86_400])
        try db.execute(sql: """
            INSERT INTO recordingRanges SELECT ?,?,origin,startUS,endUS,frames FROM recordingRanges WHERE meeting=? AND piece=''
            """, arguments: [a, b, b])
        for table in ["parts", "tracks", "gaps", "meetingDevices"] {
            try db.execute(sql: "INSERT INTO cut_\(table) SELECT ?,* FROM \(table) WHERE meeting=?", arguments: [b, b])
        }
        for (from, to) in merge.runs {
            for (table, columns) in [
                ("words", "channel,ordinal,text,startUS,endUS"),
                ("turns", "id,channel,startUS,endUS,speaker,text,overlap,guessed"),
                ("activity", "speaker,startUS,endUS"),
                ("echoParts", "startUS,leadUS,measured")
            ] {
                try db.execute(sql: """
                    INSERT INTO cut_\(table)(piece,run,\(columns)) SELECT ?,?,\(columns) FROM \(table) WHERE run=?
                    """, arguments: [b, to, from])
            }
            // Word ends clipped by a trim are kept on the source clock, shared by both parts.
            try db.execute(sql: "INSERT OR IGNORE INTO clippedWords SELECT ?,channel,startUS,endUS FROM clippedWords WHERE run=?",
                           arguments: [to, from])
            // Pin every line edit to its exact words. Voice names follow in mergeVoices.
            let history = try MeetingStore.splitHistory(db, from, MeetingStore.numberedWords(db, run: from, channel: "remote"))
            for edit in history.edits where edit.voice == nil {
                guard let id = merge.secondIDs[edit.id],
                      let person = merge.people[edit.person], let first = edit.words.first, let last = edit.words.last
                else { throw MeetingAudioError.invalidAssignment }
                try db.execute(sql: """
                    INSERT INTO cut_assignments(piece,id,run,turn,lastWord,person,transferred,selectedWords)
                    VALUES (?,?,?,?,?,?,?,?)
                    """, arguments: [b, id, to, "remote-\(first)", last, person, edit.transferred,
                                     try JSONEncoder().encode(edit.words)])
            }
        }
        for (from, to) in merge.people where from == to {
            try db.execute(sql: "UPDATE people SET meeting=? WHERE id=? AND meeting=?", arguments: [a, from, b])
        }
    }

    struct VoiceState {
        let authors: [TranscriptLines.Author]
        /// The latest group assignment of each voice.
        let groups: [Int: (id: Int64, person: String, transferred: Bool)]
        /// Positions in `authors` of the words a transcript line shows, not hidden inside another voice's line.
        let shown: Set<Int>
    }

    static func voiceState(_ db: Database, meeting: UUID, run: String) throws -> VoiceState {
        let history = try MeetingStore.splitHistory(db, run, MeetingStore.numberedWords(db, run: run, channel: "remote"))
        var groups: [Int: (id: Int64, person: String, transferred: Bool)] = [:]
        for edit in history.edits { if let voice = edit.voice { groups[voice] = (edit.id, edit.person, edit.transferred) } }
        guard let id = UUID(uuidString: run) else { throw MeetingAudioError.invalidAssignment }
        let lines = try MeetingStore.readLines(ReviewKey(meetingID: meeting, runID: id), db).transcript.lines
        let shown = Set(lines.filter { $0.channel == .remote }.flatMap(\.words))
        let positions = try authoredWords(db, run: run).enumerated().filter { shown.contains($0.element) }.map(\.offset)
        return VoiceState(authors: history.authors, groups: groups, shown: Set(positions))
    }

    /// Remote word numbers that have an author, in order: every word from the first remote line on.
    static func authoredWords(_ db: Database, run: String) throws -> [Int] {
        let words = try MeetingStore.numberedWords(db, run: run, channel: "remote")
        let starts = try String.fetchAll(db, sql: "SELECT id FROM turns WHERE run=? AND channel='remote'", arguments: [run])
            .compactMap(MeetingStore.remoteOrdinal)
        return starts.min().map { first in words.map(\.number).filter { $0 >= first } } ?? []
    }

    static func mergeVoiceStates(_ db: Database, _ merge: MergePlan) throws -> [(run: String, first: VoiceState, second: VoiceState)] {
        try merge.runs.map { pair in
            (pair.first, try voiceState(db, meeting: merge.first, run: pair.first),
             try voiceState(db, meeting: merge.second, run: pair.second))
        }
    }

    /// A voice named only in one part keeps that name everywhere. A voice the parts name differently
    /// gets line assignments on the second part's lines, so every line keeps its own part's name.
    /// A reply the second part shows under a name it gave there stays its own line in the joined text.
    /// Returns the IDs of the line assignments added to the second part's own cut pieces.
    @discardableResult
    static func mergeVoices(_ db: Database, _ merge: MergePlan,
                            _ states: [(run: String, first: VoiceState, second: VoiceState)]) throws -> [Int64] {
        var piecePins: [Int64] = []
        for (run, left, right) in states {
            let secondGroups = try right.groups.mapValues { group -> (id: Int64, person: String, transferred: Bool) in
                guard let person = merge.people[group.person] else { throw MeetingAudioError.invalidAssignment }
                return (group.id, person, group.transferred)
            }
            var expected = left.groups.mapValues(\.person)
            for (voice, group) in secondGroups.sorted(by: { $0.value.id < $1.value.id }) where left.groups[voice] == nil {
                guard let mappedID = merge.secondIDs[group.id] else { throw MeetingAudioError.invalidAssignment }
                expected[voice] = group.person
                try db.execute(sql: """
                    INSERT INTO assignments(id,run,voice,person,transferred) VALUES (?,?,?,?,?)
                    """, arguments: [mappedID, run, voice, group.person, group.transferred])
            }
            if let from = merge.runs.first(where: { $0.first == run })?.second {
                for row in try Row.fetchAll(db, sql: """
                    SELECT id, voice, externalID, transferred FROM voiceRejections WHERE run=? ORDER BY id
                    """, arguments: [from]) {
                    let oldID: Int64 = row["id"], voice: Int = row["voice"],
                        externalID: String = row["externalID"], transferred: Bool = row["transferred"]
                    let leftAssignedSame: Bool
                    if let leftPerson = left.groups[voice]?.person {
                        leftAssignedSame = try String.fetchOne(db, sql: "SELECT externalID FROM people WHERE id=?",
                                                               arguments: [leftPerson]) == externalID
                    } else {
                        leftAssignedSame = false
                    }
                    guard !leftAssignedSame else { continue }
                    guard let mappedID = merge.secondIDs[oldID] else { throw MeetingAudioError.invalidAssignment }
                    try db.execute(sql: """
                        INSERT OR IGNORE INTO voiceRejections(id, run, voice, externalID, transferred)
                        VALUES (?, ?, ?, ?, ?)
                        """, arguments: [mappedID, run, voice, externalID, transferred])
                }
            }
            func conflict(_ voice: Int) -> String? {
                guard let mine = secondGroups[voice]?.person, let theirs = left.groups[voice]?.person, mine != theirs else { return nil }
                return mine
            }
            let authored = try authoredWords(db, run: run)
            guard authored.count == left.authors.count + right.authors.count else { throw MeetingAudioError.invalidAssignment }
            let joinedShown = try voiceState(db, meeting: merge.first, run: run).shown
            func pinned(_ voice: Int, at index: Int) -> String? {
                if let person = conflict(voice) { return person }
                guard left.groups[voice] == nil, right.shown.contains(index),
                      !joinedShown.contains(left.authors.count + index) else { return nil }
                return secondGroups[voice]?.person
            }
            var pins: [Int: [Int]] = [:]
            for (index, author) in right.authors.enumerated() {
                if case .voice(let voice) = author, pinned(voice, at: index) != nil {
                    pins[voice, default: []].append(authored[left.authors.count + index])
                }
            }
            for (voice, numbers) in pins.sorted(by: { $0.key < $1.key }) {
                guard let person = conflict(voice) ?? secondGroups[voice]?.person, let first = numbers.first, let last = numbers.last
                else { throw MeetingAudioError.invalidAssignment }
                try db.execute(sql: """
                    INSERT INTO assignments(id,run,turn,lastWord,selectedWords,person,transferred)
                    VALUES (\(MeetingStore.nextAssignment),?,?,?,?,?,1)
                    """, arguments: [run, "remote-\(first)", last, try JSONEncoder().encode(numbers), person])
            }
            if let from = merge.runs.first(where: { $0.first == run })?.second {
                piecePins += try pinPieceWords(db, merge, run: from, conflict)
            }
            // Check every word's shown author against the part it came from before Since sees anything.
            func shown(_ author: TranscriptLines.Author, _ groups: [Int: String]) -> String {
                switch author {
                case .person(let id): "person:" + id
                case .voice(let voice): groups[voice].map { "person:" + $0 } ?? "voice:\(voice)"
                case .me: "me"
                case .unknown: "unknown"
                }
            }
            let target = try left.authors.map { shown($0, expected) } + right.authors.map { author in
                switch author {
                case .person(let id):
                    guard let person = merge.people[id] else { throw MeetingAudioError.invalidAssignment }
                    return "person:" + person
                case .voice(let voice):
                    if let person = conflict(voice) { return "person:" + person }
                    return shown(author, expected)
                default:
                    return shown(author, expected)
                }
            }
            let joined = try voiceState(db, meeting: merge.first, run: run)
            guard joined.authors.map({ shown($0, joined.groups.mapValues(\.person)) }) == target else {
                throw MeetingAudioError.invalidAssignment
            }
        }
        return piecePins
    }

    /// Words in the second part's own cut pieces return under the second part's name of a renamed voice.
    /// Piece selections count words from the start of the piece, as trims store them.
    private static func pinPieceWords(_ db: Database, _ merge: MergePlan, run: String,
                                      _ conflict: (Int) -> String?) throws -> [Int64] {
        var added: [Int64] = []
        let pieces = try String.fetchAll(db, sql: "SELECT id FROM cutPieces WHERE meeting=? ORDER BY id",
                                         arguments: [merge.second.uuidString])
        for piece in pieces {
            let ordinals = try Int.fetchAll(db, sql: """
                SELECT ordinal FROM cut_words WHERE piece=? AND run=? AND channel='remote' ORDER BY ordinal
                """, arguments: [piece, run])
            guard !ordinals.isEmpty else { continue }
            let turns = try Row.fetchAll(db, sql: """
                SELECT id, speaker FROM cut_turns WHERE piece=? AND run=? AND channel='remote'
                """, arguments: [piece, run]).compactMap { row -> (start: Int, speaker: Int?)? in
                MeetingStore.remoteOrdinal(row["id"]).map { ($0, row["speaker"]) }
            }.sorted { $0.start < $1.start }
            var covered = Set<Int>()
            for data in try Data.fetchAll(db, sql: """
                SELECT selectedWords FROM cut_assignments WHERE piece=? AND run=? AND selectedWords IS NOT NULL
                """, arguments: [piece, run]) {
                covered.formUnion(try JSONDecoder().decode([Int].self, from: data))
            }
            var pins: [Int: [Int]] = [:]
            for (position, ordinal) in ordinals.enumerated() where !covered.contains(position) {
                guard let turn = turns.last(where: { $0.start <= ordinal }), let voice = turn.speaker,
                      conflict(voice) != nil else { continue }
                pins[voice, default: []].append(position)
            }
            for (voice, positions) in pins.sorted(by: { $0.key < $1.key }) {
                guard let person = conflict(voice), let first = positions.first, let last = positions.last,
                      let id = try Int64.fetchOne(db, sql: "SELECT \(MeetingStore.nextAssignment)")
                else { throw MeetingAudioError.invalidAssignment }
                try db.execute(sql: """
                    INSERT INTO cut_assignments(piece,id,run,turn,lastWord,person,transferred,selectedWords)
                    VALUES (?,?,?,?,?,?,1,?)
                    """, arguments: [piece, id, run, "remote-\(first)", last, person, try JSONEncoder().encode(positions)])
                added.append(id)
            }
        }
        return added
    }

    /// Second's own cut pieces join the first part. Their WAV files move only at cleanup.
    static func moveMergedPieces(_ db: Database, _ merge: MergePlan) throws {
        let a = merge.first.uuidString, b = merge.second.uuidString
        let pieces = try String.fetchAll(db, sql: "SELECT id FROM cutPieces WHERE meeting=?", arguments: [b])
        try db.execute(sql: "UPDATE cutPieces SET meeting=? WHERE meeting=?", arguments: [a, b])
        try db.execute(sql: "UPDATE recordingRanges SET meeting=? WHERE meeting=? AND piece!=''", arguments: [a, b])
        if try db.tableExists("cut_packedAudio") {
            try db.execute(sql: "UPDATE cut_packedAudio SET meeting=? WHERE meeting=?", arguments: [a, b])
        }
        try remapPieces(db, pieces, runs: merge.runs.map { ($0.second, $0.first) },
                        people: merge.people.filter { $0.key != $0.value }.map { ($0.key, $0.value) })
    }

    static func remapPieces(_ db: Database, _ pieces: [String], runs: [(String, String)], people: [(String, String)]) throws {
        for piece in pieces {
            for (from, to) in runs {
                for table in ["words", "turns", "activity", "echoParts", "assignments"] {
                    try db.execute(sql: "UPDATE cut_\(table) SET run=? WHERE piece=? AND run=?", arguments: [to, piece, from])
                }
            }
            for (from, to) in people {
                try db.execute(sql: "UPDATE cut_assignments SET person=? WHERE piece=? AND person=?", arguments: [to, piece, from])
            }
        }
    }

    /// Since rejected the merge. Return second's pieces and people before restoring first's rows.
    static func undoMerge(_ db: Database, _ row: Row) throws {
        let a: String = row["source"], b: String = row["target"]
        let people = try JSONDecoder().decode([String: String].self, from: row["people"])
        let runs = try JSONDecoder().decode([String: String].self, from: row["runMap"])
        let pieces = try String.fetchAll(db, sql: """
            SELECT id FROM cutPieces WHERE meeting=? AND id NOT IN (SELECT id FROM original_cutPieces)
            """, arguments: [a])
        // The pins the merge added to second's pieces go; the pieces return exactly as they were.
        if let data: Data = row["unreadable"] {
            for id in try JSONDecoder().decode([Int64].self, from: data) {
                try db.execute(sql: "DELETE FROM cut_assignments WHERE id=?", arguments: [id])
            }
        }
        try remapPieces(db, pieces, runs: runs.map { ($0.value, $0.key) },
                        people: people.filter { $0.key != $0.value }.map { ($0.value, $0.key) })
        for piece in pieces {
            try db.execute(sql: "UPDATE cutPieces SET meeting=? WHERE id=?", arguments: [b, piece])
            try db.execute(sql: "UPDATE recordingRanges SET meeting=? WHERE meeting=? AND piece=?", arguments: [b, a, piece])
            if try db.tableExists("cut_packedAudio") {
                try db.execute(sql: "UPDATE cut_packedAudio SET meeting=? WHERE piece=?", arguments: [b, piece])
            }
        }
        for (from, to) in people where from == to {
            try db.execute(sql: "UPDATE people SET meeting=? WHERE id=?", arguments: [b, from])
        }
        try erasePieceRows(db, b)
    }

    /// After Since commits: move second's piece folders, install the joined audio, then drop second.
    /// Every step can repeat after a crash. The rows go with the journal in the caller's transaction.
    func cleanMerge(_ db: Database, _ row: Row, _ source: UUID, _ target: UUID, done: Bool) throws {
        guard let operation = UUID(uuidString: row["id"]) else { throw MeetingAudioError.unavailable }
        let fm = FileManager.default
        let stage = staging(source, operation)
        if done {
            for key in try String.fetchAll(db, sql: "SELECT id FROM cutPieces WHERE meeting=?", arguments: [source.uuidString]) {
                guard let piece = UUID(uuidString: key) else { throw MeetingAudioError.unavailable }
                let old = pieceFolder(target, piece), new = pieceFolder(source, piece)
                guard try Self.hasDirectory(old) else { continue }
                try fm.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: old, to: new)
                try PartFile.syncDirectory(old.deletingLastPathComponent())
                try PartFile.syncDirectory(new.deletingLastPathComponent())
            }
            for ch in [Channel.mic, .remote] {
                let pending = stage.appending(path: ch.rawValue)
                guard try Self.hasDirectory(pending) else { continue }
                let hasStagedFiles = (try? fm.contentsOfDirectory(atPath: pending.path).isEmpty) == false
                guard hasStagedFiles else { continue }
                let active = folder(source, ch)
                if try Self.hasDirectory(active) { try fm.removeItem(at: active) }
                try probe(ch, .splitFileRemoved)
                try fm.moveItem(at: pending, to: active)
                try PartFile.syncDirectory(folder(source))
            }
            try finalizePackedAudioFiles(db, source: source, operation: operation)
        }
        if try Self.hasDirectory(stage) { try fm.removeItem(at: stage) }
        try PartFile.syncDirectory(folder(source))
        if done {
            let rest = folder(target)
            // Damaged WAVs the split preserved with the second part stay preserved with the joined meeting.
            let kept = rest.appending(path: "Quarantine")
            if try Self.hasDirectory(kept) {
                for name in try fm.contentsOfDirectory(atPath: kept.path) {
                    let taken = fm.fileExists(atPath: folder(source).appending(path: "Quarantine/\(name)").path)
                    try quarantine(kept.appending(path: name), source, name: taken ? UUID().uuidString : name)
                }
            }
            if try Self.hasDirectory(rest) {
                try fm.removeItem(at: rest)
                try PartFile.syncDirectory(rest.deletingLastPathComponent())
            }
        }
    }
}
