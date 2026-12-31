import AVFoundation
import CoreAudio
import AudioToolbox
import os

/// Both controls play inside the process excluded by the global tap.
enum ProbeSelfTone {
    enum Tone: String {
        case micTone, routeTone, selfTone

        var amplitude: Double {
            switch self {
            case .micTone, .routeTone: 0.06
            case .selfTone: 0.008
            }
        }
    }

    struct Control {
        let key: Tone
        let frequency: Double
        let second: Int64
        let duration: Double
        let device: AudioObjectID?
    }

    static func controls(speaker: AudioObjectID?, output: AudioObjectID?) -> [Control] {
        [Control(key: .micTone, frequency: 1450, second: 15, duration: 0.5, device: speaker),
         Control(key: .selfTone, frequency: 2600, second: 30, duration: 2, device: output)]
    }

    static func play(in scenario: ProbeScenario, origin: Int64, speaker: AudioObjectID?) async -> [String: Int64] {
        guard scenario == .short || scenario == .hour else { return [:] }
        var evidence = [String: Int64]()
        for control in controls(speaker: speaker, output: ProbeSystemTap.route()?.output) {
            guard !Task.isCancelled else { break }
            evidence.merge(await pulse(control, origin: origin)) { _, new in new }
        }
        return evidence
    }

    static func pulse(_ control: Control, origin: Int64) async -> [String: Int64] {
        let target = origin + control.second * 1_000_000
        let key = control.key.rawValue
        var evidence = [key + "DueUS": target - origin]
        do {
            // Arm the engine before the deadline. The audio device schedules the onset.
            try await Task.sleep(for: .microseconds(max(0, target - recordingHostUS() - 1_000_000)))
            guard var device = control.device, device != kAudioObjectUnknown else { throw ProbeFailure("tone-output") }
            let engine = AVAudioEngine()
            guard let unit = engine.outputNode.audioUnit,
                  AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                       0, &device, UInt32(MemoryLayout.size(ofValue: device))) == noErr else {
                throw ProbeFailure("route-tone")
            }
            let rate = 24_000.0
            let frames = AVAudioFrameCount(rate * control.duration)
            guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
                  let samples = buffer.floatChannelData?[0] else { throw ProbeFailure("self-tone-format") }
            buffer.frameLength = frames
            // Match the acoustic marker level on the speaker. The headphone control is digital.
            let amplitude = control.key.amplitude
            for index in 0..<Int(frames) {
                samples[index] = Float(amplitude * sin(2 * .pi * control.frequency * Double(index) / rate))
            }
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            try engine.start()
            defer { player.stop(); engine.stop() }
            var bound = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout.size(ofValue: bound))
            guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                       0, &bound, &size) == noErr, bound == device else { throw ProbeFailure("tone-route-changed") }
            evidence[key + "RouteConfirmed"] = 1
            let played = OSAllocatedUnfairLock(initialState: false)
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
                played.withLock { $0 = true }
            }
            let start = max(target, recordingHostUS() + 20_000)
            evidence[key + "StartUS"] = start - origin
            player.play(at: AVAudioTime(hostTime: AudioConvertNanosToHostTime(UInt64(start) * 1000)))
            while !played.withLock({ $0 }) && recordingHostUS() < start + Int64(control.duration * 1e6) + 5_000_000 {
                try await Task.sleep(for: .milliseconds(50))
            }
            evidence[key + "Played"] = played.withLock { $0 ? 1 : 0 }
        } catch is CancellationError {
            evidence[key + "Cancelled"] = 1
        } catch {
            evidence[key + "Error"] = 1
        }
        return evidence
    }
}
