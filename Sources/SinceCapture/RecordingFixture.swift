#if DEBUG
import Foundation
import WhisprCore
import WhisprMeetings

/// Explicit debug-only entry in a disposable temporary catalog. No HAL device opens.
package enum RecordingFixture {
    package enum Scenario: String { case denied, returns, noData, silence, packetlessSilence, overflow, stalledDisk, closeFailure, microphoneLost, rehearsal }

    // Two independent presentation routes for the generated acoustic trial.
    static let rehearsalOutputLatencyUS: Int64 = 160_000
    package static let rehearsalSpeakerLatencyUS: Int64 = 15_600

    package static func scenario(root: URL?) -> Scenario? {
        let args = Array(CommandLine.arguments.dropFirst())
        guard (args.count == 2 || args.count == 3 && args.last == "--check"), args[0] == "--synthetic-recording",
              let root,
              root.resolvingSymlinksInPath().deletingLastPathComponent().standardizedFileURL.path ==
                FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path,
              root.lastPathComponent.hasPrefix("Whispr-Synthetic-") else { return nil }
        return Scenario(rawValue: args[1])
    }

    package static func inputs(for scenario: Scenario?) -> RecordingInputs {
        RecordingInputs(microphones: [.init(id: 1, name: "Тестовый микрофон", builtIn: true)],
                        microphoneAccess: .allowed, macAccessCode: scenario == .denied ? 1 : 0)
    }

    package static func start(store: MeetingStore) async throws -> CallRecording {
        guard let scenario = scenario(root: store.root) else { throw RecordingFailure.sourceLost }
        let lock = try await RecordingLock.acquire()
        do {
            let recorder = try await store.createRecording()
            return try await CallRecording.begin(recorder: recorder, lock: lock,
                mic: SyntheticRecordingSource(.mic, scenario), mac: SyntheticRecordingSource(.remote, scenario))
        } catch { await lock.release(); throw error }
    }
}

final class SyntheticRecordingSource: RecordingSource, @unchecked Sendable {
    let channel: Channel
    let scenario: RecordingFixture.Scenario
    private var frame: Int64 = 0

    init(_ channel: Channel, _ scenario: RecordingFixture.Scenario) {
        self.channel = channel
        self.scenario = scenario
        if scenario == .rehearsal && channel == .remote { frame = 4_013 }
    }

    func otherOutputPlaying(at elapsedUS: Int64) -> Bool? {
        scenario != .silence && (scenario != .packetlessSilence || elapsedUS >= 120_000_000)
    }

    func accessCode(at elapsedUS: Int64) -> Int? {
        if scenario == .denied || scenario == .returns && (1_000_000..<8_000_000).contains(elapsedUS) { return 1 }
        return 0
    }
    func rebuild() async {}
    func finish() async throws {}
    func routeChange() -> MacRebuildReason? { nil }
    func read(_ pcm: CapturePCM, clock: CaptureClock, access: CaptureClock?, now: Int64) throws {
        let elapsed = now - clock.origin
        let end = max(0, elapsed * 24_000 / 1_000_000)
        while frame < end {
            let boundary = min((frame / 240 + 1) * 240, end)
            let count = boundary - frame
            defer { frame = boundary }
            if channel == .mic && scenario == .microphoneLost && frame >= 24_000 { throw RecordingFailure.sourceLost }
            if channel == .remote && scenario == .overflow && (24_000..<30_000).contains(frame) {
                pcm.noteOverflow(at: clock.origin + frame * 125 / 3, until: clock.origin + boundary * 125 / 3)
                continue
            }
            if channel == .remote && scenario == .packetlessSilence && frame < 120 * 24_000 { continue }
            if channel == .remote && scenario == .noData && (24_000..<192_000).contains(frame) { continue }
            let value: Float = channel == .mic ? 0.25 : scenario == .silence ? 0 : 0.5
            let samples: [Float]
            if scenario == .rehearsal {
                samples = (frame..<boundary).map { position in
                    let t = Double(position) / 24_000
                    let phase = 2 * Double.pi * t
                    // Begin the carriers after the tap has started, as in the hardware trial.
                    let signal = channel == .mic ? sin(1450 * phase) : (t < 0.20 ? 0 : sin(600 * phase) + sin(1000 * phase))
                    // Define the common pulse on the presentation grid. A tap packet
                    // stamped at t carries the sound presented one output delay later.
                    let markerTime = channel == .remote ? t + Double(RecordingFixture.rehearsalOutputLatencyUS) / 1e6 : t
                    let marker = (0.5..<0.9).contains(markerTime) || (2.5..<2.9).contains(markerTime)
                        ? sin(2050 * 2 * Double.pi * markerTime) : 0
                    return Float(0.12 * signal + 0.35 * marker)
                }
            } else {
                samples = [Float](repeating: value, count: Int(count))
            }
            let latency = scenario == .rehearsal && channel == .remote ? RecordingFixture.rehearsalOutputLatencyUS : 0
            try samples.withUnsafeBufferPointer {
                try pcm.accept($0, channels: 1, start: clock.origin + frame * 125 / 3,
                               end: clock.origin + boundary * 125 / 3, latency: latency, clock: clock, access: access)
            }
        }
        try pcm.present(through: now, clock: clock, access: access)
    }
}
#endif
