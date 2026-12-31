@preconcurrency import AVFoundation
import Foundation
import WhisprCore
import WhisprMeetings

package enum GigaAMAudio {
    /// Product derivatives are mono, 16 kHz. Read only the current VAD or
    /// encoder window; the conversion path also accepts other recording formats.
    package struct Input {
        package let count: Int
        let read: (Range<Int>) throws -> ArraySlice<Float>

        package init(_ samples: [Float]) {
            count = samples.count
            read = { samples[$0] }
        }

        package init(file url: URL) throws {
            let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
            guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1 else {
                self = Input(try GigaAMAudio.samples(from: url))
                return
            }
            let length = Int(file.length)
            count = length
            read = { range in
                guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= length,
                      let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                 frameCapacity: AVAudioFrameCount(min(8192, range.count)))
                else { throw GigaAMError.invalidInput }
                file.framePosition = AVAudioFramePosition(range.lowerBound)
                var samples: [Float] = []
                samples.reserveCapacity(range.count)
                while samples.count < range.count {
                    try Task.checkCancellation()
                    let request = min(Int(pcm.frameCapacity), range.count - samples.count)
                    try file.read(into: pcm, frameCount: AVAudioFrameCount(request))
                    guard pcm.frameLength > 0, let data = pcm.floatChannelData?[0] else { throw GigaAMError.invalidInput }
                    samples.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(pcm.frameLength)))
                }
                return samples[...]
            }
        }
    }

    package static func samples(from url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0 else { return [] }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: target),
              let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 16_000)
        else { throw GigaAMError.invalidInput }
        var result: [Float] = []
        while true {
            try Task.checkCancellation()
            let status = autoreleasepool {
                var error: NSError?
                return converter.convert(to: out, error: &error) { count, state in
                    guard file.framePosition < file.length else {
                        state.pointee = .endOfStream
                        return nil
                    }
                    guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count),
                          (try? file.read(into: input, frameCount: count)) != nil, input.frameLength > 0 else {
                        state.pointee = .noDataNow
                        return nil
                    }
                    state.pointee = .haveData
                    return input
                }
            }
            guard status != .error, status != .inputRanDry, let data = out.floatChannelData else {
                throw GigaAMError.invalidInput
            }
            result.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
            if status == .endOfStream { return result }
            guard out.frameLength > 0 else { throw GigaAMError.invalidInput }
        }
    }

    /// Both reference and candidate consume the same closed derivative during this scope.
    package static func withTrack<T: Sendable>(_ track: AudioTrack, meeting: UUID, store: MeetingStore,
                                               scratch: URL, body: (URL) async throws -> T) async throws -> T? {
        let workspace = try RecognitionWorkspace(in: scratch)
        guard let audio = try await DerivedAudio.write(track: track, meeting: meeting, store: store, workspace: workspace)
        else { return nil }
        defer { withExtendedLifetime(workspace) {} }
        return try await body(audio.url)
    }
}
