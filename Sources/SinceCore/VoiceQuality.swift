import Foundation

/// Remote reference and version rows carry no transcript text or model data.
package struct ReferenceSpeech: Hashable, Sendable {
    package let span: Span
    package let person: String

    package init(span: Span, person: String) {
        self.span = span
        self.person = person
    }
}

package struct ScoredSpeech: Sendable {
    package let span: Span
    package let voice: Int
    package let guessed: Bool?

    package init(span: Span, voice: Int, guessed: Bool?) {
        self.span = span
        self.voice = voice
        self.guessed = guessed
    }
}

private extension Span {
    var ticks: Range<Int> { Int(startUS)..<Int(endUS) }
}

private func timeline(_ spans: [Span]) -> IndexSet {
    spans.reduce(into: IndexSet()) { $0.insert(integersIn: $1.ticks) }
}

package struct VoiceQuality: Equatable, Sendable {
    package enum Detection: Sendable { case found, missed, unchecked }

    package struct Guessed: Equatable, Sendable {
        package let turns: Int
        package let wrong: Int
    }

    package let voiceByPerson: [String: Int]
    package let people: [String: Detection]
    package let quietestPerson: String?
    package let mergedVoices: Set<Int>
    package let extraVoices: Set<Int>
    package let correctShortTurns: Set<ReferenceSpeech>
    package let wrongAuthors: Int
    package let reviewedDurationUS: Int64
    package let guessed: Guessed?

    package var wrongAuthorsPerHour: Double? {
        guard reviewedDurationUS > 0 else { return nil }
        return Double(wrongAuthors) * 3_600_000_000 / Double(reviewedDurationUS)
    }
}

package struct VoiceReference: Sendable {
    package let people: Set<String>
    package let turns: [ReferenceSpeech]
    package let reviewed: [Span]

    package init(people: Set<String>, turns: [ReferenceSpeech], reviewed: [Span]) {
        self.people = people
        self.turns = turns
        self.reviewed = reviewed
    }

    package func score(_ version: [ScoredSpeech]) -> VoiceQuality {
        let windows = timeline(reviewed)
        let checked = turns.filter { windows.contains(integersIn: $0.span.ticks) }
        let scoped = version.filter { windows.intersects(integersIn: $0.span.ticks) }
        let voices = Dictionary(grouping: scoped, by: \.voice).mapValues {
            timeline($0.map(\.span)).intersection(windows)
        }
        let fullTime = Dictionary(grouping: turns, by: \.person).mapValues { timeline($0.map(\.span)) }
        let peopleTime = fullTime.mapValues { $0.intersection(windows) }.filter { !$0.value.isEmpty }

        struct Pair {
            let person: String
            let voice: Int
            let duration: Int
            let first: Int
            let majority: Bool
        }
        var pairs: [Pair] = []
        var majorities: [Int: Int] = [:]
        for (person, time) in peopleTime {
            for (voice, speech) in voices {
                let shared = time.intersection(speech)
                guard let first = shared.first else { continue }
                let majority = shared.count > time.count / 2
                pairs.append(Pair(person: person, voice: voice, duration: shared.count, first: first, majority: majority))
                if majority { majorities[voice, default: 0] += 1 }
            }
        }
        pairs.sort {
            if $0.duration != $1.duration { return $0.duration > $1.duration }
            return ($0.first, $0.person, $0.voice) < ($1.first, $1.person, $1.voice)
        }
        var assigned: [String: Int] = [:]
        var assignedVoices: Set<Int> = []
        var detection = Dictionary(uniqueKeysWithValues: people.map { ($0, VoiceQuality.Detection.unchecked) })
        for person in peopleTime.keys { detection[person] = .missed }
        for pair in pairs where assigned[pair.person] == nil && !assignedVoices.contains(pair.voice) {
            assigned[pair.person] = pair.voice
            assignedVoices.insert(pair.voice)
            if pair.majority { detection[pair.person] = .found }
        }

        let guessedTime = timeline(scoped.filter { $0.guessed == true }.map(\.span))
        var correctShort: Set<ReferenceSpeech> = []
        var wrong = 0, guessedCount = 0, guessedWrong = 0
        for row in checked {
            let half = Int(row.span.durationUS / 2)
            let covered = assigned[row.person].flatMap { voices[$0]?.count(in: row.span.ticks) } ?? 0
            if covered <= half { wrong += 1 }
            if covered > half && row.span.durationUS <= 1_000_000 { correctShort.insert(row) }
            if guessedTime.count(in: row.span.ticks) > half {
                guessedCount += 1
                if covered <= half { guessedWrong += 1 }
            }
        }
        let quietest = people.min { (fullTime[$0]?.count ?? 0, $0) < (fullTime[$1]?.count ?? 0, $1) }
        return VoiceQuality(
            voiceByPerson: assigned, people: detection, quietestPerson: quietest,
            mergedVoices: Set(majorities.filter { $0.value >= 2 }.keys),
            extraVoices: Set(voices.keys).subtracting(assignedVoices), correctShortTurns: correctShort,
            wrongAuthors: wrong, reviewedDurationUS: Int64(windows.count),
            guessed: scoped.isEmpty || scoped.contains { $0.guessed == nil } ? nil :
                .init(turns: guessedCount, wrong: guessedWrong)
        )
    }
}

extension ReferenceSpeech {
    /// Label current-version spans from the synthetic script. Silence has no author.
    package static func labeling(_ spans: [Span], from script: [ReferenceSpeech]) -> [ReferenceSpeech] {
        let orderedScript = script.sorted { $0.span.startUS < $1.span.startUS }
        var next = orderedScript.startIndex
        var active: [ReferenceSpeech] = []
        return spans.sorted { ($0.startUS, $0.endUS) < ($1.startUS, $1.endUS) }.compactMap { span in
            while next < orderedScript.endIndex && orderedScript[next].span.startUS < span.endUS {
                active.append(orderedScript[next])
                next += 1
            }
            active.removeAll { $0.span.endUS <= span.startUS }
            var coverage: [String: (time: IndexSet, start: Int64)] = [:]
            for row in active {
                guard let common = row.span.intersecting(span) else { continue }
                // Active rows retain start order, so the first inserted start wins a duration tie.
                coverage[row.person, default: ([], row.span.startUS)].time.insert(integersIn: common.ticks)
            }
            let winner = coverage.min {
                (-$0.value.time.count, $0.value.start, $0.key) < (-$1.value.time.count, $1.value.start, $1.key)
            }
            return winner.map { ReferenceSpeech(span: span, person: $0.key) }
        }
    }
}
