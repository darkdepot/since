import Foundation

public enum VoiceQualityMode: String, Codable, CaseIterable, Sendable {
    // Preference order after all measured tie-breaks.
    case offline, offlineFiltered, fast128, fast128Filtered

    public static let recordingDefault: Self = .offline

    package var unfiltered: Self? {
        switch self {
        case .offlineFiltered: .offline
        case .fast128Filtered: .fast128
        default: nil
        }
    }
}

package struct SyntheticVoiceVersion: Sendable {
    package let turns: [ScoredSpeech]
    package let activity: [Activity]

    package init(turns: [ScoredSpeech], activity: [Activity]) {
        self.turns = turns
        self.activity = activity
    }
}

/// All versions in a comparison share this script and clock.
package struct VoiceFilterScenario: Sendable {
    package let speech: [ReferenceSpeech]
    package let nonSpeech: [Span]
    package let versions: [VoiceQualityMode: SyntheticVoiceVersion]

    package init(speech: [ReferenceSpeech], nonSpeech: [Span], versions: [VoiceQualityMode: SyntheticVoiceVersion]) {
        self.speech = speech
        self.nonSpeech = nonSpeech
        self.versions = versions
    }

    package func nonSpeechVoices(in version: SyntheticVoiceVersion) -> Set<Int> {
        let interiors = nonSpeech.compactMap { span -> Span? in
            guard span.durationUS > 500_000 else { return nil }
            return Span(span.startUS + 250_000, span.endUS - 250_000)
        }
        return Set(version.activity.compactMap { activity in
            interiors.contains { $0.intersecting(activity.span) != nil } ? activity.group : nil
        })
    }

    package func passes(_ mode: VoiceQualityMode) -> Bool {
        guard let base = mode.unfiltered, let before = versions[base], let after = versions[mode],
              !nonSpeechVoices(in: before).isEmpty, nonSpeechVoices(in: after).isEmpty else { return false }
        let short = speech.filter { $0.span.durationUS <= 1_000_000 }
        guard !short.isEmpty, let end = speech.map(\.span.endUS).max(), let recording = Span(0, end) else {
            return false
        }
        let reference = VoiceReference(people: Set(speech.map(\.person)), turns: speech, reviewed: [recording])
        return Set(short).isSubset(of: reference.score(after.turns).correctShortTurns)
    }
}

package struct VoiceQualityTrial: Sendable {
    package let turns: [ScoredSpeech]
    package let reprocessingDurationUS: Int64

    package init?(completedAndValid: Bool, turns: [ScoredSpeech], reprocessingDurationUS: Int64?) {
        guard completedAndValid, let reprocessingDurationUS, reprocessingDurationUS >= 0 else { return nil }
        self.turns = turns
        self.reprocessingDurationUS = reprocessingDurationUS
    }
}

package struct VoiceQualityCall: Sendable {
    package let reference: VoiceReference
    package let trials: [VoiceQualityMode: VoiceQualityTrial]

    package let changedWords: Set<VoiceQualityMode>

    package init(reference: VoiceReference, trials: [VoiceQualityMode: VoiceQualityTrial], changedWords: Set<VoiceQualityMode> = []) {
        self.changedWords = changedWords
        self.reference = reference
        self.trials = trials
    }
}

package struct VoiceModeVerdict: Sendable {
    package let selected: VoiceQualityMode
    /// Count a call once even if both its time and a short turn regress.
    package let regressedCalls: [VoiceQualityMode: Int]
    package let missingPairs: [VoiceQualityMode: Int]

    private struct Totals {
        var people = 0, extras = 0, wrong = 0
        var duration: Decimal = 0

        mutating func add(_ score: VoiceQuality, durationUS: Int64) {
            people += score.people.values.filter { $0 == .found }.count
            extras += score.extraVoices.count
            wrong += score.wrongAuthors
            duration += Decimal(durationUS)
        }

        func improves(on current: Self) -> Bool {
            people >= current.people && extras <= current.extras && wrong <= current.wrong &&
                (people > current.people || extras < current.extras || wrong < current.wrong)
        }

        func preferred(over other: Self) -> Bool {
            // All admissible candidates have the same reviewed duration across the three calls.
            (-people, extras, wrong, duration) < (-other.people, other.extras, other.wrong, other.duration)
        }
    }

    package static func regresses(before: VoiceQuality, durationUS: Int64, after: VoiceQuality,
                                  reprocessingDurationUS: Int64, changedWords: Bool) -> Bool {
        changedWords || !before.correctShortTurns.isSubset(of: after.correctShortTurns)
            || reprocessingDurationUS - durationUS > durationUS / 4
    }

    package static func select(calls: [String: VoiceQualityCall], filter: VoiceFilterScenario? = nil) -> Self {
        let comparisons = calls.values.map { call in
            (call, call.trials[.offline].map { (call.reference.score($0.turns), $0.reprocessingDurationUS) })
        }
        var selected = VoiceQualityMode.offline
        var best: Totals?
        var regressions: [VoiceQualityMode: Int] = [:], missing: [VoiceQualityMode: Int] = [:]
        for mode in VoiceQualityMode.allCases where mode != .offline {
            var baseline = Totals(), candidate = Totals()
            var regressed = 0, unpaired = 0
            for (call, current) in comparisons {
                guard let (before, elapsed) = current, let trial = call.trials[mode] else {
                    unpaired += 1
                    continue
                }
                let after = call.reference.score(trial.turns)
                baseline.add(before, durationUS: elapsed)
                candidate.add(after, durationUS: trial.reprocessingDurationUS)
                if regresses(before: before, durationUS: elapsed, after: after,
                             reprocessingDurationUS: trial.reprocessingDurationUS, changedWords: call.changedWords.contains(mode)) {
                    regressed += 1
                }
            }
            regressions[mode] = regressed
            missing[mode] = unpaired
            guard calls.count == 3, unpaired == 0, regressed == 0, candidate.improves(on: baseline),
                  mode.unfiltered == nil || filter?.passes(mode) == true else { continue }
            if best.map({ candidate.preferred(over: $0) }) ?? true {
                selected = mode
                best = candidate
            }
        }
        return Self(selected: selected, regressedCalls: regressions, missingPairs: missing)
    }
}
