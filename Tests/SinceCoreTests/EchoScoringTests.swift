import Testing
import WhisprCore

@Test func echoAfterAgaIsLeakageAtZeroDelay() {
    let events = [EchoEvent(.owner, .overlap, "ага", 74_138_000, 74_512_000),
                  EchoEvent(.remote, .overlap, "придется", 74_400_000, 74_680_000)]
    let mic = [EchoWord("придётся", 74_520_000, 74_760_000)]
    let remote = [EchoWord("придется", 74_400_000, 74_680_000)]
    let score = EchoScoring.score(events: events, mic: mic, remote: remote, echoOnly: [], headphones: [], lagUS: 0)
    #expect(score.ownerPairs.isEmpty && score.echo == [0] && score.leakage == 1)
}

@Test func uguUsesTheSamePairForLeakageAndAnswer() {
    let events = [EchoEvent(.owner, .overlap, "угу", 111_426_000, 111_815_000),
                  EchoEvent(.remote, .overlap, "развесить", 111_240_000, 111_720_000)]
    let score = EchoScoring.score(events: events, mic: [.init("Угу!", 111_640_000, 111_680_000)], remote: [],
                                  echoOnly: [], headphones: [], lagUS: 20_000)
    #expect(score.ownerPairs == [0: 0])
    #expect(score.ownerPairs.filter { EchoScoring.isAnswer(events[$0.key]) } == [0: 0])
    #expect(score.leakage == 0)
}

@Test func echoScoreUsesNearestUniquePairAndClassifiesMacSound() {
    let events = [EchoEvent(.owner, .music, "да-да", 500_000, 800_000),
                  EchoEvent(.owner, .music, "да", 650_000, 750_000),
                  EchoEvent(.mac, .music, "", 100_000, 1_000_000),
                  EchoEvent(.mac, .voiceNotification, "кактус", 1_000_000, 2_000_000),
                  EchoEvent(.owner, .voiceNotification, "цветёт", 1_250_000, 1_750_000)]
    let mic: [EchoWord] = [.init("Да", 630_000, 640_000), .init("дада", 510_000, 600_000),
                           .init("лишнее", 700_000, 900_000), .init("кактус", 1_020_000, 1_200_000),
                           .init("цветет!", 1_260_000, 1_770_000), .init("ветка", 1_800_000, 1_900_000)]
    let score = EchoScoring.score(events: events, mic: mic, remote: [], echoOnly: [], headphones: [mic[3], mic[5]], lagUS: 20_000)
    #expect(score.ownerPairs == [0: 1, 1: 0, 4: 4])
    #expect(score.echo == [3] && score.unresolved == [2] && score.recognitionErrors == [5])
    #expect(score.leakage == 2)
    let far = [EchoWord("КАКТУС!", 1_520_000, 1_600_000)]
    #expect(EchoScoring.wordFilter(mic, remote: far).count == mic.count - 1)
}

@Test func echoBindingRequiresTwentyConsistentPairs() {
    let events: [EchoEvent] = (0..<20).map { index in
        let start = Int64(index) * 2_000_000
        return EchoEvent(.remote, .remoteOnly, "штрих", start, start + 100_000)
    }
    func words(_ deltas: [Int64]) -> [EchoWord] {
        zip(events, deltas).map { event, delta in EchoWord("Штрих.", event.startUS + delta, event.endUS + delta) }
    }
    let consistent = words(Array(repeating: 88_000, count: 20))
    #expect(EchoScoring.offset(events: events, source: .remote, words: consistent) == 88_000)
    #expect(EchoScoring.offset(events: events, source: .remote, words: Array(consistent.dropLast())) == nil)
    #expect(EchoScoring.offset(events: events, source: .remote, words: words(Array(repeating: 0, count: 10) + Array(repeating: 100_001, count: 10))) == nil)
}

@Test func simultaneousWordRequiresBothChannelsAndEchoOnlyControl() {
    let events = [EchoEvent(.owner, .simultaneous, "камень", 1_000_000, 1_500_000),
                  EchoEvent(.remote, .simultaneous, "камень", 1_000_000, 1_500_000)]
    let word = [EchoWord("камень", 1_010_000, 1_400_000)]
    func score(_ mic: [EchoWord], _ remote: [EchoWord], _ echo: [EchoWord]) -> EchoScoring.Score {
        EchoScoring.score(events: events, mic: mic, remote: remote, echoOnly: echo, headphones: [], lagUS: 0)
    }
    #expect(score(word, word, []).simultaneousOK)
    #expect(!score([], word, []).simultaneousOK)
    #expect(!score(word, [], []).simultaneousOK)
    #expect(!score(word, word, word).simultaneousOK)
}
