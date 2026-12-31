import Testing
@testable import WhisprCore

private let second: Int64 = 1_000_000

/// Unit basis vector `i` of `size` dimensions.
private func axis(_ i: Int, _ size: Int = 10) -> [Float] {
    (0..<size).map { $0 == i ? 1 : 0 }
}

/// A unit voice whose cosine with axis 0 is exactly `similarity`; the rest lies on the last axis.
private func voice(similarity: Float, size: Int = 10) -> [Float] {
    var vector = [Float](repeating: 0, count: size)
    vector[0] = similarity
    vector[size - 1] = (1 - similarity * similarity).squareRoot()
    return vector
}

private func memory(people: Int) -> [String: [Float]] {
    Dictionary(uniqueKeysWithValues: (0..<people).map { ("person-\($0)", axis($0)) })
}

@Test func simpleRuleNamesFromSixtyFiveHundredths() {
    let known = memory(people: 3)
    let above = VoiceMatching.best(voice(similarity: 0.66), memory: known, adjusted: false)!
    #expect(above.person == "person-0" && above.score >= VoiceMatching.simpleThreshold)
    let below = VoiceMatching.best(voice(similarity: 0.64), memory: known, adjusted: false)!
    #expect(below.person == "person-0" && below.score < VoiceMatching.simpleThreshold)
    #expect(VoiceMatching.best(voice(similarity: 0.9), memory: [:], adjusted: false) == nil)
}

@Test func adjustedRuleSubtractsTheMeanSimilarityToOthersAndNeedsSevenPeople() {
    // Orthogonal memories: A(x) and A(m) are zero, so the adjusted score equals the cosine.
    let seven = memory(people: 7)
    let named = VoiceMatching.best(voice(similarity: 0.51), memory: seven, adjusted: true)!
    #expect(named.person == "person-0" && named.score >= VoiceMatching.adjustedThreshold)
    let unnamed = VoiceMatching.best(voice(similarity: 0.49), memory: seven, adjusted: true)!
    #expect(unnamed.score < VoiceMatching.adjustedThreshold)
    #expect(VoiceMatching.best(voice(similarity: 0.99), memory: memory(people: 6), adjusted: true) == nil)

    // A voice close to everybody: 0.70 to the candidate passes the simple rule, the correction removes it.
    var crowd = [Float](repeating: 0.25, count: 10)
    crowd[0] = 0.70
    crowd = VoiceMatching.normalized(crowd)!
    let simple = VoiceMatching.best(crowd, memory: seven, adjusted: false)!
    let adjusted = VoiceMatching.best(crowd, memory: seven, adjusted: true)!
    #expect(simple.person == "person-0" && adjusted.person == "person-0")
    #expect(simple.score > adjusted.score)
    let expected = simple.score - VoiceMatching.cosine(crowd, axis(1)) * 6 / 6 / 2
    #expect(abs(adjusted.score - expected) < 1e-5)
}

@Test func alternatingRepliesOfOneToThreeSecondsAreMixedOnlyWhenCutPerReply() {
    // Two fictional speakers alternate under one voice: 1, 2 and 3 s replies.
    var intervals: [Span] = [], owner: [Span: Int] = [:]
    var cursor: Int64 = 0
    for (i, length) in [2, 3, 1, 2, 3, 2, 3, 2, 1, 3, 2, 3, 2, 2, 3, 2].enumerated() {
        let span = Span(cursor, cursor + Int64(length) * second)!
        intervals.append(span)
        owner[span] = i % 2
        cursor = span.endUS + second / 10
    }
    let pieces = VoiceChunks.mix(intervals)
    #expect(pieces.allSatisfy { $0.durationUS >= VoiceChunks.mixMinimumUS && $0.durationUS <= VoiceChunks.mixPieceUS })
    #expect(pieces.allSatisfy { owner[$0] != nil })
    let vectors = pieces.map { axis(owner[$0]!) }
    #expect(VoiceMatching.isMixed(vectors))

    // Glued 10 s pieces hold both speakers, so every piece looks alike and the mix is invisible.
    let glued = VoiceChunks.fingerprint(intervals).map { piece -> [Float] in
        var sum: [Float] = [0, 0]
        for part in piece {
            let speaker = owner[intervals.first { $0.startUS <= part.startUS && part.endUS <= $0.endUS }!]!
            sum[speaker] += Float(part.durationUS)
        }
        return VoiceMatching.normalized(sum)!
    }
    #expect(glued.count >= 3 && !VoiceMatching.isMixed(glued))

    // One speaker with small variation is clean; a 20% minority is not reported either.
    let clean = (0..<10).map { VoiceMatching.normalized([1, Float($0) * 0.02, 0])! }
    #expect(!VoiceMatching.isMixed(clean))
    let minority = (0..<10).map { axis($0 < 2 ? 1 : 0) }
    #expect(!VoiceMatching.isMixed(minority))
    #expect(!VoiceMatching.isMixed([axis(0)]))
}

@Test func fingerprintGluesIntervalsFromHalfASecondIntoAtMostTwelveTenSecondPieces() {
    #expect(VoiceChunks.fingerprint([Span(0, 9 * second)!]).isEmpty)
    // Intervals under 0.5 s never count toward the 10 s.
    let short = (0..<40).map { Span(Int64($0) * second, Int64($0) * second + 400_000)! }
    #expect(VoiceChunks.fingerprint(short + [Span(100 * second, 109 * second)!]).isEmpty)

    let pieces = VoiceChunks.fingerprint([Span(0, 6 * second)!, Span(10 * second, 16 * second)!, Span(20 * second, 23 * second)!])
    #expect(pieces.count == 2)
    #expect(pieces[0] == [Span(0, 6 * second)!, Span(10 * second, 14 * second)!])
    #expect(pieces[1] == [Span(14 * second, 16 * second)!, Span(20 * second, 23 * second)!])

    let long = VoiceChunks.fingerprint([Span(0, 600 * second)!])
    #expect(long.count == VoiceChunks.fingerprintPieces)
    #expect(long.first![0].startUS < 60 * second && long.last![0].startUS > 540 * second)
}

@Test func renamedLinesLeaveTheVoiceAndMixPiecesStayWithinOneReply() {
    let left = VoiceChunks.subtract([Span(0, 10 * second)!, Span(8 * second, 12 * second)!], [Span(4 * second, 6 * second)!])
    #expect(left == [Span(0, 4 * second)!, Span(6 * second, 10 * second)!, Span(8 * second, 12 * second)!])
    #expect(VoiceChunks.speechUS(left) == 10 * second)
    let pieces = VoiceChunks.mix([Span(0, 11 * second)!, Span(20 * second, 21 * second)!])
    #expect(pieces == [Span(0, 5 * second)!, Span(5 * second, 10 * second)!])
    let many = VoiceChunks.mix((0..<40).map { Span(Int64($0) * 3 * second, Int64($0) * 3 * second + 2 * second)! })
    #expect(many.count == VoiceChunks.mixPieces)
}

@Test func touchingRepliesOfTwoPeopleStaySeparateInTheMixCheck() {
    // Replies of 2 s and 3 s alternate without a pause, three times; one group holds them all.
    var intervals: [Span] = [], owner: [Span: Int] = [:], cursor: Int64 = 0
    for i in 0..<6 {
        let span = Span(cursor, cursor + (i.isMultiple(of: 2) ? 2 : 3) * second)!
        intervals.append(span)
        owner[span] = i % 2
        cursor = span.endUS
    }
    let pieces = VoiceChunks.mix(intervals)
    #expect(pieces == intervals)
    #expect(VoiceMatching.isMixed(pieces.map { owner[$0] == 0 ? [1, 0] : [0, 1] }))
    // Speech time and the fingerprint still treat the touching replies as one stretch.
    #expect(VoiceChunks.speechUS(intervals) == 15 * second)
    #expect(VoiceChunks.fingerprint(intervals).first == [Span(0, 10 * second)!])
}

@Test func matchSuppressesVoiceCloserToRejectionThanToPersonMemoryWhileKeepingRealPerson() {
    let anna: [Float] = [1, 0, 0, 0]
    let boris: [Float] = [0, 1, 0, 0]
    let memory = ["anna": anna, "boris": boris]

    // A stranger whose cosine with Anna is 0.78 (above 0.65) gets Anna's name before rejection.
    let stranger = VoiceMatching.normalized([0.78, 0, 0.625, 0])!
    #expect(VoiceMatching.match(stranger, memory: memory) == "anna")

    // After "Not Anna", a voice closer to the rejection than to Anna no longer receives Anna's name.
    let rejections = ["anna": [stranger]]
    let repeatStranger = VoiceMatching.normalized([0.76, 0, 0.65, 0])!
    #expect(VoiceMatching.cosine(repeatStranger, anna) >= VoiceMatching.simpleThreshold)
    #expect(VoiceMatching.cosine(repeatStranger, stranger) > VoiceMatching.cosine(repeatStranger, anna))
    #expect(VoiceMatching.match(repeatStranger, memory: memory, rejections: rejections) == nil)

    // Real Anna (exact or slightly varied) stays closer to Anna's memory and is still recognized.
    let realAnnaSlightlyVaried = VoiceMatching.normalized([0.96, 0, 0.28, 0])!
    #expect(VoiceMatching.cosine(realAnnaSlightlyVaried, anna) > VoiceMatching.cosine(realAnnaSlightlyVaried, stranger))
    #expect(VoiceMatching.match(anna, memory: memory, rejections: rejections) == "anna")
    #expect(VoiceMatching.match(realAnnaSlightlyVaried, memory: memory, rejections: rejections) == "anna")

    // Multiple rejections for Anna each suppress their own similar voices without hiding Anna or Boris.
    let secondStranger = VoiceMatching.normalized([0.75, 0, 0, 0.66])!
    let twoRejections = ["anna": [stranger, secondStranger]]
    #expect(VoiceMatching.match(repeatStranger, memory: memory, rejections: twoRejections) == nil)
    #expect(VoiceMatching.match(secondStranger, memory: memory, rejections: twoRejections) == nil)
    #expect(VoiceMatching.match(anna, memory: memory, rejections: twoRejections) == "anna")
    #expect(VoiceMatching.match(boris, memory: memory, rejections: twoRejections) == "boris")
}
