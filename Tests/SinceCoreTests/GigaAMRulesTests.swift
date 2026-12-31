import Testing
@testable import WhisprCore

struct GigaAMRulesTests {
    @Test func blankAdvancesOnlyTimeAndTenEmissionsAdvanceOneFrame() throws {
        var ids = [Int](), calls = [Int]()
        let words = try GigaAMDecoding.words(vocabulary: ["▁а", "б", "▁в"], frames: 3, samples: 0..<16001,
                                              trackSamples: 16001) { frame in
            calls.append(frame)
            if frame == 0 { return ids.isEmpty ? 0 : 1 }
            if frame == 2 && ids.count == 10 { return 2 }
            return 3
        } advance: { ids.append($0) }
        #expect(calls.filter { $0 == 0 }.count == 10)
        #expect(ids.count == 11)
        #expect(words.map(\.text) == ["а" + String(repeating: "б", count: 9), "в"])
        #expect(words.map(\.span) == [Span(0, 333_000), Span(667_000, 1_000_000)])
    }

    @Test func standaloneSentencePieceBoundaryOwnsFirstFrame() throws {
        var previous = -1
        let words = try GigaAMDecoding.words(vocabulary: ["▁", "дом"], frames: 2, samples: 0..<16000,
                                              trackSamples: 16000) { frame in
            if previous == frame { return 2 }
            previous = frame
            return frame
        } advance: { _ in }
        #expect(words.map(\.span) == [Span(0, 1_000_000)])
    }

    @Test func zeroLengthIsDroppedAndLastWordIsClipped() throws {
        var current = -1
        let words = try GigaAMDecoding.words(vocabulary: ["▁да"], frames: 3, samples: 0..<28,
                                              trackSamples: 28) { frame in
            if current == frame { return 1 }
            current = frame
            return 0
        } advance: { _ in }
        #expect(words.map(\.span) == [Span(0, 1000), Span(1000, 1750)])
    }

    @Test func hysteresisMergePaddingAndDuration() {
        let p: [Float] = [0,0,0,0,0,0,0,0.5,0.35,0.45,0.34,0.2,0.1,0.51,0.51,0.51,0,0,0,0,0,0,0,0]
        #expect(GigaAMSegmentation.utterances(probabilities: p, samples: p.count * 640) == [1280..<13440])
        #expect(GigaAMSegmentation.utterances(probabilities: [0.5,0.5,0,0,0], samples: 3200).isEmpty)
        #expect(GigaAMSegmentation.utterances(probabilities: [], samples: 0).isEmpty)
    }

    @Test func encoderWindowsKeepGateUtterancesAndCoverEveryFrameOnce() throws {
        var p = Array(repeating: Float(0.8), count: 550)
        p[260] = 0.36
        #expect(GigaAMSegmentation.utterances(probabilities: p, samples: 352000) == [0..<352000])
        p.replaceSubrange(260..<290, with: repeatElement(0, count: 30))
        #expect(GigaAMSegmentation.utterances(probabilities: p, samples: 352000) == [0..<169600, 182400..<352000])

        // Include a final partial feature hop, a non-aligned utterance origin,
        // and the switch from one to two and from two to three encoder windows.
        for n in [320, 16_000, 239_999, 240_000, 240_001, 446_719, 446_720, 446_721, 352_000, 447_519, 479_999, 480_000] {
            let utterance = 127..<(127 + n)
            let windows = GigaAMSegmentation.windows(in: utterance) { _ in nil }
            #expect((windows.count == 1) == (n <= 240_000))
            #expect(windows.first?.samples.lowerBound == utterance.lowerBound)
            #expect(windows.last?.samples.upperBound == utterance.upperBound)
            #expect(windows.flatMap(\.outputFrames) == Array(0..<GigaAMSegmentation.frameCount(n)))
            #expect(windows.allSatisfy { window in
                window.samples.count <= 240_000 && !window.outputFrames.isEmpty &&
                    window.outputFrames.upperBound - window.firstInputFrame <= GigaAMSegmentation.frameCount(window.samples.count)
            })
            for (left, right) in zip(windows, windows.dropFirst()) {
                #expect(left.samples.upperBound - right.samples.lowerBound >= 32_000)
            }
        }
        let dense = Array(repeating: Float(0.8), count: 90_000)
        let phrases = GigaAMSegmentation.utterances(probabilities: dense, samples: dense.count * 640)
        #expect(phrases.reduce(0) { $0 + $1.count } == dense.count * 640)
        #expect(phrases.flatMap { GigaAMSegmentation.windows(in: $0) { _ in nil } }.allSatisfy { $0.samples.count <= 240_000 })
    }

    @Test func pauseBetweenWordsIsEncodedOnlyOnceOnTheUtteranceFrameGrid() throws {
        let utterance = 117..<(117 + 18 * 16_000)
        var signal = Array(repeating: Float(0.2), count: utterance.upperBound)
        let gap = (117 + 9 * 16_000 - 3_200)..<(117 + 9 * 16_000)
        signal.replaceSubrange(gap, with: repeatElement(0, count: gap.count))
        let windows = GigaAMSegmentation.windows(in: utterance) {
            GigaAMSegmentation.pauseFrame(in: signal[$0])
        }
        try #require(windows.count == 2)
        #expect(gap.contains(windows[1].samples.lowerBound))
        #expect(windows[0].samples.upperBound == windows[1].samples.lowerBound)
        #expect(windows.reduce(0) { $0 + $1.samples.count } == utterance.count)
        #expect(windows.flatMap(\.outputFrames) == Array(0..<GigaAMSegmentation.frameCount(utterance.count)))
    }

    @Test func voicedSeamUsesAvailableContextAndEmitsEachFrameOnce() {
        let origin = 117, utterance = origin..<(origin + 18 * 16_000)
        let windows = GigaAMSegmentation.windows(in: utterance) { _ in nil }
        #expect(windows.map(\.samples) == [origin..<(origin + 240_000), (origin + 48_640)..<utterance.upperBound])
        #expect(windows.map(\.ownedSamples) == [origin..<(origin + 144_000), (origin + 144_000)..<utterance.upperBound])
        #expect(windows.flatMap(\.outputFrames) == Array(0..<GigaAMSegmentation.frameCount(utterance.count)))
    }

    @Test func offCenterPauseCanSeparateTwoCompleteInputsWithoutEncodingItTwice() throws {
        let utterance = 0..<(18 * 16_000)
        var signal = Array(repeating: Float(0.2), count: utterance.count)
        // A 130 ms pause at 11 s sits beyond the old +/-1 s search. Its
        // unaligned ends leave only two whole quiet 40 ms frames.
        let gap = (11 * 16_000 + 160)..<(11 * 16_000 + 2_240)
        signal.replaceSubrange(gap, with: repeatElement(0, count: gap.count))
        let windows = GigaAMSegmentation.windows(in: utterance) { GigaAMSegmentation.pauseFrame(in: signal[$0]) }
        try #require(windows.count == 2)
        #expect(gap.contains(windows[0].samples.upperBound))
        #expect(windows.map(\.samples) == windows.map(\.ownedSamples))
        #expect(windows[0].samples.upperBound == windows[1].samples.lowerBound)
    }

    @Test func aVoicedOverlapStopsAtThePrecedingPause() throws {
        let utterance = 0..<(30 * 16_000), pause = 11 * 16_000
        let windows = GigaAMSegmentation.windows(in: utterance) { search in
            search.contains(pause) ? (pause - search.lowerBound) / 640 : nil
        }
        try #require(windows.count == 3)
        #expect(windows[0].samples == 0..<pause)
        #expect(windows[1].samples.lowerBound == pause)
        #expect(windows[2].samples.lowerBound >= pause)
        #expect(windows[1].samples.overlaps(windows[2].samples))
        #expect(windows.flatMap(\.outputFrames) == Array(0..<GigaAMSegmentation.frameCount(utterance.count)))
    }

    @Test func cancellationStopsDecoderBeforeAnotherSymbolInTheSameFrame() async throws {
        let task = Task {
            var emissions = 0
            defer { #expect(emissions == 1) }
            return try GigaAMDecoding.words(vocabulary: ["▁да"], frames: 1, samples: 0..<16000,
                                            trackSamples: 16000) { _ in
                emissions += 1
                return 0
            } advance: { _ in withUnsafeCurrentTask { $0?.cancel() } }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
