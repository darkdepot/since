import Foundation

/// Look ahead one 5 ms block. Both ends of the gain ramp fit the current
/// block's peak; the right endpoint also prepares for the following block.
struct PlaybackLimiter {
    private static let block = PCMClock.rate / 200
    private static let ceiling = Float(pow(10.0, -1.0 / 20)).nextDown
    private static let release = Float(1 - exp(-0.005 / 0.050))
    let gain: Float
    private var attenuation: Float = 1
    private var pending: [Float] = []

    init(gain: Float) { self.gain = gain }

    mutating func process(_ samples: [Int16], final: Bool = false) -> [Float] {
        process(scaled: samples.map { Float($0) * (gain / 32768) }, final: final)
    }

    /// Samples already at playback level (a mix of tracks with their own gains).
    mutating func process(scaled samples: [Float], final: Bool = false) -> [Float] {
        pending.append(contentsOf: samples)
        var output: [Float] = []
        output.reserveCapacity(pending.count)
        var offset = 0
        let block = Self.block
        func limit(_ start: Int, _ end: Int) -> Float {
            var peak: Float = 0
            for i in start..<end { peak = max(peak, abs(pending[i])) }
            return peak > Self.ceiling ? Self.ceiling / peak : 1
        }
        var current = limit(0, min(block, pending.count))
        while offset < pending.count && (final || pending.count - offset >= 2 * block) {
            let end = min(offset + block, pending.count)
            let next = limit(end, min(end + block, pending.count))
            let startGain = min(attenuation, current)
            let endGain = min(current, next, startGain + (1 - startGain) * Self.release)
            let slope = (endGain - startGain) / Float(end - offset)
            for i in offset..<end {
                let envelope = startGain + Float(i - offset) * slope
                output.append(pending[i] * envelope)
            }
            attenuation = endGain
            current = next
            offset = end
        }
        pending.removeFirst(offset)
        return output
    }
}
