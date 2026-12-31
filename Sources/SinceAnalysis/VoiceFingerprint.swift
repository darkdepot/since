@preconcurrency import AVFoundation
import CoreML
import CryptoKit
@preconcurrency import FluidAudio
import Foundation
import WhisprCore

public enum VoiceModelError: Error, Equatable {
    /// The folder lacks `wespeaker_v2.mlmodelc` or its weights differ from the measured model.
    case unavailable
}

/// WeSpeaker ResNet34-LM through FluidAudio's `EmbeddingExtractor`. One 16 kHz piece of
/// up to 10 s in, one unit vector out; a shorter piece is repeated to 10 s by the extractor.
public final class VoiceEmbedder: @unchecked Sendable {
    public static let bundleName = "wespeaker_v2.mlmodelc"
    /// `weights/weight.bin` of revision 7eab74f3 in FluidInference/speaker-diarization-coreml.
    static let weightsSHA256 = "34004f6798d35cad7071e2fdc67e63faaa782f53697e1cb49bcb452cf81ae151"
    static let pieceSamples = 160_000
    static let maskFrames = 589

    #if compiler(>=6.2)
    private let extractor: EmbeddingExtractor
    #endif

    /// Accepts the bundle itself or a folder that contains it. Nothing is downloaded.
    public init(modelFolder: URL) async throws {
        var bundle = modelFolder.resolvingSymlinksInPath()
        if bundle.lastPathComponent != Self.bundleName { bundle = bundle.appending(path: Self.bundleName) }
        guard let weights = try? Data(contentsOf: bundle.appending(path: "weights/weight.bin")),
              SHA256.hash(data: weights).map({ String(format: "%02x", $0) }).joined() == Self.weightsSHA256
        else { throw VoiceModelError.unavailable }
        #if compiler(>=6.2)
        let model = try await MLModel.load(contentsOf: bundle, configuration: MLModelConfiguration())
        extractor = EmbeddingExtractor(embeddingModel: model)
        #else
        throw VoiceModelError.unavailable
        #endif
    }

    /// Verifies the full Core ML bundle pinned in `ModelCatalog.voiceEmbedding` before loading.
    public convenience init(kit: ModelKit) async throws {
        try await self.init(modelFolder: try kit.voiceEmbeddingModelDirectory())
    }

    /// 24 kHz recording samples of one piece; nil when the piece is silent or the model returns nothing.
    public func embed(_ samples24k: [Int16]) throws -> [Float]? {
        let audio = try Self.resample(samples24k)
        guard !audio.isEmpty else { return nil }
        #if compiler(>=6.2)
        let ones = [Float](repeating: 1, count: Self.maskFrames)
        let vectors = try extractor.getEmbeddings(audio: Array(audio.prefix(Self.pieceSamples)), masks: [ones], minActivityThreshold: 0)
        return vectors.first.flatMap(VoiceMatching.normalized)
        #else
        return nil
        #endif
    }

    static func resample(_ samples: [Int16]) throws -> [Float] {
        guard !samples.isEmpty,
              let input = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: false),
              let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: output),
              let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(samples.count)),
              let target = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(samples.count * 2 / 3 + 1024))
        else { return [] }
        source.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source.int16ChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        nonisolated(unsafe) var supplied = false
        var failure: NSError?
        let status = converter.convert(to: target, error: &failure) { _, state in
            if supplied { state.pointee = .endOfStream; return nil }
            supplied = true
            state.pointee = .haveData
            return source
        }
        guard status != .error, let channel = target.floatChannelData?[0] else { throw failure ?? VoiceModelError.unavailable }
        return Array(UnsafeBufferPointer(start: channel, count: Int(target.frameLength)))
    }
}
