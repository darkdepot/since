@preconcurrency import AVFoundation
import Foundation
import WhisprCore

/// Canonical, ready-to-analyze WAV. The file may include standard metadata chunks.
private actor WAVInput {
    private let file: AVAudioFile
    init(_ url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: 12)
        guard header?.prefix(4) == Data("RIFF".utf8), header?.suffix(4) == Data("WAVE".utf8)
        else { throw MeetingAudioError.invalidWAV }
        file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        guard file.processingFormat.channelCount == 1, file.processingFormat.sampleRate == Double(PCMClock.rate),
              file.length > 0 else { throw MeetingAudioError.invalidWAV }
    }

    func next() throws -> [Int16]? {
        guard file.framePosition < file.length else { return nil }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(PCMClock.rate))
        else { throw MeetingAudioError.invalidWAV }
        try file.read(into: buffer)
        guard buffer.frameLength > 0, let pointer = buffer.int16ChannelData?[0] else { throw MeetingAudioError.invalidWAV }
        return Array(UnsafeBufferPointer(start: pointer, count: Int(buffer.frameLength)))
    }
}

extension MeetingStore {
    /// Import one ready mono 24 kHz WAV at a specified point on an open track.
    @discardableResult public func importWAV(_ file: URL, into recorder: MeetingRecorder,
                                             channel: Channel, startUS: Int64 = 0) async throws -> Int64 {
        do {
            let input = try WAVInput(file)
            var frame = try PCMClock.frame(startUS)
            while let chunk = try await input.next() {
                try Task.checkCancellation()
                guard try await recorder.accept(chunk, channel: channel, startUS: PCMClock.time(frame)) == .accepted
                else { throw MeetingAudioError.unavailable }
                frame += Int64(chunk.count)
                guard await recorder.checkpoint(channel) == PCMClock.time(frame) else { throw MeetingAudioError.unavailable }
            }
            return PCMClock.time(frame)
        } catch is CancellationError { throw CancellationError() }
        catch let error as MeetingAudioError { throw error }
        catch { throw MeetingAudioError.invalidWAV }
    }
}
