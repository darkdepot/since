/// Word-level acceptance measurements on the shared meeting clock.
public struct EchoWordCounts: Codable, Sendable {
    public let remoteWords: Int
    public let rawDuplicates: Int
    public let ownerWords: Int
    public let duplicates: Int
    public let retained: Int

    public struct Losses: Codable, Sendable {
        package init() {}

        public var simultaneous = 0
        public var quiet = 0
        public var simultaneousPossibleEcho = 0
        public var quietPossibleEcho = 0
    }

    public struct Repeats: Codable, Sendable {
        public let duplicates: Int
        public let remoteWords: Int
        public let share: Double?

        init(duplicates: Int, remoteWords: Int) {
            self.duplicates = duplicates
            self.remoteWords = remoteWords
            share = remoteWords > 0 ? Double(duplicates) / Double(remoteWords) : nil
        }
    }

    public struct Split: Codable, Sendable {
        public let switchUS: Int64
        public let before: Repeats
        public let after: Repeats
        public let whole: Repeats
    }

    public let split: Split?
    public let losses: Losses

    public var eligible: Bool { rawDuplicates >= 100 && ownerWords >= 100 }

    private struct Word {
        let text: String
        let start: Int64
        let source: Int
    }

    private static func tokens(_ words: [TimedWord], normalize: (String) -> String = { $0.lowercased().filter(\.isLetter) }) -> [Word] {
        words.enumerated().compactMap { index, word -> Word? in
            let text = normalize(word.text)
            return text.isEmpty ? nil : Word(text: text, start: word.span.startUS, source: index)
        }.sorted { $0.start < $1.start }
    }

    /// Indices refer to the caller's original arrays, including unsorted input.
    package static func pairs(_ microphone: [TimedWord], remote: [TimedWord], normalize: (String) -> String) -> [(mic: Int, remote: Int)] {
        let mic = tokens(microphone, normalize: normalize), mac = tokens(remote, normalize: normalize)
        return matches(mic, in: mac, tolerance: 1_500_000).map { (mic[$0.query].source, mac[$0.target].source) }
    }

    public init(raw: [TimedWord], remote: [TimedWord], cleaned: [TimedWord], switchUS: Int64? = nil) {
        let mic = Self.tokens(raw), mac = Self.tokens(remote), me = Self.tokens(cleaned)
        let echoes = Self.matches(mic, in: mac, tolerance: 1_500_000)
        let consumed = Set(echoes.map(\.query))
        let owner = mic.indices.filter { !consumed.contains($0) }.map { mic[$0] }
        remoteWords = mac.count
        rawDuplicates = echoes.count
        ownerWords = owner.count
        let repeated = Self.matches(me, in: mac, tolerance: 1_500_000)
        duplicates = repeated.count
        if let switchUS {
            // Match once across the boundary; attribute each duplicate to the remote word it consumed.
            let before = mac.prefix { $0.start < switchUS }.count
            let beforeDuplicates = repeated.filter { $0.target < before }.count
            split = Split(switchUS: switchUS, before: Repeats(duplicates: beforeDuplicates, remoteWords: before),
                          after: Repeats(duplicates: duplicates - beforeDuplicates, remoteWords: mac.count - before),
                          whole: Repeats(duplicates: duplicates, remoteWords: mac.count))
        } else { split = nil }
        let kept = Self.matches(owner, in: me, tolerance: 600_000)
        retained = kept.count
        let saved = Set(kept.map(\.query))
        let nearby = PossibleEcho(mac)
        var losses = Losses(), cursor = 0, latestEnd: Int64?
        for (index, word) in owner.enumerated() where !saved.contains(index) {
            while cursor < mac.count && mac[cursor].start - word.start <= 500_000 {
                let end = remote[mac[cursor].source].span.endUS
                latestEnd = max(latestEnd ?? end, end)
                cursor += 1
            }
            let possible = nearby.contains(word)
            if let latestEnd, word.start - latestEnd <= 500_000 {
                losses.simultaneous += 1
                if possible { losses.simultaneousPossibleEcho += 1 }
            } else {
                losses.quiet += 1
                if possible { losses.quietPossibleEcho += 1 }
            }
        }
        self.losses = losses
    }

    /// A remote word can flag any number of nearby words.
    private struct PossibleEcho {
        let byText: [String: [Word]]
        init(_ remote: [Word]) { byText = Dictionary(grouping: remote, by: \.text) }

        func contains(_ query: Word) -> Bool {
            guard let candidates = byText[query.text] else { return false }
            var low = 0, high = candidates.count
            while low < high {
                let mid = low + (high - low) / 2
                if candidates[mid].start - query.start < -4_000_000 { low = mid + 1 }
                else { high = mid }
            }
            return low < candidates.count && candidates[low].start - query.start <= 4_000_000
        }
    }

    public struct Additions: Codable, Sendable {
        public let count: Int
        public let possibleEcho: Int

        public init(takenRaw: [TimedWord], copy: [TimedWord], remote: [TimedWord]) {
            let raw = tokens(takenRaw)
            let matched = Set(matches(raw, in: tokens(copy), tolerance: 600_000).map(\.query))
            let nearby = PossibleEcho(tokens(remote))
            count = raw.count - matched.count
            possibleEcho = raw.indices.filter { !matched.contains($0) && nearby.contains(raw[$0]) }.count
        }
    }

    /// Chronological queries consume the closest still available target; ties go to the earlier word.
    private static func matches(_ queries: [Word], in candidates: [Word], tolerance: Int64) -> [(query: Int, target: Int)] {
        let byText = Dictionary(grouping: candidates.indices, by: { candidates[$0].text })
        var used = Set<Int>(), matched: [(Int, Int)] = []
        for (index, query) in queries.enumerated() {
            guard let indices = byText[query.text] else { continue }
            var low = 0, high = indices.count
            while low < high {
                let mid = low + (high - low) / 2
                if candidates[indices[mid]].start < query.start - tolerance { low = mid + 1 }
                else { high = mid }
            }
            var best: Int?, distance = tolerance + 1
            for candidate in indices[low...] {
                let delta = candidates[candidate].start - query.start
                if delta > tolerance { break }
                if abs(delta) < distance && !used.contains(candidate) {
                    best = candidate
                    distance = abs(delta)
                }
            }
            if let best { matched.append((index, best)); used.insert(best) }
        }
        return matched
    }
}
