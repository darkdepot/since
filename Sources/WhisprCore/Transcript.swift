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

    package static func attributedTurns(microphone: [TimedWord], mac: [TimedWord], activity: [Activity]) -> [AttributedTurn] {
        let mic = phrases(microphone, channel: .mic, activity: [], simultaneous: mac)
        let remote = phrases(mac, channel: .remote, activity: activity, simultaneous: microphone)
        return (mic + remote).sorted { ($0.turn.span.startUS, $0.turn.id) < ($1.turn.span.startUS, $1.turn.id) }
    }

    private static func phrases(_ words: [TimedWord], channel: Channel, activity: [Activity], simultaneous: [TimedWord]) -> [AttributedTurn] {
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
            guard !tokens.isEmpty, let span = Span(words[first].span.startUS, end) else { return }
            let turn = Turn(id: "\(channel.rawValue)-\(first)", span: span, speaker: author,
                            text: tokens.joined(separator: " "), overlap: overlap, channel: channel)
            result.append(AttributedTurn(turn: turn, guessed: channel == .remote ? !previousPassed : nil))
            tokens.removeAll(keepingCapacity: true)
            overlap = false
        }
        for (index, word) in words.enumerated() {
            let (speaker, passes) = channel == .mic ? (Speaker.me, true)
                : attribution.assignment(for: word.span, previous: author)
            if !tokens.isEmpty && (author != speaker || previousPassed != passes || word.span.startUS - end >= 750_000) {
                flush()
            }
            previousPassed = passes
            if tokens.isEmpty { first = index; author = speaker; end = word.span.endUS }
            end = max(end, word.span.endUS)
            overlap = overlap || overlaps(word.span)
            tokens.append(word.text)
        }
        flush()
        return result
    }
}
