/// Read-time projection of stored turns. Word numbers belong to their channel and run.
package struct TranscriptLines: Equatable, Sendable {
    package typealias NumberedWord = (number: Int, word: TimedWord)

    package enum Author: Hashable, Sendable {
        case me, voice(Int), unknown, person(String)
    }

    package struct Correction: Sendable {
        package let words: ClosedRange<Int>
        package let person: String
        package let selectedWords: [Int]?

        package init(words: ClosedRange<Int>, person: String, selectedWords: [Int]? = nil) {
            self.words = words
            self.person = person
            self.selectedWords = selectedWords
        }
    }

    package struct SpeakerSpan: Equatable, Sendable {
        package let speaker: Speaker
        package let span: Span
    }

    package struct Line: Equatable, Sendable {
        package let channel: Channel
        package let firstWord: Int
        package let lastWord: Int
        package var id: String { "\(channel.rawValue)-\(firstWord)" }
        package let span: Span
        package let speaker: Speaker
        package var turn: Turn {
            Turn(id: id, span: span, speaker: speaker, text: text, overlap: overlap, channel: channel)
        }
        package let author: Author
        package let text: String
        package let overlap: Bool
        /// Channel word numbers that make up `text`, in order; other voices' hidden words are excluded.
        package let words: [Int]
        /// Original diarizer speaker spans inside this line (a merged edited line can span multiple voices).
        package let speakerSpans: [SpeakerSpan]
    }

    package struct HiddenPiece: Equatable, Sendable {
        package let channel: Channel
        package let firstWord: Int
        package let lastWord: Int
        package let wordCount: Int
        package let durationUS: Int64
    }

    package let lines: [Line]
    package let hidden: [HiddenPiece]
    package let correctedWordNumbers: [[Int]]

    private enum Threshold {
        static let pause: Int64 = 1_500_000
        static let shortWords = 2
        static let shortDuration: Int64 = 1_000_000
        static let target: Int64 = 30_000_000
        static let gap: Int64 = 300_000
        static let limit: Int64 = 34_000_000
    }

    /// A short reply with one of these words answers the other speaker and stays visible.
    private static let answers: Set<String> = ["да", "нет", "не", "ок", "yes", "no", "ok"]

    fileprivate struct Word {
        let offset: Int
        let sourceStart: Int
        let number: Int
        let token: TimedWord
        let channel: Channel
        let speaker: Speaker
        var author: Author
        let filler: Bool
        var start: Int64 { token.span.startUS }
        var end: Int64 { token.span.endUS }
    }

    private static func words(_ input: [NumberedWord], channel: Channel, turns: [Turn], excluding: Set<Int> = []) -> [Word] {
        var starts: [Int: Speaker] = [:]
        let prefix = channel.rawValue + "-"
        for turn in turns where turn.channel == channel && turn.id.hasPrefix(prefix) {
            guard let number = Int(turn.id.dropFirst(prefix.count)) else { continue }
            starts[number] = channel == .mic ? .me : turn.speaker
        }
        var sourceStart = 0
        var speaker: Speaker?
        var result: [Word] = []
        let fillerPattern = /м{2,}|х+м+|э+м+|m{2,}|h+m+|u+h+|u+m+|m+h+m+/
        for (number, word) in input.sorted(by: { $0.number < $1.number }) {
            if let sourceSpeaker = starts[number] {
                sourceStart = number
                speaker = sourceSpeaker
            }
            guard let speaker, !excluding.contains(number) else { continue }
            let spelling = word.text.lowercased().filter { $0.isLetter || $0.isNumber }
            let filler = spelling.isEmpty || spelling.wholeMatch(of: fillerPattern) != nil
            let author: Author = switch speaker {
            case .me: .me
            case .remote(let voice): .voice(voice)
            case .unknown: .unknown
            }
            result.append(Word(offset: result.count, sourceStart: sourceStart, number: number, token: word, channel: channel, speaker: speaker, author: author, filler: filler))
        }
        return result
    }

    /// Replay in insertion order. Publication can require an exact match before applying an edit.
    package struct RemoteEdits {
        fileprivate var words: [Word]
        private let offsets: [Int: Int]
        package var authors: [Author] { words.map(\.author) }

        package init(turns: [Turn], remote: [NumberedWord]) {
            words = TranscriptLines.words(remote, channel: .remote, turns: turns)
            offsets = Dictionary(uniqueKeysWithValues: words.map { ($0.number, $0.offset) })
        }

        @discardableResult
        package mutating func apply(_ correction: Correction, matching expected: [Int]? = nil) -> [Int] {
            guard let start = offsets[correction.words.lowerBound] else { return [] }
            var selected: [Int] = []
            if let exact = correction.selectedWords {
                selected = exact.compactMap { offsets[$0] }
                guard selected.count == exact.count else { return [] }
            } else {
                let author = words[start].author
                for index in start..<words.count {
                    let word = words[index]
                    if word.number > correction.words.upperBound { break }
                    if word.author == author { selected.append(index) }
                }
            }
            let numbers = selected.map { words[$0].number }
            if let expected, numbers != expected { return [] }
            for index in selected { words[index].author = .person(correction.person) }
            return numbers
        }
    }

    /// A nonempty slice of one author's substantive words; fillers cannot affect its bounds.
    private struct Piece {
        var words: ArraySlice<Word>
        var end: Int64
        var first: Word { words[words.startIndex] }
        var last: Word { words[words.endIndex - 1] }
        var duration: Int64 { end - first.start }
        var short: Bool { words.count <= Threshold.shortWords && duration <= Threshold.shortDuration }
        var corrected: Bool {
            if case .person = first.author { return true }
            return false
        }
        var answers: Bool {
            words.contains { TranscriptLines.answers.contains($0.token.text.lowercased().filter(\.isLetter)) }
        }

        static func split(_ words: ArraySlice<Word>,
                          before: (_ first: Word, _ end: Int64, _ next: Word) -> Bool) -> [Self] {
            guard let first = words.first else { return [] }
            var result: [Self] = []
            var start = words.startIndex
            var end = first.end
            for i in words.indices.dropFirst() {
                if before(words[start], end, words[i]) {
                    result.append(Self(words: words[start..<i], end: end))
                    start = i
                    end = words[i].end
                } else {
                    end = max(end, words[i].end)
                }
            }
            result.append(Self(words: words[start...], end: end))
            return result
        }

        static func ordered(_ lhs: Self, _ rhs: Self) -> Bool {
            (lhs.first.start, lhs.first.channel.rawValue, lhs.first.number)
                < (rhs.first.start, rhs.first.channel.rawValue, rhs.first.number)
        }
    }

    private static func speakerRuns(_ words: [Word]) -> [Piece] {
        let speech = words.filter { !$0.filler }.sorted {
            ($0.start, $0.channel.rawValue, $0.number) < ($1.start, $1.channel.rawValue, $1.number)
        }
        let stretches = Piece.split(speech[...]) { first, end, next in
            first.author != next.author || next.start - end >= Threshold.pause
        }
        var runs: [Piece] = []
        var runOfStretch: [Int] = []
        var previousStretch: [Author: Int] = [:]
        for (i, stretch) in stretches.enumerated() {
            let first = stretch.first
            var run = runs.count
            if let previous = previousStretch[first.author] {
                let priorRun = runOfStretch[previous]
                let end = runs[priorRun].end
                let changedSource = stretches[previous].last.sourceStart != first.sourceStart
                // A complete answer in the gap ends the old phrase. Two separate
                // source asides are also independent if the earlier speaker took
                // the floor again between them. Confidence cuts alone join.
                let interrupted = first.start - end >= Threshold.pause || ((previous + 1)..<i).contains { j in
                    let other = stretches[j]
                    if !other.short && other.first.start >= end && other.end <= first.start { return true }
                    return changedSource && runs[runOfStretch[j]].first.start < runs[priorRun].first.start
                        && other.last.start >= end && other.first.start < first.start
                }
                if !interrupted { run = priorRun }
            }
            if run == runs.count {
                runs.append(stretch)
            } else {
                runs[run].words.append(contentsOf: stretch.words)
                runs[run].end = max(runs[run].end, stretch.end)
            }
            runOfStretch.append(run)
            previousStretch[first.author] = i
        }
        return runs
    }

    private static func pieces(_ words: [Word]) -> (shown: [Piece], hidden: [HiddenPiece]) {
        let runs = speakerRuns(words)
        // A long answer interrupts either channel. An edit boundary splits words
        // on the edited channel, including a short phrase straddling that edit.
        let longStarts = runs.filter { !$0.short }.map(\.first.start).sorted()
        let editStarts = runs.filter(\.corrected).map(\.first.start).sorted()
        // A visible answer of another Mac voice splits the line around it, so each
        // line stays one stretch of its channel for quotes and playback.
        let answerStarts = runs.filter { $0.first.channel == .remote && $0.short && $0.answers }.map(\.first.start)
        let remoteBreaks = (longStarts + editStarts + answerStarts).sorted()
        let candidates = runs.flatMap { run in
            let cuts: [Int64]
            if run.first.channel == .remote {
                cuts = run.short ? editStarts : remoteBreaks
            } else {
                cuts = run.short ? [] : longStarts
            }
            var cursor = firstCut(after: run.first.start, in: cuts)
            return Piece.split(run.words) { first, end, next in
                if cursor < cuts.count && cuts[cursor] <= next.start {
                    while cursor < cuts.count && cuts[cursor] <= next.start { cursor += 1 }
                    return true
                }
                return max(end, next.end) - first.start > Threshold.limit
                    || (next.start - first.start >= Threshold.target && next.start - end >= Threshold.gap)
            }.map { (piece: $0, canHide: run.short && !run.corrected && !$0.answers) }
        }.sorted { Piece.ordered($0.piece, $1.piece) }

        var shown: [Piece] = []
        var hidden: [HiddenPiece] = []
        var enclosing: [Piece] = []
        for (piece, canHide) in candidates {
            enclosing.removeAll { $0.last.start <= piece.first.start }
            if canHide && enclosing.contains(where: {
                $0.first.author != piece.first.author && $0.first.start < piece.first.start && $0.last.start >= piece.end
            }) {
                hidden.append(HiddenPiece(channel: piece.first.channel, firstWord: piece.first.number,
                                          lastWord: piece.last.number, wordCount: piece.words.count, durationUS: piece.duration))
            } else {
                shown.append(piece)
                enclosing.append(piece)
            }
        }
        return (shown, hidden)
    }

    private static func firstCut(after start: Int64, in cuts: [Int64]) -> Int {
        var low = 0, high = cuts.count
        while low < high {
            let mid = low + (high - low) / 2
            if cuts[mid] <= start { low = mid + 1 } else { high = mid }
        }
        return low
    }

    // Both lists have ordered starts. The first opposite word that hasn't ended is
    // sufficient, even when ends are nested or two intervals only touch.
    private static func overlapping(_ words: [Word], with other: [Word]) -> Set<Int> {
        var cursor = 0
        var numbers: Set<Int> = []
        for word in words {
            while cursor < other.count && other[cursor].end <= word.start { cursor += 1 }
            if cursor < other.count && other[cursor].start < word.end { numbers.insert(word.number) }
        }
        return numbers
    }

    package static func build(turns: [Turn], microphone: [NumberedWord], remote: [NumberedWord],
                              corrections: [Correction] = [], boundaries: [Int64] = []) -> Self {
        let orderedMic = microphone.sorted { $0.number < $1.number }
        let repeated = Transcript.repeatedMicrophoneIndices(microphone: orderedMic.map(\.word), mac: remote.map(\.word))
        let excludedMic = Set(repeated.map { orderedMic[$0].number })
        let mic = words(orderedMic, channel: .mic, turns: turns, excluding: excludedMic)
        var edits = RemoteEdits(turns: turns, remote: remote)
        let selected = corrections.map { edits.apply($0) }
        let mac = edits.words
        // Keep original word numbers for playback, corrections and promise links.
        let (shown, hidden): ([Piece], [HiddenPiece])
        if boundaries.isEmpty {
            (shown, hidden) = pieces(mic + mac)
        } else {
            let sections = Dictionary(grouping: mic + mac) { firstCut(after: $0.start, in: boundaries) }
            let segments = sections.keys.sorted().map { pieces(sections[$0]!) }
            shown = segments.flatMap(\.shown)
            hidden = segments.flatMap(\.hidden)
        }
        let visible = shown.flatMap(\.words).sorted { $0.start < $1.start }
        let micSpeech = visible.filter { $0.channel == .mic }
        let macSpeech = visible.filter { $0.channel == .remote }
        let micOverlap = overlapping(micSpeech, with: macSpeech)
        let macOverlap = overlapping(macSpeech, with: micSpeech)
        let lines = shown.map { piece in
            let first = piece.first, last = piece.last
            let source = first.channel == .mic ? mic : mac
            let overlaps = first.channel == .mic ? micOverlap : macOverlap
            let shownWords = source[first.offset...last.offset].filter {
                $0.author == first.author && (!$0.filler || $0.end <= piece.end) && !$0.token.text.isEmpty
            }
            let text = shownWords.map(\.token.text).joined(separator: " ")
            // A single overlong source timestamp cannot be split at a word boundary.
            // Keep its text and ordinal once and bound its display/playback interval.
            let end = first.start + min(piece.duration, Threshold.limit)
            var speakerSpans: [SpeakerSpan] = []
            if var current = shownWords.first {
                var groupStart = current.start
                var groupEnd = min(end, current.end)
                for word in shownWords.dropFirst() {
                    if word.speaker == current.speaker {
                        groupEnd = max(groupEnd, min(end, word.end))
                    } else {
                        if let span = Span(groupStart, groupEnd) {
                            speakerSpans.append(SpeakerSpan(speaker: current.speaker, span: span))
                        }
                        current = word
                        groupStart = word.start
                        groupEnd = min(end, word.end)
                    }
                }
                if let span = Span(groupStart, groupEnd) {
                    speakerSpans.append(SpeakerSpan(speaker: current.speaker, span: span))
                }
            }
            return Line(channel: first.channel, firstWord: first.number, lastWord: last.number,
                        span: Span(first.start, end)!, speaker: first.speaker, author: first.author, text: text,
                        overlap: piece.words.contains { overlaps.contains($0.number) }, words: shownWords.map(\.number),
                        speakerSpans: speakerSpans)
        }
        return Self(lines: lines, hidden: hidden, correctedWordNumbers: selected)
    }
}
