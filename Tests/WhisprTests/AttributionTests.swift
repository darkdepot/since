import Testing
import WhisprCore

private let word = Span(0, 100)!
private func voice(_ group: Int, _ a: Int64, _ b: Int64) -> Activity {
    Activity(group: group, span: Span(a, b)!)
}
private func classify(_ events: [Activity]) -> Speaker {
    Attribution.remoteSpeaker(for: word, candidates: events)
}

@Test func validClock() {
    #expect(Span(-1, 1) == nil)
    #expect(Span(7, 7) == nil)
    #expect(Span(8, 7) == nil)
    #expect(Span(3_661_000_000, 3_662_000_000)?.timestamp == "61:01")
}

@Test func adjacentIntervalsDoNotOverlap() {
    #expect(word.intersecting(Span(100, 200)!) == nil)
    #expect(word.intersecting(Span(90, 110)!)?.durationUS == 10)
}

@Test func maximumUnionCoverageWinsEvenWithLittleEvidence() {
    #expect(classify([voice(2, 0, 30), voice(1, 30, 59)]) == .remote(2))
    #expect(classify([voice(2, 0, 35), voice(2, 10, 55), voice(7, 0, 56)]) == .remote(7))
    #expect(classify([voice(2, 65, 125), voice(2, 0, 25), voice(1, 0, 59)]) == .remote(2))
}

@Test func nearestActivityWinsInGapsOrOutsideAllSpeech() {
    let events = [voice(3, 200, 220), voice(2, 100, 120)]
    for (start, end, group): (Int64, Int64, Int) in [(0, 99, 2), (120, 130, 2), (176, 190, 3), (220, 250, 3)] {
        #expect(Attribution.remoteSpeaker(for: Span(start, end)!, candidates: events) == .remote(group))
    }
    #expect(classify([]) == .remote(1))
}

@Test func tiedVoicesUseMeetingSpeechUnionThenNumberRegardlessOfInputOrder() {
    let tie = [voice(1, 0, 25), voice(2, 0, 25)]
    let distant = [voice(1, 200, 220), voice(1, 200, 220), voice(2, 300, 330)]
    #expect(classify(tie + distant) == .remote(2))
    #expect(classify(tie.reversed()) == .remote(1))
    let between = Span(150, 170)!
    #expect(Attribution.remoteSpeaker(for: between, candidates: [voice(4, 100, 130), voice(7, 190, 230)]) == .remote(7))
}

private func token(_ text: String, _ start: Int64, _ end: Int64) -> TimedWord {
    TimedWord(text: text, span: Span(start, end)!)
}

@Test func previousMacWordBreaksOnlyTiesEvenAcrossTurnBoundaries() {
    let words = [token("снег", 0, 100), token("лёд", 900_000, 900_100), token("вода", 901_000, 901_100)]
    let events = [voice(3, 0, 100), voice(2, 900_000, 901_100), voice(3, 900_000, 900_100)]
    let turns = Transcript.turns(microphone: [token("эхо", 200, 300)], mac: words, activity: events)
    #expect(turns.map(\.speaker) == [.remote(3), .me, .remote(3), .remote(2)])
}

@Test func equallyNearVoicesPreferThePreviousWordOverMoreMeetingSpeech() {
    let words = [token("снег", 0, 100), token("да", 130, 150)]
    let events = [voice(3, 0, 100), voice(1, 180, 500)]
    let turns = Transcript.turns(microphone: [], mac: words, activity: events)
    #expect(turns.map(\.speaker) == [.remote(3), .remote(3)])
    #expect(turns.map(\.text) == ["снег", "да"])
}

@Test func guessFlagChangesAtTheCoverageThresholdInBothDirections() {
    let words = [token("снег", 0, 100_000), token("да", 400_000, 500_000), token("идёт", 520_000, 620_000)]
    for coverage: Int64 in [0, 30_000, 59_999, 60_000] {
        var events = [voice(1, 0, 100_000), voice(1, 520_000, 620_000)]
        if coverage > 0 { events.append(voice(1, 400_000, 400_000 + coverage)) }
        let attributed = Transcript.attributedTurns(microphone: [], mac: words, activity: events)
        #expect(attributed.map(\.guessed) == (coverage == 60_000 ? [false] : [false, true, false]))
        let turns = attributed.map(\.turn)
        #expect(turns.allSatisfy { $0.speaker == .remote(1) })
        #expect(turns.map(\.text) == (coverage == 60_000 ? ["снег да идёт"] : ["снег", "да", "идёт"]))
    }
    let below = Transcript.attributedTurns(microphone: [], mac: Array(words.prefix(2)), activity: [voice(1, 0, 30_000)])
    #expect(below.map(\.turn.text) == ["снег да"])
    #expect(below.map(\.guessed) == [true])
}

@Test func twentyPointLeadAndPauseOf750MillisecondsAreInclusive() {
    let words = [token("снег", 0, 100), token("да", 200, 300), token("пора", 750_300, 750_400)]
    for runnerUp: Int64 in [40, 41] {
        let activity = [voice(2, 0, 100), voice(2, 200, 260), voice(3, 200, 200 + runnerUp), voice(2, 750_300, 750_400)]
        let turns = Transcript.turns(microphone: [], mac: words, activity: activity)
        #expect(turns.map(\.text) == (runnerUp == 40 ? ["снег да", "пора"] : ["снег", "да", "пора"]))
        #expect(turns.allSatisfy { $0.speaker == .remote(2) })
    }
}

@Test func speechInThePauseBetweenTwoWordsIsNotMarkedAsAnInterruption() {
    func word(_ a: Int64, _ b: Int64) -> TimedWord { TimedWord(text: "да", span: Span(a, b)!) }
    let mic = [word(0, 200_000), word(650_000, 800_000)]
    let mac = [word(250_000, 400_000)]
    let turns = Transcript.turns(microphone: mic, mac: mac, activity: [])
    #expect(turns.map(\.overlap) == [false, false])
    let overlapping = Transcript.turns(microphone: mic, mac: [word(600_000, 700_000)], activity: [])
    #expect(overlapping.map(\.overlap) == [true, true])
}
