import Testing
@testable import WhisprCore

private let second: Int64 = 1_000_000

private func seconds(_ start: Int64, _ end: Int64) -> Span {
    Span(start * second, end * second)!
}

private func row(_ person: String, _ start: Int64, _ end: Int64) -> ReferenceSpeech {
    ReferenceSpeech(span: seconds(start, end), person: person)
}

private func line(_ voice: Int, _ start: Int64, _ end: Int64, guessed: Bool? = false) -> ScoredSpeech {
    ScoredSpeech(span: seconds(start, end), voice: voice, guessed: guessed)
}

@Test func splitMergedAndMissingSpeechCostTwoErrorsPerTenMinutes() {
    let reference = VoiceReference(people: ["A", "B", "C"], turns: [
        row("A", 0, 10), row("A", 12, 20), row("B", 20, 25), row("C", 30, 35)
    ], reviewed: [seconds(0, 600)])
    let score = reference.score([
        line(8, 0, 6), line(8, 6, 10), line(8, 12, 25, guessed: true)
    ])
    #expect(score.wrongAuthors == 2)
    #expect(score.wrongAuthorsPerHour == 12)
    #expect(score.guessed?.turns == 2 && score.guessed?.wrong == 1)
    #expect(score.mergedVoices == [8])
    #expect(score.extraVoices.isEmpty)
}

@Test func turnAcrossTouchingOrOverlappingReviewWindowsCountsOnce() {
    for start: Int64 in [10, 9] {
        let reference = VoiceReference(people: ["A"], turns: [row("A", 5, 15)],
                                       reviewed: [seconds(start, 20), seconds(0, 10)])
        let score = reference.score([line(1, 5, 15, guessed: true)])
        #expect(score.people == ["A": .found])
        #expect(score.extraVoices.isEmpty)
        #expect(score.guessed == .init(turns: 1, wrong: 0))
        #expect(score.wrongAuthors == 0)
        #expect(score.reviewedDurationUS == 20 * second)
    }
}

@Test func personAtReviewEdgeIsFoundWithWholeOrSplitSpeech() {
    let reference = VoiceReference(people: ["B"], turns: [row("B", 50, 62)], reviewed: [seconds(0, 60)])
    let score = reference.score([line(1, 50, 62, guessed: true)])
    #expect(score == reference.score([line(1, 50, 60, guessed: true), line(1, 60, 62, guessed: true)]))
    #expect(score.people == ["B": .found])
    #expect(score.extraVoices.isEmpty)
    #expect(score.wrongAuthors == 0)
    #expect(score.guessed == .init(turns: 0, wrong: 0))
    #expect(reference.score([]).wrongAuthors == 0)
}

@Test func unmatchedVoiceAtReviewEdgeIsExtraWithWholeOrSplitSpeech() {
    let reference = VoiceReference(people: [], turns: [], reviewed: [seconds(0, 60)])
    let score = reference.score([line(3, 50, 62)])
    #expect(score == reference.score([line(3, 50, 60), line(3, 60, 62)]))
    #expect(score.extraVoices == [3])
}

@Test func unmatchedVoiceMostlyOutsideReviewIsStillExtra() {
    let reference = VoiceReference(people: [], turns: [], reviewed: [seconds(0, 60)])
    #expect(reference.score([line(3, 55, 120), line(4, 60, 120)]).extraVoices == [3])
}

@Test func unreviewedGapContributesNeitherToMatchingNorToWholeTurnMetrics() {
    let reference = VoiceReference(people: ["A", "B"], turns: [row("A", 0, 11), row("B", 11, 12)],
                                   reviewed: [seconds(0, 1), seconds(10, 12)])
    let score = reference.score([line(2, 1, 10), line(1, 0, 12, guessed: true)])
    #expect(score.voiceByPerson == ["A": 1])
    #expect(score.people == ["A": .found, "B": .missed])
    #expect(score.extraVoices.isEmpty && score.mergedVoices == [1])
    #expect(score.correctShortTurns.isEmpty)
    #expect(score.guessed == .init(turns: 1, wrong: 1))
    #expect(score.wrongAuthors == 1 && score.reviewedDurationUS == 3 * second)
}

@Test func fivePeopleFourFoundOneMergeAndAnUnassignedVoice() {
    let people = ["A", "B", "C", "D", "E"]
    let reference = VoiceReference(people: Set(people), turns: [
        row("A", 0, 10), row("B", 10, 18), row("C", 18, 24), row("D", 24, 28), row("E", 28, 30)
    ], reviewed: [seconds(0, 60)])
    let score = reference.score([line(1, 0, 10), line(2, 10, 18), line(3, 18, 24),
                                 line(4, 24, 30), line(9, 35, 36)])
    #expect(score.people == ["A": .found, "B": .found, "C": .found, "D": .found, "E": .missed])
    #expect(score.quietestPerson == "E")
    #expect(score.mergedVoices == [4] && score.extraVoices == [9])
}

@Test func majorityUsesUnionOfOverlapsAndGuessedLabelsAreOptional() {
    let reference = VoiceReference(people: ["A"], turns: [row("A", 0, 10)], reviewed: [seconds(0, 10)])
    for (end, wrong) in [(Int64(5), 1), (6, 0)] {
        let score = reference.score([line(2, 0, end, guessed: true), line(2, 1, 4, guessed: true)])
        #expect(score.wrongAuthors == wrong)
        #expect(score.people["A"] == (wrong == 0 ? .found : .missed))
        #expect(score.guessed?.turns == (wrong == 0 ? 1 : 0))
    }
    #expect(reference.score([line(2, 0, 9, guessed: nil)]).guessed == nil)
    #expect(reference.score([line(2, 0, 9)]).guessed?.turns == 0)
}

@Test func partialReviewCountsWholeReferenceRowsAndElapsedReviewedTime() {
    let reference = VoiceReference(people: ["A", "B"], turns: [
        row("A", 0, 10), row("A", 29, 31), row("B", 40, 41), row("A", 60, 62)
    ], reviewed: [seconds(0, 30), seconds(5, 15), seconds(60, 90)])
    let score = reference.score([line(1, 0, 6), line(9, 40, 41, guessed: nil)])
    #expect(score.reviewedDurationUS == 60 * second && score.wrongAuthorsPerHour == 60)
    #expect(score.wrongAuthors == 1 && score.extraVoices.isEmpty)
    #expect(score.guessed?.turns == 0)
    #expect(score.quietestPerson == "B" && score.people["B"] == .unchecked)
    #expect(VoiceReference(people: ["X"], turns: [], reviewed: []).score([]).wrongAuthorsPerHour == nil)
}

@Test func matchingBreaksTiesByFirstCommonTimeThenPersonThenVoice() {
    let window = [seconds(0, 30)]
    let early = VoiceReference(people: ["A", "B"], turns: [row("B", 0, 10), row("A", 10, 20)], reviewed: window)
    #expect(early.score([line(5, 0, 20)]).voiceByPerson == ["B": 5])
    let rows = [row("B", 0, 10), row("A", 0, 10)]
    let lines = [line(7, 0, 10), line(2, 0, 10)]
    let reference = VoiceReference(people: ["B", "A"], turns: rows, reviewed: window)
    let score = reference.score(lines)
    #expect(score.voiceByPerson == ["A": 2, "B": 7])
    let shuffled = VoiceReference(people: ["A", "B"], turns: rows.reversed(), reviewed: window)
    #expect(shuffled.score(lines.reversed()) == score)
}

@Test func syntheticLabelsUseTotalTimeThenThePersonWhoStarted() {
    let script = [row("B", 0, 3), row("A", 3, 8), row("B", 8, 10)]
    let spans = [seconds(11, 12), seconds(0, 10), seconds(1, 9)]
    let expected = [row("B", 0, 10), row("A", 1, 9)]
    #expect(ReferenceSpeech.labeling(spans, from: script) == expected)
    #expect(ReferenceSpeech.labeling(spans.reversed(), from: script.reversed()) == expected)
}

private func filterScenario(unfiltered: VoiceQualityMode = .fast128,
                            filtered: VoiceQualityMode = .fast128Filtered,
                            before: [Activity], after: [Activity], shortEnd: Int64 = 1_000_000) -> VoiceFilterScenario {
    let long = line(9, 3, 13)
    return VoiceFilterScenario(speech: [row("A", 0, 1), row("A", 3, 13)],
                               nonSpeech: [seconds(15, 16), seconds(17, 19)], versions: [
        unfiltered: .init(turns: [long, line(9, 0, 1)], activity: before),
        filtered: .init(turns: [long, ScoredSpeech(span: Span(0, shortEnd)!, voice: 9, guessed: false)],
                        activity: after)
    ])
}

@Test func filterNeedsABenefitCleanActivityAndEveryShortResponse() {
    let speech = Activity(group: 9, span: seconds(3, 13))
    let atEdge = Activity(group: 10, span: Span(15_000_000, 15_250_000)!)
    let atRight = Activity(group: 10, span: Span(15_750_000, 16_000_000)!)
    for interior in [Span(15_250_000, 15_250_001)!, Span(18_749_999, 18_750_000)!] {
        let noise = Activity(group: 9, span: interior)
        let withoutTurns = Activity(group: 12, span: interior)
        let good = filterScenario(before: [noise], after: [atEdge, atRight, speech])
        #expect(good.passes(.fast128Filtered))
        #expect(!good.passes(.offlineFiltered))
        for activity in [noise, withoutTurns] {
            let bad = filterScenario(before: [noise], after: [speech, activity])
            #expect(!bad.passes(.fast128Filtered))
        }
        #expect(!filterScenario(before: [speech], after: []).passes(.fast128Filtered))
        #expect(!filterScenario(before: [noise], after: [], shortEnd: 500_000).passes(.fast128Filtered))
    }
}

private func trial(_ turns: [ScoredSpeech], _ elapsed: Int64) -> VoiceQualityTrial {
    VoiceQualityTrial(completedAndValid: true, turns: turns, reprocessingDurationUS: elapsed)!
}

private let firstShort = line(1, 4, 5)
private let secondShort = line(1, 6, 7)
private let full = [line(1, 0, 3), firstShort, secondShort, line(2, 10, 14)]
private let current = [line(1, 0, 3), firstShort]

private func call(_ candidates: [VoiceQualityMode: VoiceQualityTrial], elapsed: Int64 = 100) -> VoiceQualityCall {
    let reference = VoiceReference(people: ["A", "B"], turns: [
        row("A", 0, 3), row("A", 4, 5), row("A", 6, 7), row("B", 10, 14)
    ], reviewed: [seconds(0, 20)])
    var trials = candidates
    trials[.offline] = trial(current, elapsed)
    return VoiceQualityCall(reference: reference, trials: trials)
}

private func choose(_ common: VoiceQualityCall, third: VoiceQualityCall? = nil,
                    filter: VoiceFilterScenario? = nil) -> VoiceModeVerdict {
    .select(calls: ["one": common, "two": common, "three": third ?? common], filter: filter)
}

@Test func strictImprovementRequiresThreeValidPairsAndNoSingleCallRegression() {
    let good = call([.fast128: trial(full, 125)])
    #expect(choose(good).selected == .fast128)
    #expect(choose(call([.fast128: trial(current, 5)])).selected == .offline)
    let lostFirst = [line(1, 0, 3), secondShort, line(2, 10, 14)]
    for rejected in [trial(lostFirst, 125), trial(full, 126), trial(lostFirst, 126)] {
        let verdict = choose(good, third: call([.fast128: rejected]))
        #expect(verdict.selected == .offline && verdict.regressedCalls[.fast128] == 1)
    }
    let missing = choose(good, third: call([:]))
    #expect(missing.selected == .offline && missing.missingPairs[.fast128] == 1)
    let noBaseline = VoiceQualityCall(reference: good.reference, trials: [.fast128: trial(full, 100)])
    #expect(choose(good, third: noBaseline).selected == .offline)
    #expect(VoiceModeVerdict.select(calls: ["1": good, "2": good]).selected == .offline)
    #expect(VoiceQualityTrial(completedAndValid: false, turns: [], reprocessingDurationUS: 10) == nil)
    #expect(VoiceQualityTrial(completedAndValid: true, turns: [], reprocessingDurationUS: nil) == nil)
    #expect(VoiceQualityTrial(completedAndValid: true, turns: [], reprocessingDurationUS: -1) == nil)
}

@Test func multiplePassingModesRankByQualityThenDurationThenCandidateOrder() {
    let noise = Activity(group: 99, span: seconds(15, 16))
    let filter = filterScenario(unfiltered: .offline, filtered: .offlineFiltered, before: [noise], after: [])
    func winner(_ filtered: VoiceQualityTrial, _ fast: VoiceQualityTrial) -> VoiceQualityMode {
        choose(call([.offlineFiltered: filtered, .fast128: fast]), filter: filter).selected
    }
    #expect(winner(trial(full, 110), trial(full, 110)) == .offlineFiltered)
    #expect(winner(trial(full, 110), trial(full, 109)) == .fast128)
    #expect(winner(trial(full, 120), trial(current + [line(2, 10, 14)], 100)) == .offlineFiltered)
    #expect(winner(trial(current + [secondShort], 100), trial(current + [line(2, 10, 14)], 120)) == .fast128)
    #expect(choose(call([.offlineFiltered: trial(full, 100)])).selected == .offline)
    let baselineWithExtra = current + [line(9, 18, 19)]
    let cleaner = call([.fast128: trial(full + [line(8, 18, 19)], 100), .offlineFiltered: trial(full, 125)])
    var candidates = cleaner.trials
    candidates[.offline] = trial(baselineWithExtra, 100)
    #expect(choose(.init(reference: cleaner.reference, trials: candidates), filter: filter).selected == .offlineFiltered)
}

@Test func matchingCommitsTheLargestPairBeforeConsideringOtherAssignments() {
    let reference = VoiceReference(people: ["A", "B"], turns: [row("A", 0, 20), row("B", 20, 30)],
                                   reviewed: [seconds(0, 30)])
    // A-1: 10, A-2: 9, B-1: 8. Greedy matching gives voice 1 to A even though swapping yields more time.
    let score = reference.score([line(1, 10, 28), line(2, 0, 9)])
    #expect(score.voiceByPerson == ["A": 1])
    #expect(score.extraVoices == [2])
    #expect(score.people == ["A": .missed, "B": .missed])
}

@Test func improvementCannotCompensateForMoreExtraVoicesAcrossThreeCalls() {
    let morePeopleAndAnExtra = call([.fast128: trial(full + [line(9, 18, 19)], 100)])
    #expect(choose(morePeopleAndAnExtra).selected == .offline)
    let equal = call([.fast128: trial(current, 125)])
    #expect(choose(equal, third: call([.fast128: trial(full, 125)])).selected == .fast128)
}
