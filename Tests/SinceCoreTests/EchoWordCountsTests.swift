import Testing
import WhisprCore

private func word(_ text: String, _ start: Int64) -> TimedWord {
    TimedWord(text: text, span: Span(start, start + 1)!)
}

@Test func twoOwnerAnswersCannotClaimOneCleanedAnswerTwice() {
    let count = EchoWordCounts(raw: [word("ДА!", 0), word("да", 500_000)], remote: [],
                               cleaned: [word("Да", 300_000)])
    #expect(count.ownerWords == 2 && count.retained == 1)
    #expect(count.duplicates == 0 && !count.eligible)
}

@Test func equalDistancesConsumeEarlierRemoteWordAndToleranceIsInclusive() {
    // Sorting the queries and choosing the earlier of the two matches leaves the last word within range.
    let raw = [word("эхо", 4_500_000), word("Эхо", 2_000_000), word("лёд", 8_000_000)]
    let mac = [word("эхо", 3_000_000), word("эхо", 1_000_000), word("лед", 8_000_000)]
    let clean = [word("эхо", 1_200_000), word("эхо", 1_300_000), word("лёд", 8_600_000)]
    let count = EchoWordCounts(raw: raw, remote: mac, cleaned: clean)
    #expect(count.rawDuplicates == 2 && count.ownerWords == 1)
    #expect(count.remoteWords == 3 && count.duplicates == 1 && count.retained == 1)
}

@Test func nearestUnoccupiedCandidateWinsBeforeLaterQueries() {
    let count = EchoWordCounts(raw: [word("раз", 2_400_000), word("раз", 4_500_000)],
                               remote: [word("раз", 1_000_000), word("раз", 3_000_000)], cleaned: [])
    #expect(count.rawDuplicates == 1 && count.ownerWords == 1)
}

@Test func lostWordsUseMacIntervalsAndPossibleEchoIsReusableInBothBuckets() {
    let remote = [TimedWord(text: "снег", span: Span(5_000_000, 7_000_000)!)]
    let raw = [word("снег", 1_000_000), word("снег", 999_999), word("лес", 4_500_000),
               word("лес", 4_499_999), word("снег", 7_500_000), word("снег", 7_500_001)]
    let count = EchoWordCounts(raw: raw, remote: remote, cleaned: [])
    #expect(count.losses.simultaneous == 2 && count.losses.quiet == 4)
    #expect(count.losses.simultaneousPossibleEcho == 1 && count.losses.quietPossibleEcho == 2)
    let taken = [word("СНЕГ!", 8_400_000), word("снег", 9_000_000), word("снег", 9_000_001)]
    let added = EchoWordCounts.Additions(takenRaw: taken, copy: [word("снег", 7_800_000)], remote: remote)
    #expect(added.count == 2 && added.possibleEcho == 1)
}
