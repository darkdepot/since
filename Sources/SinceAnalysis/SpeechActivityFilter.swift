@preconcurrency import AVFoundation
import CoreML
@preconcurrency import FluidAudio
import Foundation
import WhisprCore

enum SpeechActivityFilter {
    /// Both inputs use the meeting clock. Intersect each voice independently so overlaps survive.
    static func clip(_ activity: [Activity], to speech: [Span]) -> [Activity] {
        let padding: Int64 = 100_000
        var windows: [Span] = []
        for span in speech.sorted(by: { $0.startUS < $1.startUS }) {
            var start = max(0, span.startUS - padding)
            var end = min(span.endUS, Int64.max - padding) + padding
            if let last = windows.last, last.endUS >= start {
                start = last.startUS
                end = max(end, last.endUS)
                windows.removeLast()
            }
            windows.append(Span(start, end)!)
        }
        var result: [Activity] = []
        var first = windows.startIndex
        for voice in activity.sorted(by: { $0.span.startUS < $1.span.startUS }) {
            while first < windows.count && windows[first].endUS <= voice.span.startUS { first += 1 }
            for window in windows[first...] {
                if window.startUS >= voice.span.endUS { break }
                if let overlap = voice.span.intersecting(window) {
                    result.append(Activity(group: voice.group, span: overlap))
                }
            }
        }
        return result
    }

    static func loadModel(in kit: ModelKit, using load: (URL, MLModelConfiguration) async throws -> MLModel = {
        try await MLModel.load(contentsOf: $0, configuration: $1)
    }) async throws -> MLModel {
        let bundle = kit.root.appending(path: ModelCatalog.sileroBundle)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = VadConfig.default.computeUnits
        return try await load(bundle.resolvingSymlinksInPath(), configuration)
    }

    static func speech(in source: DerivedAudio, kit: ModelKit) async throws -> [Span] {
        let model = try await loadModel(in: kit)
        let detector = VadManager(config: .default, vadModel: model)
        let file = try AVAudioFile(forReading: source.url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(VadManager.chunkSize))
        else { throw RecognitionFailure.workerFailed }

        // Keep the recurrent state across 256 ms chunks. Apply padding once, in clip().
        var state = VadStreamState.initial()
        let config = VadSegmentationConfig(speechPadding: 0)
        var speech: [Span] = []
        var start: Int?
        func append(until end: Int) {
            guard let start,
                  let relative = Span(Int64(start) * 1_000_000 / 16_000, Int64(end) * 1_000_000 / 16_000),
                  let span = source.timeline.meetingSpan(relative) else { return }
            speech.append(span)
        }
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else { throw RecognitionFailure.workerFailed }
            let chunk = Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
            let result = try await detector.processStreamingChunk(chunk, state: state, config: config)
            state = result.state
            if let event = result.event {
                switch event.kind {
                case .speechStart: start = event.sampleIndex
                case .speechEnd:
                    append(until: event.sampleIndex)
                    start = nil
                }
            }
        }
        append(until: Int(file.length))
        return speech
    }
}
