import Foundation

public enum Transcript {
    package struct AttributedTurn: Sendable {
        package let turn: Turn
        package let guessed: Bool?
    }

    /// Stable IDs use the first source-word index, including for a partial microphone result.
    public static func turns(microphone: [TimedWord], mac: [TimedWord], activity: [Activity]) -> [Turn] {
        attributedTurns(microphone: microphone, mac: mac, activity: activity).map(\.turn)
    }

    private enum PhraseRepeat {
        static let minimumWords = 3
        static let maxStartDeltaUS: Int64 = 500_000
    }

    private static func normalizedWord(_ text: String) -> String {
        EchoScoring.normalizedSpelling(text).filter { $0.isLetter || $0.isNumber }
    }

    /// Indices in `microphone` belonging to any run of at least 3 consecutive words
    /// matching `mac` words in the same order with each start time within 0.5 s.
    package static func repeatedMicrophoneIndices(microphone: [TimedWord], mac: [TimedWord]) -> Set<Int> {
        let minWords = PhraseRepeat.minimumWords
        guard microphone.count >= minWords, mac.count >= minWords else { return [] }
        let orderedMac = mac.sorted { $0.span.startUS < $1.span.startUS }
        var macByText: [String: [Int]] = [:]
        for (index, word) in orderedMac.enumerated() {
            let key = normalizedWord(word.text)
            guard !key.isEmpty else { continue }
            macByText[key, default: []].append(index)
        }
        guard !macByText.isEmpty else { return [] }
        let micKeys = microphone.map { normalizedWord($0.text) }
        var repeated: Set<Int> = []
        let limit = PhraseRepeat.maxStartDeltaUS

        func nextMacIndex(matching key: String, after previous: Int, near time: Int64) -> Int? {
            guard !key.isEmpty, let indices = macByText[key] else { return nil }
            var low = 0, high = indices.count
            while low < high {
                let mid = low + (high - low) / 2
                let idx = indices[mid]
                if idx <= previous || orderedMac[idx].span.startUS - time < -limit {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            guard low < indices.count else { return nil }
            let candidate = indices[low]
            return orderedMac[candidate].span.startUS - time <= limit ? candidate : nil
        }

        // Every word in a valid run of length >= 3 belongs to at least one valid window of length 3.
        for start in 0...(microphone.count - minWords) {
            var previousMac = -1
            var matched = true
            for offset in 0..<minWords {
                let index = start + offset
                guard let found = nextMacIndex(matching: micKeys[index], after: previousMac, near: microphone[index].span.startUS) else {
                    matched = false
                    break
                }
                previousMac = found
            }
            if matched {
                for offset in 0..<minWords { repeated.insert(start + offset) }
            }
        }
        return repeated
    }

    package static func attributedTurns(microphone: [TimedWord], mac: [TimedWord], activity: [Activity]) -> [AttributedTurn] {
        let repeated = repeatedMicrophoneIndices(microphone: microphone, mac: mac)
        let keptMic = microphone.enumerated().compactMap { repeated.contains($0.offset) ? nil : (index: $0.offset, word: $0.element) }
        let indexedMac = mac.enumerated().map { (index: $0.offset, word: $0.element) }
        let mic = phrases(keptMic, channel: .mic, activity: [], simultaneous: mac)
        let remote = phrases(indexedMac, channel: .remote, activity: activity, simultaneous: keptMic.map(\.word))
        return (mic + remote).sorted { ($0.turn.span.startUS, $0.turn.id) < ($1.turn.span.startUS, $1.turn.id) }
    }

    private static func phrases(_ words: [(index: Int, word: TimedWord)], channel: Channel, activity: [Activity], simultaneous: [TimedWord]) -> [AttributedTurn] {
        let attribution = Attribution(activity: activity)
        // Opposite-source words have ordered starts but may have nested ends.
        var longestEnd: Int64 = 0
        let ends = simultaneous.map { word in
            longestEnd = max(longestEnd, word.span.endUS)
            return longestEnd
        }
        func overlaps(_ span: Span) -> Bool {
            var low = 0, high = simultaneous.count
            while low < high {
                let mid = low + (high - low) / 2
                if simultaneous[mid].span.startUS < span.endUS { low = mid + 1 } else { high = mid }
            }
            return low > 0 && ends[low - 1] > span.startUS
        }
        var overlap = false
        var result: [AttributedTurn] = []
        var tokens: [String] = []
        var first = 0
        var end: Int64 = 0
        var author = Speaker.me
        var previousPassed = true
        func flush() {
            guard !tokens.isEmpty, let span = Span(words[first].word.span.startUS, end) else { return }
            let turn = Turn(id: "\(channel.rawValue)-\(words[first].index)", span: span, speaker: author,
                            text: tokens.joined(separator: " "), overlap: overlap, channel: channel)
            result.append(AttributedTurn(turn: turn, guessed: channel == .remote ? !previousPassed : nil))
            tokens.removeAll(keepingCapacity: true)
            overlap = false
        }
        for (offset, entry) in words.enumerated() {
            let word = entry.word
            let (speaker, passes) = channel == .mic ? (Speaker.me, true)
                : attribution.assignment(for: word.span, previous: author)
            if !tokens.isEmpty && (author != speaker || previousPassed != passes || word.span.startUS - end >= 750_000) {
                flush()
            }
            previousPassed = passes
            if tokens.isEmpty { first = offset; author = speaker; end = word.span.endUS }
            end = max(end, word.span.endUS)
            overlap = overlap || overlaps(word.span)
            tokens.append(word.text)
        }
        flush()
        return result
    }
}
