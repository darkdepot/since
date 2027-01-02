import Foundation
import GRDB
import SinceCore
import SinceMeetings

/// Visibility state of a promise, proof or mention quote.
public enum PromiseQuoteState: Equatable, Hashable, Sendable {
    case visible
    /// Source fragment is stored in a cut piece until `restoreUntil`.
    case cut(sourceMeetingTitle: String, restoreUntil: Date, recordingID: UUID, pieceID: UUID)
    /// Source fragment was permanently erased at `deletedAt`.
    case deleted(sourceMeetingTitle: String, deletedAt: Date)

    public var rawState: String {
        switch self {
        case .visible: "visible"
        case .cut: "cut"
        case .deleted: "deleted"
        }
    }

    public var isVisible: Bool {
        if case .visible = self { return true }
        return false
    }

    public var sourceMeetingTitle: String? {
        switch self {
        case .visible: nil
        case .cut(let title, _, _, _): title
        case .deleted(let title, _): title
        }
    }

    public var restoreUntil: Date? {
        if case .cut(_, let date, _, _) = self { return date }
        return nil
    }

    public var deletedAt: Date? {
        if case .deleted(_, let date) = self { return date }
        return nil
    }

    public var sourceRecordingID: UUID? {
        if case .cut(_, _, let recordingID, _) = self { return recordingID }
        return nil
    }

    public var pieceID: UUID? {
        if case .cut(_, _, _, let pieceID) = self { return pieceID }
        return nil
    }

    /// Resolves the live meeting title when the source recording card still exists.
    public func resolvingTitle(_ lookup: (UUID) -> String?) -> PromiseQuoteState {
        guard case .cut(let fallback, let until, let recordingID, let pieceID) = self else { return self }
        let live = lookup(RecordingNote.id(recordingID))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (live?.isEmpty == false ? live! : fallback)
        return .cut(sourceMeetingTitle: title, restoreUntil: until, recordingID: recordingID, pieceID: pieceID)
    }
}

/// Pure word-level quote matching and pre-commit transfer verification.
enum PromiseQuoteLocator {
    struct Token: Equatable, Sendable {
        let text: String
        let startUS: Int64
        let endUS: Int64
        let sourceStartUS: Int64
    }

    struct Resolved: Equatable, Sendable {
        let channel: Channel
        let startUS: Int64
        let wordCount: Int
        let ambiguous: Bool
    }

    static let disambiguationWindowUS: Int64 = 2_000_000

    static func normalizedWords(_ text: String) -> [String] {
        PromiseTranscriptIndex.normalize(text).split(separator: " ").map(String.init)
    }

    static func tokens(in timeline: RecordingTimeline, channel: Channel) -> [Token] {
        var result: [Token] = []
        for word in timeline.shownWords(channel: channel) {
            for part in normalizedWords(word.text) {
                result.append(Token(text: part, startUS: word.startUS, endUS: word.endUS, sourceStartUS: word.sourceStartUS))
            }
        }
        return result
    }

    struct SourceMatch: Equatable, Sendable {
        let channel: Channel
        /// nil: the live part of the recording; otherwise the still-cut piece holding the first word.
        let piece: UUID?
        let startUS: Int64
        let sourceStartUS: Int64
        /// Words in the same part as the first word; the rest continue across a trim boundary.
        let wordCount: Int
    }

    struct SourceResolved: Equatable, Sendable {
        let match: SourceMatch
        let ambiguous: Bool
        let atWord: Bool
    }

    /// Quote matches on the shared source scale of the live recording and its still-cut pieces,
    /// so a quote that spans a trim boundary is found. A match belongs to the part of its first word.
    static func sourceMatches(for quote: String, live: RecordingTimeline,
                              pieces: [(id: UUID, timeline: RecordingTimeline)]) -> [SourceMatch] {
        let needle = normalizedWords(quote)
        guard !needle.isEmpty else { return [] }
        let parts: [(piece: UUID?, timeline: RecordingTimeline)] = [(nil, live)] + pieces.map { ($0.id, $0.timeline) }
        var found: [SourceMatch] = []
        for channel in [Channel.mic, .remote] {
            var stream: [(token: Token, piece: UUID?, order: Int)] = []
            for part in parts {
                for token in tokens(in: part.timeline, channel: channel) {
                    stream.append((token, part.piece, stream.count))
                }
            }
            stream.sort { ($0.token.sourceStartUS, $0.order) < ($1.token.sourceStartUS, $1.order) }
            guard stream.count >= needle.count else { continue }
            for index in 0...(stream.count - needle.count)
            where (0..<needle.count).allSatisfy({ stream[index + $0].token.text == needle[$0] }) {
                let first = stream[index]
                let inPart = (0..<needle.count).prefix { stream[index + $0].piece == first.piece }.count
                found.append(SourceMatch(channel: channel, piece: first.piece, startUS: first.token.startUS,
                                         sourceStartUS: first.token.sourceStartUS, wordCount: inPart))
            }
        }
        return found.sorted { ($0.sourceStartUS, $0.channel.rawValue) < ($1.sourceStartUS, $1.channel.rawValue) }
    }

    /// Resolves a quote saved before quote sources existed against the live recording and
    /// its still-cut pieces. `quoteAt` may be on the source scale (saved before a trim) or on the
    /// live scale (saved after it): a live match takes the closer of the two.
    static func resolveSource(quote: String, quoteAt: Int?, live: RecordingTimeline,
                              pieces: [(id: UUID, timeline: RecordingTimeline)]) -> SourceResolved? {
        let all = sourceMatches(for: quote, live: live, pieces: pieces)
        guard let first = all.first else { return nil }
        let targetUS = quoteAt.map { Int64($0) * 1_000_000 }
        func fit(_ match: SourceMatch) -> (distanceUS: Int64, live: Bool) {
            guard let targetUS else { return (0, false) }
            let source = abs(match.sourceStartUS - targetUS)
            guard match.piece == nil else { return (source, false) }
            let local = abs(match.startUS - targetUS)
            return local < source ? (local, true) : (source, false)
        }
        let best: SourceMatch
        let ambiguous: Bool
        if all.count == 1 {
            (best, ambiguous) = (first, false)
        } else if targetUS != nil {
            best = all.min { lhs, rhs in
                let dl = fit(lhs).distanceUS, dr = fit(rhs).distanceUS
                return dl != dr ? dl < dr : lhs.sourceStartUS < rhs.sourceStartUS
            } ?? first
            ambiguous = fit(best).distanceUS > disambiguationWindowUS
        } else {
            (best, ambiguous) = (all.first { $0.piece == nil } ?? first, true)
        }

        var atWord = false
        let part = best.piece == nil ? live : pieces.first { $0.id == best.piece }?.timeline
        if let quoteAt, let part {
            let onLive = fit(best).live
            let lineUS = part.lineStartUS(at: best.startUS, channel: best.channel) ?? best.startUS
            let wordUS = onLive ? best.startUS : best.sourceStartUS
            let headUS = onLive ? lineUS : (part.localToSource(lineUS) ?? best.sourceStartUS)
            atWord = abs(quoteAt - Int(max(0, wordUS) / 1_000_000)) <= abs(quoteAt - Int(max(0, headUS) / 1_000_000))
        }
        return SourceResolved(match: best, ambiguous: ambiguous, atWord: atWord)
    }

    /// Verifies that `wordCount` normalized words of `quote` exist at `startUS` on `channel`
    /// in `destination`, allowing a split across the boundary into `continuation` when non-nil.
    /// Returns the number of words now residing in `destination`, or nil on mismatch.
    static func verifyWords(quote: String, expectedWordCount: Int, channel: Channel, startUS: Int64,
                            in destination: RecordingTimeline, continuation: RecordingTimeline? = nil) -> Int? {
        let allNeedle = normalizedWords(quote)
        let count = min(expectedWordCount, allNeedle.count)
        guard count > 0 else { return nil }
        let expected = Array(allNeedle.prefix(count))
        let stream = tokens(in: destination, channel: channel)
        guard let startIndex = stream.firstIndex(where: { $0.startUS == startUS && $0.text == expected[0] }) else {
            return nil
        }
        if startIndex + expected.count <= stream.count {
            var fullMatch = true
            for offset in 0..<expected.count where stream[startIndex + offset].text != expected[offset] {
                fullMatch = false
                break
            }
            if fullMatch { return expected.count }
        }
        guard let continuation else { return nil }
        let prefixCount = stream.count - startIndex
        guard prefixCount >= 1, prefixCount < expected.count else { return nil }
        for offset in 0..<prefixCount where stream[startIndex + offset].text != expected[offset] {
            return nil
        }
        let right = tokens(in: continuation, channel: channel)
        let suffixCount = expected.count - prefixCount
        guard right.count >= suffixCount else { return nil }
        for offset in 0..<suffixCount where right[offset].text != expected[prefixCount + offset] {
            return nil
        }
        return prefixCount
    }

    /// Computes whether `oldQuoteAt` tracked the word second rather than the transcript line heading.
    /// A tie (the word opens its line) follows the word, which a later head trim or restore cannot move.
    static func tracksWord(oldQuoteAt: Int?, oldStartUS: Int64, oldTimeline: RecordingTimeline, channel: Channel) -> Bool {
        guard let oldQuoteAt else { return false }
        let oldWordSec = Int(max(0, oldStartUS) / 1_000_000)
        let oldLineSec = Int(max(0, oldTimeline.lineStartUS(at: oldStartUS, channel: channel) ?? oldStartUS) / 1_000_000)
        return abs(oldQuoteAt - oldWordSec) <= abs(oldQuoteAt - oldLineSec)
    }

    /// Computes the shifted `quoteAt` second for an active or restored quote, preserving `nil`.
    static func shiftedQuoteAt(oldQuoteAt: Int?, tracksWord: Bool, newStartUS: Int64,
                               newTimeline: RecordingTimeline, channel: Channel) -> Int? {
        guard oldQuoteAt != nil else { return nil }
        if tracksWord {
            return Int(max(0, newStartUS) / 1_000_000)
        }
        return Int(max(0, newTimeline.lineStartUS(at: newStartUS, channel: channel) ?? newStartUS) / 1_000_000)
    }

}

// MARK: - Schema & Migration

extension AppDatabase {
    static func registerPromiseQuoteSources(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v26-promise-quote-sources") { db in
            try db.execute(sql: """
                CREATE TABLE promiseQuoteSources (
                    ownerKind TEXT NOT NULL CHECK(ownerKind IN ('promise','event')),
                    ownerID TEXT NOT NULL,
                    recordingID TEXT,
                    channel TEXT NOT NULL DEFAULT '',
                    startUS INTEGER,
                    wordCount INTEGER NOT NULL DEFAULT 0,
                    ambiguous INTEGER NOT NULL DEFAULT 0 CHECK(ambiguous IN (0,1)),
                    -- `quoteAt` follows the first word, not the line heading: a shift and its reverse keep the second.
                    atWord INTEGER NOT NULL DEFAULT 0 CHECK(atWord IN (0,1)),
                    PRIMARY KEY(ownerKind, ownerID)
                ) STRICT;
                CREATE INDEX promiseQuoteSources_recording ON promiseQuoteSources(recordingID) WHERE recordingID IS NOT NULL;
                CREATE TABLE recordingCutQuotes (
                    ownerKind TEXT NOT NULL CHECK(ownerKind IN ('promise','event')),
                    ownerID TEXT NOT NULL,
                    promiseID TEXT NOT NULL,
                    piece TEXT NOT NULL,
                    recordingID TEXT NOT NULL,
                    channel TEXT NOT NULL DEFAULT '',
                    originStartUS INTEGER NOT NULL,
                    quote TEXT NOT NULL DEFAULT '',
                    quoteAt INTEGER,
                    atWord INTEGER NOT NULL DEFAULT 0 CHECK(atWord IN (0,1)),
                    quoteSpeaker TEXT NOT NULL DEFAULT '',
                    sourceTitle TEXT NOT NULL DEFAULT '',
                    state TEXT NOT NULL CHECK(state IN ('cut','deleted')),
                    restoreUntil REAL,
                    deletedAt TEXT,
                    PRIMARY KEY(ownerKind, ownerID)
                ) STRICT;
                CREATE INDEX recordingCutQuotes_piece ON recordingCutQuotes(piece);
                CREATE INDEX recordingCutQuotes_promise ON recordingCutQuotes(promiseID);
                CREATE INDEX recordingCutQuotes_recording ON recordingCutQuotes(recordingID);
                DROP TRIGGER IF EXISTS promises_delete;
                CREATE TRIGGER promises_delete AFTER DELETE ON promises BEGIN
                    DELETE FROM promiseQuoteSources WHERE (ownerKind = 'promise' AND ownerID = old.id)
                        OR (ownerKind = 'event' AND ownerID IN (SELECT CAST(id AS TEXT) FROM promiseEvents WHERE promiseID = old.id));
                    -- A text-free receipt keeps the piece -> owner link, so erasing the piece
                    -- still scrubs this quote from standalone copies of the database.
                    UPDATE recordingCutQuotes
                    SET quote = '', quoteAt = NULL, quoteSpeaker = '', state = 'deleted', restoreUntil = NULL,
                        deletedAt = COALESCE(deletedAt, strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
                    WHERE promiseID = old.id;
                    DELETE FROM promiseLinks WHERE promiseID = old.id;
                    DELETE FROM promiseEvents WHERE promiseID = old.id;
                END;
                """)
        }
    }

    /// Parses a joined `recordingCutQuotes` row into `PromiseQuoteState`.
    static func quoteState(_ row: Row) -> PromiseQuoteState {
        guard let rawState: String = row["cutQuoteState"] else { return .visible }
        let title: String = row["cutQuoteSourceTitle"] ?? ""
        switch rawState {
        case "cut":
            guard let until: Double = row["cutQuoteRestoreUntil"],
                  let recRaw: String = row["cutQuoteRecordingID"], let recordingID = UUID(uuidString: recRaw),
                  let pieceRaw: String = row["cutQuotePiece"], let pieceID = UUID(uuidString: pieceRaw) else {
                return .visible
            }
            return .cut(sourceMeetingTitle: title, restoreUntil: Date(timeIntervalSince1970: until),
                        recordingID: recordingID, pieceID: pieceID)
        case "deleted":
            let deletedDate = (row["cutQuoteDeletedAt"] as String?).flatMap(PlaudTime.parseUTC) ?? .distantPast
            return .deleted(sourceMeetingTitle: title, deletedAt: deletedDate)
        default:
            return .visible
        }
    }

    /// Backfills `promiseQuoteSources` for unresolved quotes from engine recordings.
    /// Never moves a promise or event. A quote found only in a piece that is still cut
    /// (trimmed before quote sources existed) is stored as cut, its text moved out of the
    /// promise row, so it is hidden, restored and erased with the piece like any other.
    public func migratePromiseQuoteSources(using store: MeetingStore, recordingID filterRecording: UUID? = nil,
                                           promiseID filterPromise: UUID? = nil, original: Bool = false) async throws {
        struct Candidate: Sendable {
            let ownerKind: String
            let ownerID: String
            let recordingID: UUID
            let quote: String
            let quoteAt: Int?
            let quoteSpeaker: String
        }

        let candidates: [Candidate] = try await writer.read { db in
            var result: [Candidate] = []
            var recordingCache: [UUID: UUID?] = [:]
            func recordingFor(cardID raw: String?) throws -> UUID? {
                guard let raw, let cardID = UUID(uuidString: raw) else { return nil }
                if let cached = recordingCache[cardID] { return cached }
                let resolved = try? MeetingCardResolver.resolve(cardID, in: db)
                let recID = resolved?.recording.flatMap { RecordingNote.recordingID($0.plaudID) }
                recordingCache[cardID] = recID
                return recID
            }

            // 1. Unresolved promise quotes: the card of the `created` event, where the quote was said.
            //    Its card deleted (cardID cleared), the quote has no recording left: never fall back to
            //    the promise's current card, which may be another meeting saying the same words.
            let promiseSQL = """
                SELECT p.id, p.cardID, p.quote, p.quoteAt, p.quoteSpeaker,
                       EXISTS(SELECT 1 FROM promiseEvents e WHERE e.promiseID = p.id AND e.kind = 'created') AS hasCreated,
                       (SELECT e.cardID FROM promiseEvents e WHERE e.promiseID = p.id AND e.kind = 'created' ORDER BY e.id LIMIT 1) AS createdCardID
                FROM promises p
                WHERE p.quote <> ''
                  \(filterPromise != nil ? "AND p.id = ?" : "")
                  AND NOT EXISTS (SELECT 1 FROM promiseQuoteSources s WHERE s.ownerKind = 'promise' AND s.ownerID = p.id)
                  AND NOT EXISTS (SELECT 1 FROM recordingCutQuotes c WHERE c.ownerKind = 'promise' AND c.ownerID = p.id)
                """
            let promiseArgs: StatementArguments = filterPromise.map { [$0.uuidString] } ?? []
            for row in try Row.fetchAll(db, sql: promiseSQL, arguments: promiseArgs) {
                let id: String = row["id"]
                let sourceCard: String? = (row["hasCreated"] as Bool) ? row["createdCardID"] : row["cardID"]
                guard let recID = try recordingFor(cardID: sourceCard) else { continue }
                if let filterRecording, recID != filterRecording { continue }
                result.append(Candidate(ownerKind: "promise", ownerID: id, recordingID: recID,
                                        quote: row["quote"], quoteAt: row["quoteAt"], quoteSpeaker: row["quoteSpeaker"]))
            }

            // 2. Unresolved proof and mention event quotes.
            let eventSQL = """
                SELECT e.id, e.cardID, e.quote, e.quoteAt, e.quoteSpeaker
                FROM promiseEvents e
                WHERE e.kind IN ('proof', 'mention') AND e.quote <> ''
                  \(filterPromise != nil ? "AND e.promiseID = ?" : "")
                  AND NOT EXISTS (SELECT 1 FROM promiseQuoteSources s WHERE s.ownerKind = 'event' AND s.ownerID = CAST(e.id AS TEXT))
                  AND NOT EXISTS (SELECT 1 FROM recordingCutQuotes c WHERE c.ownerKind = 'event' AND c.ownerID = CAST(e.id AS TEXT))
                """
            let eventArgs: StatementArguments = filterPromise.map { [$0.uuidString] } ?? []
            for row in try Row.fetchAll(db, sql: eventSQL, arguments: eventArgs) {
                let id = String(row["id"] as Int64)
                guard let recID = try recordingFor(cardID: row["cardID"]) else { continue }
                if let filterRecording, recID != filterRecording { continue }
                result.append(Candidate(ownerKind: "event", ownerID: id, recordingID: recID,
                                        quote: row["quote"], quoteAt: row["quoteAt"], quoteSpeaker: row["quoteSpeaker"]))
            }
            return result
        }

        guard !candidates.isEmpty else { return }

        struct PieceMatch: Sendable {
            let piece: UUID
            let expiresAt: Double
            let channel: Channel
            let originStartUS: Int64
            let wordCount: Int
            let atWord: Bool
        }
        enum Outcome: Sendable {
            case active(PromiseQuoteLocator.Resolved, atWord: Bool)
            case cut(PieceMatch)
            case unmatched
        }

        let recordings = Set(candidates.map(\.recordingID))
        let hiddenPieces: [UUID: [(id: UUID, expiresAt: Double)]] = try await writer.read { db in
            guard try db.tableExists("recordingPieces") else { return [:] }
            var result: [UUID: [(id: UUID, expiresAt: Double)]] = [:]
            for recording in recordings {
                result[recording] = try Row.fetchAll(db, sql: """
                    SELECT piece, expiresAt FROM recordingPieces WHERE recordingID = ? AND state = 'hidden' ORDER BY expiresAt, rowid
                    """, arguments: [recording.uuidString]).compactMap { row in
                    (row["piece"] as String?).flatMap(UUID.init(uuidString:)).map { ($0, row["expiresAt"] as Double) }
                }
            }
            return result
        }

        var timelines: [UUID: RecordingTimeline?] = [:]
        var pieceTimelines: [UUID: [(id: UUID, timeline: RecordingTimeline)]] = [:]
        var resolved: [(Candidate, Outcome)] = []
        for candidate in candidates {
            let recording = candidate.recordingID
            if timelines[recording] == nil {
                timelines[recording] = try? await store.recordingTimeline(recording, piece: nil, original: original)
                var loaded: [(id: UUID, timeline: RecordingTimeline)] = []
                for piece in hiddenPieces[recording] ?? [] {
                    if let timeline = try? await store.recordingTimeline(recording, piece: piece.id, original: false) {
                        loaded.append((piece.id, timeline))
                    }
                }
                pieceTimelines[recording] = loaded
            }
            guard let live = timelines[recording] ?? nil else { continue }
            // One source scale for the live part and the cut pieces: the quote's own occurrence wins
            // over a repeat elsewhere, and a quote across a trim boundary belongs to its first word.
            guard let found = PromiseQuoteLocator.resolveSource(quote: candidate.quote, quoteAt: candidate.quoteAt,
                                                                live: live, pieces: pieceTimelines[recording] ?? []) else {
                resolved.append((candidate, .unmatched))
                continue
            }
            let match = found.match
            if let pieceID = match.piece {
                guard let piece = hiddenPieces[recording]?.first(where: { $0.id == pieceID }) else { continue }
                resolved.append((candidate, .cut(PieceMatch(piece: pieceID, expiresAt: piece.expiresAt, channel: match.channel,
                                                            originStartUS: match.sourceStartUS, wordCount: match.wordCount,
                                                            atWord: found.atWord))))
            } else {
                let active = PromiseQuoteLocator.Resolved(channel: match.channel, startUS: match.startUS,
                                                          wordCount: match.wordCount, ambiguous: found.ambiguous)
                resolved.append((candidate, .active(active, atWord: found.atWord)))
            }
        }

        guard !resolved.isEmpty else { return }
        let entries = resolved
        let trackSync = isItemSyncTrackingEnabled
        let stampDate = syncClock()
        try await writer.write { db in
            // Moving text out of a promise is a card write; a card under an edit marker waits for the next pass.
            let editing = try Self.hasRecordingEdit(db)
            let activeAccount = try Self.activeItemSyncAccountForAutomaticWrites(trackSync: trackSync, in: db)
            var titles: [UUID: String] = [:]
            for (candidate, outcome) in entries {
                let promiseID: String?
                if candidate.ownerKind == "promise" {
                    promiseID = candidate.ownerID
                } else if candidate.ownerKind == "event", let eventID = Int64(candidate.ownerID) {
                    promiseID = try String.fetchOne(db, sql: "SELECT promiseID FROM promiseEvents WHERE id = ?", arguments: [eventID])
                } else {
                    promiseID = nil
                }
                let runBody: () throws -> Void = {
                    switch outcome {
                    case .active(let match, let atWord):
                        try db.execute(sql: """
                            INSERT OR IGNORE INTO promiseQuoteSources(ownerKind, ownerID, recordingID, channel, startUS, wordCount, ambiguous, atWord)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                            """, arguments: [candidate.ownerKind, candidate.ownerID, candidate.recordingID.uuidString,
                                             match.channel.rawValue, match.startUS, match.wordCount, match.ambiguous, atWord])
                        if trackSync && db.changesCount > 0 {
                            try Self.recordQuoteSourceSyncStamps(ownerKind: candidate.ownerKind, ownerID: candidate.ownerID, at: stampDate, in: db)
                        }
                    case .unmatched:
                        try db.execute(sql: """
                            INSERT OR IGNORE INTO promiseQuoteSources(ownerKind, ownerID, recordingID, channel, startUS, wordCount, ambiguous)
                            VALUES (?, ?, NULL, '', NULL, 0, 0)
                            """, arguments: [candidate.ownerKind, candidate.ownerID])
                        if trackSync && db.changesCount > 0 {
                            try Self.recordQuoteSourceSyncStamps(ownerKind: candidate.ownerKind, ownerID: candidate.ownerID, at: stampDate, in: db)
                        }
                    case .cut(let piece):
                        guard !editing else { return }
                        try Self.storeLegacyCutQuote(candidate.ownerKind, candidate.ownerID, recording: candidate.recordingID,
                                                     quote: candidate.quote, quoteAt: candidate.quoteAt,
                                                     quoteSpeaker: candidate.quoteSpeaker, piece: piece.piece,
                                                     expiresAt: piece.expiresAt, channel: piece.channel,
                                                     originStartUS: piece.originStartUS, wordCount: piece.wordCount,
                                                     atWord: piece.atWord, titles: &titles, trackSync: trackSync,
                                                     stampDate: stampDate, in: db)
                    }
                }
                if let promiseID {
                    try Self.withAutomaticSyncItemWritePreservingForeignAccount(
                        kind: ItemSyncKind.promise,
                        id: promiseID,
                        trackSync: trackSync,
                        activeAccount: activeAccount,
                        at: stampDate,
                        in: db
                    ) {
                        try runBody()
                    }
                } else {
                    try runBody()
                }
            }
        }
    }

    /// A quote whose words now live only in a still-cut piece: the cut row takes the text,
    /// the promise or event keeps none. Skipped when another pass already resolved the owner
    /// or its text changed meanwhile.
    private static func storeLegacyCutQuote(_ ownerKind: String, _ ownerID: String, recording: UUID, quote: String,
                                            quoteAt: Int?, quoteSpeaker: String, piece: UUID, expiresAt: Double,
                                            channel: Channel, originStartUS: Int64, wordCount: Int, atWord: Bool,
                                            titles: inout [UUID: String], trackSync: Bool, stampDate: Date,
                                            in db: Database) throws {
        let promiseID: String
        if ownerKind == "promise" {
            guard try String.fetchOne(db, sql: "SELECT quote FROM promises WHERE id = ?", arguments: [ownerID]) == quote else { return }
            promiseID = ownerID
        } else {
            guard let eventID = Int64(ownerID),
                  let row = try Row.fetchOne(db, sql: "SELECT promiseID, quote FROM promiseEvents WHERE id = ?", arguments: [eventID]),
                  (row["quote"] as String) == quote else { return }
            promiseID = row["promiseID"]
        }
        try db.execute(sql: """
            INSERT OR IGNORE INTO promiseQuoteSources(ownerKind, ownerID, recordingID, channel, startUS, wordCount, ambiguous, atWord)
            VALUES (?, ?, ?, ?, NULL, ?, 0, ?)
            """, arguments: [ownerKind, ownerID, recording.uuidString, channel.rawValue, wordCount, atWord])
        guard db.changesCount == 1 else { return }
        let title: String
        if let cached = titles[recording] { title = cached } else {
            title = try cardDisplayTitle(forRecording: recording, in: db)
            titles[recording] = title
        }
        try db.execute(sql: """
            INSERT INTO recordingCutQuotes
                (ownerKind, ownerID, promiseID, piece, recordingID, channel, originStartUS,
                 quote, quoteAt, atWord, quoteSpeaker, sourceTitle, state, restoreUntil, deletedAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'cut', ?, NULL)
            """, arguments: [ownerKind, ownerID, promiseID, piece.uuidString, recording.uuidString, channel.rawValue,
                             originStartUS, quote, quoteAt, atWord, quoteSpeaker, title, expiresAt])
        if ownerKind == "promise" {
            try db.execute(sql: "UPDATE promises SET quote = '', quoteAt = NULL, quoteSpeaker = '' WHERE id = ?", arguments: [ownerID])
            try db.execute(sql: "UPDATE promiseEvents SET quote = '', quoteAt = NULL, quoteSpeaker = '' WHERE promiseID = ? AND kind = 'created'",
                           arguments: [ownerID])
            if trackSync {
                try recordSyncItemFieldStamps(kind: ItemSyncKind.promise, id: ownerID, fields: ["quote", "quoteAt", "quoteSpeaker"], at: stampDate, in: db)
                try recordCreatedEventSyncStamps(promiseID: ownerID, fields: ["quote", "quoteAt", "quoteSpeaker"], at: stampDate, in: db)
            }
        } else if let eventID = Int64(ownerID) {
            try db.execute(sql: "UPDATE promiseEvents SET quote = '', quoteAt = NULL, quoteSpeaker = '' WHERE id = ?", arguments: [eventID])
            if trackSync {
                try recordEventRowSyncStamps(localEventID: eventID, fields: ["quote", "quoteAt", "quoteSpeaker"], at: stampDate, in: db)
            }
        }
        if trackSync {
            try recordQuoteSourceSyncStamps(ownerKind: ownerKind, ownerID: ownerID, at: stampDate, in: db)
            try ItemSyncStore.scrubPendingUploadForCutQuote(
                promiseID: promiseID,
                ownerKind: ownerKind,
                ownerID: ownerID,
                in: db
            )
        }
    }
}

// MARK: - Edit Transfer Plan & Pre-Commit Verification

extension AppDatabase {
    struct QuoteEditPlan: Sendable {
        struct ActiveUpdate: Sendable {
            let ownerKind: String
            let ownerID: String
            let promiseID: String
            let newRecordingID: UUID
            let newStartUS: Int64
            let newWordCount: Int
            let moveCardTo: UUID?
            let newQuoteAt: Int?
            /// A promise moved to another card keeps its created event on the part, which follows the joined text.
            var createdEventQuoteAt: Int? = nil
            var createdEventSeparate = false
        }

        struct CutInsert: Sendable {
            let ownerKind: String
            let ownerID: String
            let promiseID: String
            let pieceID: UUID
            let recordingID: UUID
            let channel: String
            let originStartUS: Int64
            let wordCount: Int
            let quote: String
            let quoteAt: Int?
            let atWord: Bool
            let quoteSpeaker: String
            let restoreUntil: Double
        }

        struct RestoreUpdate: Sendable {
            let ownerKind: String
            let ownerID: String
            let promiseID: String
            let recordingID: UUID
            let channel: String
            let newStartUS: Int64
            let newWordCount: Int
            let quote: String
            let newQuoteAt: Int?
            let quoteSpeaker: String
        }

        let activeUpdates: [ActiveUpdate]
        let cutInserts: [CutInsert]
        let restoreUpdates: [RestoreUpdate]
        let movedPiecesToSecond: [UUID]
        let secondRecordingID: UUID?
        /// Undo split: the second part whose remaining quote rows join `mergedIntoRecordingID`.
        var mergedRecordingID: UUID? = nil
        var mergedIntoRecordingID: UUID? = nil
    }

    struct ActiveQuoteRow: Sendable {
        let recordingID: String
        let ownerKind: String
        let ownerID: String
        let promiseID: String
        let cardID: String?
        let quote: String
        let quoteAt: Int?
        let quoteSpeaker: String
        let channel: Channel
        let startUS: Int64
        let wordCount: Int
        let ambiguous: Bool
        /// `quoteAt` follows the first word rather than the line heading (stored at resolve time).
        let atWord: Bool
        /// The card of a promise's created event, which stays put when the promise moves to another card.
        var createdCardID: String? = nil
    }

    struct CutQuoteRow: Sendable {
        let ownerKind: String
        let ownerID: String
        let promiseID: String
        let channel: Channel
        let originStartUS: Int64
        let wordCount: Int
        let quote: String
        let quoteAt: Int?
        let atWord: Bool
        let quoteSpeaker: String
    }

    /// Computes and verifies all promise/proof/mention quote transfers for `edit` against the engine timelines.
    /// Throws a non-retryable error if any quote cannot be transferred into the target scale,
    /// causing `MeetingRecording.completeRecordingEdit` to roll back the engine cleanly.
    func prepareQuoteEditPlan(for edit: PendingSplit, pieces: [CutPiece], in store: MeetingStore) async throws -> QuoteEditPlan {
        let source = edit.source
        let sourceKey = source.uuidString
        let sourceCardKey = RecordingNote.id(source).uuidString

        // Undo split moves quotes of both parts onto the joined first part.
        let recordings = [sourceKey] + (edit.kind == .merge ? [edit.meetingID.uuidString] : [])
        let marks = databaseQuestionMarks(count: recordings.count)
        let (activeRows, restoreRows) = try await writer.read { db -> ([ActiveQuoteRow], [CutQuoteRow]) in
            var active: [ActiveQuoteRow] = []
            // Active promise quotes sourced from `source`
            for row in try Row.fetchAll(db, sql: """
                SELECT s.recordingID, s.ownerID, s.channel, s.startUS, s.wordCount, s.ambiguous, s.atWord,
                       p.cardID, p.quote, p.quoteAt, p.quoteSpeaker,
                       (SELECT cardID FROM promiseEvents WHERE promiseID = p.id AND kind = 'created' LIMIT 1) AS createdCardID
                FROM promiseQuoteSources s
                JOIN promises p ON p.id = s.ownerID
                WHERE s.ownerKind = 'promise' AND s.recordingID IN (\(marks)) AND s.startUS IS NOT NULL
                  AND p.quote <> ''
                  AND NOT EXISTS (SELECT 1 FROM recordingCutQuotes c WHERE c.ownerKind = 'promise' AND c.ownerID = s.ownerID)
                """, arguments: StatementArguments(recordings)) {
                guard let channel = Channel(rawValue: row["channel"] as String) else { continue }
                active.append(ActiveQuoteRow(
                    recordingID: row["recordingID"], ownerKind: "promise", ownerID: row["ownerID"], promiseID: row["ownerID"],
                    cardID: row["cardID"], quote: row["quote"], quoteAt: row["quoteAt"],
                    quoteSpeaker: row["quoteSpeaker"], channel: channel, startUS: row["startUS"],
                    wordCount: row["wordCount"], ambiguous: row["ambiguous"], atWord: row["atWord"],
                    createdCardID: row["createdCardID"]
                ))
            }
            // Active event quotes (proof / mention) sourced from `source`
            for row in try Row.fetchAll(db, sql: """
                SELECT s.recordingID, s.ownerID, s.channel, s.startUS, s.wordCount, s.ambiguous, s.atWord,
                       e.promiseID, e.cardID, e.quote, e.quoteAt, e.quoteSpeaker
                FROM promiseQuoteSources s
                JOIN promiseEvents e ON CAST(e.id AS TEXT) = s.ownerID
                WHERE s.ownerKind = 'event' AND s.recordingID IN (\(marks)) AND s.startUS IS NOT NULL
                  AND e.quote <> ''
                  AND NOT EXISTS (SELECT 1 FROM recordingCutQuotes c WHERE c.ownerKind = 'event' AND c.ownerID = s.ownerID)
                """, arguments: StatementArguments(recordings)) {
                guard let channel = Channel(rawValue: row["channel"] as String) else { continue }
                active.append(ActiveQuoteRow(
                    recordingID: row["recordingID"], ownerKind: "event", ownerID: row["ownerID"], promiseID: row["promiseID"],
                    cardID: row["cardID"], quote: row["quote"], quoteAt: row["quoteAt"],
                    quoteSpeaker: row["quoteSpeaker"], channel: channel, startUS: row["startUS"],
                    wordCount: row["wordCount"], ambiguous: row["ambiguous"], atWord: row["atWord"]
                ))
            }

            var restoring: [CutQuoteRow] = []
            if edit.kind == .restore {
                for row in try Row.fetchAll(db, sql: """
                    SELECT c.ownerKind, c.ownerID, c.promiseID, c.channel, c.originStartUS,
                           c.quote, c.quoteAt, c.atWord, c.quoteSpeaker,
                           COALESCE(s.wordCount, 0) AS wordCount
                    FROM recordingCutQuotes c
                    LEFT JOIN promiseQuoteSources s ON s.ownerKind = c.ownerKind AND s.ownerID = c.ownerID
                    WHERE c.piece = ? AND c.recordingID = ? AND c.state = 'cut'
                    """, arguments: [edit.meetingID.uuidString, sourceKey]) {
                    guard let channel = Channel(rawValue: row["channel"] as String) else {
                        throw CardReadError.invalid(MeetingRecording.rejectedEdit)
                    }
                    restoring.append(CutQuoteRow(
                        ownerKind: row["ownerKind"], ownerID: row["ownerID"], promiseID: row["promiseID"],
                        channel: channel, originStartUS: row["originStartUS"], wordCount: row["wordCount"],
                        quote: row["quote"], quoteAt: row["quoteAt"], atWord: row["atWord"],
                        quoteSpeaker: row["quoteSpeaker"]
                    ))
                }
            }
            return (active, restoring)
        }

        let movedPieces = edit.kind == .split ? pieces.map(\.id) : []
        let merged = edit.kind == .merge ? edit.meetingID : nil
        guard !activeRows.isEmpty || !restoreRows.isEmpty else {
            return QuoteEditPlan(activeUpdates: [], cutInserts: [], restoreUpdates: [],
                                 movedPiecesToSecond: movedPieces,
                                 secondRecordingID: edit.kind == .split ? edit.meetingID : nil, mergedRecordingID: merged,
                                 mergedIntoRecordingID: merged.map { _ in source })
        }

        guard let preTimeline = try await store.recordingTimeline(source, piece: nil, original: true),
              let postSourceTimeline = try await store.recordingTimeline(source, piece: nil, original: false) else {
            throw CardReadError.invalid(MeetingRecording.rejectedEdit)
        }

        var activeUpdates: [QuoteEditPlan.ActiveUpdate] = []
        var cutInserts: [QuoteEditPlan.CutInsert] = []
        var restoreUpdates: [QuoteEditPlan.RestoreUpdate] = []

        switch edit.kind {
        case .split:
            let second = edit.meetingID
            guard let postSecondTimeline = try await store.recordingTimeline(second, piece: nil, original: false) else {
                throw CardReadError.invalid(MeetingRecording.rejectedEdit)
            }
            let secondCard = RecordingNote.id(second)
            for row in activeRows {
                guard let originUS = preTimeline.localToSource(row.startUS) else {
                    throw CardReadError.invalid(MeetingRecording.rejectedEdit)
                }
                if let newStart = postSourceTimeline.sourceToLocal(originUS) {
                    guard let verifiedCount = PromiseQuoteLocator.verifyWords(
                        quote: row.quote, expectedWordCount: row.wordCount, channel: row.channel,
                        startUS: newStart, in: postSourceTimeline, continuation: postSecondTimeline
                    ) else {
                        throw CardReadError.invalid(MeetingRecording.rejectedEdit)
                    }
                    let newAt = row.cardID == sourceCardKey
                        ? PromiseQuoteLocator.shiftedQuoteAt(oldQuoteAt: row.quoteAt, tracksWord: row.atWord, newStartUS: newStart,
                                                             newTimeline: postSourceTimeline, channel: row.channel)
                        : row.quoteAt
                    activeUpdates.append(.init(ownerKind: row.ownerKind, ownerID: row.ownerID, promiseID: row.promiseID,
                                               newRecordingID: source, newStartUS: newStart, newWordCount: verifiedCount,
                                               moveCardTo: nil, newQuoteAt: newAt))
                } else if let newStart = postSecondTimeline.sourceToLocal(originUS) {
                    guard let verifiedCount = PromiseQuoteLocator.verifyWords(
                        quote: row.quote, expectedWordCount: row.wordCount, channel: row.channel,
                        startUS: newStart, in: postSecondTimeline, continuation: nil
                    ) else {
                        throw CardReadError.invalid(MeetingRecording.rejectedEdit)
                    }
                    // Unambiguous quote on the split recording moves its card to Part 2;
                    // ambiguous quotes and quotes whose card is another meeting stay on their card.
                    let moveCard: UUID? = (!row.ambiguous && row.cardID == sourceCardKey) ? secondCard : nil
                    let newAt = moveCard != nil
                        ? PromiseQuoteLocator.shiftedQuoteAt(oldQuoteAt: row.quoteAt, tracksWord: row.atWord, newStartUS: newStart,
                                                             newTimeline: postSecondTimeline, channel: row.channel)
                        : row.quoteAt
                    activeUpdates.append(.init(ownerKind: row.ownerKind, ownerID: row.ownerID, promiseID: row.promiseID,
                                               newRecordingID: second, newStartUS: newStart, newWordCount: verifiedCount,
                                               moveCardTo: moveCard, newQuoteAt: newAt))
                } else {
                    throw CardReadError.invalid(MeetingRecording.rejectedEdit)
                }
            }

        case .before, .after:
            let pieceID = edit.meetingID
            guard let piece = pieces.first(where: { $0.id == pieceID }),
                  let pieceTimeline = try await store.recordingTimeline(source, piece: pieceID, original: false) else {
                throw CardReadError.invalid(MeetingRecording.rejectedEdit)
            }
            for row in activeRows {
                guard let originUS = preTimeline.localToSource(row.startUS) else {
                    throw CardReadError.invalid(MeetingRecording.rejectedEdit)
                }
                if let newStart = postSourceTimeline.sourceToLocal(originUS) {
                    let continuation: RecordingTimeline? = edit.kind == .after ? pieceTimeline : nil
                    guard let verifiedCount = PromiseQuoteLocator.verifyWords(
                        quote: row.quote, expectedWordCount: row.wordCount, channel: row.channel,
                        startUS: newStart, in: postSourceTimeline, continuation: continuation
                    ) else {
                        throw CardReadError.invalid(MeetingRecording.rejectedEdit)
                    }
                    let newAt = PromiseQuoteLocator.shiftedQuoteAt(oldQuoteAt: row.quoteAt, tracksWord: row.atWord, newStartUS: newStart,
                                                                   newTimeline: postSourceTimeline, channel: row.channel)
                    activeUpdates.append(.init(ownerKind: row.ownerKind, ownerID: row.ownerID, promiseID: row.promiseID,
                                               newRecordingID: source, newStartUS: newStart, newWordCount: verifiedCount,
                                               moveCardTo: nil, newQuoteAt: newAt))
                } else if let pieceStart = pieceTimeline.sourceToLocal(originUS) {
                    let continuation: RecordingTimeline? = edit.kind == .before ? postSourceTimeline : nil
                    guard let verifiedCount = PromiseQuoteLocator.verifyWords(
                        quote: row.quote, expectedWordCount: row.wordCount, channel: row.channel,
                        startUS: pieceStart, in: pieceTimeline, continuation: continuation
                    ) else {
                        throw CardReadError.invalid(MeetingRecording.rejectedEdit)
                    }
                    let atWord = row.atWord
                    cutInserts.append(.init(
                        ownerKind: row.ownerKind, ownerID: row.ownerID, promiseID: row.promiseID,
                        pieceID: pieceID, recordingID: source, channel: row.channel.rawValue,
                        originStartUS: originUS, wordCount: verifiedCount, quote: row.quote,
                        quoteAt: row.quoteAt, atWord: atWord, quoteSpeaker: row.quoteSpeaker,
                        restoreUntil: piece.expiresAt.timeIntervalSince1970
                    ))
                } else {
                    throw CardReadError.invalid(MeetingRecording.rejectedEdit)
                }
            }

        case .restore:
            for row in activeRows {
                guard let originUS = preTimeline.localToSource(row.startUS),
                      let newStart = postSourceTimeline.sourceToLocal(originUS) else {
                    throw CardReadError.invalid(MeetingRecording.rejectedEdit)
                }
                let fullCount = PromiseQuoteLocator.normalizedWords(row.quote).count
                let verifiedCount = PromiseQuoteLocator.verifyWords(
                    quote: row.quote, expectedWordCount: fullCount, channel: row.channel,
                    startUS: newStart, in: postSourceTimeline
                ) ?? PromiseQuoteLocator.verifyWords(
                    quote: row.quote, expectedWordCount: row.wordCount, channel: row.channel,
                    startUS: newStart, in: postSourceTimeline
                )
                guard let verifiedCount else {
                    throw CardReadError.invalid(MeetingRecording.rejectedEdit)
                }
                let newAt = PromiseQuoteLocator.shiftedQuoteAt(oldQuoteAt: row.quoteAt, tracksWord: row.atWord, newStartUS: newStart,
                                                               newTimeline: postSourceTimeline, channel: row.channel)
                activeUpdates.append(.init(ownerKind: row.ownerKind, ownerID: row.ownerID, promiseID: row.promiseID,
                                           newRecordingID: source, newStartUS: newStart, newWordCount: verifiedCount,
                                           moveCardTo: nil, newQuoteAt: newAt))
            }
            for row in restoreRows {
                guard let newStart = postSourceTimeline.sourceToLocal(row.originStartUS) else {
                    throw CardReadError.invalid(MeetingRecording.rejectedEdit)
                }
                let fullCount = PromiseQuoteLocator.normalizedWords(row.quote).count
                let fallbackCount = row.wordCount > 0 ? row.wordCount : fullCount
                let verifiedCount = PromiseQuoteLocator.verifyWords(
                    quote: row.quote, expectedWordCount: fullCount, channel: row.channel,
                    startUS: newStart, in: postSourceTimeline
                ) ?? PromiseQuoteLocator.verifyWords(
                    quote: row.quote, expectedWordCount: fallbackCount, channel: row.channel,
                    startUS: newStart, in: postSourceTimeline
                )
                guard let verifiedCount else {
                    throw CardReadError.invalid(MeetingRecording.rejectedEdit)
                }
                let newAt = PromiseQuoteLocator.shiftedQuoteAt(oldQuoteAt: row.quoteAt, tracksWord: row.atWord,
                                                               newStartUS: newStart, newTimeline: postSourceTimeline,
                                                               channel: row.channel)
                restoreUpdates.append(.init(
                    ownerKind: row.ownerKind, ownerID: row.ownerID, promiseID: row.promiseID,
                    recordingID: source, channel: row.channel.rawValue, newStartUS: newStart,
                    newWordCount: verifiedCount, quote: row.quote, newQuoteAt: newAt,
                    quoteSpeaker: row.quoteSpeaker
                ))
            }

        case .merge:
            // The engine keeps the second part's rows until cleanup, so its own timeline still maps
            // its quotes to the shared source clock; the joined first part maps them back.
            let second = edit.meetingID, secondCardKey = RecordingNote.id(second).uuidString
            guard let preSecondTimeline = try await store.recordingTimeline(second, piece: nil, original: false) else {
                throw CardReadError.invalid(MeetingRecording.rejectedEdit)
            }
            for row in activeRows {
                let before = row.recordingID == second.uuidString ? preSecondTimeline : preTimeline
                guard let originUS = before.localToSource(row.startUS),
                      let newStart = postSourceTimeline.sourceToLocal(originUS) else {
                    throw CardReadError.invalid(MeetingRecording.rejectedEdit)
                }
                let fullCount = PromiseQuoteLocator.normalizedWords(row.quote).count
                let verifiedCount = PromiseQuoteLocator.verifyWords(
                    quote: row.quote, expectedWordCount: fullCount, channel: row.channel,
                    startUS: newStart, in: postSourceTimeline
                ) ?? PromiseQuoteLocator.verifyWords(
                    quote: row.quote, expectedWordCount: row.wordCount, channel: row.channel,
                    startUS: newStart, in: postSourceTimeline
                )
                guard let verifiedCount else {
                    throw CardReadError.invalid(MeetingRecording.rejectedEdit)
                }
                // Promises and events of the second card move with the card; their positions follow the joined text.
                // A promise moved to another card keeps its time there, while its created event stays on a part.
                let shifted = PromiseQuoteLocator.shiftedQuoteAt(oldQuoteAt: row.quoteAt, tracksWord: row.atWord,
                                                                 newStartUS: newStart, newTimeline: postSourceTimeline,
                                                                 channel: row.channel)
                func quoteAt(on card: String?) -> Int? {
                    card == sourceCardKey || card == secondCardKey ? shifted : row.quoteAt
                }
                activeUpdates.append(.init(ownerKind: row.ownerKind, ownerID: row.ownerID, promiseID: row.promiseID,
                                           newRecordingID: source, newStartUS: newStart, newWordCount: verifiedCount,
                                           moveCardTo: row.cardID == secondCardKey ? RecordingNote.id(source) : nil,
                                           newQuoteAt: quoteAt(on: row.cardID),
                                           createdEventQuoteAt: quoteAt(on: row.createdCardID ?? row.cardID),
                                           createdEventSeparate: row.ownerKind == "promise"))
            }

        case .expire:
            break
        }

        return QuoteEditPlan(activeUpdates: activeUpdates, cutInserts: cutInserts, restoreUpdates: restoreUpdates,
                             movedPiecesToSecond: movedPieces,
                             secondRecordingID: edit.kind == .split ? edit.meetingID : nil, mergedRecordingID: merged,
                                 mergedIntoRecordingID: merged.map { _ in source })
    }

    static func cardDisplayTitle(forRecording recordingID: UUID, in db: Database) throws -> String {
        let cardID = RecordingNote.id(recordingID)
        if let card = try? MeetingCardResolver.resolve(cardID, in: db) {
            return card.title
        }
        return try String.fetchOne(db, sql: """
            SELECT COALESCE(NULLIF(t.title, ''), n.title)
            FROM notes n LEFT JOIN noteTitles t ON t.id = n.id
            WHERE n.id = ?
            """, arguments: [cardID.uuidString]) ?? ""
    }

    static func applyQuoteEditPlan(
        _ plan: QuoteEditPlan,
        at stampDate: Date = Date(),
        trackSync knownTrackSync: Bool? = nil,
        in db: Database
    ) throws {
        let trackSync = try knownTrackSync ?? hasSyncItemsTriggers(in: db)
        let activeAccount = try activeItemSyncAccountForAutomaticWrites(trackSync: trackSync, in: db)

        // 1. Update active quotes (shifts, part transfers, wordCount updates).
        for update in plan.activeUpdates {
            try withAutomaticSyncItemWritePreservingForeignAccount(
                kind: ItemSyncKind.promise,
                id: update.promiseID,
                trackSync: trackSync,
                activeAccount: activeAccount,
                at: stampDate,
                in: db
            ) {
                try db.execute(sql: """
                    UPDATE promiseQuoteSources SET recordingID = ?, startUS = ?, wordCount = ?
                    WHERE ownerKind = ? AND ownerID = ?
                    """, arguments: [update.newRecordingID.uuidString, update.newStartUS, update.newWordCount,
                                     update.ownerKind, update.ownerID])
                if trackSync {
                    try recordQuoteSourceSyncStamps(ownerKind: update.ownerKind, ownerID: update.ownerID, at: stampDate, in: db)
                }
                if update.ownerKind == "promise" {
                    let createdAt = update.createdEventSeparate ? update.createdEventQuoteAt : update.newQuoteAt
                    if let targetCard = update.moveCardTo {
                        try db.execute(sql: "UPDATE promises SET cardID = ?, quoteAt = ? WHERE id = ?",
                                       arguments: [targetCard.uuidString, update.newQuoteAt, update.ownerID])
                        try db.execute(sql: "UPDATE promiseEvents SET cardID = ?, quoteAt = ? WHERE promiseID = ? AND kind = 'created'",
                                       arguments: [targetCard.uuidString, createdAt, update.ownerID])
                        if trackSync {
                            try recordSyncItemFieldStamps(kind: ItemSyncKind.promise, id: update.ownerID, fields: ["cardID", "quoteAt"], at: stampDate, in: db)
                            try recordCreatedEventSyncStamps(promiseID: update.ownerID, fields: ["cardID", "quoteAt"], at: stampDate, in: db)
                        }
                    } else {
                        try db.execute(sql: "UPDATE promises SET quoteAt = ? WHERE id = ?",
                                       arguments: [update.newQuoteAt, update.ownerID])
                        try db.execute(sql: "UPDATE promiseEvents SET quoteAt = ? WHERE promiseID = ? AND kind = 'created'",
                                       arguments: [createdAt, update.ownerID])
                        if trackSync {
                            try recordSyncItemFieldStamps(kind: ItemSyncKind.promise, id: update.ownerID, fields: ["quoteAt"], at: stampDate, in: db)
                            try recordCreatedEventSyncStamps(promiseID: update.ownerID, fields: ["quoteAt"], at: stampDate, in: db)
                        }
                    }
                } else if let eventID = Int64(update.ownerID) {
                    if let targetCard = update.moveCardTo {
                        try db.execute(sql: "UPDATE promiseEvents SET cardID = ?, quoteAt = ? WHERE id = ?",
                                       arguments: [targetCard.uuidString, update.newQuoteAt, eventID])
                        if trackSync {
                            try recordEventRowSyncStamps(localEventID: eventID, fields: ["cardID", "quoteAt"], at: stampDate, in: db)
                        }
                    } else {
                        try db.execute(sql: "UPDATE promiseEvents SET quoteAt = ? WHERE id = ?",
                                       arguments: [update.newQuoteAt, eventID])
                        if trackSync {
                            try recordEventRowSyncStamps(localEventID: eventID, fields: ["quoteAt"], at: stampDate, in: db)
                        }
                    }
                }
            }
        }

        // 2. Move quotes cut into the new piece out of promises/promiseEvents into recordingCutQuotes.
        if !plan.cutInserts.isEmpty {
            var titleCache: [UUID: String] = [:]
            for cut in plan.cutInserts {
                let title: String
                if let cached = titleCache[cut.recordingID] { title = cached }
                else {
                    let resolved = try cardDisplayTitle(forRecording: cut.recordingID, in: db)
                    titleCache[cut.recordingID] = resolved
                    title = resolved
                }
                try withAutomaticSyncItemWritePreservingForeignAccount(
                    kind: ItemSyncKind.promise,
                    id: cut.promiseID,
                    trackSync: trackSync,
                    activeAccount: activeAccount,
                    at: stampDate,
                    in: db
                ) {
                    try db.execute(sql: """
                        INSERT OR REPLACE INTO recordingCutQuotes
                            (ownerKind, ownerID, promiseID, piece, recordingID, channel, originStartUS,
                             quote, quoteAt, atWord, quoteSpeaker, sourceTitle, state, restoreUntil, deletedAt)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'cut', ?, NULL)
                        """, arguments: [
                            cut.ownerKind, cut.ownerID, cut.promiseID, cut.pieceID.uuidString, cut.recordingID.uuidString,
                            cut.channel, cut.originStartUS, cut.quote, cut.quoteAt, cut.atWord, cut.quoteSpeaker, title, cut.restoreUntil
                        ])
                    try db.execute(sql: """
                        UPDATE promiseQuoteSources SET startUS = NULL, wordCount = ? WHERE ownerKind = ? AND ownerID = ?
                        """, arguments: [cut.wordCount, cut.ownerKind, cut.ownerID])
                    if trackSync {
                        try recordQuoteSourceSyncStamps(ownerKind: cut.ownerKind, ownerID: cut.ownerID, at: stampDate, in: db)
                        try ItemSyncStore.scrubPendingUploadForCutQuote(
                            promiseID: cut.promiseID,
                            ownerKind: cut.ownerKind,
                            ownerID: cut.ownerID,
                            in: db
                        )
                    }
                    if cut.ownerKind == "promise" {
                        try db.execute(sql: "UPDATE promises SET quote = '', quoteAt = NULL, quoteSpeaker = '' WHERE id = ?",
                                       arguments: [cut.ownerID])
                        try db.execute(sql: "UPDATE promiseEvents SET quote = '', quoteAt = NULL, quoteSpeaker = '' WHERE promiseID = ? AND kind = 'created'",
                                       arguments: [cut.ownerID])
                        if trackSync {
                            try recordSyncItemFieldStamps(kind: ItemSyncKind.promise, id: cut.ownerID, fields: ["quote", "quoteAt", "quoteSpeaker"], at: stampDate, in: db)
                            try recordCreatedEventSyncStamps(promiseID: cut.ownerID, fields: ["quote", "quoteAt", "quoteSpeaker"], at: stampDate, in: db)
                        }
                    } else if let eventID = Int64(cut.ownerID) {
                        try db.execute(sql: "UPDATE promiseEvents SET quote = '', quoteAt = NULL, quoteSpeaker = '' WHERE id = ?",
                                       arguments: [eventID])
                        if trackSync {
                            try recordEventRowSyncStamps(localEventID: eventID, fields: ["quote", "quoteAt", "quoteSpeaker"], at: stampDate, in: db)
                        }
                    }
                }
            }
        }

        // 3. Restore cut quotes back into promises/promiseEvents.
        for restore in plan.restoreUpdates {
            try withAutomaticSyncItemWritePreservingForeignAccount(
                kind: ItemSyncKind.promise,
                id: restore.promiseID,
                trackSync: trackSync,
                activeAccount: activeAccount,
                at: stampDate,
                in: db
            ) {
                if restore.ownerKind == "promise" {
                    try db.execute(sql: "UPDATE promises SET quote = ?, quoteAt = ?, quoteSpeaker = ? WHERE id = ?",
                                   arguments: [restore.quote, restore.newQuoteAt, restore.quoteSpeaker, restore.ownerID])
                    try db.execute(sql: "UPDATE promiseEvents SET quote = ?, quoteAt = ?, quoteSpeaker = ? WHERE promiseID = ? AND kind = 'created'",
                                   arguments: [restore.quote, restore.newQuoteAt, restore.quoteSpeaker, restore.ownerID])
                    if trackSync {
                        try recordSyncItemFieldStamps(kind: ItemSyncKind.promise, id: restore.ownerID, fields: ["quote", "quoteAt", "quoteSpeaker"], at: stampDate, in: db)
                        try recordCreatedEventSyncStamps(promiseID: restore.ownerID, fields: ["quote", "quoteAt", "quoteSpeaker"], at: stampDate, in: db)
                    }
                } else if let eventID = Int64(restore.ownerID) {
                    try db.execute(sql: "UPDATE promiseEvents SET quote = ?, quoteAt = ?, quoteSpeaker = ? WHERE id = ?",
                                   arguments: [restore.quote, restore.newQuoteAt, restore.quoteSpeaker, eventID])
                    if trackSync {
                        try recordEventRowSyncStamps(localEventID: eventID, fields: ["quote", "quoteAt", "quoteSpeaker"], at: stampDate, in: db)
                    }
                }
                try db.execute(sql: """
                    UPDATE promiseQuoteSources SET recordingID = ?, channel = ?, startUS = ?, wordCount = ?
                    WHERE ownerKind = ? AND ownerID = ?
                    """, arguments: [restore.recordingID.uuidString, restore.channel, restore.newStartUS,
                                     restore.newWordCount, restore.ownerKind, restore.ownerID])
                if trackSync {
                    try recordQuoteSourceSyncStamps(ownerKind: restore.ownerKind, ownerID: restore.ownerID, at: stampDate, in: db)
                }
                try db.execute(sql: "DELETE FROM recordingCutQuotes WHERE ownerKind = ? AND ownerID = ?",
                               arguments: [restore.ownerKind, restore.ownerID])
            }
        }

        // 4. Undo split: cut quotes of the second part's pieces and its unresolved quotes join the first part.
        if let merged = plan.mergedRecordingID, let into = plan.mergedIntoRecordingID {
            let title = try cardDisplayTitle(forRecording: into, in: db)
            try db.execute(sql: """
                UPDATE recordingCutQuotes SET recordingID = ?, sourceTitle = COALESCE(NULLIF(?, ''), sourceTitle)
                WHERE recordingID = ? AND state = 'cut'
                """, arguments: [into.uuidString, title, merged.uuidString])
            if !trackSync {
                try db.execute(sql: "UPDATE promiseQuoteSources SET recordingID = ? WHERE recordingID = ?",
                               arguments: [into.uuidString, merged.uuidString])
            } else {
                let affected = try Row.fetchAll(db, sql: "SELECT ownerKind, ownerID FROM promiseQuoteSources WHERE recordingID = ?", arguments: [merged.uuidString])
                for row in affected {
                    let ownerKind: String = row["ownerKind"]
                    let ownerID: String = row["ownerID"]
                    let promiseID: String? = ownerKind == "promise"
                        ? ownerID
                        : Int64(ownerID).flatMap { try? String.fetchOne(db, sql: "SELECT promiseID FROM promiseEvents WHERE id = ?", arguments: [$0]) }
                    let moveSource: () throws -> Void = {
                        try db.execute(sql: "UPDATE promiseQuoteSources SET recordingID = ? WHERE ownerKind = ? AND ownerID = ?",
                                       arguments: [into.uuidString, ownerKind, ownerID])
                        try recordQuoteSourceSyncStamps(ownerKind: ownerKind, ownerID: ownerID, at: stampDate, in: db)
                    }
                    if let promiseID {
                        try withAutomaticSyncItemWritePreservingForeignAccount(
                            kind: ItemSyncKind.promise,
                            id: promiseID,
                            trackSync: true,
                            activeAccount: activeAccount,
                            at: stampDate,
                            in: db
                        ) {
                            try moveSource()
                        }
                    } else {
                        try moveSource()
                    }
                }
            }
        }
        // 5. Keep cut quotes aligned with cut pieces that moved to Part 2 on split.
        if let second = plan.secondRecordingID, !plan.movedPiecesToSecond.isEmpty {
            let secondKey = second.uuidString
            let secondTitle = try cardDisplayTitle(forRecording: second, in: db)
            for piece in plan.movedPiecesToSecond {
                let pieceKey = piece.uuidString
                try db.execute(sql: """
                    UPDATE recordingCutQuotes SET recordingID = ?, sourceTitle = COALESCE(NULLIF(?, ''), sourceTitle)
                    WHERE piece = ? AND state = 'cut'
                    """, arguments: [secondKey, secondTitle, pieceKey])
                if !trackSync {
                    try db.execute(sql: """
                        UPDATE promiseQuoteSources SET recordingID = ?
                        WHERE (ownerKind, ownerID) IN (
                            SELECT ownerKind, ownerID FROM recordingCutQuotes WHERE piece = ? AND state = 'cut'
                        )
                        """, arguments: [secondKey, pieceKey])
                } else {
                    let affected = try Row.fetchAll(db, sql: """
                        SELECT ownerKind, ownerID FROM promiseQuoteSources
                        WHERE (ownerKind, ownerID) IN (
                            SELECT ownerKind, ownerID FROM recordingCutQuotes WHERE piece = ? AND state = 'cut'
                        )
                        """, arguments: [pieceKey])
                    for row in affected {
                        let ownerKind: String = row["ownerKind"]
                        let ownerID: String = row["ownerID"]
                        let promiseID: String? = ownerKind == "promise"
                            ? ownerID
                            : Int64(ownerID).flatMap { try? String.fetchOne(db, sql: "SELECT promiseID FROM promiseEvents WHERE id = ?", arguments: [$0]) }
                        let moveSource: () throws -> Void = {
                            try db.execute(sql: "UPDATE promiseQuoteSources SET recordingID = ? WHERE ownerKind = ? AND ownerID = ?",
                                           arguments: [secondKey, ownerKind, ownerID])
                            try recordQuoteSourceSyncStamps(ownerKind: ownerKind, ownerID: ownerID, at: stampDate, in: db)
                        }
                        if let promiseID {
                            try withAutomaticSyncItemWritePreservingForeignAccount(
                                kind: ItemSyncKind.promise,
                                id: promiseID,
                                trackSync: true,
                                activeAccount: activeAccount,
                                at: stampDate,
                                in: db
                            ) {
                                try moveSource()
                            }
                        } else {
                            try moveSource()
                        }
                    }
                }
            }
        }
    }

    /// Marks stored cut quotes of an erased piece or deleted recording as permanently deleted,
    /// wiping all quote text immediately while preserving the source meeting title and deletion date.
    static func eraseCutQuotes(
        _ recording: String,
        piece: String,
        at date: Date,
        trackSync knownTrackSync: Bool? = nil,
        in db: Database
    ) throws {
        guard try db.tableExists("recordingCutQuotes") else { return }
        let stamp = timestamp(date)
        let liveTitle = (UUID(uuidString: recording).flatMap { try? cardDisplayTitle(forRecording: $0, in: db) }) ?? ""
        let erasingRows: [Row]
        if piece.isEmpty {
            erasingRows = try Row.fetchAll(db, sql: """
                SELECT ownerKind, ownerID, promiseID FROM recordingCutQuotes
                WHERE recordingID = ? AND state = 'cut'
                """, arguments: [recording])
            try db.execute(sql: """
                UPDATE recordingCutQuotes
                SET quote = '', quoteAt = NULL, quoteSpeaker = '', state = 'deleted',
                    restoreUntil = NULL, deletedAt = ?, sourceTitle = COALESCE(NULLIF(?, ''), sourceTitle)
                WHERE recordingID = ? AND state = 'cut'
                """, arguments: [stamp, liveTitle, recording])
            if try db.tableExists("promiseQuoteSources") {
                let trackSync = try knownTrackSync ?? hasSyncItemsTriggers(in: db)
                if !trackSync {
                    // Unresolved, not removed: a later pass must not bind the quote to another recording.
                    try db.execute(sql: """
                        UPDATE promiseQuoteSources SET recordingID = NULL, channel = '', startUS = NULL, wordCount = 0, ambiguous = 0
                        WHERE recordingID = ?
                        """, arguments: [recording])
                } else {
                    let activeAccount = try activeItemSyncAccountForAutomaticWrites(trackSync: true, in: db)
                    let affected = try Row.fetchAll(db, sql: "SELECT ownerKind, ownerID FROM promiseQuoteSources WHERE recordingID = ?", arguments: [recording])
                    for row in affected {
                        let ownerKind: String = row["ownerKind"]
                        let ownerID: String = row["ownerID"]
                        let promiseID: String? = ownerKind == "promise"
                            ? ownerID
                            : Int64(ownerID).flatMap { try? String.fetchOne(db, sql: "SELECT promiseID FROM promiseEvents WHERE id = ?", arguments: [$0]) }
                        let clearSource: () throws -> Void = {
                            try db.execute(sql: """
                                UPDATE promiseQuoteSources SET recordingID = NULL, channel = '', startUS = NULL, wordCount = 0, ambiguous = 0
                                WHERE ownerKind = ? AND ownerID = ?
                                """, arguments: [ownerKind, ownerID])
                            try recordQuoteSourceSyncStamps(ownerKind: ownerKind, ownerID: ownerID, at: date, in: db)
                        }
                        if let promiseID {
                            try withAutomaticSyncItemWritePreservingForeignAccount(
                                kind: ItemSyncKind.promise,
                                id: promiseID,
                                trackSync: true,
                                activeAccount: activeAccount,
                                at: date,
                                in: db
                            ) {
                                try clearSource()
                            }
                        } else {
                            try clearSource()
                        }
                    }
                }
            }
        } else {
            erasingRows = try Row.fetchAll(db, sql: """
                SELECT ownerKind, ownerID, promiseID FROM recordingCutQuotes
                WHERE piece = ? AND state = 'cut'
                """, arguments: [piece])
            try db.execute(sql: """
                UPDATE recordingCutQuotes
                SET quote = '', quoteAt = NULL, quoteSpeaker = '', state = 'deleted',
                    restoreUntil = NULL, deletedAt = ?, sourceTitle = COALESCE(NULLIF(?, ''), sourceTitle)
                WHERE piece = ? AND state = 'cut'
                """, arguments: [stamp, liveTitle, piece])
            if try db.tableExists("promiseQuoteSources") {
                let trackSync = try knownTrackSync ?? hasSyncItemsTriggers(in: db)
                if !trackSync {
                    try db.execute(sql: """
                        UPDATE promiseQuoteSources SET recordingID = NULL, channel = '', startUS = NULL, wordCount = 0, ambiguous = 0
                        WHERE (ownerKind, ownerID) IN (SELECT ownerKind, ownerID FROM recordingCutQuotes WHERE piece = ?)
                        """, arguments: [piece])
                } else {
                    let activeAccount = try activeItemSyncAccountForAutomaticWrites(trackSync: true, in: db)
                    let affected = try Row.fetchAll(db, sql: """
                        SELECT ownerKind, ownerID FROM promiseQuoteSources
                        WHERE (ownerKind, ownerID) IN (SELECT ownerKind, ownerID FROM recordingCutQuotes WHERE piece = ?)
                        """, arguments: [piece])
                    for row in affected {
                        let ownerKind: String = row["ownerKind"]
                        let ownerID: String = row["ownerID"]
                        let promiseID: String? = ownerKind == "promise"
                            ? ownerID
                            : Int64(ownerID).flatMap { try? String.fetchOne(db, sql: "SELECT promiseID FROM promiseEvents WHERE id = ?", arguments: [$0]) }
                        let clearSource: () throws -> Void = {
                            try db.execute(sql: """
                                UPDATE promiseQuoteSources SET recordingID = NULL, channel = '', startUS = NULL, wordCount = 0, ambiguous = 0
                                WHERE ownerKind = ? AND ownerID = ?
                                """, arguments: [ownerKind, ownerID])
                            try recordQuoteSourceSyncStamps(ownerKind: ownerKind, ownerID: ownerID, at: date, in: db)
                        }
                        if let promiseID {
                            try withAutomaticSyncItemWritePreservingForeignAccount(
                                kind: ItemSyncKind.promise,
                                id: promiseID,
                                trackSync: true,
                                activeAccount: activeAccount,
                                at: date,
                                in: db
                            ) {
                                try clearSource()
                            }
                        } else {
                            try clearSource()
                        }
                    }
                }
            }
        }
        // Scrub erased quote text from `syncItems` snapshots (`acceptedSnapshot`, `lastLiveContent`, `pendingUpload`).
        if try db.tableExists("syncItems") {
            try scrubErasedQuotesInSyncItems(erasingRows: erasingRows, in: db)
        }
    }

    private static func scrubErasedQuotesInSyncItems(erasingRows: [Row], in db: Database) throws {
        guard !erasingRows.isEmpty else { return }
        var scrubPromiseQuoteFor: Set<String> = []
        var scrubEventsByPromise: [String: Set<String>] = [:]
        var affectedPromises: Set<String> = []
        let hasEventIDColumn: Bool = try db.tableExists("promiseEvents")
            && db.columns(in: "promiseEvents").contains { $0.name == "eventID" }

        for row in erasingRows {
            let ownerKind: String = row["ownerKind"]
            let ownerID: String = row["ownerID"]
            let promiseID: String = row["promiseID"]
            affectedPromises.insert(promiseID)
            if ownerKind == "promise" {
                scrubPromiseQuoteFor.insert(promiseID)
            } else if ownerKind == "event", hasEventIDColumn, let localID = Int64(ownerID),
                      let eventID = try String.fetchOne(db, sql: "SELECT eventID FROM promiseEvents WHERE id = ?", arguments: [localID]),
                      !eventID.isEmpty {
                scrubEventsByPromise[promiseID, default: []].insert(eventID)
            } else if ownerKind == "event" {
                // Backup DB predating `eventID` or already-deleted event row: scrub all event quotes for this promise.
                scrubEventsByPromise[promiseID, default: []].insert("*")
            }
        }
        try ItemSyncStore.scrubErasedPromiseQuotes(
            affectedPromises: affectedPromises,
            scrubPromiseQuoteFor: scrubPromiseQuoteFor,
            scrubEventsByPromise: scrubEventsByPromise,
            in: db
        )
    }

    private static func recordQuoteSourceSyncStamps(ownerKind: String, ownerID: String, at date: Date, in db: Database) throws {
        let promiseID: String
        let stableKey: String
        if ownerKind == "promise" {
            promiseID = ownerID
            stableKey = ItemSyncStore.quoteSourceRowKey(ownerKind: "promise", stableOwnerID: ownerID)
        } else if ownerKind == "event", let localID = Int64(ownerID),
                  let row = try Row.fetchOne(db, sql: "SELECT promiseID, eventID FROM promiseEvents WHERE id = ?", arguments: [localID]) {
            let pid: String = row["promiseID"]
            let eid: String = row["eventID"]
            guard !eid.isEmpty else { return }
            promiseID = pid
            stableKey = ItemSyncStore.quoteSourceRowKey(ownerKind: "event", stableOwnerID: eid)
        } else {
            return
        }
        let fields = [
            "ownerKind", "ownerID", "recordingID", "channel", "startUS", "wordCount", "ambiguous", "atWord",
            "cutState", "cutPiece", "cutRecordingID", "cutOriginStartUS", "cutSourceTitle", "cutRestoreUntil", "cutDeletedAt"
        ].map { ItemSyncStore.childStampKey("quoteSources", rowID: stableKey, field: $0) }
        try recordSyncItemFieldStamps(kind: ItemSyncKind.promise, id: promiseID, fields: fields, at: date, in: db)
    }

    private static func recordCreatedEventSyncStamps(promiseID: String, fields: [String], at date: Date, in db: Database) throws {
        let eventIDs = try String.fetchAll(
            db,
            sql: "SELECT eventID FROM promiseEvents WHERE promiseID = ? AND kind = 'created' AND eventID <> ''",
            arguments: [promiseID]
        )
        guard !eventIDs.isEmpty else { return }
        let stamped = eventIDs.flatMap { eid in fields.map { ItemSyncStore.childStampKey("events", rowID: eid, field: $0) } }
        try recordSyncItemFieldStamps(kind: ItemSyncKind.promise, id: promiseID, fields: stamped, at: date, in: db)
    }

    private static func recordEventRowSyncStamps(localEventID: Int64, fields: [String], at date: Date, in db: Database) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT promiseID, eventID FROM promiseEvents WHERE id = ?", arguments: [localEventID]) else {
            return
        }
        let promiseID: String = row["promiseID"]
        let eventID: String = row["eventID"]
        guard !eventID.isEmpty else { return }
        let stamped = fields.map { ItemSyncStore.childStampKey("events", rowID: eventID, field: $0) }
        try recordSyncItemFieldStamps(kind: ItemSyncKind.promise, id: promiseID, fields: stamped, at: date, in: db)
    }

    /// Scrubs erased cut-quote texts from standalone pre-migration backup copies of `since.sqlite`.
    static func cleanBackupCutQuotes(_ backup: Database, recording: String, piece: String,
                                     descendants: [String], live: Database) throws {
        guard try backup.tableExists("promises") else { return }
        let liveDeleted: [Row]
        if try live.tableExists("recordingCutQuotes") {
            if piece.isEmpty {
                let ids = Array(Set(descendants + [recording]))
                liveDeleted = try Row.fetchAll(live, sql: """
                    SELECT ownerKind, ownerID, promiseID, piece, recordingID, sourceTitle, deletedAt
                    FROM recordingCutQuotes
                    WHERE state = 'deleted' AND recordingID IN (\(databaseQuestionMarks(count: ids.count)))
                    """, arguments: StatementArguments(ids))
            } else {
                liveDeleted = try Row.fetchAll(live, sql: """
                    SELECT ownerKind, ownerID, promiseID, piece, recordingID, sourceTitle, deletedAt
                    FROM recordingCutQuotes
                    WHERE state = 'deleted' AND piece = ?
                    """, arguments: [piece])
            }
        } else {
            liveDeleted = []
        }

        let backupHasCutQuotes = try backup.tableExists("recordingCutQuotes")
        let backupHasSources = try backup.tableExists("promiseQuoteSources")
        for row in liveDeleted {
            let ownerKind: String = row["ownerKind"]
            let ownerID: String = row["ownerID"]
            let promiseID: String = row["promiseID"]
            let rowPiece: String = row["piece"]
            let rowRecording: String = row["recordingID"]
            let sourceTitle: String = row["sourceTitle"]
            let deletedAt: String? = row["deletedAt"]
            if ownerKind == "promise" {
                try backup.execute(sql: "UPDATE promises SET quote = '', quoteAt = NULL, quoteSpeaker = '' WHERE id = ?",
                                   arguments: [ownerID])
                if try backup.tableExists("promiseEvents") {
                    try backup.execute(sql: "UPDATE promiseEvents SET quote = '', quoteAt = NULL, quoteSpeaker = '' WHERE promiseID = ? AND kind = 'created'",
                                       arguments: [ownerID])
                }
            } else if let eventID = Int64(ownerID), try backup.tableExists("promiseEvents") {
                try backup.execute(sql: "UPDATE promiseEvents SET quote = '', quoteAt = NULL, quoteSpeaker = '' WHERE id = ?",
                                   arguments: [eventID])
            }
            if backupHasCutQuotes {
                try backup.execute(sql: """
                    INSERT OR REPLACE INTO recordingCutQuotes
                        (ownerKind, ownerID, promiseID, piece, recordingID, channel, originStartUS,
                         quote, quoteAt, atWord, quoteSpeaker, sourceTitle, state, restoreUntil, deletedAt)
                    VALUES (?, ?, ?, ?, ?, '', 0, '', NULL, 0, '', ?, 'deleted', NULL, ?)
                    """, arguments: [ownerKind, ownerID, promiseID, rowPiece, rowRecording, sourceTitle, deletedAt])
            }
            if backupHasSources {
                try backup.execute(sql: "DELETE FROM promiseQuoteSources WHERE ownerKind = ? AND ownerID = ?",
                                   arguments: [ownerKind, ownerID])
            }
        }

        // Also scrub any matching cut rows already in the backup (even if the promise was later deleted in live).
        var backupExtraCutRows: [Row] = []
        if backupHasCutQuotes {
            let nowStamp = timestamp(Date())
            if piece.isEmpty {
                let ids = Array(Set(descendants + [recording]))
                backupExtraCutRows = try Row.fetchAll(backup, sql: """
                    SELECT ownerKind, ownerID, promiseID FROM recordingCutQuotes
                    WHERE recordingID IN (\(databaseQuestionMarks(count: ids.count)))
                    """, arguments: StatementArguments(ids))
                try backup.execute(sql: """
                    UPDATE recordingCutQuotes
                    SET quote = '', quoteAt = NULL, quoteSpeaker = '', state = 'deleted',
                        restoreUntil = NULL, deletedAt = COALESCE(deletedAt, ?)
                    WHERE recordingID IN (\(databaseQuestionMarks(count: ids.count)))
                    """, arguments: StatementArguments([nowStamp] + ids))
            } else {
                backupExtraCutRows = try Row.fetchAll(backup, sql: """
                    SELECT ownerKind, ownerID, promiseID FROM recordingCutQuotes WHERE piece = ?
                    """, arguments: [piece])
                try backup.execute(sql: """
                    UPDATE recordingCutQuotes
                    SET quote = '', quoteAt = NULL, quoteSpeaker = '', state = 'deleted',
                        restoreUntil = NULL, deletedAt = COALESCE(deletedAt, ?)
                    WHERE piece = ?
                    """, arguments: [nowStamp, piece])
            }
        }

        // Scrub erased quote texts from `syncItems` in the backup copy as well.
        if try backup.tableExists("syncItems") {
            let combined = liveDeleted + backupExtraCutRows
            if !combined.isEmpty {
                try scrubErasedQuotesInSyncItems(erasingRows: combined, in: backup)
            }
        }
    }
}
