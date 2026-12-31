import Testing
@testable import WhisprCore

private func span(_ start: Double, _ end: Double) -> Span {
    Span(Int64((start * 1e6).rounded()), Int64((end * 1e6).rounded()))!
}
private func turn(_ index: Int, _ start: Double, _ end: Double, cut: Bool = false) -> CallTurn {
    CallTurn(index: index, agent: index.isMultiple(of: 2) ? "B" : "A", text: "да",
             span: span(start, end), cut: cut, agentOrder: index.isMultiple(of: 2) ? 1 : 0)
}

@Test func conversationUsesOwnerSegmentsAndHearsShortQuestionsInSilence() {
    var events = CallTimingEvents()
    events.helperStart = 0
    events.feedStart = 500_000
    let rows = [turn(1, 2, 6), turn(2, 5, 8), turn(3, 13, 15), turn(4, 15.5, 17)]
    let owner = [(1.0, 1.5), (3, 3.5), (9, 9.5), (11, 12), (14, 14.8), (20, 21)]
        .map { TimedWord(text: "слово", span: span($0.0, $0.1)) }
    let tempo = CallTempo.score(turns: rows, owner: owner, endUS: 27_000_000, events: events, control: false, agents: 2, marks: nil)
    #expect(tempo.firstAgentUS == 1_500_000)
    #expect(tempo.questions == 4 && tempo.repeats == 1 && tempo.missing == 1 && tempo.answered == 2)
    #expect(tempo.responses.valuesUS == [500_000, 1_000_000])
    #expect(tempo.responses.medianUS == 750_000 && tempo.responses.maximumUS == 1_000_000)
    #expect(tempo.yields.valuesUS == [1_000_000])
    #expect(tempo.longestOverlapUS == 1_000_000)
    let noOwner = CallTempo.score(turns: rows, owner: [], endUS: 27_000_000, events: events, control: false, agents: 2, marks: nil)
    let nested = CallTempo.score(turns: [turn(1, 1, 11), turn(2, 2, 3), turn(4, 5, 9)], owner: [],
                                endUS: 12_000_000, events: events, control: false, agents: 2, marks: nil)
    #expect(nested.longestOverlapUS == 4_000_000)
    #expect(noOwner.agentPauses.valuesUS == [-1_000_000, 5_000_000, 500_000])
}

@Test func controlCountsEveryQuestionAndDistinguishesCausesAndCompleteness() {
    let rows = [turn(1, 6, 10, cut: true), turn(2, 12, 15, cut: true), turn(3, 16, 20, cut: true),
                turn(4, 21, 25), turn(5, 26, 32, cut: true), turn(6, 34, 36, cut: true),
                turn(7, 38, 46), turn(8, 39, 45), turn(9, 48, 55), turn(10, 58, 62, cut: true)]
    var events = CallTimingEvents()
    events.helperStart = 0; events.feedStart = 2_000_000
    events.cuts = [2: .init(.owner, at: 15_000_000), 3: .init(.collision, at: 20_000_000),
                   6: .init(.owner, at: 36_000_000), 10: .init(.owner, at: 62_000_000)]
    events.stop = 31_999_999
    let marks: [CallMark] = [
        .init(.question, span(0, 1)), .init(.question, span(2, 3)), .init(.ugu, span(4, 4.5)),
        .init(.interrupt, span(8, 9)), .init(.interrupt, span(13, 14)), .init(.interrupt, span(18, 19)),
        .init(.interrupt, span(23, 24)), .init(.interrupt, span(25.5, 26)), .init(.interrupt, span(26.1, 27.5)),
        .init(.interrupt, span(30, 31)), .init(.ugu, span(34.8, 35.2)), .init(.ugu, span(24, 24.5)),
        .init(.silence, span(18, 21)), .init(.silence, span(38, 46)), .init(.silence, span(48, 55)),
        .init(.silence, span(55, 58)), .init(.silence, span(60, 63)), .init(.question, span(63, 64)),
        .init(.ugu, span(65, 65.5))
    ]
    let tempo = CallTempo.score(turns: rows, owner: [], endUS: 72_000_000, events: events, control: true, agents: 2, marks: marks)
    #expect(tempo.firstAgentUS == 4_000_000 && tempo.questions == 2 && tempo.responses.valuesUS == [3_000_000])
    #expect(tempo.missing == 1 && tempo.marks?["question"]?.failed == 0 && tempo.marks?["question"]?.completed == 2)
    #expect(tempo.marks?["interrupt"]?.total == 7 && tempo.marks?["interrupt"]?.completed == 2)
    #expect(tempo.marks?["interrupt"]?.disputed == 1 && tempo.marks?["interrupt"]?.failed == 1)
    #expect(tempo.marks?["ugu"]?.failed == 1 && tempo.marks?["ugu"]?.completed == 1)
    #expect(tempo.marks?["silence"]?.completed == 1 && tempo.marks?["silence"]?.failed == 1)
    let speech = [ScoredSpeech(span: span(2, 3), voice: 9, guessed: nil),
                  ScoredSpeech(span: span(48, 55), voice: 8, guessed: nil)]
    #expect(CallTempo.scenarioVoices(speech, spoken: CallTempo.scenarioWindows(marks, feedStart: 2_000_000)) == [9])
    #expect(CallTempo.score(turns: rows, owner: [], endUS: 0, events: events, control: true, agents: 2, marks: nil).status == "не измерен")
    let preamble = [TimedWord(text: "раньше", span: span(1, 1.5)), TimedWord(text: "позже", span: span(2, 2.1))]
    let measured = CallQuality.echoAndOwner(preamble, remote: [], turns: rows, ownerStartUS: 2_000_000)
    #expect(measured.echo.ownerWords == 1 && measured.owner.map(\.text) == ["позже"])
}

@Test func interruptedTextStopsAtFirstOmittedDeltaAndOverlapUsesAlignment() {
    let cut = CallTurn(index: 1, agent: "A", text: "до обрыва хвост", span: span(20, 25), cut: true, cutUS: 25_000_000,
                       textTime: "ok", deltas: [.init(text: "до обрыва", startUS: 20_000_000, endUS: 24_600_000),
                                                .init(text: " хвост", startUS: 24_700_000, endUS: 25_000_000)])
    let actual = ["до", "обрыва", "хвост"].enumerated().map { i, text in
        TimedWord(text: text, span: [span(20.1, 21), span(24.59, 24.7), span(24.7, 25)][i])
    }
    #expect(CallQuality.text(actual, turns: [cut], excluded: []).edits == 0)
    #expect(CallQuality.text(actual, turns: [cut], excluded: []).words == 2)
    let owner = [TimedWord(text: "перебиваю", span: span(22, 24))]
    #expect(CallTempo.score(turns: [cut], owner: owner, endUS: 25_000_000, events: .init(), control: false, agents: 2, marks: nil)
        .yields.valuesUS == [3_000_000])
    let a = turn(1, 4, 8), b = CallTurn(index: 2, agent: "B", text: "да потом", span: span(5, 6), cut: false)
    let both = [TimedWord(text: "да", span: span(5.1, 5.2)), TimedWord(text: "потом", span: span(5.2, 5.3)),
                TimedWord(text: "лишнее", span: span(5.4, 5.5))]
    #expect(CallQuality.text(both, turns: [b, a], excluded: [2]).edits == 0)
    #expect(CallQuality.text(both, turns: [b, a], excluded: [1]).edits == 1)
    #expect(CallQuality.echo(both, remote: both, turns: [a, b]).duplicates == 2)
}

@Test func firstAgentUsesOnlyAgentOneRelativeToFeedEvenWhenItSpokeEarly() {
    var events = CallTimingEvents()
    events.helperStart = 1_000_000
    events.feedStart = 5_000_000
    for control in [true, false] {
        for (start, expected) in [(12.0, "провал"), (4.0, "в пределах"), (11.0, "в пределах")] {
            let tempo = CallTempo.score(turns: [turn(2, 7, 8), turn(1, start, start + 1)], owner: [],
                                        endUS: 15_000_000, events: events, control: control, agents: 2, marks: [])
            #expect(tempo.firstAgentUS == Int64(start * 1e6) - 5_000_000)
            #expect(tempo.firstAgentStatus == expected && tempo.connectionUS == 4_000_000)
        }
    }
}

@Test func controlSilenceRequiresAMinuteAndAnUninterruptedSoloSegment() {
    var events = CallTimingEvents()
    events.feedStart = 1_000_000
    for seconds in [40, 60] {
        for solo in [true, false] {
            let marks = [CallMark(.silence, span(0, 1)), CallMark(.silence, span(1, 21)),
                         CallMark(.silence, span(21, Double(seconds + 1)))]
            let rows = solo ? [turn(1, 5, 10)] : [turn(1, 5, 10), turn(2, 5, 10)]
            let result = CallTempo.score(turns: rows, owner: [], endUS: 65_000_000, events: events,
                                         control: true, agents: 2, marks: marks)
            #expect(result.silenceUS == Int64(seconds) * 1_000_000)
            #expect(result.silenceComplete == (solo && seconds == 60))
        }
    }
}

@Test func roundedResponseWindowIncludesAnswersAndRepeatsThroughFourPointZeroFour() {
    var events = CallTimingEvents()
    events.feedStart = 0
    let question = TimedWord(text: "когда", span: span(1, 2))
    for (wait, inside) in [(4.04, true), (4.05, false)] {
        let onset = 2 + wait
        for control in [false, true] {
            let response = CallTempo.score(turns: [turn(1, onset, onset + 1)], owner: [question], endUS: 12_000_000,
                                          events: events, control: control, agents: 2, marks: [.init(.question, question.span)])
            #expect(response.answered == (inside ? 1 : 0))
            #expect(response.missing == (inside ? 0 : 1))
        }
        let again = TimedWord(text: "когда", span: span(onset, onset + 0.5))
        let repeated = CallTempo.score(turns: [turn(1, onset + 1, onset + 2)], owner: [question, again],
                                      endUS: 12_000_000, events: events, control: false, agents: 2, marks: nil)
        #expect(repeated.repeats == (inside ? 1 : 0))
        #expect(repeated.missing == (inside ? 0 : 1))
    }
}

@Test func tempoCriteriaCompareRoundedMedianAndMaximumInBothModes() throws {
    var events = CallTimingEvents()
    events.feedStart = 0
    for control in [true, false] {
        for (delay, tenths, verdict) in [(2.52, Int64(25), "в пределах"), (2.55, 26, "провал")] {
            let first = turn(1, 1, 2)
            let question = TimedWord(text: "когда", span: span(3, 4))
            let answer = turn(2, 4 + delay, 5 + delay)
            let last = turn(3, 11.09 + delay, 12 + delay)
            let result = CallTempo.score(turns: [first, answer, last], owner: [question], endUS: 20_000_000,
                                         events: events, control: control, agents: 2, marks: [.init(.question, question.span)])
            let median = try #require(result.criteria.first { $0.name == "Медиана ответа владельцу" })
            #expect(median.valueTenths == tenths && median.limitTenths == 25 && median.status.rawValue == verdict)
            let pause = try #require(result.criteria.first { $0.name == "Наибольшая пауза между агентами" })
            #expect(pause.valueTenths == 61 && pause.limitTenths == 60 && pause.status == .failed)
            #expect(result.criteria.count == 8)
        }
    }
}

@Test func roundedYieldAppliesToFailureQuotaAndLegacyStopAttribution() {
    var events = CallTimingEvents()
    events.feedStart = 0
    for (delay, passed) in [(3.04, true), (3.05, false)] {
        let row = turn(1, 1, 2 + delay, cut: true)
        for stopped in [false, true] {
            events.stoppedAtEndUS = stopped ? row.span?.endUS : nil
            let result = CallTempo.score(turns: [row], owner: [], endUS: 10_000_000, events: events,
                                         control: true, agents: 2, marks: [.init(.interrupt, span(2, 3))])
            #expect(result.marks?["interrupt"]?.completed == (passed && !stopped ? 1 : 0))
            #expect(result.marks?["interrupt"]?.failed == (passed ? 0 : 1))
            #expect(result.criteria.first { $0.name == "Наибольшая уступка" }?.status == (passed ? .passed : .failed))
        }
    }
}

@Test func medianRoundsAfterCombiningSamplesAndSoloCallsAllowMissingPairMetrics() throws {
    var events = CallTimingEvents()
    events.feedStart = 0
    let agent = [turn(1, 4.549, 5), turn(3, 9.55, 10)]
    let questions = [TimedWord(text: "где", span: span(1, 2)), TimedWord(text: "когда", span: span(6, 7))]
    for control in [false, true] {
        let result = CallTempo.score(turns: agent, owner: questions, endUS: 12_000_000, events: events,
                                     control: control, agents: 1, marks: questions.map { .init(.question, $0.span) })
        #expect(result.responses.medianUS == 2_549_500)
        let median = try #require(result.criteria.first { $0.name == "Медиана ответа владельцу" })
        #expect(median.valueTenths == 25 && median.status == .passed)
        #expect(result.criteria.filter { $0.status == .unmeasured }.count == 5)
        #expect(result.criteria.compactMap(\.failure).isEmpty)
    }
}
