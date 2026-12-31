import CoreML
import Foundation
import WhisprCore

package final class GigaAMRecognizer {
    private enum Encoder {
        case cpu(GigaAMCPUEncoder)
        case coreML(MLModel)
    }
    private let encoder: Encoder
    private let vad: MLModel
    private let decoder: MLModel
    private let joint: MLModel
    private let vocabulary: [String]

    package static let defaultEncoderUnits: MLComputeUnits = .cpuOnly
    private let observeEncoder: ((_ samples: Int, _ beforePrediction: Bool) throws -> Void)?

    package init(models: URL, encoderComputeUnits: MLComputeUnits = defaultEncoderUnits,
                 observeEncoder: ((_ samples: Int, _ beforePrediction: Bool) throws -> Void)? = nil) throws {
        self.observeEncoder = observeEncoder
        func open(_ name: String, computeUnits: MLComputeUnits = .cpuOnly) throws -> MLModel {
            try Task.checkCancellation()
            let config = MLModelConfiguration()
            config.computeUnits = computeUnits
            return try MLModel(contentsOf: models.appending(path: name + ".mlmodelc"), configuration: config)
        }
        try Task.checkCancellation()
        if encoderComputeUnits == .cpuOnly {
            encoder = .cpu(try GigaAMCPUEncoder(model: models.appending(path: "Encoder.mlmodelc")))
        } else {
            encoder = .coreML(try open("Encoder", computeUnits: encoderComputeUnits))
        }
        vad = try open("VAD")
        decoder = try open("Decoder")
        joint = try open("Joint")
        vocabulary = try JSONDecoder().decode([String].self, from: Data(contentsOf: models.appending(path: "tokens.json")))
        guard !vocabulary.isEmpty else { throw GigaAMError.invalidInput }
    }

    package func recognize(_ url: URL) throws -> [TimedWord] {
        let samples = try GigaAMAudio.Input(file: url)
        return try wholeTrack(samples).words
    }

    private func acoustic(_ model: MLModel, _ samples: ArraySlice<Float>, output: String) throws -> MLMultiArray {
        let wave = try MLMultiArray(shape: [1, 1, NSNumber(value: samples.count)], dataType: .float32)
        wave.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
            _ = buffer.initialize(from: samples)
        }
        let frames = try MLMultiArray(shape: [1], dataType: .int32)
        frames[0] = NSNumber(value: (samples.count - 320) / 160 + 1)
        let input = try MLDictionaryFeatureProvider(dictionary: ["wave": wave, "frames": frames])
        guard let result = try model.prediction(from: input).featureValue(for: output)?.multiArrayValue
        else { throw GigaAMError.invalidOutput }
        return result
    }

    private func encode(_ samples: ArraySlice<Float>) throws -> MLMultiArray {
        try observeEncoder?(samples.count, true)
        let output = switch encoder {
        case .cpu(let graph): try graph.encode(samples)
        case .coreML(let model): try acoustic(model, samples, output: "encoded")
        }
        try observeEncoder?(samples.count, false)
        return output
    }

    package func utterances(in samples: GigaAMAudio.Input) throws -> [Range<Int>] {
        var probabilities: [Float] = [], offset = 0
        // Consecutive 1000-frame windows share the 160 samples required by the STFT.
        while samples.count - offset >= 320 {
            try Task.checkCancellation()
            let end = min(samples.count, offset + 160_160)
            try autoreleasepool {
                let values = try acoustic(vad, samples.read(offset..<end), output: "probabilities")
                for i in 0..<values.count {
                    let p = values[i].floatValue
                    guard p.isFinite else { throw GigaAMError.invalidOutput }
                    probabilities.append(p)
                }
            }
            offset += 160_000
        }
        return GigaAMSegmentation.utterances(probabilities: probabilities, samples: samples.count)
    }

    package func wholeTrack(_ samples: GigaAMAudio.Input) throws -> (words: [TimedWord], cuts: [Range<Int>]) {
        return try recognize(samples, utterances: utterances(in: samples))
    }

    /// Encode each pause-delimited span. Voiced seams share acoustic context and decoder history.
    package func recognize(_ samples: GigaAMAudio.Input, utterances: [Range<Int>]) throws -> (words: [TimedWord], cuts: [Range<Int>]) {
        var cuts: [Range<Int>] = []
        let words = try Self.words(sampleCount: samples.count, chunks: utterances) { utterance in
            let windows = try GigaAMSegmentation.windows(in: utterance) { range in
                GigaAMSegmentation.pauseFrame(in: try samples.read(range))
            }
            cuts.append(contentsOf: windows.map(\.ownedSamples))
            var words: [TimedWord] = [], first = 0
            for last in windows.indices {
                // Keep one RNNT state across a voiced seam. A disjoint pause
                // starts a fresh decoder, as at the original VAD boundaries.
                if last + 1 < windows.count && windows[last].samples.overlaps(windows[last + 1].samples) { continue }
                let span = windows[first].ownedSamples.lowerBound..<windows[last].ownedSamples.upperBound
                if first == last {
                    words += try decode(samples, span)
                } else {
                    let encoded = try joinedEncoding(samples, utterance: span, windows: windows[first...last])
                    words += try decode(encoded, chunk: span, trackSamples: samples.count)
                }
                first = last + 1
            }
            return words
        }
        return (words, cuts)
    }

    private func joinedEncoding(_ samples: GigaAMAudio.Input, utterance: Range<Int>,
                                windows: ArraySlice<GigaAMSegmentation.EncoderWindow>) throws -> MLMultiArray {
        guard let firstFrame = windows.first?.outputFrames.lowerBound else { throw GigaAMError.invalidInput }
        let frames = GigaAMSegmentation.frameCount(utterance.count)
        var joined: MLMultiArray?
        for window in windows {
            try Task.checkCancellation()
            try autoreleasepool {
                let part = try encode(samples.read(window.samples))
                let first = window.outputFrames.lowerBound - window.firstInputFrame
                guard part.shape.count == 3, part.shape[0] == 1,
                      part.shape[1].intValue == GigaAMSegmentation.frameCount(window.samples.count),
                      first + window.outputFrames.count <= part.shape[1].intValue else { throw GigaAMError.invalidOutput }
                if joined == nil {
                    joined = try MLMultiArray(shape: [1, NSNumber(value: frames), part.shape[2]], dataType: .float32)
                }
                guard let joined, joined.shape[2] == part.shape[2] else { throw GigaAMError.invalidOutput }
                part.withUnsafeBufferPointer(ofType: Float.self) { source in
                    joined.withUnsafeMutableBufferPointer(ofType: Float.self) { target, strides in
                        let row = part.strides[1].intValue, column = part.strides[2].intValue
                        let width = part.shape[2].intValue
                        for frame in window.outputFrames {
                            let offset = (frame - window.firstInputFrame) * row
                            for j in 0..<width {
                                target[(frame - firstFrame) * strides[1] + j * strides[2]] = source[offset + j * column]
                            }
                        }
                    }
                }
            }
        }
        guard let joined else { throw GigaAMError.invalidInput }
        return joined
    }

    package func words(in samples: [Float], chunks: [Range<Int>]) throws -> [TimedWord] {
        try Self.words(sampleCount: samples.count, chunks: chunks) { try decode(GigaAMAudio.Input(samples), $0) }
    }

    static func words(sampleCount: Int, chunks: [Range<Int>],
                      decode: (Range<Int>) throws -> [TimedWord]) throws -> [TimedWord] {
        var words: [TimedWord] = [], previousEnd = 0
        for chunk in chunks {
            try Task.checkCancellation()
            guard chunk.lowerBound >= previousEnd, chunk.upperBound <= sampleCount,
                  (320...480_000).contains(chunk.count) else { throw GigaAMError.invalidInput }
            previousEnd = chunk.upperBound
            let next = try autoreleasepool { try decode(chunk) }
            if let start = next.first?.span.startUS, let previous = words.last?.span.startUS, start < previous {
                throw GigaAMError.invalidOutput
            }
            words += next
        }
        return words
    }

    private func decode(_ samples: GigaAMAudio.Input, _ chunk: Range<Int>) throws -> [TimedWord] {
        let encoded = try encode(samples.read(chunk))
        return try decode(encoded, chunk: chunk, trackSamples: samples.count)
    }

    private func decode(_ encoded: MLMultiArray, chunk: Range<Int>, trackSamples: Int) throws -> [TimedWord] {
        guard encoded.shape.count == 3, encoded.shape[0] == 1 else { throw GigaAMError.invalidOutput }
        let dimension = encoded.shape[2].intValue
        let frame = try MLMultiArray(shape: [1, 1, encoded.shape[2]], dataType: .float32)
        let token = try MLMultiArray(shape: [1, 1], dataType: .int32)
        let shape = decoder.modelDescription.inputDescriptionsByName["hidden"]?.multiArrayConstraint?.shape
        guard let shape else { throw GigaAMError.invalidOutput }
        var hidden = try MLMultiArray(shape: shape, dataType: .float32)
        var cell = try MLMultiArray(shape: shape, dataType: .float32)
        for i in 0..<hidden.count { hidden[i] = 0; cell[i] = 0 }
        func predict(_ id: Int) throws -> MLMultiArray {
            try Task.checkCancellation()
            token[0] = NSNumber(value: id)
            let input = try MLDictionaryFeatureProvider(dictionary: ["token": token, "hidden": hidden, "cell": cell])
            let output = try decoder.prediction(from: input)
            guard let h = output.featureValue(for: "nextHidden")?.multiArrayValue,
                  let c = output.featureValue(for: "nextCell")?.multiArrayValue,
                  let p = output.featureValue(for: "prediction")?.multiArrayValue else { throw GigaAMError.invalidOutput }
            hidden = h
            cell = c
            return p
        }
        var prediction = try predict(vocabulary.count), lastFrame = -1
        return try GigaAMDecoding.words(vocabulary: vocabulary, frames: encoded.shape[1].intValue, samples: chunk,
                                        trackSamples: trackSamples) { index in
            try autoreleasepool {
                if lastFrame != index {
                    encoded.withUnsafeBufferPointer(ofType: Float.self) { data in
                        let base = index * encoded.strides[1].intValue, stride = encoded.strides[2].intValue
                        frame.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
                            for j in 0..<dimension { buffer[j] = data[base + j * stride] }
                        }
                    }
                    lastFrame = index
                }
                let input = try MLDictionaryFeatureProvider(dictionary: ["frame": frame, "prediction": prediction])
                guard let value = try joint.prediction(from: input).featureValue(for: "label")?.multiArrayValue
                else { throw GigaAMError.invalidOutput }
                return value[0].intValue
            }
        } advance: { prediction = try predict($0) }
    }
}
