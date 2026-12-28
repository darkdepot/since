#if DEBUG
import CoreAudio
import Foundation
import WhisprCore
import WhisprMeetings

/// Drives only the acoustic controls. The app's normal Start button, capture,
/// latency correction, storage and Stop path are used unchanged.
package actor RecordingTrial {
    package enum Failure: Error { case muted, invalidResult }
    package nonisolated let scenario: ProbeScenario
    private let directory: LocalCallsDirectory
    private let speaker: AudioObjectID
    private let control: URL
    private var originalInput: (previous: AudioObjectID, selected: AudioObjectID)?
    private var routeTone: Task<[String: Int64], Never>?
    private var routeCommandUS: Int64?
    private var forced = false
    private var pendingAction: String?
    private var actionDueUS: Int64 = 0
    private var markerDueUS: Int64?
    private var markedSegments = 1
    private var markersPlayed = 0
    private var playersStarted = false
    private var interruptedUS: Int64?
    private var resumedUS: Int64?
    private let playback: ProbePlayback
    private var tone: Task<[String: Int64], Never>?

    package static func scenarioArgument(root: URL?) -> ProbeScenario? {
        guard let scenario = scenario(for: Array(CommandLine.arguments.dropFirst())),
              Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier == "io.darkdepot.whispr.dev",
              let root = root?.resolvingSymlinksInPath(),
              root.deletingLastPathComponent().standardizedFileURL.path ==
                LocalCallsDirectory.standardRoot.appending(path: "Probes").resolvingSymlinksInPath().standardizedFileURL.path,
              root.lastPathComponent.hasPrefix("W90-Trial-") else { return nil }
        return scenario
    }

    static func scenario(for args: [String]) -> ProbeScenario? {
        guard args.count == 2, args[0] == "--recording-trial",
              let scenario = ProbeScenario(rawValue: args[1]), [.short, .hour, .silence].contains(scenario) else { return nil }
        return scenario
    }

    package init(_ scenario: ProbeScenario, directory: LocalCallsDirectory) throws {
        self.directory = directory
        self.scenario = scenario
        speaker = try Self.checkedMarkerSpeaker()
        control = directory.probes.appending(path: "hour-control")
        playback = try ProbePlayback(directory: directory, scenario: scenario, speakerUID: ProbeDeviceIO.uid(speaker), silenceTrial: scenario == .silence)
    }

    package static func checkedMarkerSpeaker() throws -> AudioObjectID {
        let speaker = try ProbeDeviceIO.builtInDevice(scope: kAudioDevicePropertyScopeOutput)
        guard try ProbeDeviceIO.markerSpeakerIsAudible(speaker) else { throw Failure.muted }
        return speaker
    }

    package func play(origin: Int64) throws {
        if scenario == .hour {
            try? FileManager.default.removeItem(at: control)
            try FileManager.default.createDirectory(at: control, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        guard scenario != .silence else { return }
        try playback.start()
        tone = Task { [scenario, speaker] in await ProbeSelfTone.play(in: scenario, origin: origin, speaker: speaker) }
    }

    package func tick(_ progress: RecordingProgress, session: CallRecording) async throws {
        let t = progress.elapsedUS
        if scenario == .silence {
            if !playersStarted && t >= 120_000_000 {
                try playback.start()
                playersStarted = true
            }
            if interruptedUS == nil && t >= 130_000_000 {
                try await session.setTrialReading(false)
                interruptedUS = recordingHostUS() - session.originUS
            } else if let interruptedUS, resumedUS == nil && t >= interruptedUS + 15_000_000 {
                try await session.setTrialReading(true)
                resumedUS = recordingHostUS() - session.originUS
            }
            return
        }
        if scenario == .hour && routeCommandUS == nil && pendingAction == nil {
            for name in ["switch-route", "force-rebuild"] {
                let request = control.appending(path: name)
                guard FileManager.default.fileExists(atPath: request.path) else { continue }
                try FileManager.default.removeItem(at: request)
                pendingAction = name
                actionDueUS = t + 2_000_000
                routeTone = Task { [speaker] in
                    await ProbeSelfTone.pulse(.init(key: .routeTone, frequency: 1450, second: 0, duration: 10, device: speaker),
                                              origin: recordingHostUS())
                }
                break
            }
        }
        if let action = pendingAction, t >= actionDueUS {
            pendingAction = nil
            routeCommandUS = t
            originalInput = try ProbeDeviceIO.switchTrialInput()
            if action == "force-rebuild" { forced = true; await session.requestTrialRebuild() }
            markerDueUS = t + 3_000_000
        }
        if progress.segments.count > markedSegments {
            markedSegments = progress.segments.count
            markerDueUS = t + 2_000_000
        }
        if let due = markerDueUS, t >= due {
            try playback.playRouteMarker(speakerUID: ProbeDeviceIO.uid(speaker))
            markersPlayed += 1
            markerDueUS = nil
        }
    }

    package func stop() {
        tone?.cancel()
        routeTone?.cancel()
        if let originalInput { try? ProbeDeviceIO.restoreTrialInput(originalInput) }
        if scenario == .hour { try? FileManager.default.removeItem(at: control) }
        playback.stop()
    }

    package func export(_ saved: StoredRecording, from store: MeetingStore,
                        progress: RecordingProgress) async throws {
        let segments = progress.segments
        let controls = await tone?.value ?? [:]
        try await Self.exportAudio(saved, from: store, probes: directory.probes, label: scenario.rawValue,
                                   segments: segments, controls: scenario == .silence ? nil : controls,
                                   interruptedUS: interruptedUS, resumedUS: resumedUS,
                                   routeCommandUS: routeCommandUS, forced: forced, markersPlayed: markersPlayed, rebuilds: progress.rebuilds)
    }

    package static func exportRehearsal(_ saved: StoredRecording, from store: MeetingStore, segment: MacCaptureSegment) async throws {
        try await exportAudio(saved, from: store, probes: LocalCallsDirectory(root: store.root).probes, label: "rehearsal", segments: [segment])
    }

    static func exportAudio(_ saved: StoredRecording, from store: MeetingStore, probes: URL, label: String,
                            segments: [MacCaptureSegment], controls: [String: Int64]? = nil, interruptedUS: Int64? = nil,
                            resumedUS: Int64? = nil, routeCommandUS: Int64? = nil,
                            forced: Bool = false, markersPlayed: Int = 0, rebuilds: [RebuildEvent] = []) async throws {
        guard let duration = saved.positions.map(\.confirmedUS).max(), let range = Span(0, duration) else {
            throw Failure.invalidResult
        }
        try FileManager.default.createDirectory(at: probes, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let root = probes.appending(path: "measurement-" + label)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for channel in [Channel.mic, .remote] {
            let file = root.appending(path: channel.rawValue + ".wav")
            let frames = CapturePCM.frame(at: duration)
            guard FileManager.default.createFile(atPath: file.path, contents: ProbeTrack.header(frames: frames),
                                                 attributes: [.posixPermissions: 0o600]) else { throw Failure.invalidResult }
            let writer = try FileHandle(forWritingTo: file)
            do {
                try writer.seekToEnd()
                try await store.render(saved.id, channel: channel, range: range) { samples in
                    try samples.withUnsafeBytes { try writer.write(contentsOf: $0) }
                }
                try writer.close()
            } catch { try? writer.close(); throw error }
        }
        struct Gap: Encodable {
            let startUS, endUS: Int64
            let kind: String
        }
        struct Timing: Encodable {
            let markerTimebase = "recordingPresentation"
            let controls: [String: Int64]
            let segments: [MacCaptureSegment]
            let routeCommandUS: Int64?
            let forced: Bool
            let routeMarkers: Int
            let rebuilds: [RebuildEvent]
            let interruptedUS, resumedUS: Int64?
            let micGapCount: Int?
            let saved: Bool
            let macGaps: [Gap]
        }
        let timing = Timing(controls: controls ?? [:], segments: segments, routeCommandUS: routeCommandUS, forced: forced, routeMarkers: markersPlayed,
                            rebuilds: rebuilds, interruptedUS: interruptedUS, resumedUS: resumedUS,
                            micGapCount: saved.tracks.first { $0.channel == .mic }?.audioGaps.count, saved: saved.outcome == .saved, macGaps: saved.tracks.first { $0.channel == .remote }?.audioGaps.map {
                                Gap(startUS: $0.span.startUS, endUS: $0.span.endUS, kind: $0.kind.rawValue)
                            } ?? [])
        try JSONEncoder().encode(timing).write(to: root.appending(path: "timing.json"), options: .atomic)
        // Retain both WAVs and the playback diagnostics even if an output refused a control.
        if let controls {
            for (key, due) in [("micTone", Int64(15_000_000)), ("selfTone", 30_000_000)] {
                guard controls[key + "Played"] == 1, controls[key + "RouteConfirmed"] == 1,
                      let start = controls[key + "StartUS"], (due...due + 100_000).contains(start) else {
                    throw Failure.invalidResult
                }
            }
            guard !segments.isEmpty, segments.allSatisfy({ $0.markerSpeakerLatencyUS != nil }) else { throw Failure.invalidResult }
        }
    }
}
#endif
