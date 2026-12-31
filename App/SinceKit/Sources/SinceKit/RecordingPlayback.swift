import Foundation
import Observation
import WhisprMeetings

/// A single page owns its listener. Switching rows cancels just this page's range.
@MainActor @Observable final class RecordingPlayback {
    private(set) var playing: String?
    private(set) var error: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var listener: (store: MeetingStore, meeting: UUID, output: UInt32?, token: UUID)?

    func toggle(_ line: RecordingTranscript.Line, in transcript: RecordingTranscript, controller: MeetingRecording,
                devices: @escaping () async -> RecordingDevices = { await RecordingDevices.read() }) {
        let key = transcript.key, turn = line.turn
        toggle(line.id, meeting: key.meetingID, controller: controller, failure: "Couldn’t play this line.", devices: devices) { store, output in
            try await controller.ensureAudioReady(for: key.meetingID, channel: turn.channel)
            try await store.play(turn, in: key, outputDeviceID: output)
        }
    }

    /// Plays `play` under `id` on this page's listener of `meeting`; the same id again stops it.
    func toggle(_ id: String, meeting: UUID, controller: MeetingRecording, failure: String,
                devices: @escaping () async -> RecordingDevices = { await RecordingDevices.read() },
                play: @escaping (MeetingStore, UInt32?) async throws -> Void) {
        let previous = task
        previous?.cancel()
        error = nil
        guard playing != id else { playing = nil; return }
        playing = id
        task = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            defer { if !Task.isCancelled { playing = nil } }
            do {
                guard let store = controller.store else { throw MeetingAudioError.unavailable }
                let snapshot = await devices()
                try Task.checkCancellation()
                let output = try controller.settings.preferences.outputDeviceID(in: snapshot)
                if listener?.meeting != meeting || listener?.output != output {
                    await releaseListener()
                    let token = try await store.openPlayback(for: meeting, outputDeviceID: output)
                    if Task.isCancelled {
                        await store.closePlayback(for: meeting, listener: token)
                        return
                    }
                    listener = (store, meeting, output, token)
                }
                try await play(store, output)
            } catch {
                // Another excerpt of this meeting took the output (the trim window): the line stops quietly.
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                if error is RecordingPreferences.Failure {
                    self.error = "Output unavailable. Choose an output in Recording settings."
                } else if error as? MeetingAudioError == .audioNotDownloaded {
                    self.error = "Audio is not downloaded yet."
                } else {
                    self.error = failure
                }
                await releaseListener()
            }
        }
    }

    func close() {
        task?.cancel()
        task = nil
        error = nil
        playing = nil
        if let current = listener {
            listener = nil
            Task { await current.store.closePlayback(for: current.meeting, listener: current.token) }
        }
    }

    private func releaseListener() async {
        guard let current = listener else { return }
        listener = nil
        await current.store.closePlayback(for: current.meeting, listener: current.token)
    }
}
