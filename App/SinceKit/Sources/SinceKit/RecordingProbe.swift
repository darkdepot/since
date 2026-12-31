#if DEBUG
import Foundation
import SinceAnalysis
import SinceCapture
import SinceCore
import SinceMeetings

/// Dev-only entry before the normal app session, calendar and Plaud sync.
public struct RecordingProbe {
    public static let commands = ["--whispr-pair", "--whispr-reference", "--whispr-load"]

    enum Failure: String, Error {
        case invalidDirectory, modelsUnavailable, microphoneUnavailable, macAudioUnavailable
        case cancelled, timedOut, partialRecording, processingFailed, emptyTranscript, invalidReference, incompleteOverlap
    }

    let directory: URL
    let store: MeetingStore
    let queue: ProcessingQueue

    static func directory(for id: UUID, bundleID: String?, data: URL) throws -> URL {
        guard bundleID == AppIdentity.devBundleIdentifier, data.lastPathComponent == AppIdentity.devDataDirectoryName else { throw Failure.invalidDirectory }
        // The final directory does not exist yet. Resolving the whole URL can miss a linked parent.
        var root = data.deletingLastPathComponent()
        for name in [AppIdentity.devDataDirectoryName, AppIdentity.devRecordingDirectoryName, "Probes", id.uuidString] {
            root.appendPathComponent(name, isDirectory: true)
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: root.path)) != nil {
                throw Failure.invalidDirectory
            }
        }
        return root
    }

    public static func run(_ command: String, id: UUID) async -> Int32 {
        do {
            let data = AppIdentity.dataDirectory
            let root = try directory(for: id, bundleID: Bundle.main.bundleIdentifier, data: data)
            let fm = FileManager.default
            switch command {
            case "--whispr-pair", "--whispr-load":
                try fm.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            case "--whispr-reference":
                // The operator stages one closed, synthetic stand copy under Meet Dev.
                try checkReferenceDirectory(root)
            default: throw Failure.invalidDirectory
            }
            if command == "--whispr-load" {
                do {
                    try await runLoadProbe(in: root)
                    appendLoadReport(in: root, line: "probeComplete=1")
                    print("probeComplete=1")
                    return 0
                } catch {
                    let line = errorLine(error)
                    appendLoadReport(in: root, line: line)
                    throw error
                }
            }
            let kit = ModelKit(root: data.appending(path: AppIdentity.devRecordingDirectoryName))
            guard try await kit.readiness().allSatisfy(\.isReady) else { throw Failure.modelsUnavailable }
            let store = try await MeetingStore.open(in: EngineDirectory(root: root))
            let probe = Self(directory: root, store: store, queue: ProcessingQueue(store: store, kit: kit))
            do {
                if command == "--whispr-pair" {
                    try await probe.pair()
                } else {
                    try await probe.compareReference()
                }
            } catch {
                try? await store.close()
                throw error
            }
            try await store.close()
            print("probeComplete=1")
            return 0
        } catch RecordingLock.Failure.busy {
            print("error=recordingBusy")
        } catch ProcessingError.failed {
            print("error=processingFailed")
        } catch RecordingFailure.microphoneDenied {
            print("error=microphoneDenied")
        } catch {
            print(errorLine(error))
        }
        return 1
    }

    static func errorLine(_ error: Error) -> String {
        "error=\((error as? Failure)?.rawValue ?? "probeFailed")"
    }

    static func checkReferenceDirectory(_ root: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.appending(path: "params.json").path),
              fm.fileExists(atPath: root.appending(path: EngineDirectory.databaseFileName).path) else { throw Failure.invalidDirectory }
        for path in try fm.subpathsOfDirectory(atPath: root.path) {
            let file = root.appending(path: path)
            guard try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
            else { throw Failure.invalidDirectory }
        }
    }

    private func pair() async throws {
        let first = try await capture(1)
        let (second, end) = try await withThrowingTaskGroup(of: Int64.self) { group in
            group.addTask { try await process(first.id, index: 1) }
            guard try await waitForStart(first.id) else {
                _ = try await group.next()
                throw Failure.incompleteOverlap
            }
            let second = try await capture(2, during: first.id)
            let end = try await waitForFirst(&group)
            return (second, end)
        }
        let overlap = second.overlapUS(until: end)
        print("firstRunningAtSecondReady=\(second.duringProcessing) overlapUS=\(overlap) " +
              "secondReadyToStopUS=\(second.stopUS - second.readyUS) firstFinishedAfterSecondStop=\(end >= second.stopUS)")
        _ = try await process(second.id, index: 2)
        guard overlap > 0, end >= second.stopUS else { throw Failure.incompleteOverlap }
    }

    private func waitForStart(_ id: UUID) async throws -> Bool {
        // Observe the engine's actual claim, not just the creation of a Task.
        let deadline = ContinuousClock.now + .seconds(30)
        var state = try await store.analysisRun(for: id).status
        while state == .queued {
            if exists("cancel") { throw Failure.cancelled }
            guard ContinuousClock.now < deadline else { throw Failure.timedOut }
            try await Task.sleep(for: .milliseconds(20))
            state = try await store.analysisRun(for: id).status
        }
        return state == .running
    }

    func waitForFirst(_ group: inout ThrowingTaskGroup<Int64, Error>) async throws -> Int64 {
        group.addTask {
            while !exists("cancel") {
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure.cancelled
        }
        defer { group.cancelAll() }
        guard let end = try await group.next() else { throw Failure.processingFailed }
        if exists("cancel") { throw Failure.cancelled }
        return end
    }

    private func process(_ id: UUID, index: Int) async throws -> Int64 {
        try await queue.process(meeting: id)
        let finished = Self.nowUS
        let turns = try await transcript(id)
        print("call\(index) turns=\(turns.count)")
        return finished
    }

    private func transcript(_ id: UUID) async throws -> [String] {
        let run = try await store.analysisRun(for: id)
        guard run.status == .complete else { throw Failure.processingFailed }
        let lines = try await store.review(run.key).meeting.turns.map(\.text)
        guard lines.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { throw Failure.emptyTranscript }
        return lines
    }

    private static var nowUS: Int64 { Int64(DispatchTime.now().uptimeNanoseconds / 1_000) }

    struct Capture {
        let id: UUID
        let readyUS: Int64
        let stopUS: Int64
        let duringProcessing: Bool

        func overlapUS(until completion: Int64) -> Int64 {
            duringProcessing ? max(0, min(completion, stopUS) - readyUS) : 0
        }
    }

    private func capture(_ index: Int, during first: UUID? = nil) async throws -> Capture {
        if exists("cancel") { throw Failure.cancelled }
        let recording: CallRecording
        do {
            recording = try await RecordingPreferences().start(in: store)
        } catch RecordingPreferences.Failure.macAudioDenied {
            throw Failure.macAudioUnavailable
        } catch is RecordingPreferences.Failure {
            throw Failure.microphoneUnavailable
        }
        var ready: Int64?
        var overlap = false
        let deadline = ContinuousClock.now + .seconds(600)
        do {
            while true {
                let progress = await recording.snapshot()
                guard !progress.microphoneLost, progress.stops[.mic] == nil else { throw Failure.microphoneUnavailable }
                guard progress.stops[.remote] == nil, progress.macStatus != .denied else { throw Failure.macAudioUnavailable }
                if case .noData = progress.macStatus { throw Failure.macAudioUnavailable }
                if exists("cancel") { throw Failure.cancelled }
                if ContinuousClock.now >= deadline { throw Failure.timedOut }
                if ready == nil, progress.elapsedUS > 0, RecordingInputs.macAccessCodeNow() == 0,
                   progress.macStatus == .silence || progress.macStatus == .sound {
                    if let first { overlap = try await store.analysisRun(for: first).status == .running }
                    ready = Self.nowUS
                    try Data(recording.id.uuidString.utf8).write(to: directory.appending(path: "ready-\(index)"), options: .atomic)
                }
                if exists("stop-\(index)") { break }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            try await Self.stopAfterFailure(error, label: "call\(index)", stop: recording.stop)
        }
        let stop = Self.nowUS
        let saved = try await recording.stop()
        try Self.report(saved, label: "call\(index)")
        guard let ready else { throw Failure.macAudioUnavailable }
        return Capture(id: saved.id, readyUS: ready, stopUS: stop, duringProcessing: overlap)
    }

    static func stopAfterFailure(_ failure: Error, label: String, stop: () async throws -> StoredRecording,
                                 emit: (String) -> Void = { print($0) }) async throws -> Never {
        if let saved = try? await stop() {
            try? report(saved, label: label, emit: emit)
        }
        throw failure
    }

    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: name).path)
    }

    struct TrackMetrics {
        let samples: Int
        let gaps: Int
        let gapUS: Int64
        let losses: Int
        let lossUS: Int64

        init(_ track: AudioTrack) {
            samples = track.parts.reduce(0) { $0 + $1.sampleCount }
            gaps = track.audioGaps.count
            gapUS = track.audioGaps.reduce(0) { $0 + $1.span.durationUS }
            let lost = track.audioGaps.filter { $0.kind == .loss }
            losses = lost.count
            lossUS = lost.reduce(0) { $0 + $1.span.durationUS }
        }
    }

    static func report(_ saved: StoredRecording, label: String, emit: (String) -> Void = { print($0) }) throws {
        for track in saved.tracks {
            let m = TrackMetrics(track)
            emit("\(label) channel=\(track.channel.rawValue) samples=\(m.samples) gaps=\(m.gaps) gapUS=\(m.gapUS) losses=\(m.losses) lossUS=\(m.lossUS)")
        }
        guard saved.tracks.allSatisfy({ !$0.audioGaps.contains { $0.kind == .macAccessDenied || $0.kind == .macNoData } })
        else { throw Failure.macAudioUnavailable }
        guard saved.outcome == .saved,
              saved.positions.allSatisfy({ $0.closed && !$0.unknownTail && $0.stop == nil }),
              saved.tracks.allSatisfy({ !$0.parts.isEmpty }) else { throw Failure.partialRecording }
    }

    static func trackEndUS(track: AudioTrack, position: TrackPosition) -> Int64 {
        let partEnd = track.parts.last.map { part -> Int64 in
            let startFrame = (part.startUS * 3 + 124) / 125
            return (startFrame + Int64(part.sampleCount)) * 125 / 3
        } ?? 0
        let gapEnd = track.audioGaps.last?.span.endUS ?? 0
        return max(position.confirmedUS, max(partEnd, gapEnd))
    }

    static func reportLoad(_ saved: StoredRecording, label: String, emit: (String) -> Void = { print($0) }) {
        emit("\(label) recordingOutcome=\(saved.outcome.rawValue)")
        for track in saved.tracks {
            let m = TrackMetrics(track)
            let pos = saved.positions.first { $0.channel == track.channel }
            let endUS = pos.map { trackEndUS(track: track, position: $0) } ?? 0
            let confirmedUS = pos?.confirmedUS ?? 0
            let closed = pos?.closed ?? false
            let unknownTail = pos?.unknownTail ?? false
            let admissionStopped = pos?.stop != nil
            var reasons: [String: Int] = [:]
            for gap in track.audioGaps {
                let key = "\(gap.kind.rawValue)/\(gap.reason?.rawValue ?? "none")"
                reasons[key, default: 0] += 1
            }
            let reasonsText = reasons.isEmpty ? "none" : reasons.keys.sorted().map { "\($0):\(reasons[$0]!)" }.joined(separator: ",")
            emit("\(label) channel=\(track.channel.rawValue) endUS=\(endUS) confirmedUS=\(confirmedUS) closed=\(closed) unknownTail=\(unknownTail) admissionStopped=\(admissionStopped) parts=\(track.parts.count) samples=\(m.samples) gaps=\(m.gaps) gapUS=\(m.gapUS) losses=\(m.losses) lossUS=\(m.lossUS) reasons=\(reasonsText)")
        }
    }

    static func selectBlackHoleMicrophone(in devices: RecordingDevices) throws -> RecordingDevices.Device {
        guard devices.microphoneAccess != .denied else { throw Failure.microphoneUnavailable }
        guard devices.macAccess != 1 else { throw Failure.macAudioUnavailable }
        guard let blackHole = devices.microphones.first(where: {
            $0.uid == "BlackHole2ch_UID" || $0.name == "BlackHole 2ch"
        }) else {
            throw Failure.microphoneUnavailable
        }
        return blackHole
    }

    static func appendLoadReport(in root: URL, line: String) {
        let url = root.appending(path: "load-report.txt")
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Single Dev recording under external load: allows reasoned partial losses, handles
    /// closeTimedOut by waiting for background save, then reopens the catalog from disk.
    private static func runLoadProbe(in root: URL) async throws {
        let localDir = try EngineDirectory(root: root)
        let (meetingID, stopOutcome, closeTimedOut, backgroundCompleted) = try await recordOneUnderLoad(in: root, localDir: localDir)
        let reopened = try await MeetingStore.open(in: localDir)
        do {
            let recovered = reopened.takeRecoveredRecordings().contains { $0.id == meetingID }
            let saved = try await reopened.recording(meetingID)
            let emit: (String) -> Void = { line in
                appendLoadReport(in: root, line: line)
                print(line)
            }
            emit("loadLiveStop outcome=\(stopOutcome) closeTimedOut=\(closeTimedOut) backgroundCompleted=\(backgroundCompleted) recoveredOnReopen=\(recovered)")
            reportLoad(saved, label: "loadLive", emit: emit)
            try await reopened.close()
        } catch {
            try? await reopened.close()
            throw error
        }
    }

    private static func recordOneUnderLoad(
        in root: URL,
        localDir: EngineDirectory
    ) async throws -> (UUID, String, Bool, Bool) {
        let store = try await MeetingStore.open(in: localDir)
        let recording: CallRecording
        do {
            let devices = await RecordingDevices.read()
            let blackHole = try selectBlackHoleMicrophone(in: devices)
            recording = try await CallRecording.start(microphoneID: blackHole.id, store: store)
        } catch {
            try? await store.close()
            throw error
        }
        let id = recording.id
        var ready = false
        let deadline = ContinuousClock.now + .seconds(600)
        func exists(_ name: String) -> Bool {
            FileManager.default.fileExists(atPath: root.appending(path: name).path)
        }
        do {
            while true {
                let progress = await recording.snapshot()
                // Only abort on actual capture-device or permission loss; a writer-induced
                // admission stop under load must be preserved and reported after Stop.
                guard !progress.microphoneLost else { throw Failure.microphoneUnavailable }
                guard progress.macStatus != .denied else { throw Failure.macAudioUnavailable }
                if case .noData = progress.macStatus { throw Failure.macAudioUnavailable }
                if exists("cancel") { throw Failure.cancelled }
                if ContinuousClock.now >= deadline { throw Failure.timedOut }
                if !ready, progress.elapsedUS > 0, RecordingInputs.macAccessCodeNow() == 0,
                   progress.macStatus == .silence || progress.macStatus == .sound {
                    ready = true
                    try Data(id.uuidString.utf8).write(to: root.appending(path: "ready-1"), options: .atomic)
                }
                if exists("stop-1") { break }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            _ = try? await recording.stop()
            try? await store.close()
            throw error
        }

        let initialOutcome: String
        var closeTimedOut = false
        var backgroundCompleted = false
        do {
            let saved = try await recording.stop()
            initialOutcome = saved.outcome.rawValue
            backgroundCompleted = true
        } catch MeetingAudioError.closeTimedOut {
            initialOutcome = "closeTimedOut"
            closeTimedOut = true
            try? Data("closeTimedOut\n".utf8).write(to: root.appending(path: "stop-timed-out"), options: .atomic)
            let waitDeadline = ContinuousClock.now + .seconds(45)
            while ContinuousClock.now < waitDeadline {
                do {
                    _ = try await recording.stop()
                    backgroundCompleted = true
                    break
                } catch MeetingAudioError.closeTimedOut {
                    continue
                } catch {
                    break
                }
            }
        } catch {
            initialOutcome = "error(\(error))"
        }
        try? Data("\(initialOutcome)\n".utf8).write(to: root.appending(path: "stop-done"), options: .atomic)
        try? await store.close()
        return (id, initialOutcome, closeTimedOut, backgroundCompleted)
    }

    /// Repeat recognition on the very same PCM, without reusing any words from the stand.
    private func compareReference() async throws {
        let ids = try await store.closedMeetingIDs()
        guard ids.count == 1, let id = ids.first else { throw Failure.invalidReference }
        struct StandResult: Decodable { let meetingID: UUID; let processing: String; let outcome: String }
        let file = directory.appending(path: "Meetings/\(id)/agent-call/call.json")
        let result = try JSONDecoder().decode(StandResult.self, from: Data(contentsOf: file))
        guard result.meetingID == id, result.processing == "complete", result.outcome == "finished" else { throw Failure.invalidReference }
        let original = try await store.recording(id)
        try Self.report(original, label: "reference")
        let expected = try await transcript(id)
        let replay = try await importReference(original)
        try Self.report(replay, label: "replay")
        try await queue.process(meeting: replay.id)
        let actual = try await transcript(replay.id)
        print("referenceTurns=\(expected.count) replayTurns=\(actual.count) textEqual=\(expected == actual)")
        guard expected == actual else { throw Failure.invalidReference }
    }

    func importReference(_ source: StoredRecording) async throws -> StoredRecording {
        let recorder = try await store.createRecording()
        let end = source.positions.map(\.confirmedUS).max() ?? 0
        func append(_ gap: AudioGap, to channel: Channel) async throws {
            guard try await recorder.recordGap(gap.span, channel: channel, kind: gap.kind, reason: gap.reason) == nil
            else { throw Failure.partialRecording }
        }
        do {
            for track in source.tracks {
                var gaps = track.audioGaps[...]
                for part in track.parts {
                    while let gap = gaps.first, gap.span.startUS < part.startUS {
                        try await append(gap, to: track.channel)
                        gaps.removeFirst()
                    }
                    try await store.importWAV(part.file, into: recorder, channel: track.channel, startUS: part.startUS)
                }
                for gap in gaps { try await append(gap, to: track.channel) }
            }
        } catch {
            _ = try? await recorder.close(endUS: end)
            throw error
        }
        return try await recorder.close(endUS: end)
    }
}
#endif
