import Foundation

// The address of a transcript line. A promise stores its
// meeting, a second and a quote; the line itself is found from the transcript
// text at display time, so Plaud re-imports never need a migration.

/// The transcript line a promise points at.
public struct PromiseAnchor: Equatable, Sendable {
    /// `TranscriptUtterance.id`: the line's position in the parsed transcript.
    public let utterance: Int
    public let speaker: String
    /// The line's own `mm:ss` heading and its seconds.
    public let timecode: String
    public let seconds: Int
    /// true when the quote was found in this line (rules 1-2), false for the
    /// only line of the second (rule 3).
    public let quoteFound: Bool
}

/// One parse of a transcript, reused for every promise of the meeting (long
/// recordings have up to ~1300 lines).
public struct PromiseTranscriptIndex: Sendable {
    struct Line: Sendable {
        let id: Int
        let speaker: String
        let timecode: String
        let seconds: Int
        /// Normalized words padded with spaces, so a quote matches whole words only.
        let text: String
    }
    let lines: [Line]
    /// Allowed distance between the named second and the line's heading.
    static let proofWindow = 2

    /// nil when the text is not Since's own `**Name** · mm:ss` transcript.
    public init?(transcript: String) {
        guard let utterances = TranscriptUtterance.parse(transcript) else { return nil }
        self.init(utterances)
    }
    init(_ utterances: [TranscriptUtterance]) {
        lines = utterances.compactMap { utterance in
            Self.seconds(utterance.timecode).map {
                Line(id: utterance.id, speaker: utterance.speaker, timecode: utterance.timecode, seconds: $0,
                     text: " " + Self.normalize(utterance.content) + " ")
            }
        }
    }

    /// Navigation, the line under the transcript and `get_promise.anchor`:
    /// 1) the same second and the quote; 2) the quote closest to the second
    /// (earlier on a tie); 3) the only line of that second; else no anchor.
    public func locate(at seconds: Int, quote: String) -> PromiseAnchor? {
        let words = Self.normalize(quote), needle = " " + words + " "
        if !words.isEmpty {
            if let line = lines.first(where: { $0.seconds == seconds && $0.text.contains(needle) }) { return anchor(line, found: true) }
            let matches = lines.filter { $0.text.contains(needle) }
            if let line = matches.min(by: { abs($0.seconds - seconds) < abs($1.seconds - seconds) }) { return anchor(line, found: true) }
        }
        let same = lines.filter { $0.seconds == seconds }
        if same.count == 1 { return anchor(same[0], found: false) }
        return nil
    }

    /// Agent proof: the quote is inside a line whose heading is at most 2 s
    /// away from the named second. No "only line of the second" fallback. Any length
    /// works (`N4`): whole words inside a line 2 s from `at` keep a short quote exact.
    public func verifies(at seconds: Int, quote: String) -> Bool {
        let words = Self.normalize(quote), needle = " " + words + " "
        guard !words.isEmpty else { return false }
        return lines.contains { abs($0.seconds - seconds) <= Self.proofWindow && $0.text.contains(needle) }
    }

    /// Anchored promises keyed by line id, for the small line under a transcript line.
    public func marks(for promises: [PromiseRecord]) -> [Int: [PromiseRecord]] {
        var result: [Int: [PromiseRecord]] = [:]
        for promise in promises {
            guard promise.quoteState.isVisible, let at = promise.quoteAt, let anchor = locate(at: at, quote: promise.quote) else { continue }
            result[anchor.utterance, default: []].append(promise)
        }
        return result
    }

    private func anchor(_ line: Line, found: Bool) -> PromiseAnchor {
        PromiseAnchor(utterance: line.id, speaker: line.speaker, timecode: line.timecode, seconds: line.seconds, quoteFound: found)
    }

    /// `mm:ss` (minutes may exceed 59) or `h:mm:ss`.
    public static func seconds(_ timecode: String) -> Int? {
        let parts = timecode.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else { return nil }
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == parts.count, numbers.dropFirst().allSatisfy({ $0 < 60 }) else { return nil }
        return numbers.reduce(0) { $0 * 60 + $1 }
    }
    /// `m:ss`, or `h:mm:ss` from an hour on.
    public static func timecode(_ seconds: Int) -> String {
        let s = max(0, seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
    /// Case and diacritics folded, markup and punctuation dropped, spaces collapsed.
    static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }
}
