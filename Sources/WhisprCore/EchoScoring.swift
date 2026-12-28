import Foundation

/// Scenario times and aligned recognition times share a microsecond clock.
public struct EchoEvent: Codable, Sendable {
    public enum Source: String, Codable, Sendable { case owner, remote, mac }
    public enum Kind: String, Codable, Sendable {
        case remoteOnly, ownerOnly, overlap, simultaneous, distorted, music, signal, voiceNotification
    }
    public let source: Source
    public let kind: Kind
    public let text: String
    public let startUS: Int64
    public let endUS: Int64

    public init(_ source: Source, _ kind: Kind, _ text: String, _ start: Int64, _ end: Int64) {
        self.source = source
        self.kind = kind
        self.text = text
        startUS = start
        endUS = end
    }
}

public struct EchoWord: Sendable {
    public let text: String
    public let startUS: Int64
    public let endUS: Int64

    public init(_ text: String, _ start: Int64, _ end: Int64) {
        self.text = text
        startUS = start
        endUS = end
    }
}

public enum EchoScoring {
    public struct Score: Sendable {
        /// Key: scenario event index. Value: index in this variant's microphone words.
        public let ownerPairs: [Int: Int]
        public let echo: [Int]
        public let unresolved: [Int]
        public let recognitionErrors: [Int]
        public let simultaneousOK: Bool
        public var leakage: Int { echo.count + unresolved.count }
    }

    static func normalizedSpelling(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "ё", with: "е")
    }

    public static func normalized(_ text: String) -> String {
        normalizedSpelling(text).filter(\.isLetter)
    }

    private static func same(_ event: String, _ word: String) -> Bool {
        let expected = normalized(event), actual = normalized(word)
        return !actual.isEmpty && (expected == actual || (expected == "дада" && actual == "да"))
    }

    public static func isAnswer(_ event: EchoEvent) -> Bool {
        event.source == .owner && ["да", "дада", "ага", "угу"].contains(normalized(event.text))
    }

    private struct Candidate {
        let event: Int
        let word: Int
        let delta: Int64
    }

    private static func pairs(_ events: [EchoEvent], source: EchoEvent.Source, words: [EchoWord],
                              tolerance: Int64, allowed: (EchoEvent, EchoWord) -> Bool) -> [Int: Int] {
        var candidates: [Candidate] = []
        for (i, event) in events.enumerated() where event.source == source {
            for (j, word) in words.enumerated() {
                let delta = abs(word.startUS - event.startUS)
                if delta <= tolerance && same(event.text, word.text) && allowed(event, word) {
                    candidates.append(Candidate(event: i, word: j, delta: delta))
                }
            }
        }
        candidates.sort { ($0.delta, $0.event, $0.word) < ($1.delta, $1.event, $1.word) }
        var result: [Int: Int] = [:], used = Set<Int>()
        for pair in candidates where result[pair.event] == nil && used.insert(pair.word).inserted {
            result[pair.event] = pair.word
        }
        return result
    }

    public static func median(_ sorted: [Int64]) -> Int64 {
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? sorted[mid - 1] + (sorted[mid] - sorted[mid - 1]) / 2 : sorted[mid]
    }

    public static func offset(events: [EchoEvent], source: EchoEvent.Source, words: [EchoWord]) -> Int64? {
        let matched = pairs(events, source: source, words: words, tolerance: 1_000_000) { _, _ in true }
        let deltas = matched.map { words[$0.value].startUS - events[$0.key].startUS }.sorted()
        guard deltas.count >= 20 else { return nil }
        let half = deltas.count / 2
        guard median(Array(deltas.suffix(half))) - median(Array(deltas.prefix(half))) <= 100_000 else { return nil }
        return median(deltas)
    }

    private static func contains(_ words: [EchoWord], _ text: String, at time: Int64, radius: Int64 = 400_000) -> Bool {
        words.contains { abs($0.startUS - time) <= radius && same(text, $0.text) }
    }

    public static func wordFilter(_ mic: [EchoWord], remote: [EchoWord]) -> [EchoWord] {
        mic.filter { !contains(remote, $0.text, at: $0.startUS, radius: 500_000) }
    }

    public static func score(events: [EchoEvent], mic: [EchoWord], remote: [EchoWord],
                             echoOnly: [EchoWord], headphones: [EchoWord], lagUS: Int64) -> Score {
        let owner = pairs(events, source: .owner, words: mic, tolerance: 400_000) { event, _ in
            event.kind != .simultaneous || !contains(echoOnly, event.text, at: event.startUS)
        }
        let assigned = Set(owner.values)
        let macEvents = events.filter { $0.source != .owner }
        let simultaneous = events.indices.filter { events[$0].source == .owner && events[$0].kind == .simultaneous }
        let simultaneousOK = !simultaneous.isEmpty && simultaneous.allSatisfy {
            owner[$0] != nil && contains(remote, events[$0].text, at: events[$0].startUS)
        }
        var echo: [Int] = [], unresolved: [Int] = [], errors: [Int] = []
        for (index, word) in mic.enumerated() where !assigned.contains(index) {
            let origin = word.startUS - lagUS
            let controlMatch = contains(echoOnly, word.text, at: word.startUS)
            let remoteMatch = contains(remote, word.text, at: origin)
            let eventMatch = macEvents.contains {
                $0.source == .mac && abs($0.startUS - origin) <= 400_000 && same($0.text, word.text)
            }
            // Include ASR onsets just after a marked word when its echo is identified.
            let onMac = macEvents.contains {
                word.startUS < $0.endUS && word.endUS > $0.startUS ||
                    origin < $0.endUS && word.endUS - lagUS > $0.startUS
            }
            guard onMac || remoteMatch || eventMatch || controlMatch else { continue }
            if controlMatch || remoteMatch || eventMatch { echo.append(index) }
            else if contains(headphones, word.text, at: word.startUS) { errors.append(index) }
            else { unresolved.append(index) }
        }
        return Score(ownerPairs: owner, echo: echo, unresolved: unresolved,
                     recognitionErrors: errors, simultaneousOK: simultaneousOK)
    }
}
