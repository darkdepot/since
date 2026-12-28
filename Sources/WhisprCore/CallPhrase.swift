import Foundation

/// Pairwise measurements on aligned, mono PCM16 at the recording rate (24 kHz).
package struct CallPhrase: Encodable, Sendable {
    // Mean-square PCM16 at -50 dBFS.
    private static let audiblePower = 32768.0 * 32768.0 * 0.00001

    package struct Pair: Encodable, Sendable {
        package let levelDB, dipDB, correlation: Double
        package let silenceUS: Int64

        init(_ earlier: [Int16], _ later: [Int16], reference: [Int16], audible: [Bool]) {
            var earlyEnergy = 0.0, lateEnergy = 0.0, dot = 0.0
            var zeros = 0, longest = 0
            for i in earlier.indices {
                let a = Double(earlier[i]), b = Double(later[i])
                earlyEnergy += a * a
                lateEnergy += b * b
                dot += a * b
                if audible[i / 480], b == 0 {
                    zeros += 1
                    longest = max(longest, zeros)
                } else { zeros = 0 }
            }
            levelDB = abs(Self.ratio(earlyEnergy, lateEnergy))
            correlation = dot / max(1, sqrt(earlyEnergy * lateEnergy))
            dipDB = Self.attenuation(earlier, later, reference: reference)
            silenceUS = Int64(longest) * 1_000_000 / 24_000
        }

        // Each sliding 100 ms window has five complete 20 ms reference blocks.
        // Masking on a separate grid can leave just one sample to decide the ratio.
        private static func attenuation(_ earlier: [Int16], _ later: [Int16], reference: [Int16]) -> Double {
            let block = 480, window = 5 * block
            guard reference.count >= window else { return 0 }
            var blocks = Array(repeating: (early: 0.0, late: 0.0), count: window)
            var ref = 0.0, early = 0.0, late = 0.0, dip = 0.0
            for i in reference.indices {
                let r = Double(reference[i]), a = Double(earlier[i]), b = Double(later[i])
                ref += r * r
                early += a * a
                late += b * b
                if i >= block {
                    let j = i - block
                    let r = Double(reference[j]), a = Double(earlier[j]), b = Double(later[j])
                    ref -= r * r
                    early -= a * a
                    late -= b * b
                }
                let slot = i % window
                blocks[slot] = ref >= audiblePower * Double(block) ? (early, late) : (0, 0)
                if i >= window - 1 {
                    var x = 0.0, y = 0.0
                    for j in stride(from: slot % block, to: window, by: block) {
                        x += blocks[j].early
                        y += blocks[j].late
                    }
                    dip = max(dip, ratio(x, y))
                }
            }
            return dip
        }

        private static func ratio(_ a: Double, _ b: Double) -> Double {
            10 * log10(max(1, a) / max(1, b))
        }
    }

    package let baseline, comparison: Pair?
    package var silenceLimitUS: Int64 = 20_000
    package var dipLimitDB: Double = 3
    package var correlationLimit: Double = 0.8
    package var brokenMeasures: [String] = []
    package var failures: [String] = []

    package init(_ clips: [[Int16]?], reference: [Int16]) {
        let audible = stride(from: 0, to: reference.count, by: 480).map { start in
            let block = reference[start..<min(start + 480, reference.count)]
            let energy = block.reduce(0.0) { $0 + Double($1) * Double($1) }
            return energy >= Self.audiblePower * Double(block.count)
        }
        func pair(_ a: [Int16]?, _ b: [Int16]?) -> Pair? {
            guard let a, let b, !a.isEmpty, a.count == reference.count, b.count == reference.count else { return nil }
            return Pair(a, b, reference: reference, audible: audible)
        }
        let three = clips.count == 3 ? clips : [nil, nil, nil]
        baseline = pair(three[0], three[1])
        comparison = pair(three[1], three[2])
        if baseline == nil || comparison == nil { failures.append("фраза не найдена") }
        if let baseline {
            if baseline.levelDB > 1 { failures.append("уровень без помощника") }
            if baseline.silenceUS >= silenceLimitUS {
                brokenMeasures.append("мера сломана: пропуск")
                silenceLimitUS = baseline.silenceUS + 20_000
            }
            if baseline.dipDB > dipLimitDB {
                brokenMeasures.append("мера сломана: приглушение")
                dipLimitDB = baseline.dipDB + 1
            }
            if baseline.correlation < correlationLimit {
                brokenMeasures.append("мера сломана: наложение")
                correlationLimit = baseline.correlation - 0.05
            }
        }
        if let comparison {
            if comparison.levelDB > 1 { failures.append("уровень с помощником") }
            if comparison.silenceUS >= silenceLimitUS { failures.append("пропуск") }
            if comparison.dipDB > dipLimitDB { failures.append("приглушение") }
            if comparison.correlation < correlationLimit { failures.append("наложение") }
        }
    }
}
