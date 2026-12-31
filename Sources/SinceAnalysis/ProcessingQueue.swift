import CoreML
import Darwin
import Foundation
import os
import WhisprCore
import WhisprMeetings

private final class ResidentMemory: Sendable {
    private let peak = OSAllocatedUnfairLock(initialState: Int64(0))
    func sample() -> Int64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        let resident = status == KERN_SUCCESS ? Int64(info.resident_size) : 0
        return peak.withLock {
            $0 = max($0, resident)
            return $0
        }
    }
}

public enum ProcessingError: Error { case busy, failed }

public enum ModelFailure: Error { case unavailable, worker }

/// Durable queued runs live in the catalog. Only one is admitted to model execution.
public actor ProcessingQueue {
    let store: MeetingStore
    private typealias Transcribe = @Sendable (AudioTrack, DerivedAudio) async throws -> ([TimedWord], Int64)
    private struct CleanupFailed: Error { let parts: [EchoPart] }
    private typealias MacPass = (source: DerivedAudio?, words: [TimedWord], peak: Int64)
    private let makeTranscriber: @Sendable () -> Transcribe
    private let diarize: @Sendable (AudioTrack, DerivedAudio, DiarizationMode) async throws -> [Activity]
    private let makeVoiceEmbedder: @Sendable () async throws -> (@Sendable ([Int16]) throws -> [Float]?)
    private let voiceNamingEnabled: Bool
    private let quietMic: Bool
    private let makeCleaner: (@Sendable () throws -> EchoCleaner)?
    private let beginPhase: (@Sendable (String) -> Void)?
    private let beginActivity: @Sendable () -> RecordingActivity
    private let onPackedVerify: (@Sendable (URL) -> Void)?
    private let voiceFingerprintSavedSink = OSAllocatedUnfairLock<(@Sendable (UUID) -> Void)?>(initialState: nil)
    private var active = false

    /// Registers a callback invoked immediately whenever a voice fingerprint is persisted
    /// (both from background `syncVoiceFingerprints` passes and from `computeVoiceNames` during
    /// processing of a later meeting, including prior meetings saved before cancellation).
    public nonisolated func setOnVoiceFingerprintSaved(_ handler: (@Sendable (UUID) -> Void)?) {
        voiceFingerprintSavedSink.withLock { $0 = handler }
    }

    public init(store: MeetingStore, kit: ModelKit, cleanEcho: Bool = EchoProcessing.enabled,
                quietMic: Bool = EchoProcessing.quietMic, voiceNamingEnabled: Bool = false) {
        self.init(store: store, kit: kit, cleanEcho: cleanEcho, quietMic: quietMic,
                  voiceNamingEnabled: voiceNamingEnabled, beginPhase: nil)
    }

    package init(store: MeetingStore, kit: ModelKit, cleanEcho: Bool,
                 quietMic: Bool = EchoProcessing.quietMic, encoderComputeUnits: MLComputeUnits = GigaAMRecognizer.defaultEncoderUnits,
                 voiceNamingEnabled: Bool = false,
                 activity: @escaping @Sendable () -> RecordingActivity = RecordingActivity.beginProcessing,
                 beginPhase: (@Sendable (String) -> Void)?) {
        self.beginActivity = activity
        self.quietMic = quietMic
        self.voiceNamingEnabled = voiceNamingEnabled
        self.beginPhase = beginPhase
        self.onPackedVerify = nil
        if cleanEcho { makeCleaner = { try EchoCleaner(kit: kit) } } else { makeCleaner = nil }
        self.store = store
        makeTranscriber = {
            let client = RecognitionClient(kit: kit, encoderComputeUnits: encoderComputeUnits)
            return { track, source in
                let model = LocalTranscriber(source: source, client: client)
                return (try await model.words(in: track), 0) // No child process contributes worker RSS.
            }
        }
        diarize = { track, source, mode in
            try await LocalDiarizer(source: source, kit: kit, mode: mode).activity(inRemoteTrack: track)
        }
        makeVoiceEmbedder = {
            let embedder = try await VoiceEmbedder(kit: kit)
            return { samples in try embedder.embed(samples) }
        }
    }

    init(store: MeetingStore, makeCleaner: (@Sendable () throws -> EchoCleaner)? = nil,
         quietMic: Bool = EchoProcessing.quietMic,
         activity: @escaping @Sendable () -> RecordingActivity = RecordingActivity.beginProcessing,
         transcribe: @escaping @Sendable (AudioTrack, DerivedAudio) async throws -> ([TimedWord], Int64),
         diarize: @escaping @Sendable (AudioTrack, DerivedAudio, DiarizationMode) async throws -> [Activity],
         embedVoice: (@Sendable ([Int16]) throws -> [Float]?)? = nil,
         voiceNamingEnabled: Bool = false,
         onPackedVerify: (@Sendable (URL) -> Void)? = nil) {
        self.store = store
        self.quietMic = quietMic
        self.voiceNamingEnabled = voiceNamingEnabled
        self.beginPhase = nil
        self.beginActivity = activity
        self.makeCleaner = makeCleaner
        self.onPackedVerify = onPackedVerify
        makeTranscriber = { transcribe }
        self.diarize = diarize
        if let embedVoice {
            makeVoiceEmbedder = { embedVoice }
        } else {
            makeVoiceEmbedder = { throw VoiceModelError.unavailable }
        }
    }

    public func process(meeting: UUID) async throws {
        do { try await processWithModelDiagnostics(meeting: meeting) }
        catch is ModelFailure { throw ProcessingError.failed }
    }

    package func processWithModelDiagnostics(meeting: UUID,
                                             resumeOnCancellation: @MainActor @Sendable () -> Bool = { false }) async throws {
        try await process(run: store.analysisRun(for: meeting), resumeOnCancellation: resumeOnCancellation)
    }

    public func processTrial(_ key: ReviewKey) async throws {
        let trial = try await store.analysisRun(key)
        guard trial.kind == .trial, trial.publication == nil, trial.status == .queued
        else { throw ProcessingError.failed }
        try await process(run: trial, resumeOnCancellation: { false })
    }

    /// One background pass: prune stale fingerprints and compute missing/outdated ones.
    /// Yields to recording and transcription; silently returns when the voice model is unavailable.
    /// Returns the set of meeting IDs for which at least one fingerprint was newly saved.
    @discardableResult
    public func syncVoiceFingerprints(excluding: Set<UUID> = [],
                                      modelVersion: String = VoiceMemory.modelVersion) async throws -> Set<UUID> {
        guard !active else { throw ProcessingError.busy }
        active = true
        defer { active = false }
        do {
            return try await syncPendingVoiceFingerprints(excluding: excluding, modelVersion: modelVersion,
                                                          embedProvider: makeVoiceEmbedder)
        } catch is VoiceModelError {
            return []
        }
    }

    @discardableResult
    private func syncPendingVoiceFingerprints(
        excluding: Set<UUID> = [],
        modelVersion: String = VoiceMemory.modelVersion,
        embedProvider: () async throws -> (@Sendable ([Int16]) throws -> [Float]?),
        yieldToRecording: Bool = true,
        reusingSource: (meeting: UUID, parts: [AudioPart], packed: PackedAudio?, source: MeetingStore.RemoteSampleSource)? = nil
    ) async throws -> Set<UUID> {
        try Task.checkCancellation()
        if yieldToRecording {
            guard !(try await store.hasActiveRecording()) else { return [] }
        }
        let pending = try await store.voiceFingerprintPlan(excluding: excluding, modelVersion: modelVersion)
        guard !pending.isEmpty else { return [] }
        try Task.checkCancellation()
        if yieldToRecording {
            guard !(try await store.hasActiveRecording()) else { return [] }
        }
        let embed = try await embedProvider()
        var currentSource: (meeting: UUID, source: MeetingStore.RemoteSampleSource)?
        var savedMeetings = Set<UUID>()
        for work in pending {
            try Task.checkCancellation()
            if yieldToRecording {
                guard !(try await store.hasActiveRecording()) else { return savedMeetings }
            }
            let source: MeetingStore.RemoteSampleSource
            if let reused = reusingSource,
               reused.meeting == work.meeting,
               reused.packed == work.packedAudio,
               reused.parts.count == work.parts.count,
               zip(reused.parts, work.parts).allSatisfy({ $0.file == $1.file && $0.sha256 == $1.sha256 && $0.sampleCount == $1.sampleCount }) {
                source = reused.source
            } else if let existing = currentSource, existing.meeting == work.meeting {
                source = existing.source
            } else {
                source = MeetingStore.RemoteSampleSource(parts: work.parts, packed: work.packedAudio,
                                                         onPackedVerify: onPackedVerify)
                currentSource = (work.meeting, source)
            }
            guard let computed = try Self.computeVoiceFingerprint(intervals: work.intervals, source: source,
                                                                  embed: embed) else { continue }
            try Task.checkCancellation()
            if try await store.saveVoiceFingerprint(work, modelVersion: modelVersion,
                                                    mixed: computed.mixed, vector: computed.vector,
                                                    yieldToRecording: yieldToRecording) {
                savedMeetings.insert(work.meeting)
                voiceFingerprintSavedSink.withLock { $0 }?(work.meeting)
            }
        }
        return savedMeetings
    }

    /// Computes voice-matched Meet person IDs before `.turns` commits.
    /// Syncs missing memory and rejection fingerprints first (even during another active recording);
    /// any non-cancellation error yields an empty map.
    private func computeVoiceNames(recording: StoredRecording, activity: [Activity]) async throws -> [Int: String] {
        var byVoice: [Int: [Span]] = [:]
        for item in activity {
            byVoice[item.group, default: []].append(item.span)
        }
        let eligible = byVoice.sorted(by: { $0.key < $1.key }).filter { !VoiceChunks.fingerprint($0.value).isEmpty }
        guard !eligible.isEmpty else { return [:] }
        let remoteParts = recording.tracks.first(where: { $0.channel == .remote })?.parts ?? []
        guard !remoteParts.isEmpty else { return [:] }
        let remotePacked = try await store.packedAudio(for: recording.id, channel: .remote)
        let source = MeetingStore.RemoteSampleSource(parts: remoteParts, packed: remotePacked,
                                                     onPackedVerify: onPackedVerify)
        var cachedEmbed: (@Sendable ([Int16]) throws -> [Float]?)?
        func loadEmbed() async throws -> (@Sendable ([Int16]) throws -> [Float]?) {
            if let cachedEmbed { return cachedEmbed }
            let embed = try await makeVoiceEmbedder()
            cachedEmbed = embed
            return embed
        }
        do {
            try await syncPendingVoiceFingerprints(
                embedProvider: loadEmbed,
                yieldToRecording: false,
                reusingSource: (recording.id, remoteParts, remotePacked, source)
            )
            try Task.checkCancellation()
            let memory = try await store.voiceMemory()
            guard !memory.isEmpty else { return [:] }
            let rejections = try await store.voiceRejections()
            let embed = try await loadEmbed()
            var names: [Int: String] = [:]
            for (voice, intervals) in eligible {
                try Task.checkCancellation()
                guard let computed = try Self.computeVoiceFingerprint(intervals: intervals, source: source,
                                                                      embed: embed),
                      !computed.mixed,
                      let person = VoiceMatching.match(computed.vector, memory: memory, rejections: rejections) else { continue }
                names[voice] = person
            }
            return names
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            return [:]
        }
    }

    private static func computeVoiceFingerprint(
        intervals: [Span],
        source: MeetingStore.RemoteSampleSource,
        embed: @Sendable ([Int16]) throws -> [Float]?
    ) throws -> (vector: [Float], mixed: Bool)? {
        var mixVectors: [[Float]] = []
        for span in VoiceChunks.mix(intervals) {
            try Task.checkCancellation()
            let read = source.samples(in: [span])
            if let vector = try embed(read.samples) { mixVectors.append(vector) }
        }
        var pieces: [[Float]] = []
        var heard = 0
        for spans in VoiceChunks.fingerprint(intervals) {
            try Task.checkCancellation()
            let read = source.samples(in: spans)
            heard += read.samples.count
            if let vector = try embed(read.samples) { pieces.append(vector) }
        }
        guard heard * 125 / 3 >= VoiceChunks.fingerprintPieceUS,
              let vector = VoiceMatching.mean(pieces) else { return nil }
        return (vector, VoiceMatching.isMixed(mixVectors))
    }

    private func process(run: AnalysisRun, resumeOnCancellation: @MainActor @Sendable () -> Bool) async throws {
        guard !active else { throw ProcessingError.busy }
        active = true
        defer { active = false }
        guard let first = run.step, run.status != .complete else { return }
        let activity = beginActivity()
        defer { activity.end() }
        let attempt = try await store.claim(run.key)
        let memory = ResidentMemory()
        let sampling = Task(priority: .utility) {
            while !Task.isCancelled {
                _ = memory.sample()
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        defer { sampling.cancel() }
        do {
            try await execute(run: run, first: first, attempt: attempt, memory: memory)
        } catch {
            // Read the cancellation state before detaching the catalog write.
            let interrupted = if error is CancellationError && Task.isCancelled {
                await resumeOnCancellation()
            } else { false }
            try await Task.detached { [store] in
                try await store.fail(run.key, attempt: attempt, appRSS: memory.sample(), interrupted: interrupted)
            }.value
            if error is CancellationError { throw CancellationError() }
            switch error as? RecognitionFailure {
            case .unavailable: throw ModelFailure.unavailable
            case .workerFailed, .invalidResponse: throw ModelFailure.worker
            default: throw ProcessingError.failed
            }
        }
    }

    private func execute(run: AnalysisRun, first: ProcessingStep, attempt: Int64, memory: ResidentMemory) async throws {
        let meeting = run.key.meetingID
        let recording = try await store.recording(meeting)
        let scratch = try await store.analysisScratch(run.key)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let workspace = try RecognitionWorkspace(in: scratch)
        var sources: [Channel: DerivedAudio] = [:]
        guard let mic = recording.tracks.first(where: { $0.channel == .mic }),
              let mac = recording.tracks.first(where: { $0.channel == .remote }) else { throw ProcessingError.failed }
        var transcribe: Transcribe? = makeTranscriber()
        var earlyMac: Result<MacPass, Error>?
        for step in ProcessingStep.allCases where step.rawValue >= first.rawValue {
            try Task.checkCancellation()
            if step == .macAudio && run.kind == .trial { continue } // Mac words came from the base.
            if step == .microphone { beginPhase?("rawMic") }
            else if step == .macAudio && earlyMac != nil { beginPhase?("commitMacAudio") }
            else { beginPhase?(String(describing: step)) }
            let sourceToRender: AudioTrack? = switch step {
            case .prepare: mic
            case .microphone where first == .microphone && !run.rawMicSaved: mic
            case .diarization where first == .diarization || run.kind == .trial: mac
            default: nil
            }
            if let track = sourceToRender {
                sources[track.channel] = try await DerivedAudio.write(track: track, meeting: meeting, store: store, workspace: workspace)
            }
            let result: StepOutput
            var workerPeak: Int64 = 0
            switch step {
            case .prepare:
                result = .prepared
            case .microphone:
                guard let transcribe else { throw ProcessingError.failed }
                let original: [TimedWord]
                if run.rawMicSaved {
                    original = try await store.rawMicrophone(run.key)
                } else {
                    if let file = sources[.mic] {
                        (original, workerPeak) = try await transcribe(mic, file)
                    } else { original = [] }
                    try Task.checkCancellation()
                    try await store.checkpointMicrophone(original, key: run.key, attempt: attempt, workerRSS: workerPeak)
                }
                var cleanedWords: CleanedMicrophone?
                var parts: [EchoPart] = []
                beginPhase?(run.kind == .afterStop && makeCleaner != nil ? "echoAndMacAudio" : "echo")
                async let cleaned = cleanedMicrophone(meeting: meeting, scratch: scratch)
                if run.kind == .afterStop && makeCleaner != nil {
                    // Keep speculative Mac work in this attempt. Publish it (or its
                    // error) only at the durable Mac step, after microphone commit.
                    do {
                        earlyMac = .success(try await recognizeMac(mac, meeting: meeting, workspace: workspace, transcribe: transcribe))
                    } catch {
                        try Task.checkCancellation()
                        earlyMac = .failure(error)
                    }
                }
                do {
                    let (source, quiet, measuredParts) = try await cleaned
                    parts = measuredParts
                    beginPhase?("cleanMic")
                    let copy: [TimedWord]
                    if let source {
                        let result = try await transcribe(mic, source)
                        copy = try EchoCleaner.dropSilentWords(result.0, in: source.url, startUS: source.timeline.extent.startUS)
                        workerPeak = max(workerPeak, result.1)
                    } else { copy = [] }
                    cleanedWords = CleanedMicrophone(words: quiet?.microphone(raw: original, copy: copy) ?? copy,
                                                     copy: copy, marker: EchoProcessing.marker(quietMic: quietMic))
                } catch let failure as CleanupFailed {
                    parts = failure.parts
                } catch { try Task.checkCancellation() }
                let turns = Transcript.attributedTurns(microphone: cleanedWords?.words ?? original, mac: [], activity: [])
                result = .microphone(cleaned: cleanedWords, parts: parts, turns: turns)
            case .macAudio:
                guard let transcribe else { throw ProcessingError.failed }
                let pass: MacPass
                if let earlyMac { pass = try earlyMac.get() }
                else { pass = try await recognizeMac(mac, meeting: meeting, workspace: workspace, transcribe: transcribe) }
                sources[.remote] = pass.source
                result = .macAudio(pass.words)
                workerPeak = pass.peak
                earlyMac = nil
            case .diarization:
                transcribe = nil // Release the Core ML recognition models before loading the speaker model.
                if let file = sources[.remote] { result = .activity(try await diarize(mac, file, run.mode)) }
                else { result = .activity([]) }
            case .turns:
                let (mic, mac, activity) = try await store.analysisInputs(run.key)
                let turns = Transcript.attributedTurns(microphone: mic, mac: mac, activity: activity)
                let voiceNames = voiceNamingEnabled
                    ? try await computeVoiceNames(recording: recording, activity: activity)
                    : [:]
                result = .turns(turns, voiceNames: voiceNames)
            }
            try Task.checkCancellation()
            try await store.save(result, key: run.key, attempt: attempt, appRSS: memory.sample(), workerRSS: workerPeak)
        }
    }

    private func recognizeMac(_ mac: AudioTrack, meeting: UUID, workspace: RecognitionWorkspace,
                              transcribe: Transcribe) async throws -> MacPass {
        guard let file = try await DerivedAudio.write(track: mac, meeting: meeting, store: store, workspace: workspace)
        else { return (nil, [], 0) }
        let (words, peak) = try await transcribe(mac, file)
        return (file, words, peak)
    }

    private func cleanedMicrophone(meeting: UUID, scratch: URL) async throws -> (DerivedAudio?, QuietMac?, [EchoPart]) {
        guard let makeCleaner else { throw ProcessingError.failed }
        let cleaner = try makeCleaner()
        let workspace = try RecognitionWorkspace(in: scratch)
        let audio = try await EchoAudio.prepare(meeting: meeting, store: store, in: workspace.directory)
        guard let interval = Span(0, audio.micEndUS) else { return (nil, nil, []) }
        let parts = try EchoAlignment.measure(audio)
        do {
            let file = try await cleaner.write(audio, interval: interval, parts: parts, in: workspace.directory)
            return (DerivedAudio(url: file, timeline: DerivedTimeline(extent: interval), workspace: workspace),
                    quietMic ? try QuietMac(track: audio.remote) : nil, parts)
        } catch {
            try Task.checkCancellation()
            throw CleanupFailed(parts: parts)
        }
    }
}
