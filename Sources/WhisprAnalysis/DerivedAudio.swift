import AudioToolbox
import Foundation
import WhisprCore
import WhisprMeetings

/// ExtAudioFile keeps a single sample-rate converter across part and gap boundaries.
actor WAVWriter {
    private var file: ExtAudioFileRef?

    init(url: URL) throws {
        var output = Self.pcm(rate: 16_000)
        var handle: ExtAudioFileRef?
        guard ExtAudioFileCreateWithURL(url as CFURL, kAudioFileWAVEType, &output, nil, 0, &handle) == noErr,
              let handle else { throw MeetingAudioError.invalidWAV }
        var source = Self.pcm(rate: 24_000)
        guard ExtAudioFileSetProperty(handle, kExtAudioFileProperty_ClientDataFormat,
                                      UInt32(MemoryLayout.size(ofValue: source)), &source) == noErr else {
            ExtAudioFileDispose(handle)
            throw MeetingAudioError.invalidWAV
        }
        file = handle
    }

    private static func pcm(rate: Double) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                    mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                    mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
                                    mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
    }

    func append(_ samples: [Int16]) throws {
        guard let file else { throw MeetingAudioError.closed }
        try samples.withUnsafeBytes { bytes in
            let buffer = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count),
                                     mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress))
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
            guard ExtAudioFileWrite(file, UInt32(samples.count), &list) == noErr else { throw MeetingAudioError.invalidWAV }
        }
    }

    func close() throws {
        guard let handle = file else { return }
        file = nil
        guard ExtAudioFileDispose(handle) == noErr else { throw MeetingAudioError.invalidWAV }
    }
}

struct DerivedAudio: Sendable {
    let url: URL
    let timeline: DerivedTimeline
    let workspace: RecognitionWorkspace

    static func write(track: AudioTrack, meeting: UUID, store: MeetingStore, workspace: RecognitionWorkspace) async throws -> Self? {
        guard let timeline = DerivedTimeline(track: track) else { return nil }
        let url = workspace.directory.appending(path: track.channel.rawValue + ".wav")
        let writer = try WAVWriter(url: url)
        do {
            try await store.render(meeting, channel: track.channel, range: timeline.extent) { try await writer.append($0) }
            try await writer.close()
        } catch {
            try? await writer.close()
            throw error
        }
        return Self(url: url, timeline: timeline, workspace: workspace)
    }
}
