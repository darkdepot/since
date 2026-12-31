import Foundation

/// Speaker vectors and the two voice-naming rules.
/// Pure functions: no catalog, no model, no I/O.
public enum VoiceMatching {
    public static let simpleThreshold: Float = 0.65
    public static let adjustedThreshold: Float = 0.50
    /// The adjusted rule averages over the other known people, so it needs this many signed people.
    public static let adjustedMinimumPeople = 7
    public static let mixSimilarity: Float = 0.50
    public static let mixMinorShare = 0.30

    public static func normalized(_ vector: [Float]) -> [Float]? {
        let norm = vector.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
        guard norm > 0, norm.isFinite else { return nil }
        return vector.map { $0 / norm }
    }

    /// Both inputs are unit length.
    public static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).reduce(Float(0)) { $0 + $1.0 * $1.1 }
    }

    /// Unit mean of unit vectors; every vector weighs the same.
    public static func mean(_ vectors: [[Float]]) -> [Float]? {
        guard let first = vectors.first, vectors.allSatisfy({ $0.count == first.count }) else { return nil }
        var sum = [Float](repeating: 0, count: first.count)
        for vector in vectors {
            for i in sum.indices { sum[i] += vector[i] }
        }
        return normalized(sum)
    }

    /// The best candidate under one rule, before any threshold. Nil for an empty memory or,
    /// with the adjusted rule, fewer than `adjustedMinimumPeople` people.
    /// Adjusted score: cos(x, m) − (A(x) + A(m)) / 2, where A(v) is the mean similarity of v
    /// to the memories of all other known people, without the candidate.
    public static func best(_ voice: [Float], memory: [String: [Float]], adjusted: Bool) -> (person: String, score: Float)? {
        let people = memory.keys.sorted()
        guard !people.isEmpty, !adjusted || people.count >= adjustedMinimumPeople else { return nil }
        let vectors = people.map { memory[$0]! }
        let direct = vectors.map { cosine(voice, $0) }
        var scores = direct
        if adjusted {
            let n = people.count
            let directSum = direct.reduce(0, +)
            for c in 0..<n {
                var cross: Float = 0
                for j in 0..<n where j != c { cross += cosine(vectors[c], vectors[j]) }
                let others = Float(n - 1)
                scores[c] = direct[c] - ((directSum - direct[c]) / others + cross / others) / 2
            }
        }
        var winner = 0
        for i in scores.indices where scores[i] > scores[winner] { winner = i }
        return (people[winner], scores[winner])
    }

    /// Active naming rule for Since: best match meeting the threshold,
    /// suppressed when the voice is closer to a stored rejection of that person than to their memory.
    /// Changing the active rule happens only here.
    public static func match(_ voice: [Float], memory: [String: [Float]],
                             rejections: [String: [[Float]]] = [:]) -> String? {
        guard let candidate = best(voice, memory: memory, adjusted: false),
              candidate.score >= simpleThreshold else { return nil }
        if let rejected = rejections[candidate.person],
           rejected.contains(where: { cosine(voice, $0) > candidate.score }) {
            return nil
        }
        return candidate.person
    }

    /// Two people under one voice: split the chunks in two from the most dissimilar pair.
    /// The halves are mixed when their centers are less similar than `mixSimilarity`
    /// and the smaller half holds at least `mixMinorShare` of the chunks.
    public static func isMixed(_ chunks: [[Float]]) -> Bool {
        guard chunks.count >= 2 else { return false }
        var seeds = (0, 1)
        var lowest = Float.infinity
        for i in chunks.indices {
            for j in chunks.indices where j > i {
                let similarity = cosine(chunks[i], chunks[j])
                if similarity < lowest { lowest = similarity; seeds = (i, j) }
            }
        }
        var centers = [chunks[seeds.0], chunks[seeds.1]]
        var labels = [Int](repeating: -1, count: chunks.count)
        for _ in 0..<50 {
            let next = chunks.map { cosine($0, centers[0]) >= cosine($0, centers[1]) ? 0 : 1 }
            if next == labels { break }
            labels = next
            for side in 0...1 {
                let members = chunks.indices.filter { labels[$0] == side }.map { chunks[$0] }
                guard let center = mean(members) else { return false }
                centers[side] = center
            }
        }
        let minor = min(labels.filter { $0 == 0 }.count, labels.filter { $0 == 1 }.count)
        return cosine(centers[0], centers[1]) < mixSimilarity && Double(minor) / Double(chunks.count) >= mixMinorShare
    }
}

/// Which stretches of a voice feed the model. All spans are on the meeting clock.
public enum VoiceChunks {
    public static let fingerprintPieceUS: Int64 = 10_000_000
    public static let fingerprintMinimumIntervalUS: Int64 = 500_000
    public static let fingerprintPieces = 12
    public static let mixPieceUS: Int64 = 5_000_000
    public static let mixMinimumUS: Int64 = 1_500_000
    public static let mixPieces = 24

    /// Sorted spans without the removed ones. Separate replies stay separate, even when they touch.
    public static func subtract(_ intervals: [Span], _ removed: [Span]) -> [Span] {
        var kept = intervals.sorted { ($0.startUS, $0.endUS) < ($1.startUS, $1.endUS) }
        for cut in removed {
            kept = kept.flatMap { span -> [Span] in
                guard span.intersecting(cut) != nil else { return [span] }
                return [Span(span.startUS, cut.startUS), Span(cut.endUS, span.endUS)].compactMap { $0 }
            }
        }
        return kept
    }

    /// Overlapping and touching spans joined, so no stretch of speech counts twice.
    public static func merged(_ intervals: [Span]) -> [Span] {
        var result: [Span] = []
        for span in subtract(intervals, []) {
            if let last = result.last, span.startUS <= last.endUS {
                result[result.count - 1] = Span(last.startUS, max(last.endUS, span.endUS))!
            } else { result.append(span) }
        }
        return result
    }

    public static func speechUS(_ intervals: [Span]) -> Int64 {
        merged(intervals).reduce(0) { $0 + $1.durationUS }
    }

    /// Intervals from 0.5 s are glued in order and cut every 10 s; at most 12 pieces from across
    /// the meeting. A shorter last piece stays: the model repeats it to 10 s. Under 10 s of speech: none.
    public static func fingerprint(_ intervals: [Span]) -> [[Span]] {
        let usable = merged(intervals).filter { $0.durationUS >= fingerprintMinimumIntervalUS }
        guard usable.reduce(0, { $0 + $1.durationUS }) >= fingerprintPieceUS else { return [] }
        var pieces: [[Span]] = [], current: [Span] = [], filled: Int64 = 0
        for interval in usable {
            var start = interval.startUS
            while start < interval.endUS {
                let end = min(interval.endUS, start + fingerprintPieceUS - filled)
                current.append(Span(start, end)!)
                filled += end - start
                start = end
                if filled == fingerprintPieceUS {
                    pieces.append(current)
                    current = []
                    filled = 0
                }
            }
        }
        if !current.isEmpty { pieces.append(current) }
        return spread(pieces, limit: fingerprintPieces)
    }

    /// Every reply (activity row) on its own, never glued to its neighbour even without a pause:
    /// long ones cut every 5 s, pieces under 1.5 s skipped, at most 24.
    public static func mix(_ intervals: [Span]) -> [Span] {
        var pieces: [Span] = []
        for interval in subtract(intervals, []) {
            var start = interval.startUS
            while start < interval.endUS {
                let end = min(interval.endUS, start + mixPieceUS)
                if end - start >= mixMinimumUS { pieces.append(Span(start, end)!) }
                start = end
            }
        }
        return spread(pieces, limit: mixPieces)
    }

    /// Evenly spaced items, so a long meeting contributes its beginning, middle and end.
    public static func spread<T>(_ items: [T], limit: Int) -> [T] {
        guard items.count > limit, limit > 0 else { return items }
        return (0..<limit).map { items[(2 * $0 + 1) * items.count / (2 * limit)] }
    }
}
