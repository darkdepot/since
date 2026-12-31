import Foundation
import WhisprMeetings

/// One scheduler per open catalog. Model work runs on ProcessingQueue.
@MainActor
public final class ProcessingScheduler {
    public enum Event: Sendable {
        case runs([AnalysisRun])
        case catalogUnavailable(Bool)
        case modelFailure(runID: UUID, failure: ModelFailure?)
    }

    private let queue: ProcessingQueue
    private let readRuns: @MainActor (MeetingStore) async throws -> [AnalysisRun]
    private let voiceMemoryEnabled: Bool
    private var wake: AsyncStream<Void>.Continuation?
    private var retryID: UUID?
    private var active: (meeting: UUID, task: Task<Void, Error>)?
    private var voiceMemoryTask: Task<Set<UUID>, Never>?
    private var recordingActive = false
    private var excluded: Set<UUID> = []
    private var deletionsInProgress: Set<UUID> = []
    public var onProcessingActiveChanged: (@MainActor (Bool) -> Void)?
    public var onVoiceFingerprintsSaved: (@MainActor (Set<UUID>) -> Void)? {
        didSet {
            if onVoiceFingerprintsSaved != nil {
                queue.setOnVoiceFingerprintSaved { [weak self] meetingID in
                    Task { @MainActor [weak self] in
                        self?.onVoiceFingerprintsSaved?([meetingID])
                    }
                }
            } else {
                queue.setOnVoiceFingerprintSaved(nil)
            }
        }
    }
    public var isProcessing: Bool { active != nil }

    public convenience init(queue: ProcessingQueue, excluding meetings: Set<UUID> = [],
                            voiceMemoryEnabled: Bool = false) {
        self.init(queue: queue, voiceMemoryEnabled: voiceMemoryEnabled, readRuns: { try await $0.processingRuns() })
        excluded = meetings
    }

    package init(queue: ProcessingQueue, voiceMemoryEnabled: Bool = false,
                 readRuns: @escaping @MainActor (MeetingStore) async throws -> [AnalysisRun]) {
        self.queue = queue
        self.voiceMemoryEnabled = voiceMemoryEnabled
        self.readRuns = readRuns
    }

    public func retry(_ run: AnalysisRun) {
        guard run.status == .failed, !excluded.contains(run.key.meetingID) else { return }
        retryID = run.id
        voiceMemoryTask?.cancel()
        wake?.yield(())
    }

    public func setRecordingActive(_ active: Bool) async {
        recordingActive = active
        if active {
            await cancelVoiceMemory()
        } else {
            wake?.yield(())
        }
    }

    public func refreshVoiceMemory() {
        guard voiceMemoryEnabled else { return }
        wake?.yield(())
    }

    public func exclude(meeting: UUID) async {
        excluded.insert(meeting)
        await cancelVoiceMemory()
        if let active, active.meeting == meeting {
            active.task.cancel()
            _ = await active.task.result
        }
    }

    public func include(meeting: UUID) {
        guard !deletionsInProgress.contains(meeting) else { return }
        excluded.remove(meeting)
        wake?.yield(())
    }

    public func delete(meeting: UUID) async throws {
        try await delete(meeting: meeting) { store, id in try await store.deleteMeeting(id) }
    }

    /// Exclude before suspending, even if selection is reading the catalog.
    /// A storage failure can be retried without letting analysis reacquire the meeting.
    public func delete(meeting: UUID, using remove: @Sendable (MeetingStore, UUID) async throws -> Void) async throws {
        guard deletionsInProgress.insert(meeting).inserted else { throw ProcessingError.busy }
        defer { deletionsInProgress.remove(meeting) }
        await exclude(meeting: meeting)
        do {
            try await remove(queue.store, meeting)
        } catch MeetingAudioError.recordingInProgress {
            // Stop can enqueue the recording while the refusal is returning.
            excluded.remove(meeting)
            wake?.yield(())
            throw MeetingAudioError.recordingInProgress
        }
    }

    /// Observe until cancelled. Only ordered observations are published to clients.
    public func run(_ update: @escaping @MainActor (Event) -> Void = { _ in }) async throws {
        guard wake == nil else { throw ProcessingError.busy }
        // A change during selection or processing must survive a stale read.
        let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        wake = signal
        defer { wake = nil }
        async let observation: Void = observe(signal, update: update)
        let voiceObserver: Task<Void, Never>? = voiceMemoryEnabled ? Task { [store = queue.store] in
            try? await store.observeVoiceMemoryInputs { signal.yield(()) }
        } : nil
        defer { voiceObserver?.cancel() }
        for await _ in changes {
            do {
                let runs = try await readRuns(queue.store)
                try Task.checkCancellation()
                update(.catalogUnavailable(false))
                if let next = nextRun(in: runs) {
                    await cancelVoiceMemory()
                    try await process(next, update: update)
                    signal.yield(())
                    continue
                }
                if voiceMemoryEnabled && !recordingActive {
                    await syncVoiceMemory()
                }
            } catch {
                try Task.checkCancellation()
                update(.catalogUnavailable(true))
                try await Task.sleep(for: .seconds(1))
                signal.yield(())
            }
        }
        try Task.checkCancellation()
        try await observation
    }

    private func observe(_ signal: AsyncStream<Void>.Continuation,
                         update: @escaping @MainActor (Event) -> Void) async throws {
        defer { signal.finish() }
        // Recovery finalizes recordings into queued runs before this first observation.
        // Leave takeRecoveredRecordings() available for the recording notification.
        try await queue.store.observeProcessing { [weak self] runs in
            await update(.runs(runs))
            await MainActor.run {
                if let self, self.nextRun(in: runs) != nil { self.voiceMemoryTask?.cancel() }
            }
            signal.yield(())
        }
    }

    private func cancelVoiceMemory() async {
        guard let task = voiceMemoryTask else { return }
        task.cancel()
        _ = await task.value
    }

    private func syncVoiceMemory() async {
        let excludedSnapshot = excluded
        let task = Task(priority: .utility) { [queue] () -> Set<UUID> in
            do {
                return try await queue.syncVoiceFingerprints(excluding: excludedSnapshot)
            } catch {
                // Missing voice model, busy queue, or cancellation never surfaces as a transcription error.
                return []
            }
        }
        voiceMemoryTask = task
        defer { if voiceMemoryTask == task { voiceMemoryTask = nil } }
        _ = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func nextRun(in runs: [AnalysisRun]) -> AnalysisRun? {
        // The catalog lists visible runs newest first, by creation order.
        let candidates = runs.reversed().filter { !excluded.contains($0.key.meetingID) && $0.kind == .afterStop }
        return candidates.first { $0.id == retryID && $0.status == .failed }
            ?? candidates.first { $0.canResumeAfterInterruption }
            ?? candidates.first { $0.status == .queued }
    }

    private func process(_ run: AnalysisRun, update: @MainActor (Event) -> Void) async throws {
        let meeting = run.key.meetingID
        let task = Task(priority: .utility) {
            try await queue.processWithModelDiagnostics(meeting: meeting) {
                // Deletion excludes the meeting before cancelling this task.
                !self.excluded.contains(meeting)
            }
        }
        active = (meeting, task)
        onProcessingActiveChanged?(true)
        defer {
            active = nil
            onProcessingActiveChanged?(false)
        }
        update(.modelFailure(runID: run.id, failure: nil))
        do {
            // Deletion and the observer both cancel this task. Join it through catalog cleanup.
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch let failure as ModelFailure { update(.modelFailure(runID: run.id, failure: failure)) }
        catch ProcessingError.failed { /* Wait for an explicit retry. */ }
        catch is CancellationError where excluded.contains(meeting) || Task.isCancelled { /* Attempt ended. */ }
        if retryID == run.id { retryID = nil }
        try Task.checkCancellation()
    }
}
