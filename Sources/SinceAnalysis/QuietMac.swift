@preconcurrency import AVFoundation
import WhisprCore

/// One bit of evidence per complete 20 ms frame on the meeting clock.
package struct QuietMac: Sendable {
    private let quiet: [Bool]

    init(track: EchoAudio.Track) throws {
        guard let file = track.file else { quiet = []; return }
        let recorded = min(track.end, Int(try AVAudioFile(forReading: file).length))
        let width = 320
        var frames = [Bool](repeating: false, count: recorded / width)
        // Compare power at the precision of the Float PCM threshold.
        let limit = Double(Float(0.001)) * Double(Float(0.001))
        for block in stride(from: 0, to: frames.count, by: 500) {
            try Task.checkCancellation()
            let end = min(block + 500, frames.count)
            let samples = try track.read(block * width..<end * width)
            for frame in block..<end {
                let start = (frame - block) * width
                let excess = samples[start..<start + width].reduce(0.0) { sum, sample in
                    sum + (Double(sample) * Double(sample) - limit)
                }
                frames[frame] = excess <= 0
            }
        }
        let gaps = track.gaps.filter { !$0.isEmpty }.map { $0.lowerBound / width..<($0.upperBound - 1) / width + 1 }
        for range in track.unrecordedFrames + gaps {
            for index in range.clamped(to: frames.indices) { frames[index] = false }
        }
        quiet = frames
    }

    package func contains(_ word: TimedWord) -> Bool {
        let span = word.span
        guard span.startUS >= 500_000, span.endUS <= Int64(quiet.count) * 20_000 else { return false }
        let first = Int((span.startUS - 500_000) / 20_000), last = Int((span.endUS - 1) / 20_000)
        return quiet[first...last].allSatisfy { $0 }
    }

    func microphone(raw: [TimedWord], copy: [TimedWord]) -> [TimedWord] {
        let taken = raw.filter(contains).sorted { $0.span.startUS < $1.span.startUS }
        var index = 0
        let remaining = copy.sorted { $0.span.startUS < $1.span.startUS }.filter { word in
            while index < taken.count && taken[index].span.endUS <= word.span.startUS { index += 1 }
            if index < taken.count && taken[index].span.startUS < word.span.endUS { return false }
            return !contains(word)
        }
        return (taken + remaining).sorted { $0.span.startUS < $1.span.startUS }
    }
}
