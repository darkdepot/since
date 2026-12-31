import Foundation

package enum GigaAMError: Error { case invalidInput, invalidOutput }

package enum GigaAMDecoding {
    /// A blank advances time without updating the predictor. After ten labels time advances too.
    package static func words(vocabulary: [String], frames: Int, samples: Range<Int>, trackSamples: Int,
                              label: (Int) throws -> Int, advance: (Int) throws -> Void) throws -> [TimedWord] {
        guard frames > 0, samples.lowerBound >= 0, samples.upperBound <= trackSamples else {
            throw GigaAMError.invalidInput
        }
        var words: [TimedWord] = []
        var text = "", first: Int?, last = 0
        let duration = Int64(trackSamples) * 1_000_000 / 16_000
        func timestamp(_ frame: Int) -> Int64 {
            let sample = Double(samples.lowerBound) + Double(frame) * Double(samples.count) / Double(frames)
            return Int64((sample / 16).rounded(.toNearestOrEven)) * 1000
        }
        func finish() throws {
            let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
            defer { text = ""; first = nil }
            guard let first, !token.isEmpty else { return }
            let start = timestamp(first), end = timestamp(last + 1)
            guard start >= (words.last?.span.startUS ?? 0), end >= start else { throw GigaAMError.invalidOutput }
            if let span = Span(start, min(end, duration)) {
                words.append(TimedWord(text: token, span: span))
            }
        }
        for frame in 0..<frames {
            for _ in 0..<10 {
                try Task.checkCancellation()
                let id = try label(frame)
                try Task.checkCancellation()
                if id == vocabulary.count { break }
                guard vocabulary.indices.contains(id) else { throw GigaAMError.invalidOutput }
                var piece = vocabulary[id]
                if piece == " " {
                    try finish()
                    try advance(id)
                    continue
                }
                if piece.hasPrefix("▁") {
                    try finish()
                    piece.removeFirst()
                }
                if first == nil { first = frame }
                text += piece
                last = frame
                try advance(id)
            }
        }
        try finish()
        return words
    }
}
