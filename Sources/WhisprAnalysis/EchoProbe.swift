import Accelerate
import Foundation
import WhisprCore

package struct EchoProbe: Sendable {
    package enum Verdict: String, Sendable { case stable = "устойчив", unstable = "неустойчив", missing = "не измерено" }
    package let verdict: Verdict
    package let leadUS: Int64?
    let segmentLags: [Int64?]
    let medianUS: Int64?

    package var summary: String {
        "verdict=\(verdict.rawValue)\tL_us=\(leadUS.map(String.init) ?? "null")\tsegments=\(segmentLags.count)"
    }

    /// Explicit Mac-only windows are annotated on the take's clock. Count independent one-second observations.
    package static func measure(_ audio: EchoAudio, macOnly: [Span]) throws -> Self {
        let extent = 0..<min(audio.mic.end, audio.remote.end)
        var windows: [Range<Int>] = []
        for span in macOnly.sorted(by: { $0.startUS < $1.startUS }) {
            guard span.startUS < EchoAudio.time(extent.upperBound) else { continue }
            let range = EchoAudio.frame(span.startUS)..<EchoAudio.frame(min(span.endUS, EchoAudio.time(extent.upperBound)))
            if let last = windows.last, range.lowerBound <= last.upperBound {
                windows[windows.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else { windows.append(range) }
        }
        let segments = audio.segments(in: extent).filter { segment in
            !(audio.mic.gaps + audio.remote.gaps).contains { $0.overlaps(segment) }
        }
        let lags: [Int64?] = try segments.map { segment in
            var observations: [Int64] = []
            for window in windows where window.overlaps(segment) {
                let intersection = segment.clamped(to: window)
                for start in stride(from: intersection.lowerBound, to: intersection.upperBound, by: 16_000) {
                    guard start + 16_000 <= intersection.upperBound else { break }
                    try Task.checkCancellation()
                    let range = start..<start + 16_000
                    if let lag = try correlate(mic: audio.mic.read(range), mac: audio.remote.read(range)) {
                        observations.append(lag)
                    }
                }
            }
            return observations.count >= 2 ? EchoScoring.median(observations.sorted()) : nil
        }
        let measured = lags.compactMap { $0 }.sorted()
        guard !measured.isEmpty, measured.count == lags.count else {
            return Self(verdict: .missing, leadUS: nil, segmentLags: lags, medianUS: nil)
        }
        let median = EchoScoring.median(measured)
        let stable = measured.allSatisfy { (median - 20_000...median + 120_000).contains($0) }
        return Self(verdict: stable ? .stable : .unstable, leadUS: 40_000 - median, segmentLags: lags, medianUS: median)
    }

    /// Normalized correlation at 4 kHz, ±300 ms. Centering removes constant offsets;
    /// ambiguous periodic peaks and silence provide no observation.
    private static func correlate(mic: [Float], mac: [Float]) -> Int64? {
        func averaged(_ samples: [Float]) -> [Float] {
            stride(from: 0, to: samples.count, by: 4).map { i in
                (samples[i] + samples[i + 1] + samples[i + 2] + samples[i + 3]) / 4
            }
        }
        let near = averaged(mic), far = averaged(mac)
        let radius = 1200, count = far.count - 2400
        let template = Array(far[radius..<radius + count])
        let mean = vDSP.mean(template)
        let centered = vDSP.add(-mean, template)
        let power = vDSP.sumOfSquares(centered)
        guard power > 1e-8 else { return nil }
        var sum = near.prefix(count).reduce(0.0) { $0 + Double($1) }
        var squared = near.prefix(count).reduce(0.0) { $0 + Double($1) * Double($1) }
        var scores: [Double] = []
        near.withUnsafeBufferPointer { samples in
            for offset in 0...2 * radius {
                var dot: Float = 0
                vDSP_dotpr(samples.baseAddress! + offset, 1, centered, 1, &dot, vDSP_Length(count))
                let energy = squared - sum * sum / Double(count)
                scores.append(energy > 1e-8 ? abs(Double(dot)) / sqrt(Double(power) * energy) : 0)
                if offset + count < near.count {
                    let old = Double(near[offset]), new = Double(near[offset + count])
                    sum += new - old
                    squared += new * new - old * old
                }
            }
        }
        guard let peak = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[peak] >= 0.35,
              !scores.indices.contains(where: { abs($0 - peak) > 8 && scores[$0] >= scores[peak] * 0.96 })
        else { return nil }
        return Int64(peak - radius) * 250
    }
}
