import Foundation
import AppKit

/// Both transcript actions share the same speaker/time/body serialization.
struct TranscriptCopy {
    private enum Source {
        case unavailable
        case utterance(TranscriptUtterance)
        case transcript(String)
    }
    private let source: Source
    private let formatTranscript: (String) -> String
    var isAvailable: Bool {
        if case .unavailable = source { return false }
        return true
    }

    init(utterance: TranscriptUtterance) {
        source = .utterance(utterance)
        formatTranscript = Self.formatTranscript
    }
    init(transcript: NoteTranscript, error: String? = nil,
         formatTranscript: @escaping (String) -> String = TranscriptCopy.formatTranscript) {
        self.formatTranscript = formatTranscript
        guard error == nil, case .ready(let text) = transcript, !text.isEmpty else {
            source = .unavailable
            return
        }
        source = .transcript(text)
    }
    private static func formatTranscript(_ text: String) -> String {
        TranscriptUtterance.parse(text).map(Self.format) ?? text
    }
    private static func format(_ utterances: [TranscriptUtterance]) -> String {
        utterances.map { "\($0.speaker) · \($0.timecode)\n\($0.content)" }.joined(separator: "\n\n")
    }
    var text: String? {
        switch source {
        case .unavailable: nil
        case .utterance(let utterance): Self.format([utterance])
        case .transcript(let text): formatTranscript(text)
        }
    }
    @MainActor func perform(write: @MainActor (String) -> Void = { TranscriptCopy.writeToPasteboard($0) }) {
        if let text { write(text) }
    }
    @MainActor static func writeToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

struct TranscriptUtterance: Identifiable, Equatable, Sendable {
    let id: Int
    let speaker: String
    let timecode: String
    let content: String
    let accessibilityText: String
    /// Computed once per line: transcript rows read it on every body.
    let initials: String
    /// The same speaker as the line before: the row leaves out the avatar and name.
    let continuation: Bool

    init(id: Int, speaker: String, timecode: String, content: String, continuation: Bool = false) {
        self.id = id; self.speaker = speaker; self.timecode = timecode; self.content = content; self.continuation = continuation
        initials = NameInitials.of(speaker)
        accessibilityText = "\(speaker), \(timecode), \(Self.plainText(content))"
    }
    /// Spoken lines are almost always plain prose: skip Foundation's Markdown parse
    /// (most of the cost of opening a long transcript) unless the line could hold markup.
    static func plainText(_ content: String) -> String {
        guard let first = content.first, let last = content.last, !first.isWhitespace, !last.isWhitespace,
              !first.isNumber, !"-+=>".contains(first),
              !content.contains(where: { $0.isNewline || "*_`[]<>&\\#!~|".contains($0) }) else {
            return SearchText(content).displayPlainText.text
        }
        return content
    }

    /// Parses only Since's own speaker/timecode headings. The caller falls back
    /// to Markdown for any other document, retaining the complete source text.
    static func parse(_ text: String) -> [TranscriptUtterance]? {
        guard let pattern = try? NSRegularExpression(pattern: #"(?m)^\*\*((?:\\.|[^\\\n])+?)\*\* · ([0-9]+:[0-5][0-9])\r?$"#) else { return nil }
        let matches = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard let first = matches.first, first.range.location == 0 else { return nil }
        var result: [TranscriptUtterance] = []
        for (index, match) in matches.enumerated() {
            guard let heading = Range(match.range, in: text), let name = Range(match.range(at: 1), in: text),
                  let time = Range(match.range(at: 2), in: text) else { return nil }
            let end: String.Index
            if index + 1 < matches.count {
                guard let next = Range(matches[index + 1].range, in: text) else { return nil }
                end = next.lowerBound
            } else { end = text.endIndex }
            let body = String(text[heading.upperBound..<end]).trimmingCharacters(in: .newlines)
            guard !body.isEmpty else { return nil }
            let speaker = String(text[name]).replacingOccurrences(of: #"\*"#, with: "*").replacingOccurrences(of: #"\\"#, with: #"\"#)
            result.append(.init(id: index, speaker: speaker, timecode: String(text[time]), content: body,
                                continuation: result.last?.speaker == speaker))
        }
        return result
    }
}

/// What the transcript observation delivers: the text and its parsed lines.
struct TranscriptKey: Equatable, Sendable {
    let id: UUID
    let text: String
    let hash: String
    /// The note's status is `none`: Plaud has no transcript for it.
    var unavailable = false
}
struct PreparedTranscript: Equatable, Sendable {
    let transcript: NoteTranscript
    let utterances: [TranscriptUtterance]?
    static let cache = TranscriptParseCache()
}
/// A few recent parses by note id + transcript hash (text length when no hash is stored).
final class TranscriptParseCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(key: String, value: PreparedTranscript)] = []
    private let capacity = 4
    func prepared(_ key: TranscriptKey) -> PreparedTranscript {
        guard !key.text.isEmpty else { return PreparedTranscript(transcript: key.unavailable ? .unavailable : .processing, utterances: nil) }
        let cacheKey = key.id.uuidString + ":" + (key.hash.isEmpty ? "len\(key.text.utf16.count)" : key.hash)
        if let hit = lock.withLock({ entries.first { $0.key == cacheKey }?.value }), hit.transcript == .ready(key.text) { return hit }
        let value = PreparedTranscript(transcript: .ready(key.text), utterances: TranscriptUtterance.parse(key.text))
        lock.withLock {
            entries.removeAll { $0.key == cacheKey }
            entries.insert((cacheKey, value), at: 0)
            if entries.count > capacity { entries.removeLast() }
        }
        return value
    }
    func removeAll() { lock.withLock { entries.removeAll() } }
}

enum DisplayFormat {
    static func relative(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        guard seconds.isFinite else { return "just now" }
        if seconds < 60 { return "just now" }
        let scale: Double = seconds < 3_600 ? 60 : seconds < 86_400 ? 3_600 : 86_400
        guard let value = Int(exactly: (seconds / scale).rounded(.down)) else { return "a long time ago" }
        return "\(value)\(scale == 60 ? "m" : scale == 3_600 ? "h" : "d") ago"
    }
    static func period(_ range: ImportDateRange, timeZone: TimeZone) -> String {
        let format = DateFormatter(); format.locale = Locale(identifier: "en_US_POSIX"); format.timeZone = timeZone
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone; format.calendar = calendar
        format.dateFormat = calendar.component(.year, from: range.from) == calendar.component(.year, from: range.through) ? "MMM d" : "MMM d, yyyy"
        let from = format.string(from: range.from)
        format.dateFormat = "MMM d, yyyy"
        return from + " – " + format.string(from: range.through)
    }
}
