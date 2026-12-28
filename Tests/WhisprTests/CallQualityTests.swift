import Foundation
import Testing
@testable import WhisprCore

private func word(_ text: String, _ start: Int64) -> TimedWord {
    TimedWord(text: text, span: Span(start, start + 50_000)!)
}

@Test func callEchoUsesMatchedMacWordAndReferenceMultiplicity() {
    let turn = CallTurn(index: 1, agent: "А", text: "Да, переезжаем в апреле, аренда дороже",
                        span: Span(10_000_000, 12_000_000)!, cut: false)
    let mac = zip(["Да", "переезжаем", "в", "апреле", "аренда", "дороже"],
                  [10_000_000, 10_300_000, 10_500_000, 10_800_000, 11_500_000, 11_700_000] as [Int64]).map(word)
    let mic = [mac[4], mac[0], word("нет", 11_000_000), mac[1], word("хорошо", 13_000_000)]
    let raw = CallQuality.echo(mic, remote: mac, turns: [turn])
    #expect(raw.duplicates == 3 && raw.referenceWords == 6 && raw.percent == 50)
    #expect(raw.ownerWords == 2 && raw.ownerOverAgent == 1)
    #expect(CallQuality.echo([mac[0]], remote: mac, turns: [turn]).duplicates == 1)
    let extras = [word("нет", 11_000_000), word("да", 11_900_000), word("аренда", 12_000_000)]
    let all = mac + extras
    let counts = EchoWordCounts(raw: all, remote: all.reversed(), cleaned: extras)
    #expect(counts.rawDuplicates == 9 && counts.duplicates == 3 && counts.ownerWords == 0)
    #expect(CallQuality.echo(all, remote: all, turns: [turn]).duplicates == 6)
}

@Test func callVoicesAndTextMatchAE2() {
    let turns = (0..<5).map { i in
        let start = Int64(i * 5_000_000)
        return CallTurn(index: i + 1, agent: i.isMultiple(of: 2) ? "А" : "Б",
                        text: "Это пример, где каждое слово стоит на своём месте сегодня.",
                        span: Span(start, start + 4_000_000)!, cut: false)
    }
    var voices = turns.enumerated().map { index, turn in
        ScoredSpeech(span: index == 3 ? Span(15_000_000, 18_000_000)! : turn.span!,
                     voice: index.isMultiple(of: 2) ? 2 : 3, guessed: nil)
    }
    voices += [.init(span: Span(18_000_000, 19_000_000)!, voice: 2, guessed: nil),
               .init(span: Span(25_000_000, 26_000_000)!, voice: 4, guessed: nil)]
    let score = CallQuality.voices(voices, turns: turns)
    #expect(score.voiceByAgent == ["А": 2, "Б": 3])
    #expect(score.correct == 5 && score.total == 5 && score.extra == 1)
    #expect(score.wrongUS == 1_000_000 && score.totalUS == 20_000_000 && score.errorPercent == 5)
    var words: [TimedWord] = []
    for turn in turns {
        var tokens = CallQuality.tokens(turn.text)
        switch turn.index {
        case 1, 2: tokens[0] = "там"
        case 3: tokens.append("вместе")
        case 4: tokens.removeFirst()
        default: break
        }
        words += tokens.enumerated().map { word($1, turn.span!.startUS + Int64($0 * 100_000)) }
    }
    let error = CallQuality.text(words, turns: turns, excluded: [])
    #expect(error.edits == 4 && error.words == 50 && error.percent == 8)
}

@Test func callTextUsesOnlyEligibleTurnsAndIgnoresCaseAndPunctuation() {
    let turns = [
        CallTurn(index: 1, agent: "A", text: "Don't STOP!", span: Span(0, 200_000)!, cut: false),
        CallTurn(index: 2, agent: "B", text: "unfinished", span: Span(200_000, 400_000)!, cut: true),
        CallTurn(index: 3, agent: "A", text: "disputed", span: Span(400_000, 600_000)!, cut: false)
    ]
    let words = [word("Dont", 0), word("stop.", 100_000), word("different", 200_000)]
    let result = CallQuality.text(words, turns: turns, excluded: [3])
    #expect(result.edits == 0 && result.words == 2)
    #expect(CallQuality.text(words, turns: turns, excluded: [1, 2, 3]).percent == nil)
}

@Test func disputeRequiresThreeWordsOrAllShortWordsAndMoreThanATenth() {
    for (length, edits, disputed) in [(12, 2, false), (12, 3, true), (40, 4, false), (2, 2, true)] {
        let reference = Array(repeating: "word", count: length).joined(separator: " ")
        let actual = Array(repeating: word("Word!", 0), count: length - edits)
        #expect(CallQuality.disputed(reference, recognized: actual) == disputed)
    }
}

@Test func callReportTreatsRussianYoAndYeAsEquivalent() {
    let turn = CallTurn(index: 1, agent: "А", text: "Ёж нашёл клён.",
                        span: Span(0, 500_000)!, cut: false)
    let remote = [word("Еж", 0), word("нашёл", 100_000), word("клен", 200_000)]
    let mic = [word("ёж", 0), word("нашел", 100_000), word("клен", 200_000)]

    #expect(!CallQuality.disputed(turn.text, recognized: remote))
    #expect(CallQuality.distance(CallQuality.tokens("Ёж нашёл ключ."), remote.flatMap { CallQuality.tokens($0.text) }) == 1)
    let text = CallQuality.text(remote, turns: [turn], excluded: [])
    #expect(text.edits == 0 && text.words == 3)
    let echo = CallQuality.echo(mic, remote: remote, turns: [turn])
    #expect(echo.duplicates == 3 && echo.ownerWords == 0)

    let benchmark = EchoWordCounts(raw: mic, remote: remote, cleaned: mic)
    #expect(benchmark.rawDuplicates == 1 && benchmark.duplicates == 1)
}

@Test func callVoicesOnlyScoreNonoverlappingPortionsPerOriginalTurn() {
    let a = CallTurn(index: 1, agent: "A", text: "да", span: Span(0, 4_000_000), cut: false)
    for nested in [true, false] {
        let b = CallTurn(index: 2, agent: "B", text: "да",
                         span: nested ? Span(1_000_000, 2_000_000) : Span(3_000_000, 7_000_000), cut: false)
        let segments = [ScoredSpeech(span: a.span!, voice: 2, guessed: nil),
                        ScoredSpeech(span: b.span!, voice: 3, guessed: nil),
                        ScoredSpeech(span: a.span!.intersecting(b.span!)!, voice: 1, guessed: nil)]
        let score = CallQuality.voices(segments, turns: [a, b])
        #expect(score.voiceByAgent == (nested ? ["A": 2] : ["A": 2, "B": 3]))
        #expect(score.total == (nested ? 1 : 2) && score.correct == score.total)
        #expect(score.wrongUS == 0 && score.totalUS == (nested ? 3_000_000 : 6_000_000))
    }
}

@Test func untimedAnswerScoresEachUtteranceInItsOwnWindow() {
    let first = CallTurn(index: 4, agent: "A", text: "Давайте проверим расписание", span: Span(20_000_000, 22_000_000),
                         cut: false, textTime: "unavailable")
    let second = CallTurn(index: 5, agent: "A", text: "на четверг", span: Span(22_800_000, 24_000_000),
                          cut: false, textTime: "unavailable")
    let words = [word("давайте", 20_000_000), word("проверим", 20_500_000), word("расписание", 21_500_000),
                 word("на", 22_800_000), word("четверг", 23_000_000)]
    let score = CallQuality.text(words, turns: [first, second], excluded: [])
    #expect(score.words == 5 && score.totalWords == 5 && score.edits == 0)
}

@Test func outsideTurnWordsScoreTheSameInControlAndOrdinaryCalls() {
    let turn = CallTurn(index: 1, agent: "A", text: "маяк", span: Span(100_000, 300_000), cut: false)
    let remote = [word("маяк", 110_000), word("остров", 320_000)]
    let ordinary = CallQuality.text(remote, turns: [turn], excluded: [])
    let control = CallQuality.text(remote, turns: [turn], excluded: [], scenario: IndexSet(integersIn: 0..<80_000))
    #expect(ordinary.edits == 0 && control.edits == ordinary.edits)
}

@Test func callEchoMatchesDigitsToRussianCardinals() {
    let turn = CallTurn(index: 1, agent: "А", text: "три", span: Span(10_000_000, 11_000_000), cut: false)
    let echo = CallQuality.echo([word("3", 10_200_000)], remote: [word("три", 10_100_000)], turns: [turn])
    #expect(echo.duplicates == 1 && echo.referenceWords == 1 && echo.ownerWords == 0)
}

@Test func numericEchoUsesTheInclusiveWindowAndConsumesOneMacWord() {
    let turn = CallTurn(index: 1, agent: "A", text: "2026", span: Span(5_000_000, 6_000_000), cut: false)
    let remote = [word("2026", 5_400_000)]
    func score(_ times: [Int64]) -> CallQuality.Echo {
        CallQuality.echo(times.map { word("2026", $0) }, remote: remote, turns: [turn])
    }
    #expect(score([5_000_000]).duplicates == 1)
    #expect(score([6_900_000]).duplicates == 1)
    #expect(score([7_000_000]).duplicates == 0 && score([7_000_000]).ownerWords == 1)
    #expect(score([5_000_000, 5_100_000]).ownerWords == 1)
}

@Test(arguments: ["двадцать пять", "twenty five"])
func compoundEchoUsesTheFirstOnsetOnEitherTrack(_ phrase: String) {
    let turn = CallTurn(index: 1, agent: "А", text: phrase, span: Span(10_000_000, 12_000_000), cut: false)
    let spoken = zip(phrase.components(separatedBy: " "), [10_000_000, 11_800_000] as [Int64]).map(word)
    let digits = [word("25", 10_100_000)]
    for (mic, mac) in [(digits, Array(spoken.reversed())), (spoken, digits), (spoken, spoken)] {
        let result = CallQuality.echoAndOwner(mic, remote: mac, turns: [turn])
        #expect(result.echo.duplicates == 1 && result.echo.referenceWords == 1 && result.owner.isEmpty)
    }
    let late = CallQuality.echo([word("25", 11_600_000)], remote: spoken, turns: [turn])
    #expect(late.duplicates == 0 && late.ownerWords == 1)
    #expect(CallQuality.text(digits, turns: [turn], excluded: []).words == 2)
}

@Test(arguments: [("five", "5"), ("zero", "0"), ("ноль", "0"), ("две тысячи двадцать шесть", "2026"),
                  ("девять тысяч девятьсот девяносто девять", "9999"),
                  ("nine thousand nine hundred and ninety-nine", "9999"), ("тысяча две", "1002"),
                  ("двумя тысячами двадцатью пятью", "2025"), ("Model7", "model7")])
func echoMatchesCardinalsAndPreservesAlphanumericWords(_ example: (String, String)) {
    let (spelling, digits) = example
    let turn = CallTurn(index: 1, agent: "A", text: digits, span: Span(0, 2_000_000), cut: false)
    let mac = spelling.split(separator: " ").enumerated().map { word(String($1), Int64($0) * 100_000) }
    let echo = CallQuality.echo([word(digits, 100_000)], remote: mac, turns: [turn])
    #expect(echo.duplicates == 1 && echo.referenceWords == 1 && echo.ownerWords == 0)
}

@Test func echoCardinalsRespectTurnBoundariesAndOverlappingReferences() {
    let a = CallTurn(index: 1, agent: "A", text: "twenty", span: Span(0, 500_000), cut: false)
    let b = CallTurn(index: 2, agent: "B", text: "five", span: Span(500_000, 900_000), cut: false)
    let mac = [word("twenty", 100_000), word("five", 500_000)]
    let separate = CallQuality.echo([word("20", 100_000), word("5", 500_000)], remote: mac, turns: [a, b])
    #expect(separate.duplicates == 2 && separate.referenceWords == 2)
    let c = CallTurn(index: 3, agent: "C", text: "25", span: Span(0, 1_000_000), cut: false)
    let spoken = CallQuality.echo([word("25", 200_000)], remote: mac, turns: [a, c])
    #expect(spoken.duplicates == 1 && spoken.referenceWords == 2)
    let foreign = CallQuality.echo([word("six", 500_000)], remote: [word("6", 500_000)], turns: [b])
    #expect(foreign.duplicates == 0 && foreign.ownerWords == 1)
}

@Test func echoKeepsCardinalsFromAdjacentTurnsSeparateOnBothTracks() {
    let turns = [
        CallTurn(index: 1, agent: "А", text: "осталось двадцать", span: Span(10_000_000, 12_000_000), cut: false),
        CallTurn(index: 2, agent: "Б", text: "пять минут", span: Span(12_500_000, 14_000_000), cut: false)
    ]
    let words = [word("двадцать", 11_800_000), word("пять", 12_600_000)]
    let echo = CallQuality.echo(words, remote: words, turns: turns)
    #expect(echo.duplicates == 2 && echo.referenceWords == 4 && echo.ownerWords == 0)
}

@Test func echoKeepsOverlappingCardinalsSeparateWhenNeitherTurnContainsTheNumber() {
    let turns = [
        CallTurn(index: 1, agent: "А", text: "осталось двадцать минут", span: Span(10_000_000, 14_000_000), cut: false),
        CallTurn(index: 2, agent: "Б", text: "пять вопросов", span: Span(11_000_000, 15_000_000), cut: false)
    ]
    let words = [word("двадцать", 12_000_000), word("пять", 12_400_000)]
    let echo = CallQuality.echo(words, remote: words, turns: turns)
    #expect(echo.duplicates == 2 && echo.referenceWords == 5 && echo.ownerWords == 0)
}

@Test func echoJoinsTheOuterTurnsNumberAcrossANestedTurn() {
    let turns = [
        CallTurn(index: 1, agent: "А", text: "сто двадцать пять", span: Span(10_000_000, 14_000_000), cut: false),
        CallTurn(index: 2, agent: "Б", text: "да", span: Span(11_000_000, 11_500_000), cut: false)
    ]
    let words = [word("сто", 10_500_000), word("двадцать", 11_200_000), word("пять", 12_000_000)]
    let digits = [word("125", 10_600_000)]
    for (mic, mac) in [(digits, words), (words, digits)] {
        let echo = CallQuality.echo(mic, remote: mac, turns: turns)
        #expect(echo.duplicates == 1 && echo.referenceWords == 2 && echo.ownerWords == 0)
    }
}

@Test func echoKeepsOwnerCardinalsAtAndAfterTheTurnEnd() {
    let turn = CallTurn(index: 1, agent: "А", text: "25", span: Span(10_000_000, 12_000_000), cut: false)
    let mic = [word("двадцать", 12_000_000), word("пять", 12_200_000)]
    let result = CallQuality.echoAndOwner(mic, remote: [word("25", 11_900_000)], turns: [turn])
    #expect(result.echo.duplicates == 0 && result.echo.ownerWords == 2 && result.echo.ownerOverAgent == 0)
    #expect(result.owner.map(\.text) == ["двадцать", "пять"])
}

@Test(arguments: [("2.5", "25"), ("2,5", "25"), (".5", "5"), ("-5", "5"), ("−5", "5"),
                  ("+5", "5"), ("1/2", "12"), ("5%", "5")])
func distinctNumericFormsAreNeverEchoes(_ example: (String, String)) {
    let (literal, integer) = example
    let turn = CallTurn(index: 1, agent: "A", text: integer, span: Span(0, 1_000_000), cut: false)
    let candidate = word(literal, 100_000)
    let digit = word(integer, 150_000)
    for (mic, mac) in [(candidate, digit), (digit, candidate), (candidate, candidate)] {
        let echo = CallQuality.echo([mic], remote: [mac], turns: [turn])
        #expect(echo.duplicates == 0 && echo.ownerWords == 1)
    }
}

@Test func echoKeepsNumericLiteralsInOverlappingTurnsAndStripsSentencePunctuation() {
    let span = Span(0, 1_000_000)
    let turns = [CallTurn(index: 1, agent: "A", text: "«2.5»!", span: span, cut: false),
                 CallTurn(index: 2, agent: "B", text: "twenty five", span: span, cut: false)]
    let words = [word("2.5", 100_000), word("25.", 300_000)]
    let echo = CallQuality.echo(words, remote: words, turns: turns)
    #expect(echo.duplicates == 2 && echo.referenceWords == 2 && echo.ownerWords == 0)
}

@Test func benchmarkContractExampleCountsEditsVocabularyAndEnglish() {
    let turn = CallTurn(index: 1, agent: "Марина",
                        text: "Ярослава Вешнякова запускает feature flags в Квиллфорд",
                        span: Span(0, 5_000_000), cut: false)
    let remote = zip(["ярослава", "вешнякова", "запускает", "фича", "флагс", "в", "квиллфорд"],
                     [100_000, 500_000, 1_000_000, 1_500_000, 2_000_000, 2_500_000, 3_000_000] as [Int64]).map(word)
    let score = CallQuality.benchmark(remote, turns: [turn], vocabulary: ["ярослав", "вешняков", "квиллфорд"])
    #expect(score == .init(edits: 2, words: 7, vocabularyHits: 3, vocabularyWords: 3,
                           englishHits: 0, englishWords: 2))
}

@Test func benchmarkInflectedMismatchCountsVocabularyWordWithoutHit() {
    let turn = CallTurn(index: 1, agent: "Марина", text: "Вешнякова",
                        span: Span(0, 1_000_000), cut: false)
    let score = CallQuality.benchmark([word("вешняковой", 100_000)], turns: [turn], vocabulary: ["вешняков"])
    #expect(score == .init(edits: 1, words: 1, vocabularyHits: 0, vocabularyWords: 1,
                           englishHits: 0, englishWords: 0))
}

@Test func benchmarkOverlapCreditsEarlierTurnOnceWithoutDoubling() {
    let earlier = CallTurn(index: 1, agent: "Марина", text: "квиллфорд",
                           span: Span(0, 2_000_000), cut: false)
    let later = CallTurn(index: 2, agent: "Олег", text: "квиллфорд",
                         span: Span(1_000_000, 3_000_000), cut: false)
    let remote = [word("квиллфорд", 1_200_000), word("пуск", 2_500_000)]
    let score = CallQuality.benchmark(remote, turns: [earlier, later], vocabulary: ["квиллфорд"])
    #expect(score == .init(edits: 1, words: 2, vocabularyHits: 1, vocabularyWords: 2,
                           englishHits: 0, englishWords: 0))
}

@Test func benchmarkAlignmentTieBreakPicksEarlierMatchedWord() {
    let alignment = CallQuality.align(["альфа", "бета"], ["бета", "альфа"])
    #expect(alignment.edits == 2)
    #expect(alignment.pairs.count == 1)
    #expect(alignment.pairs[0].expected == 0 && alignment.pairs[0].actual == 1)
    let turn = CallTurn(index: 1, agent: "Марина", text: "альфа бета",
                        span: Span(0, 1_000_000), cut: false)
    let remote = [word("бета", 100_000), word("альфа", 300_000)]
    let alphaScore = CallQuality.benchmark(remote, turns: [turn], vocabulary: ["альфа"])
    let betaScore = CallQuality.benchmark(remote, turns: [turn], vocabulary: ["бета"])
    #expect(alphaScore.vocabularyHits == 1 && alphaScore.vocabularyWords == 1)
    #expect(betaScore.vocabularyHits == 0 && betaScore.vocabularyWords == 1)
}

@Test func benchmarkExcludesGreetingPhraseUntimedCutsAndOutsideWordsAndSplitsMultiWordEntries() {
    let phrase = CallTurn(index: 1, agent: "Марина", text: "Квиллфорд canary",
                          span: Span(0, 1_000_000), cut: false, phrase: true)
    let untimedCut = CallTurn(index: 2, agent: "Олег", text: "Вешнякова rollback",
                              span: Span(1_000_000, 2_000_000), cut: true, textTime: "unavailable")
    let live = CallTurn(index: 3, agent: "Марина", text: "Ярослава Вешнякова проверяет canary",
                        span: Span(2_000_000, 4_000_000), cut: false)
    let remote = [
        word("квиллфорд", 100_000), word("canary", 200_000),
        word("вешнякова", 1_100_000),
        word("ярослава", 2_100_000), word("вешнякова", 2_400_000),
        word("проверяет", 2_700_000), word("canary", 3_000_000),
        word("лишнее", 5_000_000)
    ]
    let score = CallQuality.benchmark(remote, turns: [phrase, untimedCut, live],
                                      vocabulary: ["ярослав вешняков", "квиллфорд"])
    #expect(score == .init(edits: 0, words: 4, vocabularyHits: 2, vocabularyWords: 2,
                           englishHits: 1, englishWords: 1))
}
