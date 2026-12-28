import Foundation

/// Integer sample grid of the pinned VAD: four 160-sample feature hops per probability.
package enum GigaAMSegmentation {
    package static let maximumSeconds = 15
    private static let step = 640, pad = 3200, mergeGap = 11200
    // Use the VAD utterances before looking for a quiet encoder boundary.
    private static let utteranceLimit = 30 * 16_000

    package static func utterances(probabilities: [Float], samples: Int) -> [Range<Int>] {
        var speech: [Range<Int>] = [], onset: Int?, silence: Int?
        for (i, p) in probabilities.enumerated() {
            let position = i * step
            guard position < samples else { break }
            if p >= 0.5 {
                if onset == nil { onset = position }
                silence = nil
            } else if p < 0.35, let start = onset {
                let end = silence ?? position
                silence = end
                if position + step - end >= 1600 {
                    if end - start > 1600 { speech.append(start..<end) }
                    onset = nil
                    silence = nil
                }
            }
        }
        if let start = onset, samples - start > 1600 { speech.append(start..<samples) }

        let segments = speech.flatMap { split($0, probabilities: probabilities) }
        var chunks: [Range<Int>] = [], first = 0
        while first < segments.count {
            var last = first
            while last + 1 < segments.count && segments[last + 1].lowerBound - segments[last].upperBound <= mergeGap {
                last += 1
            }
            var start = max(0, segments[first].lowerBound - pad)
            let end = min(samples, segments[last].upperBound + pad)
            while end - start > utteranceLimit {
                var cut = start, longestGap = -1, next = first
                for index in first..<last {
                    let gap = segments[index + 1].lowerBound - segments[index].upperBound
                    let mid = segments[index].upperBound + gap / 2
                    if mid - start > utteranceLimit { break }
                    if gap >= longestGap { cut = mid; next = index + 1; longestGap = gap }
                }
                chunks.append(start..<cut)
                start = cut
                first = next
            }
            chunks.append(start..<end)
            first = last + 1
        }
        return chunks
    }

    package struct EncoderWindow {
        package let samples: Range<Int>
        // Indices on the utterance's 40 ms frame grid. Overlap supplies acoustic
        // context only; exactly one window contributes each frame to the RNNT.
        package let firstInputFrame: Int
        package let outputFrames: Range<Int>
        package let ownedSamples: Range<Int>
    }

    package static func frameCount(_ samples: Int) -> Int {
        let features = (samples - 320) / 160 + 1
        return (features + 3) / 4
    }

    package static func windows(in utterance: Range<Int>,
                                pauseIn: (Range<Int>) throws -> Int?) rethrows -> [EncoderWindow] {
        let frames = frameCount(utterance.count)
        let limit = maximumSeconds * 16_000
        if utterance.count <= limit {
            return [EncoderWindow(samples: utterance, firstInputFrame: 0, outputFrames: 0..<frames, ownedSamples: utterance)]
        }
        // Reserve a second at either side of an internal seam. Leave one hop
        // for the final partial frame, whose samples must also fit the limit.
        let context = 16_000 / step
        let capacity = limit / step - 1 - 2 * context
        let count = max(2, (frames - 2 * context + capacity - 1) / capacity)
        // End windows need context on one side only.
        let interior = frames - 2 * context
        func sample(at frame: Int) -> Int {
            frame >= frames ? utterance.upperBound : utterance.lowerBound + frame * step
        }
        var windows: [EncoderWindow] = []
        var inputStart = 0, ownedStart = 0, groupStart = 0
        for index in 1...count {
            let last = index == count
            let nominal = last ? frames : context + interior * index / count
            var end = nominal
            var overlap = last ? 0 : context
            if !last {
                // Search the available slack on both sides of the cut. Even if the
                // next cut is voiced, its right context must still fit in 15 s.
                let next = index + 1 == count ? frames : context + interior * (index + 1) / count
                let nextEnd = index + 1 == count ? utterance.count : (next + context) * step
                let earliest = max(ownedStart + 1, (nextEnd - limit + step - 1) / step)
                let latest = min(inputStart + limit / step, next - context)
                let radius = min(nominal - earliest, latest - nominal,
                                 (nominal - ownedStart) / 2, (next - nominal) / 2)
                if radius > 0, let offset = try pauseIn(sample(at: nominal - radius)..<sample(at: nominal + radius)) {
                    end = nominal - radius + offset
                    overlap = 0
                }
            }
            windows.append(EncoderWindow(samples: sample(at: inputStart)..<sample(at: end + overlap),
                                         firstInputFrame: inputStart, outputFrames: ownedStart..<end,
                                         ownedSamples: sample(at: ownedStart)..<sample(at: end)))
            if overlap == 0 {
                extendVoicedContext(in: &windows, from: groupStart, limit: limit)
                groupStart = windows.count
            }
            inputStart = end - overlap
            ownedStart = end
        }
        return windows
    }

    /// Give both sides of a voiced seam the available acoustic context. Only
    /// owned frames reach the RNNT; a disjoint cut bounds the entire group.
    private static func extendVoicedContext(in windows: inout [EncoderWindow], from first: Int, limit: Int) {
        let last = windows.count - 1
        guard first < last else { return }
        let origin = windows[first].ownedSamples.lowerBound, end = windows[last].ownedSamples.upperBound
        let originFrame = windows[first].outputFrames.lowerBound
        let lastStart = max(0, (end - origin - limit + step - 1) / step)
        for i in first...last {
            let window = windows[i], owned = window.outputFrames
            let centered = (owned.lowerBound + owned.upperBound - 2 * originFrame - limit / step) / 2
            let offset = i == last ? lastStart : min(lastStart, max(0, centered))
            // The encoder downsamples pairs of 40 ms frames internally.
            let aligned = min(offset + offset % 2, owned.lowerBound - originFrame)
            let start = origin + aligned * step
            windows[i] = EncoderWindow(samples: start..<min(start + limit, end), firstInputFrame: originFrame + aligned,
                                       outputFrames: owned, ownedSamples: window.ownedSamples)
        }
    }

    /// Find a quiet gap between two audible spans. Ignore unbounded leading and
    /// trailing quiet so a lone word at the seam retains both sides of its context.
    package static func pauseFrame(in samples: ArraySlice<Float>) -> Int? {
        // Measure the 120 ms pause on the 10 ms feature grid before snapping
        // its midpoint to the 40 ms encoder grid.
        let hop = 160, frames = samples.count / hop
        var quietStart = 0, best: Int?
        for frame in 0..<frames {
            let start = samples.startIndex + frame * hop
            var power: Float = 0
            for x in samples[start..<start + hop] { power += x * x }
            // RMS below -46 dBFS for at least 120 ms.
            if power <= Float(hop) * 0.000025 { continue }
            if quietStart > 0 && frame - quietStart >= 12 {
                let middle = (quietStart + frame) / 2
                if best.map({ abs(middle - frames / 2) < abs($0 - frames / 2) }) ?? true {
                    best = middle
                }
            }
            quietStart = frame + 1
        }
        return best.map { ($0 * hop + step / 2) / step }
    }

    private static func split(_ span: Range<Int>, probabilities: [Float]) -> [Range<Int>] {
        let inner = utteranceLimit - mergeGap - 16
        func parts(_ n: Int) -> Int { (n + inner - 1) / inner }
        let count = parts(span.count)
        guard count > 1 else { return [span] }
        let margin = utteranceLimit / 10
        let low = (span.lowerBound + margin + step - 1) / step
        let high = min(probabilities.count, (span.upperBound - margin + step - 1) / step)
        let best = (low..<max(low, high)).filter {
            parts($0 * step - span.lowerBound) + parts(span.upperBound - $0 * step) == count
        }.min { probabilities[$0] < probabilities[$1] }
        guard let best else {
            return (0..<count).map { part in
                let start = span.lowerBound + span.count * part / count
                return start..<(span.lowerBound + span.count * (part + 1) / count)
            }
        }
        return split(span.lowerBound..<(best * step), probabilities: probabilities) +
            split((best * step)..<span.upperBound, probabilities: probabilities)
    }
}
