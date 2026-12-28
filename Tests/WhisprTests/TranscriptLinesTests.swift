import Testing
import WhisprCore

private func word(_ text: String, _ startMS: Int, _ endMS: Int) -> TimedWord {
    TimedWord(text: text, span: Span(Int64(startMS) * 1_000, Int64(endMS) * 1_000)!)
}

@Test func displayJoinsAcrossGuessChangesAndTheOldPauseThreshold() {
    let words = [word("шар", 0, 100), word("летит", 200, 300), word("вверх", 1050, 1150)]
    let activity = [Activity(group: 7, span: words[0].span)]
    let source = Transcript.attributedTurns(microphone: [], mac: words, activity: activity)
    #expect(source.map(\.guessed) == [false, true, true])
    let display = TranscriptLines.build(turns: source.map(\.turn), microphone: [], remote: numbered(words))
    #expect(display.lines.map(\.text) == ["шар летит вверх"])
}

private func numbered(_ words: [TimedWord], from first: Int = 0) -> [TranscriptLines.NumberedWord] {
    words.enumerated().map { (first + $0.offset, $0.element) }
}

private func turn(_ channel: Channel, _ number: Int, _ speaker: Speaker) -> Turn {
    Turn(id: "\(channel.rawValue)-\(number)", span: Span(0, 1)!, speaker: speaker, text: "", channel: channel)
}

private let remoteTurn = turn(.remote, 0, .remote(7))
private let micTurn = turn(.mic, 0, .me)
private let explanation = (0..<9).map { word("шаг\($0)", $0 * 1000, ($0 + 1) * 1000) }

private func display(_ mac: [TimedWord], _ mic: [TimedWord] = [], turns: [Turn] = [remoteTurn, micTurn],
                     corrections: [TranscriptLines.Correction] = []) -> TranscriptLines {
    TranscriptLines.build(turns: turns, microphone: numbered(mic), remote: numbered(mac), corrections: corrections)
}

@Test func briefAcknowledgementInsideNineSecondsIsHidden() {
    let result = display(explanation, [word("угу", 4000, 4400)])
    #expect(result.lines.map(\.text) == [explanation.map(\.text).joined(separator: " ")])
    #expect(result.lines.first?.span == Span(0, 9_000_000))
    #expect(result.lines.first?.overlap == false)
    #expect(result.hidden.map(\.channel) == [.mic])
    #expect(result.hidden.first?.firstWord == 0)
    #expect(result.hidden.first?.lastWord == 0)
    #expect(result.hidden.first?.wordCount == 1)
    #expect(result.hidden.first?.durationUS == 400_000)
}

@Test func shortYesOrNoInsideAnotherSpeakersExplanationStaysVisible() {
    let whole = explanation.map(\.text).joined(separator: " ")
    for answer in [[word("Да.", 4000, 4300)], [word("нет", 4000, 4300)], [word("ну", 4000, 4100), word("ок", 4200, 4400)]] {
        let result = display(explanation, answer)
        #expect(result.lines.map(\.id) == ["remote-0", "mic-0"])
        #expect(result.lines.map(\.text) == [whole, answer.map(\.text).joined(separator: " ")])
        #expect(result.hidden.isEmpty)
    }
    let remote = display([word("yes", 4000, 4300)], explanation)
    #expect(remote.lines.map(\.id) == ["mic-0", "remote-0"])
    #expect(remote.hidden.isEmpty)
    #expect(display(explanation, [word("угу", 4000, 4400)]).hidden.map(\.channel) == [.mic])

    // On the Mac channel the answer splits the other voice's line, so each line stays one stretch of words.
    let mac = [word("строим", 10_000, 10_400), word("да", 10_450, 10_580), word("синий", 10_600, 10_820), word("мост", 10_900, 11_100)]
    let turns = [remoteTurn, turn(.remote, 1, .remote(8)), turn(.remote, 2, .remote(7))]
    let shared = display(mac, turns: turns)
    #expect(shared.lines.map(\.text) == ["строим", "да", "синий мост"])
    #expect(shared.lines.map(\.author) == [.voice(7), .voice(8), .voice(7)])
    #expect(shared.hidden.isEmpty)
}

@Test func threeWordsOrMoreThanASecondInterruptAtTheAnswer() {
    for answer in [[word("это", 4000, 4200), word("наш", 4300, 4500), word("макет", 4600, 4800)],
                   [word("погоди", 4000, 5001)]] {
        let result = display(explanation, answer)
        #expect(result.lines.map(\.id) == ["remote-0", "mic-0", "remote-4"])
        #expect(result.lines[0].lastWord == 3)
        #expect(result.lines[1].text == answer.map(\.text).joined(separator: " "))
        #expect(result.lines.map(\.overlap) == [false, true, true])
        #expect(result.hidden.isEmpty)
    }
}

@Test func independentYesBetweenQuestionAndThirdSpeakerStaysVisible() {
    let result = display([word("готово?", 0, 500), word("начинаем", 1800, 2000)], [word("да", 1500, 1700)],
                         turns: [remoteTurn, micTurn, turn(.remote, 1, .remote(8))])
    #expect(result.lines.map(\.author) == [.voice(7), .me, .voice(8)])
    #expect(result.lines.map(\.text) == ["готово?", "да", "начинаем"])
}

@Test func oldMiddleTurnCorrectionStaysOnItsOriginalWords() {
    let words = (0..<6).map { word("лист\($0)", $0 * 180, $0 * 180 + 100) }
    let turns = [remoteTurn, turn(.remote, 2, .remote(7)), turn(.remote, 4, .remote(7))]
    #expect(display(words, turns: turns).lines.map(\.id) == ["remote-0"])
    let result = display(words, turns: turns, corrections: [.init(words: 2...3, person: "p1")])
    #expect(result.lines.map(\.author) == [.voice(7), .person("p1"), .voice(7)])
    #expect(result.lines.map(\.text) == ["лист0 лист1", "лист2 лист3", "лист4 лист5"])
}

@Test func pauseUsesTheLatestWordEndAndCutsAtOneAndAHalfSeconds() {
    let words = [word("рисуем", 0, 2000), word("синим", 100, 200), word("круг", 3499, 3600),
                 word("второй", 5100, 5200), word("третий", 7200, 7300)]
    let result = display(words)
    #expect(result.lines.map(\.text) == ["рисуем синим круг", "второй", "третий"])
}

@Test func fortySecondsSplitAtFirstEligibleGapOrBeforeExceedingTheCap() {
    let continuous = (0..<40).map { word("кадр\($0)", 1000 * $0, 1000 * ($0 + 1)) }
    var paused = continuous
    paused[28] = word("ранний", 28_000, 28_650)
    paused[30] = word("малый", 30_000, 30_701)
    paused[31] = word("порог", 31_000, 31_700)
    for (words, split) in [(continuous, 34), (paused, 32)] {
        let result = display(words)
        #expect(result.lines.map(\.firstWord) == [0, split])
        #expect(result.lines.map(\.lastWord) == [split - 1, 39])
        #expect(result.lines.allSatisfy { $0.span.durationUS <= 34_000_000 })
    }
}

@Test func finalShortAnswerRemainsEvenWhenTheLastWordOverlapsIt() {
    let result = display(explanation, [word("да", 8500, 8800)])
    #expect(result.lines.map(\.id) == ["remote-0", "mic-0"])
    #expect(result.lines.map(\.overlap) == [true, true])
    #expect(result.hidden.isEmpty)
}

@Test func successiveInsertionsAreMeasuredSeparatelyAndSourceOrdinalsSurvive() {
    let mac = [word("берём", 0, 950), word("вот", 1000, 1400), word("так", 1400, 2000),
               word("круг", 2100, 2700), word("готово", 3000, 3500)]
    let turns = [turn(.remote, 9, .remote(1)), turn(.remote, 10, .remote(2)), turn(.remote, 12, .remote(1)), micTurn]
    let microphone = [word("угу", 2010, 2090)]
    // The outer speaker continues within the pause threshold. The Mac insertion is
    // exactly two words and one second; the microphone insertion is independent.
    func build(_ turns: [Turn]) -> TranscriptLines {
        TranscriptLines.build(turns: turns, microphone: numbered(microphone), remote: numbered(mac, from: 9))
    }
    let result = build(turns)
    #expect(result == build(turns))
    #expect(result == build(turns.reversed()))
    #expect(result.lines.map(\.text) == ["берём круг готово"])
    #expect(result.lines.map(\.id) == ["remote-9"])
    #expect(result.lines.first?.lastWord == 13)
    #expect(result.lines.first?.overlap == false)
    #expect(result.hidden.map(\.channel) == [.remote, .mic])
    #expect(result.hidden.map(\.firstWord) == [10, 0])
    #expect(result.hidden.map(\.lastWord) == [11, 0])
    #expect(result.hidden.map(\.wordCount) == [2, 1])
    #expect(result.hidden.map(\.durationUS) == [1_000_000, 80_000])
}

@Test func fillersOnlyContributeTextInsideTheirOwnLine() {
    let words = [word("эм", 0, 100), word("мост", 200, 300), word("Х-хмм!", 400, 600),
                 word("…", 610, 620), word("42", 700, 800), word("ммм", 1200, 2000),
                 word("новый", 2300, 2500), word("?", 2600, 3000)]
    let result = display(words, [word("Hmm!", 210, 250)])
    #expect(result.lines.map(\.text) == ["мост Х-хмм! … 42", "новый"])
    #expect(result.lines.map(\.firstWord) == [1, 6])
    #expect(result.lines.map(\.lastWord) == [4, 6])
    #expect(result.lines.map(\.span) == [Span(200_000, 800_000)!, Span(2_300_000, 2_500_000)!])
    #expect(result.lines.map(\.overlap) == [false, false])
    let fillers = ["мм", "хм", "Эээ-м", "HHHmm!", "Uummm", "", "…"].enumerated().map {
        word($0.element, $0.offset * 100, $0.offset * 100 + 80)
    }
    #expect(display(fillers).lines.isEmpty)
    #expect(display(fillers, corrections: [.init(words: 0...6, person: "p1")]).lines.isEmpty)
}

@Test func latinFillersNeverStartOrInterruptSpeechButStayInsideTheirAuthorsLine() {
    for sound in ["mm", "hm", "uh", "um", "mhm", "hmm", "M-mm!", "HhhM", "Uu-hh", "Mm-HH-mm…"] {
        let aside = word(sound, 4000, 5200)
        #expect(display([aside]).lines.isEmpty)
        let result = display(explanation, [aside])
        #expect(result.lines.map(\.span) == [Span(0, 9_000_000)!])
        #expect(result.lines.first?.overlap == false)
        #expect(result.hidden.isEmpty)

        let phrase = [word("план", 3700, 3900), aside, word("готов", 5300, 5500)]
        #expect(display(phrase).lines.map(\.text) == ["план \(sound) готов"])
    }
    for reply in ["oh", "huh", "m", "о", "а"] {
        #expect(display([word(reply, 0, 100)]).lines.map(\.text) == [reply])
    }
}

@Test func adjacentCorrectionsMergeOnlyWhenTheyAssignTheSamePerson() {
    let words = (0..<4).map { word("камень\($0)", 100 * $0, 100 * $0 + 80) }
    let first = TranscriptLines.Correction(words: 0...1, person: "p1")
    let same = display(words, corrections: [first, .init(words: 2...3, person: "p1")])
    #expect(same.lines.map(\.id) == ["remote-0"])
    #expect(same.lines.map(\.author) == [.person("p1")])
    let different = display(words, corrections: [first, .init(words: 2...3, person: "p2")])
    #expect(different.lines.map(\.id) == ["remote-0", "remote-2"])
    #expect(different.lines.map(\.author) == [.person("p1"), .person("p2")])
}

@Test func manualAssignmentProtectsAnOtherwiseHiddenWord() {
    let mac = [word("ладно", 3100, 3500)]
    #expect(display(mac, explanation).hidden.map(\.channel) == [.remote])
    let result = display(mac, explanation, corrections: [.init(words: 0...0, person: "p1")])
    #expect(result.hidden.isEmpty)
    #expect(result.lines.map(\.author) == [.me, .person("p1")])
    #expect(result.lines.map(\.id) == ["mic-0", "remote-0"])
    #expect(result.lines.map(\.overlap) == [true, true])
}

@Test func overlappingAssignmentsSelectTheCurrentAuthorOfTheirFirstWord() {
    let words = (0..<6).map { word("дуга\($0)", $0 * 150, $0 * 150 + 60) }
    let first = TranscriptLines.Correction(words: 1...3, person: "p1")
    let original = display(words, corrections: [first])
    let result = display(words, corrections: [first, .init(words: 2...5, person: "p2")])
    #expect(result.lines.map(\.text) == ["дуга0", "дуга1", "дуга2 дуга3", "дуга4 дуга5"])
    #expect(result.lines.map(\.author) == [.voice(7), .person("p1"), .person("p2"), .voice(7)])
    #expect(original.lines.map(\.text) == ["дуга0", "дуга1 дуга2 дуга3", "дуга4 дуга5"])
    #expect(original == display(words, corrections: [first]))
}

@Test func assigningTheEnclosingRangeLeavesTheOtherVoiceHidden() {
    let mac = [word("строим", 0, 400), word("угу", 450, 580), word("синий", 600, 820), word("мост", 900, 1100)]
    let turns = [remoteTurn, turn(.remote, 1, .remote(8)), turn(.remote, 2, .remote(7))]
    let original = display(mac, turns: turns)
    let edited = display(mac, turns: turns, corrections: [.init(words: 0...3, person: "p1")])
    #expect(edited.lines.map(\.author) == [.person("p1")])
    #expect(edited.lines.map(\.text) == ["строим синий мост"])
    #expect(edited.lines.map(\.words) == [[0, 2, 3]])
    #expect(edited.hidden == original.hidden)
    #expect(edited.hidden.map(\.firstWord) == [1])
    #expect(edited.lines.first?.overlap == false)
}

@Test func overlapRequiresVisibleSubstantiveWordsOnDifferentChannels() {
    let mac = [word("ноль", 0, 200), word("мм", 400, 600), word("два", 1000, 1200)]
    // Keep the test reply visible with three words. They touch speech, overlap a
    // filler, and occupy a gap between substantive words, respectively.
    let answer = [word("раз", 200, 300), word("и", 450, 550), word("два", 800, 1000)]
    #expect(display(mac, answer).lines.allSatisfy { !$0.overlap })
    let audible = [answer[0], answer[1], word("два", 800, 1001)]
    #expect(display(mac, audible).lines.map(\.overlap) == [false, true, true])
}

@Test func noTurnsProduceNoLinesAndMissingRemoteVoiceStaysUnknown() {
    #expect(display(explanation, explanation, turns: []).lines.isEmpty)
    let result = display(explanation, turns: [turn(.remote, 0, .unknown)])
    #expect(result.lines.map(\.author) == [.unknown])
}

@Test func shortAnswerKeepsBothWordsWhenALongSpeakerStartsBetweenThem() {
    let result = display([word("всё", 0, 80), word("ясно", 400, 500)], [word("показываю", 200, 1500)])
    #expect(result.lines.map(\.text) == ["всё ясно", "показываю"])
}

@Test func singleOverlongTimestampKeepsItsWordOnceAndBoundsPlayback() {
    let result = display([word("эхолот", 100, 40_100), word("сигнал", 40_200, 40_400)])
    #expect(result.lines.map(\.text) == ["эхолот", "сигнал"])
    #expect(result.lines.map(\.id) == ["remote-0", "remote-1"])
    #expect(result.lines.first?.span == Span(100_000, 34_100_000))
}

@Test func twoSeparateAcknowledgementsByOneSpeakerStayTwoHiddenPieces() {
    let mic = [word("угу", 3000, 3400), word("ага", 4500, 4800)]
    let turns = Transcript.turns(microphone: mic, mac: explanation, activity: [])
    let result = display(explanation, mic, turns: turns)
    #expect(result.lines.map(\.id) == ["remote-0"])
    #expect(result.hidden.map(\.firstWord) == [0, 1])
    #expect(result.hidden.map(\.durationUS) == [400_000, 300_000])
}

@Test func alternatingLongRepliesDoNotAbsorbTheFinalShortResponse() {
    let mic = [word("да", 700, 900), word("почти", 950, 1150), word("всё", 1300, 1500), word("ага", 2900, 3100)]
    let mac = [word("готово", 0, 500), word("отлично", 1700, 1900), word("тогда", 2000, 2200),
               word("начинаем", 2450, 2800)]
    let result = display(mac, mic)
    #expect(result.lines.map(\.text) == ["готово", "да почти всё", "отлично тогда начинаем", "ага"])
    #expect(result.hidden.isEmpty)
}

@Test func repeatedRemotePhrasesAreRemovedFromOwnerTurnsWhileShortReorderedShiftedAndAdjacentOwnerWordsStay() {
    func w(_ text: String, _ startUS: Int64, _ endUS: Int64) -> TimedWord {
        TimedWord(text: text, span: Span(startUS, endUS)!)
    }

    // AC1 + AC3: 3-word repeated phrase (with case, punctuation, ё/е differences)
    // flanked immediately by owner's words before and after.
    let before = w("слушаю", 1_800_000, 1_950_000)
    let after = w("понял", 2_650_000, 2_800_000)
    let repeatedMic = [
        before,
        w("Ёлка,", 2_000_000, 2_150_000),
        w("СИНИЙ!", 2_200_000, 2_350_000),
        w("мост.", 2_400_000, 2_600_000),
        after
    ]
    let remotePhrase = [
        w("елка", 2_050_000, 2_180_000),
        w("синий", 2_250_000, 2_380_000),
        w("мост", 2_450_000, 2_580_000)
    ]
    let turns = Transcript.turns(microphone: repeatedMic, mac: remotePhrase, activity: [Activity(group: 1, span: Span(2_000_000, 2_600_000)!)])
    let meTurns = turns.filter { $0.channel == .mic }
    #expect(meTurns.map(\.text) == ["слушаю понял"])
    let lines = TranscriptLines.build(turns: turns, microphone: numbered(repeatedMic), remote: numbered(remotePhrase))
    let meLines = lines.lines.filter { $0.channel == .mic }
    #expect(meLines.map(\.text) == ["слушаю", "понял"])
    #expect(meLines.map(\.span) == [before.span, after.span])

    // Exact 0.5s boundary (500_000 us) is still a repeat; 500_001 us is NOT.
    let atBoundaryMic = [
        w("камень", 1_500_000, 1_600_000),
        w("берег", 1_700_000, 1_800_000),
        w("ветер", 1_900_000, 2_000_000)
    ]
    let atBoundaryMac = [
        w("камень", 1_000_000, 1_100_000),
        w("берег", 1_200_000, 1_300_000),
        w("ветер", 1_400_000, 1_500_000)
    ]
    #expect(Transcript.turns(microphone: atBoundaryMic, mac: atBoundaryMac, activity: []).filter { $0.channel == .mic }.isEmpty)
    #expect(display(atBoundaryMac, atBoundaryMic).lines.filter { $0.channel == .mic }.isEmpty)

    let beyondBoundaryMic = [
        w("камень", 1_500_001, 1_600_000),
        w("берег", 1_700_001, 1_800_000),
        w("ветер", 1_900_001, 2_000_000)
    ]
    #expect(Transcript.turns(microphone: beyondBoundaryMic, mac: atBoundaryMac, activity: []).filter { $0.channel == .mic }.map(\.text) == ["камень берег ветер"])
    #expect(display(atBoundaryMac, beyondBoundaryMic).lines.filter { $0.channel == .mic }.map(\.text) == ["камень берег ветер"])

    // AC2: single matching word ("да") and two matching words stay.
    let singleYesMic = [w("да", 2_050_000, 2_180_000)]
    let singleYesMac = [w("да", 2_050_000, 2_180_000), w("ветер", 2_300_000, 2_450_000), w("стих", 2_500_000, 2_650_000)]
    #expect(Transcript.turns(microphone: singleYesMic, mac: singleYesMac, activity: []).filter { $0.channel == .mic }.map(\.text) == ["да"])
    #expect(display(singleYesMac, singleYesMic).lines.filter { $0.channel == .mic }.map(\.text) == ["да"])

    let twoWordsMic = [w("елка", 2_050_000, 2_180_000), w("синий", 2_250_000, 2_380_000)]
    #expect(Transcript.turns(microphone: twoWordsMic, mac: remotePhrase, activity: []).filter { $0.channel == .mic }.map(\.text) == ["елка синий"])
    #expect(display(remotePhrase, twoWordsMic).lines.filter { $0.channel == .mic }.map(\.text) == ["елка синий"])

    // AC2: same 3 words in a different order stay.
    let reorderedMic = [
        w("мост", 2_050_000, 2_180_000),
        w("синий", 2_250_000, 2_380_000),
        w("елка", 2_450_000, 2_580_000)
    ]
    #expect(Transcript.turns(microphone: reorderedMic, mac: remotePhrase, activity: []).filter { $0.channel == .mic }.map(\.text) == ["мост синий елка"])
    #expect(display(remotePhrase, reorderedMic).lines.filter { $0.channel == .mic }.map(\.text) == ["мост синий елка"])

    // Owner repeating one word 3 times while remote said it once stays.
    let tripleYesMic = [w("да", 2_000_000, 2_100_000), w("да", 2_120_000, 2_220_000), w("да", 2_240_000, 2_340_000)]
    #expect(Transcript.turns(microphone: tripleYesMic, mac: [w("да", 2_050_000, 2_150_000)], activity: []).filter { $0.channel == .mic }.map(\.text) == ["да да да"])
}

@Test func removedLeadingEchoPhrasePreservesSourceTurnOrdinalsAndOwnerWords() {
    let mic = [
        word("покажу", 0, 100), word("вам", 200, 300), word("карту", 400, 500),
        word("отменяем", 800, 900), word("запуск", 1400, 1500), word("синего", 1600, 1700),
        word("зонда", 1800, 1900), word("да", 4000, 4100)
    ]
    let mac = [
        word("покажу", 0, 100), word("вам", 200, 300), word("карту", 400, 500),
        word("завтра", 1200, 1300)
    ]
    let turns = Transcript.turns(microphone: mic, mac: mac, activity: [])
    #expect(turns.filter { $0.channel == .mic }.map(\.id) == ["mic-3", "mic-7"])
    let display = TranscriptLines.build(turns: turns, microphone: numbered(mic), remote: numbered(mac))
    let meLines = display.lines.filter { $0.channel == .mic }
    #expect(meLines.map(\.text) == ["отменяем запуск синего зонда", "да"])
    #expect(meLines.map(\.words) == [[3, 4, 5, 6], [7]])
}
