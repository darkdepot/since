@preconcurrency import AVFoundation
import CoreML
@preconcurrency import FluidAudio
import Foundation
import WhisprCore
import WhisprMeetings

actor LocalTranscriber: Transcribing {
    private let source: DerivedAudio
    private let client: RecognitionClient

    init(source: DerivedAudio, client: RecognitionClient) {
        self.source = source
        self.client = client
    }

    func words(in track: AudioTrack) async throws -> [TimedWord] {
        let result = try await client.recognize(wav: source.url, track: track.channel)
        return result.words.compactMap { word in
            source.timeline.meetingSpan(word.span).map { TimedWord(text: word.text, span: $0) }
        }
    }
}

extension VoiceQualityMode {
    var nemotronConfig: Nemotron3Config {
        switch self {
        case .offline, .offlineFiltered: .offline
        case .fast128, .fast128Filtered: .fast128
        }
    }
}

extension ModelKit {
    public func voiceIssues(mode: VoiceQualityMode) async throws -> [ModelFileIssue] {
        let bundle: [ModelFile] = switch mode {
        case .offline, .offlineFiltered: ModelCatalog.nemotron.files
        case .fast128, .fast128Filtered: ModelCatalog.nemotronSharedFiles + ModelCatalog.fast128.files
        }
        let detector = mode.unfiltered == nil ? [] : ModelCatalog.silero.files
        return try issues(in: bundle + detector)
    }
}

struct LocalDiarizer: Diarizing {
    let source: DerivedAudio
    let kit: ModelKit

    var mode: DiarizationMode = .recordingDefault

    func activity(inRemoteTrack track: AudioTrack) async throws -> [Activity] {
        let missing = try await kit.voiceIssues(mode: mode)
        guard missing.isEmpty else { throw RecognitionFailure.unavailable(missing) }
        let voices = try await diarize(config: mode.nemotronConfig)
        guard mode.unfiltered != nil else { return voices }
        let speech = try await SpeechActivityFilter.speech(in: source, kit: kit)
        return SpeechActivityFilter.clip(voices, to: speech)
    }

    private func diarize(config: Nemotron3Config) async throws -> [Activity] {
        let assets = kit.root.appending(path: "Models/Nemotron3")
        let bundle = assets.appending(path: config.hubSubdirectory).appending(path: config.modelFileName)
        let bytes = try Data(contentsOf: assets.appending(path: "learnable_sil_emb.bin"))
        guard bytes.count == config.preEncoderDims * MemoryLayout<Float>.size else { throw RecognitionFailure.workerFailed }
        let embedding = bytes.withUnsafeBytes { raw in
            (0..<config.preEncoderDims).map { raw.loadUnaligned(fromByteOffset: $0 * MemoryLayout<Float>.size, as: Float.self) }
        }
        // Core ML can diagnose a bundle URL. Give it only the installation path,
        // never a link inside a meeting's temporary audio directory.
        let model = try await MLModel.load(contentsOf: bundle.resolvingSymlinksInPath(), configuration: MLModelConfiguration())
        let models = try Nemotron3Models(config: config, model: model, silenceEmbedding: embedding)
        let diarizer = Nemotron3Diarizer(config: config, models: models)
        let file = try AVAudioFile(forReading: source.url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000)
        else { throw RecognitionFailure.workerFailed }
        var probabilities: [Float] = []
        func collect(_ chunks: [Nemotron3ChunkResult]) {
            for chunk in chunks { probabilities.append(contentsOf: chunk.probabilities) }
        }
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else { throw RecognitionFailure.workerFailed }
            diarizer.appendAudio(Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))))
            collect(try diarizer.processBufferedAudio())
        }
        try Task.checkCancellation()
        collect(try diarizer.finishStream())
        return Self.segments(probabilities: probabilities, voices: config.numSpeakers)
            .compactMap { segment in
                guard let relative = Span(Int64((Double(segment.startSeconds) * 1e6).rounded()),
                                          Int64((Double(segment.endSeconds) * 1e6).rounded())),
                      let span = source.timeline.meetingSpan(relative) else { return nil }
                return Activity(group: segment.speakerIndex + 1, span: span)
            }
    }

    /// One voice sounds in each 10 ms frame: the most confident one, the lower index on a tie.
    /// Overlapping segments cover a shared word fully and hand it to the previous voice.
    static func segments(probabilities: [Float], voices: Int) -> [Nemotron3Segment] {
        let frames = probabilities.count / voices
        var loudest = [Float](repeating: 0, count: frames * voices)
        for frame in 0..<frames {
            let first = frame * voices
            var best = first
            for index in first..<first + voices where probabilities[index] > probabilities[best] { best = index }
            loudest[best] = probabilities[best]
        }
        return Nemotron3Diarizer.segments(probabilities: loudest, frameCount: frames, numSpeakers: voices)
    }
}
