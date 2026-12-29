import Foundation
import GRDB

/// Plain text runs from SQLite highlight()/snippet(); note text is never treated as markup.
public struct SearchText: Equatable, Sendable {
    public struct Run: Equatable, Sendable {
        public let text: String
        public let matched: Bool
    }
    public let runs: [Run]
    public var text: String { runs.map(\.text).joined() }
    public init(_ text: String) { runs = [.init(text: text, matched: false)] }
    init(runs: [Run]) { self.runs = runs.filter { !$0.text.isEmpty } }
    init(marked: String, start: String, end: String) {
        runs = marked.components(separatedBy: start).enumerated().flatMap { index, part -> [Run] in
            guard index > 0, let boundary = part.range(of: end) else { return [.init(text: part, matched: false)] }
            return [.init(text: String(part[..<boundary.lowerBound]), matched: true),
                    .init(text: String(part[boundary.upperBound...]), matched: false)]
        }.filter { !$0.text.isEmpty }
    }
}

public struct NoteSearchResult: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let title: SearchText
    public let snippet: SearchText
    public let start: String
    public var description: String? = nil
    public var icon: String? = nil
    public var tileColor: NoteTileColor = .gray
    public var date: Date { PlaudTime.parseUTC(start) ?? .distantPast }
}

extension MeetDatabase {
    public func search(_ query: String) throws -> [NoteSearchResult] {
        try writer.read { try Self.fetchSearch(query, in: $0) }
    }
    @MainActor public func observeSearch(_ query: String,
        onError: @escaping @MainActor @Sendable (Error) -> Void,
        onChange: @escaping @MainActor @Sendable ([NoteSearchResult]) -> Void) -> AnyDatabaseCancellable {
        ValueObservation.tracking { db in
            // Explicit base-table regions also cover an initially empty MATCH result,
            // transcript-only updates and tombstones received separately from notes.
            try db.registerAccess(to: Table("notes"))
            try db.registerAccess(to: Table("noteTitles"))
            try db.registerAccess(to: Table("noteBodies"))
            try db.registerAccess(to: Table("deletedPlaudIDs"))
            try db.registerAccess(to: Table("meetings"))
            try db.registerAccess(to: Table("noteMeetings"))
            try db.registerAccess(to: Table("noteProfiles"))
            return try Self.fetchAppResults(query, in: db)
        }.removeDuplicates().start(in: writer, scheduling: .mainActor, onError: onError, onChange: onChange)
    }
    /// The app's search results now, in one read: Enter during the typing pause
    /// opens what the list is about to show.
    func appSearch(_ query: String) throws -> [NoteSearchResult] {
        try writer.read { try Self.fetchAppResults(query, in: $0) }
    }
    /// The same read off the main thread: Enter never blocks the window on FTS.
    func appSearchResults(_ query: String) async throws -> [NoteSearchResult] {
        try await writer.read { try Self.fetchAppResults(query, in: $0) }
    }
    private static func fetchAppResults(_ query: String, in db: Database) throws -> [NoteSearchResult] {
            let tokenizer = try db.makeTokenizer(.unicode61(diacritics: .remove))
            let tokens = try tokenizer.tokenize(query: query).map(\.token)
            // One letter matches most words of every transcript: titles only.
            let short = query.trimmingCharacters(in: .whitespacesAndNewlines).count < 2
            let results = try Self.fetchAppSearch(tokens, titlesOnly: short, limit: Self.appSearchLimit, in: db)
            guard !results.isEmpty else { return results }
            var cards = try Self.searchCards(for: results.map(\.id), in: db)
            // Cards found only by their Notes are calendar meetings without a recording.
            let missing = results.map(\.id).filter { cards[$0] == nil }
            if !missing.isEmpty { cards.merge(try MeetingCardResolver.cards(missing, in: db)) { first, _ in first } }
            return try results.map { result in
                guard let card = cards[result.id] else { throw MeetReadError.notFound }
                // Presentation only: both MCP entry points keep fetchSearch's raw text.
                let title: SearchText
                if card.title != result.title.text {
                    title = try SearchText.displayTitle(card.title, tokens: tokens, tokenizer: tokenizer)
                } else {
                    title = result.title
                }
                return NoteSearchResult(id: result.id, title: title, snippet: result.snippet.displayPlainText,
                    start: card.start, description: result.description, icon: card.icon, tileColor: card.tileColor)
            }
    }
    /// The app's search list shows at most this many results.
    static let appSearchLimit = 50
    private static func fetchSearch(_ query: String, in db: Database) throws -> [NoteSearchResult] {
        let tokens = try db.makeTokenizer(.unicode61(diacritics: .remove)).tokenize(query: query).map(\.token)
        return try fetchSearch(tokens, in: db)
    }
    private static func pattern(_ tokens: [String], titlesOnly: Bool = false, typedSpelling: Bool = false) -> String {
        let pattern = tokens.map { wordPattern($0, typedSpelling: typedSpelling) }.joined(separator: " AND ")
        return titlesOnly ? "{title} : (\(pattern))" : pattern
    }
    private static func transcriptPattern(_ tokens: [String]) -> String {
        "{transcript} : (\(pattern(tokens)))"
    }
    /// One query word: any word starting with its stem in either «ё»/«е» spelling
    /// or only in the spelling typed. The word itself is also a phrase,
    /// so bm25 ranks meetings with the exact form above other forms.
    private static func wordPattern(_ token: String, typedSpelling: Bool = false) -> String {
        func phrase(_ text: String) -> String { "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"*" }
        let prefixes = typedSpelling ? [SearchStem.stem(token)] : SearchStem.prefixes(token)
        let phrases = (prefixes == [token] ? prefixes : prefixes + [token]).map(phrase)
        return phrases.count == 1 ? phrases[0] : "(" + phrases.joined(separator: " OR ") + ")"
    }
    private static let visibleNotes = "noteSearch.plaudID <> '' AND noteSearch.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)"
    /// Matching ids in rank order, without highlight or snippet work.
    private static func fetchSearchIDs(_ pattern: String, typedFirst typed: String? = nil, limit: Int? = nil,
                                       in db: Database) throws -> [UUID] {
        try String.fetchAll(db, sql: """
            SELECT noteSearch.id FROM notes_fts JOIN noteSearch ON noteSearch.rowid = notes_fts.rowid
            WHERE notes_fts MATCH ? AND \(visibleNotes)
            ORDER BY \(typed == nil ? "" : typedFirst("notes_fts"))rank, noteSearch.id\(limit.map { " LIMIT \($0)" } ?? "")
            """, arguments: StatementArguments([pattern] + (typed.map { [$0] } ?? []))).compactMap(UUID.init(uuidString:))
    }
    /// Meetings with the query's own spelling come before other spellings, then
    /// rank: bm25 weighs a rare spelling above a common one, and a limit cuts after it.
    private static func typedFirst(_ table: String) -> String {
        "\(table).rowid NOT IN (SELECT rowid FROM \(table) WHERE \(table) MATCH ?), "
    }
    /// Highlighted title and transcript snippet for only these ids, in their order.
    private static func fetchSnippets(_ pattern: String, ids: [UUID], in db: Database) throws -> [NoteSearchResult] {
        guard !ids.isEmpty else { return [] }
        // Per-fetch markers cannot collide with ordinary transcript punctuation or markup.
        let marker = UUID().uuidString
        let begin = "\u{1}\(marker)\u{1}", end = "\u{2}\(marker)\u{2}"
        let encoded = String(decoding: try JSONEncoder().encode(ids.map(\.uuidString)), as: UTF8.self)
        var found: [UUID: NoteSearchResult] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT noteSearch.id, noteSearch.start,
                   highlight(notes_fts, 0, ?, ?) AS markedTitle,
                   snippet(notes_fts, 1, ?, ?, '…', 24) AS markedSnippet
            FROM notes_fts JOIN noteSearch ON noteSearch.rowid = notes_fts.rowid
            WHERE notes_fts MATCH ? AND noteSearch.id IN (SELECT value FROM json_each(?))
            """, arguments: [begin, end, begin, end, pattern, encoded]) {
            guard let id = UUID(uuidString: row["id"]) else { continue }
            found[id] = NoteSearchResult(id: id, title: SearchText(marked: row["markedTitle"], start: begin, end: end),
                                         snippet: SearchText(marked: row["markedSnippet"], start: begin, end: end), start: row["start"])
        }
        return ids.compactMap { found[$0] }
    }
    private static func fetchSearch(_ tokens: [String], titlesOnly: Bool = false, limit: Int? = nil, in db: Database) throws -> [NoteSearchResult] {
        guard !tokens.isEmpty else { return [] }
        let pattern = pattern(tokens, titlesOnly: titlesOnly)
        let typed = Self.pattern(tokens, titlesOnly: titlesOnly, typedSpelling: true)
        return try fetchSnippets(pattern, ids: fetchSearchIDs(pattern, typedFirst: typed == pattern ? nil : typed,
                                                              limit: limit, in: db), in: db)
    }

    /// App-only: recordings first (transcript/title, then their Notes/description),
    /// then calendar meetings whose Notes hold every word, in rank order.
    /// MCP continues to use fetchSearch. At most `limit` results.
    private static func fetchAppSearch(_ tokens: [String], titlesOnly: Bool = false, limit: Int, in db: Database) throws -> [NoteSearchResult] {
        let recordings = try fetchRecordingAppSearch(tokens, titlesOnly: titlesOnly, limit: limit, in: db)
        guard !tokens.isEmpty, !titlesOnly, recordings.count < limit else { return recordings }
        return recordings + (try fetchMeetingNotesSearch(tokens, excluding: Set(recordings.map(\.id)),
                                                          limit: limit - recordings.count, in: db))
    }
    /// Meeting cards (any time, any calendar, with or without a feed row) found by
    /// `noteBodies_fts` alone: all words in the Notes. A calendar page restored
    /// after deleting a local call can coexist with an imported recording.
    private static func fetchMeetingNotesSearch(_ tokens: [String], excluding: Set<UUID>, limit: Int,
                                                in db: Database) throws -> [NoteSearchResult] {
        let pattern = pattern(tokens), typed = Self.pattern(tokens, typedSpelling: true)
        let ids = try String.fetchAll(db, sql: """
            SELECT noteBodies.id FROM noteBodies_fts JOIN noteBodies ON noteBodies.rowid = noteBodies_fts.rowid
            WHERE noteBodies_fts MATCH ?
            ORDER BY \(typed == pattern ? "" : typedFirst("noteBodies_fts"))rank, noteBodies.id
            """, arguments: StatementArguments([pattern] + (typed == pattern ? [] : [typed]))).compactMap(UUID.init(uuidString:))
        var cards: [MeetingCard] = []
        for id in ids where !excluding.contains(id) {
            // Result-scoped reads only; recordings with matching Notes were found above.
            guard let card = try MeetingCardResolver.card(id, in: db), card.recording == nil else { continue }
            cards.append(card)
            if cards.count == limit { break }
        }
        guard !cards.isEmpty else { return [] }
        let marker = UUID().uuidString
        let begin = "\u{1}\(marker)\u{1}", end = "\u{2}\(marker)\u{2}"
        let encoded = String(decoding: try JSONEncoder().encode(cards.map(\.id.uuidString)), as: UTF8.self)
        var snippets: [String: String] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT noteBodies.id, snippet(noteBodies_fts, 0, ?, ?, '…', 24) AS markedSnippet
            FROM noteBodies_fts JOIN noteBodies ON noteBodies.rowid = noteBodies_fts.rowid
            WHERE noteBodies_fts MATCH ? AND noteBodies.id IN (SELECT value FROM json_each(?))
            """, arguments: [begin, end, pattern, encoded]) { snippets[row["id"]] = row["markedSnippet"] }
        let tokenizer = try db.makeTokenizer(.unicode61(diacritics: .remove))
        return try cards.map { card in
            NoteSearchResult(id: card.id, title: try SearchText.displayTitle(card.title, tokens: tokens, tokenizer: tokenizer),
                snippet: SearchText(marked: snippets[card.id.uuidString] ?? "", start: begin, end: end), start: card.start)
        }
    }
    private static func fetchRecordingAppSearch(_ tokens: [String], titlesOnly: Bool, limit: Int, in db: Database) throws -> [NoteSearchResult] {
        let legacy = try fetchSearch(tokens, titlesOnly: titlesOnly, limit: limit, in: db)
        guard !tokens.isEmpty, !titlesOnly, legacy.count < limit else { return legacy }
        let patterns = tokens.map { wordPattern($0) }
        // Each word may come from either index, including a title word + a Notes word.
        let wordMatches = patterns.map { _ in """
            (noteSearch.rowid IN (SELECT rowid FROM notes_fts WHERE notes_fts MATCH ?)
             OR noteSearch.rowid IN (SELECT rowid FROM noteText_fts WHERE noteText_fts MATCH ?))
            """ }.joined(separator: " AND ")
        let legacyIDs = Set(legacy.map(\.id))
        let any = patterns.joined(separator: " OR ")
        let candidates = try Row.fetchAll(db, sql: """
            SELECT noteSearch.rowid AS rowid, noteSearch.id, noteSearch.title, noteSearch.start
            FROM noteText_fts JOIN noteSearch ON noteSearch.rowid = noteText_fts.rowid
            WHERE noteText_fts MATCH ? AND \(visibleNotes) AND \(wordMatches)
            ORDER BY noteSearch.start DESC, noteSearch.id
            """, arguments: StatementArguments([any] + patterns.flatMap { [$0, $0] }))
            .filter { UUID(uuidString: $0["id"]).map { !legacyIDs.contains($0) } ?? false }
            .prefix(limit - legacy.count)
        guard !candidates.isEmpty else { return legacy }
        let marker = UUID().uuidString
        let begin = "\u{1}\(marker)\u{1}", end = "\u{2}\(marker)\u{2}"
        var snippets: [Int64: String] = [:]
        let rowids = String(decoding: try JSONEncoder().encode(candidates.map { $0["rowid"] as Int64 }), as: UTF8.self)
        for row in try Row.fetchAll(db, sql: """
            SELECT rowid, snippet(noteText_fts, -1, ?, ?, '…', 24) AS markedSnippet FROM noteText_fts
            WHERE noteText_fts MATCH ? AND rowid IN (SELECT value FROM json_each(?))
            """, arguments: [begin, end, any, rowids]) { snippets[row["rowid"]] = row["markedSnippet"] }
        let tokenizer = try db.makeTokenizer(.unicode61(diacritics: .remove))
        let additional: [NoteSearchResult] = try candidates.compactMap { row in
            guard let id = UUID(uuidString: row["id"]) else { return nil }
            return NoteSearchResult(id: id,
                title: try SearchText.displayTitle(row["title"], tokens: tokens, tokenizer: tokenizer),
                snippet: SearchText(marked: snippets[row["rowid"]] ?? "", start: begin, end: end), start: row["start"])
        }
        return legacy + additional
    }

    /// One result-scoped metadata read. Card title/icon/color rules stay in NoteFeedItem.
    private static func searchCards(for ids: [UUID], in db: Database) throws -> [UUID: MeetingCard] {
        let encoded = String(decoding: try JSONEncoder().encode(ids.map(\.uuidString)), as: UTF8.self)
        let rows = try Row.fetchAll(db, sql: """
            SELECT n.id, n.plaudID, n.title, NULLIF(t.title, '') AS manualTitle, n.start, n.durationSeconds, n.transcriptStatus, n.callApp,
                   m.id AS meetingID, m.calendarItemExternalID, m.occurrenceStart, m.calendarID, m.calendarTitle,
                   m.title AS meetingTitle, m.start AS meetingStart, m.end AS meetingEnd, m.attendees,
                   p.id AS profileID, p.tileColor, p.description, p.descriptionSeq, p.icon, p.iconSeq,
                   mp.id AS meetingProfileID, mp.tileColor AS meetingTileColor,
                   mp.description AS meetingDescription, mp.descriptionSeq AS meetingDescriptionSeq,
                   mp.icon AS meetingIcon, mp.iconSeq AS meetingIconSeq
            FROM notes n
            LEFT JOIN noteTitles t ON t.id = n.id
            LEFT JOIN noteMeetings l ON l.noteID = n.id
            LEFT JOIN meetings m ON m.id = l.meetingID
            LEFT JOIN noteProfiles p ON p.id = n.id
            LEFT JOIN noteProfiles mp ON mp.id = m.id
            WHERE n.id IN (SELECT value FROM json_each(?))
            """, arguments: [encoded])
        var cards: [UUID: MeetingCard] = [:]
        for row in rows {
            guard let id = UUID(uuidString: row["id"]) else { continue }
            let manual: String? = row["manualTitle"], plaud: String = row["title"]
            let note = MeetNoteSummary(id: id, plaudID: row["plaudID"], title: manual ?? plaud, plaudTitle: plaud,
                manualTitle: manual, start: row["start"], durationSeconds: row["durationSeconds"],
                transcriptStatus: TranscriptStatus(rawValue: row["transcriptStatus"]) ?? .processing, callApp: row["callApp"])
            let meeting: MeetMeeting?
            if let raw: String = row["meetingID"], let meetingID = UUID(uuidString: raw) {
                let attendees: String = row["attendees"]
                meeting = MeetMeeting(id: meetingID, calendarItemExternalID: row["calendarItemExternalID"],
                    occurrenceStart: row["occurrenceStart"], calendarID: row["calendarID"], calendarTitle: row["calendarTitle"],
                    title: row["meetingTitle"], start: row["meetingStart"], end: row["meetingEnd"],
                    attendees: (try? JSONDecoder().decode([String].self, from: Data(attendees.utf8))) ?? [])
            } else { meeting = nil }
            let profileID: String? = row["profileID"]
            let profile: NoteProfile? = profileID == nil ? nil :
                NoteProfile(id: id, tileColor: NoteTileColor(rawValue: row["tileColor"]) ?? .gray,
                    description: row["description"], descriptionSeq: row["descriptionSeq"], icon: row["icon"], iconSeq: row["iconSeq"])
            let meetingProfile: NoteProfile?
            if let raw: String = row["meetingProfileID"], let meetingID = UUID(uuidString: raw) {
                meetingProfile = NoteProfile(id: meetingID, tileColor: NoteTileColor(rawValue: row["meetingTileColor"]) ?? .gray,
                    description: row["meetingDescription"], descriptionSeq: row["meetingDescriptionSeq"],
                    icon: row["meetingIcon"], iconSeq: row["meetingIconSeq"])
            } else { meetingProfile = nil }
            cards[id] = MeetingCard(recording: note, meeting: meeting, profile: profile, meetingProfile: meetingProfile)
        }
        return cards
    }
}

extension MeetDatabase {
    /// Notes of every card (recording or calendar meeting) in their own
    /// external-content index. The triggers only mirror noteBodies writes into the
    /// index: they never create or delete rows anywhere.
    static func registerNoteBodiesSearchMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v19-note-bodies-search") { db in
            try db.execute(sql: """
                CREATE VIRTUAL TABLE noteBodies_fts USING fts5(
                    body, content='noteBodies', content_rowid='rowid',
                    tokenize='unicode61 remove_diacritics 2'
                );
                CREATE TRIGGER noteBodies_fts_insert AFTER INSERT ON noteBodies BEGIN
                    INSERT INTO noteBodies_fts(rowid, body) VALUES (new.rowid, new.body);
                END;
                CREATE TRIGGER noteBodies_fts_delete AFTER DELETE ON noteBodies BEGIN
                    INSERT INTO noteBodies_fts(noteBodies_fts, rowid, body) VALUES ('delete', old.rowid, old.body);
                END;
                CREATE TRIGGER noteBodies_fts_update AFTER UPDATE ON noteBodies BEGIN
                    INSERT INTO noteBodies_fts(noteBodies_fts, rowid, body) VALUES ('delete', old.rowid, old.body);
                    INSERT INTO noteBodies_fts(rowid, body) VALUES (new.rowid, new.body);
                END;
                INSERT INTO noteBodies_fts(noteBodies_fts) VALUES ('rebuild');
                """)
        }
    }
}

public struct NoteSearchCursor: Codable, Equatable, Sendable {
    public let start: String
    public let id: UUID
}
public struct NoteSearchPage: Sendable {
    public let results: [NoteSearchResult]
    public let hasNextPage: Bool
    public let cursor: NoteSearchCursor?
}

extension MeetDatabase {
    /// Chronological keyset pagination uses the same prefix tokenizer/index as app search.
    /// Calendar titles supplement the index without changing its app-facing contents.
    public func search(_ query: String, from: Date?, to: Date?, after: NoteSearchCursor?, limit: Int,
                       includeMeetingTitles: Bool = true, includeSummaries: Bool = false, includeNotes: Bool = false,
                       includeDocuments: Bool = false, person: (id: UUID, now: Date)? = nil, people: (ids: Set<UUID>, now: Date)? = nil,
                       space: (filter: SpaceFilter, now: Date)? = nil,
                       feed: PersonFeedSettings = PersonFeedSettings(), timeZone: TimeZone = .current) throws -> NoteSearchPage {
        try writer.read {
            try Self.search(query, from: from, to: to, after: after, limit: limit, includeMeetingTitles: includeMeetingTitles,
                            includeSummaries: includeSummaries, includeNotes: includeNotes, includeDocuments: includeDocuments,
                            person: person, people: people, space: space, feed: feed, timeZone: timeZone, in: $0)
        }
    }

    static func search(_ query: String, from: Date?, to: Date?, after: NoteSearchCursor?, limit: Int,
                       includeMeetingTitles: Bool = true, includeSummaries: Bool = false, includeNotes: Bool = false,
                       includeDocuments: Bool = false, person: (id: UUID, now: Date)? = nil, people: (ids: Set<UUID>, now: Date)? = nil,
                       space: (filter: SpaceFilter, now: Date)? = nil,
                       feed: PersonFeedSettings = PersonFeedSettings(), timeZone: TimeZone = .current,
                       in db: Database) throws -> NoteSearchPage {
            let snapshot = try Self.fetchMeetingSnapshot(db)
            let summaryIDs = includeSummaries ? Set(try String.fetchAll(db, sql: "SELECT id FROM noteSummaries")) : []
            let bodyIDs = includeNotes ? Set(try String.fetchAll(db, sql: "SELECT id FROM noteBodies WHERE body <> ''")) : []
            let documentCardIDs = includeDocuments ? Set(try String.fetchAll(db, sql: "SELECT DISTINCT cardID FROM documentMeetings")) : []
            let allCards = MeetingCardResolver(snapshot: snapshot).cards
            var secondaryByMeeting: [UUID: [UUID]] = [:]
            for card in allCards where card.isSecondaryRecording {
                if let meetingID = card.meeting?.id {
                    secondaryByMeeting[meetingID, default: []].append(card.id)
                }
            }
            var cards: [MeetingCard]
            if let group = person.map({ (ids: Set([$0.id]), now: $0.now) }) ?? people {
                // A person's (or a company's people's) meetings are exactly the counted cards,
                // filtered before paging: the same unit as meetingsCount in get_person/get_company.
                let meetings: Set<UUID> = group.ids.count == 1
                    ? try Self.attendedMeetings(in: db, person: group.ids.first!)[group.ids.first!] ?? []
                    : Set(try Self.attendedMeetings(in: db).filter { group.ids.contains($0.key) }.values.flatMap { $0 })
                cards = PersonMeetings.cards(meetingIDs: meetings, in: allCards, now: group.now,
                                             disabledIDs: feed.disabledIDs, firstLaunch: feed.firstLaunch, timeZone: timeZone)
            } else if let space {
                // A space (or the Inbox) lists every feed card in it, calendar-only ones included.
                cards = Self.feedCards(allCards, feed: feed, now: space.now, timeZone: timeZone)
            } else {
                cards = allCards.filter { !$0.isSecondaryRecording && ($0.recording != nil || summaryIDs.contains($0.id.uuidString)
                    || bodyIDs.contains($0.id.uuidString) || documentCardIDs.contains($0.id.uuidString)
                    || !($0.description ?? "").isEmpty || !($0.icon ?? "").isEmpty || !(snapshot.titles[$0.id] ?? "").isEmpty) }
            }
            if let space {
                let placed = try SpaceDirectory.load(in: db).cardSpaces
                switch space.filter {
                case .inbox: cards = SpaceInbox.cards(cards, placed: placed)
                case .space(let id): cards = cards.filter { placed[$0.id]?.spaceID == id }
                }
            }
            let tokenizer = try db.makeTokenizer(.unicode61(diacritics: .remove))
            let tokens = try tokenizer.tokenize(query: query).map(\.token)
            let isEmpty = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            // Ids only while matching: snippets are built for the returned page alone.
            // The snippet comes from the matching recording (own or secondary Plaud) for the
            // whole query, else the first transcript-matching word, else the title (nil).
            struct SnippetMatch {
                let sourceID: UUID
                let pattern: String
            }
            var snippetSource: [UUID: SnippetMatch?] = [:]
            if !tokens.isEmpty {
                let whole = Self.pattern(tokens)
                let wholeIDs = try Self.fetchSearchIDs(whole, in: db)
                let wholeSet = Set(wholeIDs)
                let wholeRank = Dictionary(wholeIDs.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
                let needsTokenSearch = includeMeetingTitles || !secondaryByMeeting.isEmpty
                let perToken: [Set<UUID>] = needsTokenSearch
                    ? try tokens.map { Set(try Self.fetchSearchIDs(Self.pattern([$0]), in: db)) }
                    : []
                let perTokenTranscript: [Set<UUID>] = needsTokenSearch
                    ? try tokens.map { Set(try Self.fetchSearchIDs(Self.transcriptPattern([$0]), in: db)) }
                    : []
                let prefixes = includeMeetingTitles ? tokens.map(SearchStem.prefixes) : []
                var titleWordsByCard: [UUID: [String]] = [:]
                func titleMatches(_ card: MeetingCard, at index: Int) throws -> Bool {
                    guard includeMeetingTitles else { return false }
                    let words: [String]
                    if let cached = titleWordsByCard[card.id] {
                        words = cached
                    } else {
                        words = try tokenizer.tokenize(query: card.title).map(\.token)
                        titleWordsByCard[card.id] = words
                    }
                    return words.contains(where: { word in prefixes[index].contains { word.hasPrefix($0) } })
                }
                func hasTranscriptMatch(_ id: UUID) -> Bool {
                    perTokenTranscript.contains { $0.contains(id) }
                }
                func bestSecondaryWhole(_ secondaries: [UUID]) -> UUID? {
                    let matching = secondaries.compactMap { id in wholeRank[id].map { (id, $0) } }
                    if let inTranscript = matching.filter({ hasTranscriptMatch($0.0) }).min(by: { $0.1 < $1.1 })?.0 {
                        return inTranscript
                    }
                    return matching.min(by: { $0.1 < $1.1 })?.0
                }
                func bestTokenSnippet(for card: MeetingCard, secondaries: [UUID],
                                      includeSecondaryFallback: Bool) throws -> SnippetMatch? {
                    let nonTitleIndices = try tokens.indices.filter { try !titleMatches(card, at: $0) }
                    let phases = [nonTitleIndices, Array(tokens.indices)]
                    // Prefer a transcript containing a query word: own recording first, then secondary Plaud.
                    for indices in phases {
                        for index in indices where perTokenTranscript[index].contains(card.id) {
                            return SnippetMatch(sourceID: card.id, pattern: Self.transcriptPattern([tokens[index]]))
                        }
                    }
                    if !secondaries.isEmpty {
                        for indices in phases {
                            for index in indices {
                                if let secondary = secondaries.first(where: { perTokenTranscript[index].contains($0) }) {
                                    return SnippetMatch(sourceID: secondary, pattern: Self.transcriptPattern([tokens[index]]))
                                }
                            }
                        }
                    }
                    // Fallback when no transcript in the meeting holds any query word.
                    for indices in phases {
                        for index in indices where perToken[index].contains(card.id) {
                            return SnippetMatch(sourceID: card.id, pattern: Self.pattern([tokens[index]]))
                        }
                        if includeSecondaryFallback {
                            for index in indices {
                                if let secondary = secondaries.first(where: { perToken[index].contains($0) }) {
                                    return SnippetMatch(sourceID: secondary, pattern: Self.pattern([tokens[index]]))
                                }
                            }
                        }
                    }
                    return nil
                }

                // Pass 1 (direct): whole-query matches on visible cards.
                for card in cards where wholeSet.contains(card.id) {
                    let secondaries = card.recording != nil ? (card.meeting.flatMap { secondaryByMeeting[$0.id] } ?? []) : []
                    if !needsTokenSearch || hasTranscriptMatch(card.id) || secondaries.isEmpty {
                        snippetSource[card.id] = .some(SnippetMatch(sourceID: card.id, pattern: whole))
                    } else if let best = bestSecondaryWhole(secondaries), hasTranscriptMatch(best) {
                        snippetSource[card.id] = .some(SnippetMatch(sourceID: best, pattern: whole))
                    } else if let secondaryTranscript = try bestTokenSnippet(for: card, secondaries: secondaries, includeSecondaryFallback: false),
                              hasTranscriptMatch(secondaryTranscript.sourceID) {
                        snippetSource[card.id] = .some(secondaryTranscript)
                    } else {
                        snippetSource[card.id] = .some(SnippetMatch(sourceID: card.id, pattern: whole))
                    }
                }
                // Pass 2 (direct): calendar title + own-recording matches before any secondary Plaud transfer.
                if includeMeetingTitles {
                    for card in cards where card.meeting != nil && snippetSource[card.id] == nil {
                        if try tokens.indices.allSatisfy({ index in
                            try titleMatches(card, at: index) || perToken[index].contains(card.id)
                        }) {
                            let secondaries = card.recording != nil ? (card.meeting.flatMap { secondaryByMeeting[$0.id] } ?? []) : []
                            let match = try bestTokenSnippet(for: card, secondaries: secondaries, includeSecondaryFallback: false)
                            snippetSource[card.id] = .some(match)
                        }
                    }
                }
                // Pass 3 & 4 (secondary Plaud transfer): only for meetings with no direct match, at most one own recording.
                if !secondaryByMeeting.isEmpty {
                    var handledMeetings = Set(cards.compactMap { card -> UUID? in
                        guard card.recording != nil, snippetSource[card.id] != nil else { return nil }
                        return card.meeting?.id
                    })
                    for card in cards where card.recording != nil && snippetSource[card.id] == nil {
                        guard let meetingID = card.meeting?.id, !handledMeetings.contains(meetingID),
                              let secondaries = secondaryByMeeting[meetingID],
                              let best = bestSecondaryWhole(secondaries) else { continue }
                        if hasTranscriptMatch(best) {
                            snippetSource[card.id] = .some(SnippetMatch(sourceID: best, pattern: whole))
                        } else if let transcriptMatch = try bestTokenSnippet(for: card, secondaries: secondaries, includeSecondaryFallback: false),
                                  hasTranscriptMatch(transcriptMatch.sourceID) {
                            snippetSource[card.id] = .some(transcriptMatch)
                        } else {
                            snippetSource[card.id] = .some(SnippetMatch(sourceID: best, pattern: whole))
                        }
                        handledMeetings.insert(meetingID)
                    }
                    if includeMeetingTitles || tokens.count > 1 {
                        for card in cards where card.recording != nil && snippetSource[card.id] == nil {
                            guard let meetingID = card.meeting?.id, !handledMeetings.contains(meetingID),
                                  let secondaries = secondaryByMeeting[meetingID], !secondaries.isEmpty else { continue }
                            guard try tokens.indices.allSatisfy({ index in
                                try titleMatches(card, at: index) || perToken[index].contains(card.id)
                                    || secondaries.contains { perToken[index].contains($0) }
                            }) else { continue }
                            let match = try bestTokenSnippet(for: card, secondaries: secondaries, includeSecondaryFallback: true)
                            snippetSource[card.id] = .some(match)
                            handledMeetings.insert(meetingID)
                        }
                    }
                }
            }
            let results = cards.filter { card in
                guard isEmpty || snippetSource[card.id] != nil,
                      from.map({ card.date >= $0 }) ?? true, to.map({ card.date < $0 }) ?? true else { return false }
                if let after {
                    let cursorDate = PlaudTime.parseUTC(after.start) ?? .distantPast
                    guard card.date < cursorDate || (card.date == cursorDate && card.id.uuidString > after.id.uuidString) else { return false }
                }
                return true
            }.sorted {
                $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date > $1.date
            }
            let pageCards = Array(results.prefix(max(1, min(limit, 100))))
            var snippets: [UUID: SearchText] = [:]
            var byPattern: [String: [(cardID: UUID, sourceID: UUID)]] = [:]
            for card in pageCards {
                guard let entry = snippetSource[card.id] else { continue }
                if let match = entry {
                    byPattern[match.pattern, default: []].append((card.id, match.sourceID))
                } else {
                    snippets[card.id] = SearchText(card.title)
                }
            }
            for (pattern, pairs) in byPattern {
                let fetched = Dictionary(
                    try Self.fetchSnippets(pattern, ids: Array(Set(pairs.map(\.sourceID))), in: db).map { ($0.id, $0.snippet) },
                    uniquingKeysWith: { first, _ in first }
                )
                for pair in pairs {
                    if let snippet = fetched[pair.sourceID] { snippets[pair.cardID] = snippet }
                }
            }
            let page = pageCards.map { card in
                NoteSearchResult(id: card.id, title: SearchText(card.title), snippet: snippets[card.id] ?? SearchText(""), start: card.start,
                                 description: card.description, icon: card.icon)
            }
            let hasNext = results.count > page.count
            return NoteSearchPage(results: page, hasNextPage: hasNext,
                                  cursor: hasNext ? page.last.map { NoteSearchCursor(start: $0.start, id: $0.id) } : nil)
    }
}

private final class SearchTitleTokens {
    let query: [String]
    var ranges: [Range<Int>] = []
    init(query: [String]) { self.query = query.flatMap(SearchStem.prefixes) }
}
private extension SearchText {
    static func displayTitle(_ title: String, tokens: [String], tokenizer: any FTS5Tokenizer) throws -> SearchText {
        let context = SearchTitleTokens(query: tokens)
        let code = title.utf8CString.withUnsafeBufferPointer { bytes in
            tokenizer.tokenize(context: Unmanaged.passUnretained(context).toOpaque(), tokenization: .document,
                pText: bytes.baseAddress, nText: CInt(bytes.count - 1), tokenCallback: { pointer, _, token, length, start, end in
                    guard let pointer, let token else { return 0 }
                    let context = Unmanaged<SearchTitleTokens>.fromOpaque(pointer).takeUnretainedValue()
                    let word = String(decoding: UnsafeRawBufferPointer(start: token, count: Int(length)), as: UTF8.self)
                    if context.query.contains(where: { word.hasPrefix($0) }) { context.ranges.append(Int(start)..<Int(end)) }
                    return 0
                })
        }
        guard code == 0 else { throw DatabaseError(resultCode: ResultCode(rawValue: code)) }
        var offset = 0
        var runs: [Run] = []
        for character in title {
            let end = offset + character.utf8.count
            let matched = context.ranges.contains { $0.overlaps(offset..<end) }
            if runs.last?.matched == matched {
                let last = runs.removeLast(); runs.append(.init(text: last.text + String(character), matched: matched))
            } else { runs.append(.init(text: String(character), matched: matched)) }
            offset = end
        }
        return SearchText(runs: runs)
    }
}
