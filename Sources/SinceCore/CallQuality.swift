import Foundation

package struct CallTurn: Sendable {
    package let index: Int
    package let agent: String
    package let agentOrder: Int?
    package let text: String
    // A kill before the first played sample can leave a zero-length turn.
    package let span: Span?
    package let cut: Bool
    package let phrase: Bool

    package struct Delta: Decodable, Sendable {
        package let text: String
        package let startUS, endUS: Int64
    }

    package let assessedText: String?
    package let assessmentEndUS: Int64?

    package init(index: Int, agent: String, text: String, span: Span?, cut: Bool,
                 agentOrder: Int? = nil, cutUS: Int64? = nil, textTime: String? = nil, deltas: [Delta] = [],
                 wavEndUS: Int64? = nil, phrase: Bool = false) {
        self.index = index
        self.agent = agent
        self.agentOrder = agentOrder
        self.text = text
        self.span = span
        self.cut = cut
        self.phrase = phrase
        if cut && textTime != "ok" {
            assessedText = nil
            assessmentEndUS = nil
        } else if textTime == "ok" {
            let end = min(wavEndUS ?? .max, (cut ? cutUS : nil) ?? span?.endUS ?? 0)
            let tail = cut ? (cutUS ?? end) - 500_000 : Int64.max
            let omitted = deltas.filter { $0.endUS > end || $0.startUS >= tail }
            assessedText = deltas.filter { $0.endUS <= end && $0.startUS < tail }.map(\.text).joined()
            assessmentEndUS = min(end, omitted.first?.startUS ?? end)
        } else {
            assessedText = text
            assessmentEndUS = span?.endUS
        }
    }
}

package enum CallQuality {
    package static func percentage(_ count: Int, of total: Int) -> Double? {
        total > 0 ? 100 * Double(count) / Double(total) : nil
    }

    package struct Echo: Encodable, Sendable {
        package let duplicates, referenceWords, ownerWords, ownerOverAgent: Int
        package let percent: Double?
    }

    package static func tokens(_ text: String) -> [String] {
        EchoScoring.normalizedSpelling(text).split(whereSeparator: \.isWhitespace).compactMap { piece in
            let token = String(piece).filter { $0.isLetter || $0.isNumber }
            return token.isEmpty ? nil : token
        }
    }

    private static func includes(_ turn: CallTurn, _ time: Int64) -> Bool {
        guard let span = turn.span else { return false }
        return span.startUS <= time && time < span.endUS
    }

    package static func echo(_ mic: [TimedWord], remote: [TimedWord], turns: [CallTurn]) -> Echo {
        echoAndOwner(mic, remote: remote, turns: turns).echo
    }

    package static func echoAndOwner(_ mic: [TimedWord], remote: [TimedWord], turns: [CallTurn],
                                     ownerStartUS: Int64 = 0) -> (echo: Echo, owner: [TimedWord]) {
        let reference = turns.map { turn in
            guard turn.span != nil else { return [String]() }
            let words = turn.text.split(whereSeparator: \.isWhitespace).map(String.init)
            return EchoCardinals.groups(words).map(\.text)
        }
        let micOrder = mic.indices.sorted { mic[$0].span.startUS < mic[$1].span.startUS }
        let microphone = micOrder.map { mic[$0] }
        let mac = remote.sorted { $0.span.startUS < $1.span.startUS }
        func groups(in words: [TimedWord]) -> [EchoCardinals.Group] {
            EchoCardinals.groups(words.map(\.text)) { first, last, number in
                // Both tracks are sorted by onset, so the endpoints cover every word in the candidate.
                turns.indices.contains { row in
                    includes(turns[row], words[first].span.startUS) &&
                    includes(turns[row], words[last].span.startUS) &&
                    reference[row].contains(number)
                }
            }
        }
        let micGroups = groups(in: microphone)
        let macGroups = groups(in: mac)
        func timed(_ groups: [EchoCardinals.Group], _ words: [TimedWord]) -> [TimedWord] {
            groups.map { TimedWord(text: $0.text, span: words[$0.indices.lowerBound].span) }
        }
        let macWords = timed(macGroups, mac)
        let attribution = attributed(macWords, turns: turns, reference: reference,
                                     lastStarts: macGroups.map { mac[$0.indices.upperBound - 1].span.startUS })
        var available = reference.map { Dictionary($0.map { ($0, 1) }, uniquingKeysWith: +) }
        var echoes = Set<Int>()
        var duplicates = 0
        for pair in EchoWordCounts.pairs(timed(micGroups, microphone), remote: macWords, normalize: { $0 }) {
            let token = macWords[pair.remote].text
            guard let row = attribution[pair.remote],
                  let count = available[row][token], count > 0 else { continue }
            available[row][token] = count - 1
            echoes.formUnion(micOrder[micGroups[pair.mic].indices])
            duplicates += 1
        }
        let owners = mic.indices.filter { i in
            mic[i].span.startUS >= ownerStartUS && !echoes.contains(i) && !tokens(mic[i].text).isEmpty
        }
        let over = owners.filter { index in turns.contains { includes($0, mic[index].span.startUS) } }
        let total = reference.reduce(0) { $0 + $1.count }
        return (Echo(duplicates: duplicates, referenceWords: total, ownerWords: owners.count,
                    ownerOverAgent: over.count, percent: percentage(duplicates, of: total)), owners.map { mic[$0] })
    }

    package static func soloRanges(of turn: CallTurn, among turns: [CallTurn]) -> IndexSet {
        guard let span = turn.span else { return [] }
        var only = IndexSet(integersIn: Int(span.startUS)..<Int(span.endUS))
        for other in turns where other.index != turn.index {
            if let shared = other.span?.intersecting(span) {
                only.remove(integersIn: Int(shared.startUS)..<Int(shared.endUS))
            }
        }
        return only
    }

    package struct Voices: Sendable {
        package let voiceByAgent: [String: Int]
        package let correct, total, extra: Int
        package let wrongUS, totalUS: Int64
        package let errorPercent: Double?
    }

    package static func voices(_ speech: [ScoredSpeech], turns: [CallTurn]) -> Voices {
        let regions = turns.map { soloRanges(of: $0, among: turns) }
        let rows = zip(turns, regions).flatMap { turn, region in
            region.rangeView.map { ReferenceSpeech(span: Span(Int64($0.lowerBound), Int64($0.upperBound))!, person: turn.agent) }
        }
        let end = max(rows.map(\.span.endUS).max() ?? 0, speech.map(\.span.endUS).max() ?? 0)
        let reference = VoiceReference(people: Set(rows.map(\.person)), turns: rows, reviewed: [Span(0, end)].compactMap { $0 })
        let quality = reference.score(speech)
        let voiceTime = Dictionary(grouping: speech, by: \.voice).mapValues { segments in
            segments.reduce(into: IndexSet()) { $0.insert(integersIn: Int($1.span.startUS)..<Int($1.span.endUS)) }
        }
        var wrong: Int64 = 0, duration: Int64 = 0
        var correct = 0, total = 0
        for (turn, region) in zip(turns, regions) where !region.isEmpty {
            let covered = quality.voiceByPerson[turn.agent].flatMap { voiceTime[$0]?.intersection(region).count } ?? 0
            total += 1
            if covered > region.count / 2 { correct += 1 }
            duration += Int64(region.count)
            wrong += Int64(region.count - covered)
        }
        return Voices(voiceByAgent: quality.voiceByPerson, correct: correct, total: total,
                      extra: quality.extraVoices.count, wrongUS: wrong, totalUS: duration,
                      errorPercent: percentage(Int(wrong), of: Int(duration)))
    }

    package struct TextScore: Encodable, Sendable {
        package let edits, words, totalWords: Int
        package let evaluatedPercent: Double?
        package let status: String
        package let percent: Double?
    }

    package struct Alignment: Sendable, Equatable {
        package let edits: Int
        package let pairs: [(expected: Int, actual: Int)]

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.edits == rhs.edits && lhs.pairs.count == rhs.pairs.count &&
            zip(lhs.pairs, rhs.pairs).allSatisfy { $0.expected == $1.expected && $0.actual == $1.actual }
        }
    }

    package struct BenchmarkScore: Encodable, Sendable, Equatable {
        package let edits, words: Int
        package let vocabularyHits, vocabularyWords: Int
        package let englishHits, englishWords: Int
    }

    // Minimize Levenshtein edits first, then maximize exact-match pairs.
    // On remaining ties, backtrack from the end in order: match/substitution,
    // reference deletion, insertion.
    package static func align(_ expected: [String], _ actual: [String]) -> Alignment {
        let m = expected.count, n = actual.count
        let stride = n + 1
        var edits = [Int](repeating: 0, count: (m + 1) * stride)
        var matches = [Int](repeating: 0, count: (m + 1) * stride)
        if m > 0 { for i in 1...m { edits[i * stride] = i } }
        if n > 0 { for j in 1...n { edits[j] = j } }
        if m > 0 && n > 0 {
            for i in 1...m {
                let row = i * stride, previous = (i - 1) * stride
                let target = expected[i - 1]
                for j in 1...n {
                    let same = target == actual[j - 1]
                    var bestEdits = edits[previous + j - 1] + (same ? 0 : 1)
                    var bestMatches = matches[previous + j - 1] + (same ? 1 : 0)

                    let delEdits = edits[previous + j] + 1
                    let delMatches = matches[previous + j]
                    if delEdits < bestEdits || (delEdits == bestEdits && delMatches > bestMatches) {
                        bestEdits = delEdits
                        bestMatches = delMatches
                    }

                    let insEdits = edits[row + j - 1] + 1
                    let insMatches = matches[row + j - 1]
                    if insEdits < bestEdits || (insEdits == bestEdits && insMatches > bestMatches) {
                        bestEdits = insEdits
                        bestMatches = insMatches
                    }

                    edits[row + j] = bestEdits
                    matches[row + j] = bestMatches
                }
            }
        }
        var pairs: [(expected: Int, actual: Int)] = []
        var i = m, j = n
        while i > 0 || j > 0 {
            let currentEdits = edits[i * stride + j]
            let currentMatches = matches[i * stride + j]
            if i > 0 && j > 0 {
                let same = expected[i - 1] == actual[j - 1]
                let diagEdits = edits[(i - 1) * stride + j - 1] + (same ? 0 : 1)
                let diagMatches = matches[(i - 1) * stride + j - 1] + (same ? 1 : 0)
                if diagEdits == currentEdits && diagMatches == currentMatches {
                    if same { pairs.append((expected: i - 1, actual: j - 1)) }
                    i -= 1
                    j -= 1
                    continue
                }
            }
            if i > 0 {
                let delEdits = edits[(i - 1) * stride + j] + 1
                let delMatches = matches[(i - 1) * stride + j]
                if delEdits == currentEdits && delMatches == currentMatches {
                    i -= 1
                    continue
                }
            }
            j -= 1
        }
        pairs.reverse()
        return Alignment(edits: edits[m * stride + n], pairs: pairs)
    }

    package static func isEnglishToken(_ token: String) -> Bool {
        token.unicodeScalars.contains { ("a"..."z").contains($0) || ("A"..."Z").contains($0) }
    }

    package static func benchmark(_ remote: [TimedWord], turns: [CallTurn],
                                  vocabulary: [String]) -> BenchmarkScore {
        let stems = vocabulary.flatMap { tokens($0) }
        let owners = attributed(remote, turns: turns)
        let ordered = remote.indices.sorted { (remote[$0].span.startUS, $0) < (remote[$1].span.startUS, $1) }
        var edits = 0, words = 0
        var vocabularyHits = 0, vocabularyWords = 0
        var englishHits = 0, englishWords = 0
        for (row, turn) in turns.enumerated() where !turn.phrase {
            guard let text = turn.assessedText, let end = turn.assessmentEndUS else { continue }
            let reference = tokens(text)
            guard !reference.isEmpty else { continue }
            var actual: [String] = []
            for i in ordered where owners[i] == row && remote[i].span.startUS < end {
                actual.append(contentsOf: tokens(remote[i].text))
            }
            let alignment = align(reference, actual)
            let matched = Set(alignment.pairs.map(\.expected))
            words += reference.count
            edits += alignment.edits
            for (index, token) in reference.enumerated() {
                if stems.contains(where: { token.hasPrefix($0) }) {
                    vocabularyWords += 1
                    if matched.contains(index) { vocabularyHits += 1 }
                }
                if isEnglishToken(token) {
                    englishWords += 1
                    if matched.contains(index) { englishHits += 1 }
                }
            }
        }
        return BenchmarkScore(edits: edits, words: words,
                              vocabularyHits: vocabularyHits, vocabularyWords: vocabularyWords,
                              englishHits: englishHits, englishWords: englishWords)
    }

    // Minimize ordinary Levenshtein distance first. Among tied alignments prefer
    // the one with fewer charged edits after discounting scenario insertions.
    private struct EditCost: Comparable {
        var edits = 0, charged = 0
        func adding(charged: Bool = true) -> Self {
            Self(edits: edits + 1, charged: self.charged + (charged ? 1 : 0))
        }
        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.edits, lhs.charged) < (rhs.edits, rhs.charged)
        }
    }

    package static func distance(_ expected: [String], _ actual: [String], freeInsertions: IndexSet = []) -> Int {
        var row = [EditCost()]
        for i in actual.indices { row.append(row[i].adding(charged: !freeInsertions.contains(i))) }
        for token in expected {
            var diagonal = row[0]
            row[0] = row[0].adding()
            for (i, observed) in actual.enumerated() {
                let old = row[i + 1]
                row[i + 1] = min(row[i].adding(charged: !freeInsertions.contains(i)), old.adding(),
                                 token == observed ? diagonal : diagonal.adding())
                diagonal = old
            }
        }
        return row[actual.count].charged
    }

    package static func disputed(_ reference: String, recognized: [TimedWord]) -> Bool {
        let original = tokens(reference)
        let edits = distance(original, recognized.flatMap { tokens($0.text) })
        return !original.isEmpty && edits >= min(3, original.count) && edits * 10 > original.count
    }

    // A word in overlapping turns needs an exact, ordered alignment.
    private static func attributed(_ remote: [TimedWord], turns: [CallTurn],
                                   reference: [[String]]? = nil, lastStarts: [Int64]? = nil) -> [Int?] {
        let candidates = remote.indices.map { i in
            turns.indices.filter { row in
                guard let span = turns[row].span else { return false }
                let start = remote[i].span.startUS
                return span.startUS <= start && (lastStarts?[i] ?? start) < span.endUS
            }
        }
        var owners = candidates.map { $0.count == 1 ? $0.first : nil }
        let overlapping = candidates.filter { $0.count > 1 }.flatMap { $0 }
        for row in Set(overlapping).sorted(by: {
            (turns[$0].span!.startUS, turns[$0].agentOrder ?? .max, turns[$0].index) <
            (turns[$1].span!.startUS, turns[$1].agentOrder ?? .max, turns[$1].index)
        }) {
            let indices = remote.indices.filter { candidates[$0].contains(row) }.sorted {
                (remote[$0].span.startUS, $0) < (remote[$1].span.startUS, $1)
            }
            let actual = indices.map { i in
                reference == nil ? tokens(remote[i].text).joined(separator: " ") : remote[i].text
            }
            let changes = actual.difference(from: reference?[row] ?? tokens(turns[row].text))
            var unmatched = Set<Int>()
            for case let .insert(offset, _, _) in changes { unmatched.insert(offset) }
            for (position, index) in indices.enumerated() where owners[index] == nil && !unmatched.contains(position) {
                owners[index] = row
            }
        }
        return owners
    }

    package static func text(_ remote: [TimedWord], turns: [CallTurn], excluded: Set<Int>,
                             scenario: IndexSet = []) -> TextScore {
        var edits = 0, words = 0
        let owners = attributed(remote, turns: turns)
        for (row, turn) in turns.enumerated() where !excluded.contains(turn.index) {
            guard let text = turn.assessedText, let end = turn.assessmentEndUS else { continue }
            let reference = tokens(text)
            var actual: [String] = [], free = IndexSet()
            for i in remote.indices where owners[i] == row && remote[i].span.startUS < end {
                let start = actual.count
                actual.append(contentsOf: tokens(remote[i].text))
                if scenario.contains(Int(remote[i].span.startUS)) {
                    free.insert(integersIn: start..<actual.count)
                }
            }
            words += reference.count
            edits += distance(reference, actual, freeInsertions: free)
        }
        let total = turns.reduce(0) { $0 + tokens($1.text).count }
        let evaluated = percentage(words, of: total)
        return TextScore(edits: edits, words: words, totalWords: total, evaluatedPercent: evaluated,
                         status: (evaluated ?? 0) < 70 ? "не подтверждена" : "подтверждена",
                         percent: percentage(edits, of: words))
    }
}
