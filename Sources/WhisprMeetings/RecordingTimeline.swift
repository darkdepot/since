import Foundation
import GRDB
import WhisprCore

/// One recognized word with both current-timeline and original-timeline positions.
public struct RecordingWord: Equatable, Sendable {
    public let channel: Channel
    public let text: String
    public let startUS: Int64
    public let endUS: Int64
    public let sourceStartUS: Int64
    /// The word's number on its channel and run (-1 when unknown).
    public let number: Int

    public init(channel: Channel, text: String, startUS: Int64, endUS: Int64, sourceStartUS: Int64, number: Int = -1) {
        self.channel = channel
        self.text = text
        self.startUS = startUS
        self.endUS = endUS
        self.sourceStartUS = sourceStartUS
        self.number = number
    }
}

/// Maps a contiguous local segment `[localStartUS, localStartUS + durationUS)` to its original source timeline.
public struct RecordingSourceRange: Equatable, Sendable {
    public let localStartUS: Int64
    public let sourceStartUS: Int64
    public let durationUS: Int64

    public var localEndUS: Int64 { localStartUS + durationUS }
    public var sourceEndUS: Int64 { sourceStartUS + durationUS }

    public init(localStartUS: Int64, sourceStartUS: Int64, durationUS: Int64) {
        self.localStartUS = localStartUS
        self.sourceStartUS = sourceStartUS
        self.durationUS = durationUS
    }
}

/// One displayed transcript line's bounds on its channel.
public struct RecordingLineSpan: Equatable, Sendable {
    public let channel: Channel
    public let startUS: Int64
    public let endUS: Int64
    /// Channel word numbers shown in this line; another voice's hidden words are not in it.
    public let words: [Int]

    public init(channel: Channel, startUS: Int64, endUS: Int64, words: [Int] = []) {
        self.channel = channel
        self.startUS = startUS
        self.endUS = endUS
        self.words = words
    }
}

/// Word-level snapshot of a completed recording (or cut piece) for quote attribution and pre-commit verification.
public struct RecordingTimeline: Equatable, Sendable {
    public let meetingID: UUID
    public let durationUS: Int64
    public let ranges: [RecordingSourceRange]
    public let words: [RecordingWord]
    public let lines: [RecordingLineSpan]

    public init(meetingID: UUID, durationUS: Int64, ranges: [RecordingSourceRange],
                words: [RecordingWord], lines: [RecordingLineSpan] = []) {
        self.meetingID = meetingID
        self.durationUS = durationUS
        self.ranges = ranges
        self.words = words
        self.lines = lines
    }

    /// Maps a local timestamp in this recording/piece to the original unedited timeline.
    public func localToSource(_ localUS: Int64) -> Int64? {
        guard localUS >= 0 else { return nil }
        for range in ranges where localUS >= range.localStartUS && localUS < range.localEndUS {
            return range.sourceStartUS + (localUS - range.localStartUS)
        }
        return nil
    }

    /// Maps an original-timeline timestamp to the local timeline of this recording/piece.
    public func sourceToLocal(_ sourceUS: Int64) -> Int64? {
        for range in ranges where sourceUS >= range.sourceStartUS && sourceUS < range.sourceEndUS {
            return range.localStartUS + (sourceUS - range.sourceStartUS)
        }
        return nil
    }

    /// The words of `channel` as the transcript shows them: the words of its lines in line order,
    /// so a quote copied from a line matches even when another voice's short reply sits between
    /// its words. Without line word numbers every word of the channel is used.
    public func shownWords(channel: Channel) -> [RecordingWord] {
        let channelWords = words.filter { $0.channel == channel }
        let channelLines = lines.filter { $0.channel == channel }
        guard !channelLines.isEmpty, channelLines.allSatisfy({ !$0.words.isEmpty }),
              channelWords.allSatisfy({ $0.number >= 0 }) else { return channelWords }
        let byNumber = Dictionary(channelWords.map { ($0.number, $0) }, uniquingKeysWith: { first, _ in first })
        return channelLines.sorted { $0.startUS < $1.startUS }.flatMap { line in line.words.compactMap { byNumber[$0] } }
    }

    /// The transcript line covering `localUS` on `channel`, if any.
    public func lineStartUS(at localUS: Int64, channel: Channel) -> Int64? {
        if let containing = lines.first(where: { $0.channel == channel && $0.startUS <= localUS && localUS <= $0.endUS }) {
            return containing.startUS
        }
        return lines.last(where: { $0.channel == channel && $0.startUS <= localUS })?.startUS
            ?? lines.first(where: { $0.channel == channel })?.startUS
    }
}

extension MeetingStore {
    /// Reads the word-level timeline of a completed recording, a stored cut piece,
    /// or the pre-edit shadow tables (`original: true`) while an edit is pending Meet commit.
    public func recordingTimeline(_ meeting: UUID, piece: UUID? = nil, original: Bool = false) async throws -> RecordingTimeline? {
        try await Self.io {
            try disk.db.read { db in
                try Self.readRecordingTimeline(meeting, piece: piece, original: original, in: db)
            }
        }
    }

    static func readRecordingTimeline(_ meeting: UUID, piece: UUID?, original: Bool, in db: Database) throws -> RecordingTimeline? {
        let meetingKey = meeting.uuidString
        guard let runRow = try Row.fetchOne(db, sql: """
            SELECT id, echo FROM visibleRuns WHERE meeting=? AND status='complete'
            """, arguments: [meetingKey]),
              let runString = runRow["id"] as String?,
              let runID = UUID(uuidString: runString) else { return nil }
        let echo = runRow["echo"] as String?
        let micChannel = echo?.isEmpty == false ? "micClean" : "mic"

        let useOriginal = try original && db.tableExists("original_words")
        let rangesTable = useOriginal ? "original_recordingRanges" : "recordingRanges"
        let pieceKey = piece?.uuidString ?? ""
        let rawRanges: [MeetingDatabase.SourceRange]
        if try db.tableExists(rangesTable) {
            rawRanges = try Row.fetchAll(db, sql: """
                SELECT origin, startUS, endUS, frames FROM \(rangesTable)
                WHERE meeting=? AND piece=? ORDER BY startUS
                """, arguments: [meetingKey, pieceKey]).map {
                MeetingDatabase.SourceRange(origin: $0["origin"], startUS: $0["startUS"], endUS: $0["endUS"], frames: $0["frames"])
            }
        } else {
            rawRanges = []
        }

        let durationUS: Int64
        let sourceRanges: [RecordingSourceRange]
        if !rawRanges.isEmpty {
            var local: Int64 = 0
            sourceRanges = rawRanges.map { range in
                let length = range.span.durationUS
                defer { local += length }
                return RecordingSourceRange(localStartUS: local, sourceStartUS: range.startUS, durationUS: length)
            }
            durationUS = local
        } else if piece != nil {
            return nil
        } else {
            let maxWordEnd = try Int64.fetchOne(db, sql: """
                SELECT max(endUS) FROM \(useOriginal ? "original_words" : "words") WHERE run=?
                """, arguments: [runString]) ?? 0
            let tracksTable = try (useOriginal && db.tableExists("original_tracks")) ? "original_tracks" : "tracks"
            let tracked = try Int64.fetchOne(db, sql: """
                SELECT max(confirmed) FROM \(tracksTable) WHERE meeting=?
                """, arguments: [meetingKey]) ?? 0
            let reviewDuration = useOriginal ? 0 : (try Int64.fetchOne(db, sql: """
                SELECT \(ReviewMetrics.durationSQL) FROM meetingNumbers n WHERE n.meeting=?
                """, arguments: [meetingKey]) ?? 0)
            durationUS = max(tracked, reviewDuration, maxWordEnd)
            sourceRanges = durationUS > 0 ? [RecordingSourceRange(localStartUS: 0, sourceStartUS: 0, durationUS: durationUS)] : []
        }

        let sourceTime: (Int64) -> Int64 = { localUS in
            for range in sourceRanges where localUS >= range.localStartUS && localUS < range.localEndUS {
                return range.sourceStartUS + (localUS - range.localStartUS)
            }
            return sourceRanges.last.map { $0.sourceEndUS } ?? localUS
        }

        let micWords = try Self.numberedWords(db, run: runString, channel: micChannel, piece: piece, original: useOriginal)
        let remoteWords = try Self.numberedWords(db, run: runString, channel: "remote", piece: piece, original: useOriginal)
        var words: [RecordingWord] = []
        words.reserveCapacity(micWords.count + remoteWords.count)
        for (number, word) in micWords {
            words.append(RecordingWord(channel: .mic, text: word.text, startUS: word.span.startUS,
                                       endUS: word.span.endUS, sourceStartUS: sourceTime(word.span.startUS), number: number))
        }
        for (number, word) in remoteWords {
            words.append(RecordingWord(channel: .remote, text: word.text, startUS: word.span.startUS,
                                       endUS: word.span.endUS, sourceStartUS: sourceTime(word.span.startUS), number: number))
        }

        let key = ReviewKey(meetingID: meeting, runID: runID)
        let lineSpans: [RecordingLineSpan]
        if useOriginal && piece == nil {
            let turns = try Self.sourceTurns(key, db, original: true)
            let edits = try Self.corrections(db, run: runString, turns: turns, lastRemote: remoteWords.last?.number, original: true)
            let transcript = TranscriptLines.build(turns: turns, microphone: micWords, remote: remoteWords,
                                                   corrections: edits.map(\.edit))
            lineSpans = transcript.lines.map { RecordingLineSpan(channel: $0.channel, startUS: $0.span.startUS, endUS: $0.span.endUS, words: $0.words) }
        } else {
            let transcript = try Self.readLines(key, db, piece: piece).transcript
            lineSpans = transcript.lines.map { RecordingLineSpan(channel: $0.channel, startUS: $0.span.startUS, endUS: $0.span.endUS, words: $0.words) }
        }

        return RecordingTimeline(meetingID: meeting, durationUS: durationUS, ranges: sourceRanges,
                                 words: words, lines: lineSpans)
    }
}
