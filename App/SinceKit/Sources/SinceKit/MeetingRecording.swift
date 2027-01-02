import Foundation
import GRDB
import Observation
import OSLog
import SinceAnalysis
import SinceCapture
import SinceCore
import SinceMeetings

struct RecordingMeter: Equatable, Sendable {
    var elapsedUS: Int64 = 0
    var paused = false
    var level = 0.0
    var warning: String?
}

protocol MeetingCapture: Sendable {
    func meter() async -> RecordingMeter
    func pause() async throws
    func resume() async throws
    func stop() async throws -> StoredRecording
}

extension CallRecording: MeetingCapture {
    func meter() async -> RecordingMeter {
        let reading = await snapshot()
        let warning: String?
        if reading.stops.count == 2 { warning = "Both inputs stopped" }
        else if reading.microphoneLost || reading.stops[.mic] != nil { warning = "Microphone unavailable" }
        else if reading.macStatus == .denied || reading.stops[.remote] != nil { warning = "Mac audio unavailable" }
        else if case .noData = reading.macStatus { warning = "No Mac audio received" }
        else if reading.lowSpace { warning = "Low disk space" }
        else { warning = nil }
        return RecordingMeter(elapsedUS: reading.elapsedUS, paused: reading.paused,
                              level: max(reading.micLevel, reading.macLevel), warning: warning)
    }
}

/// Owned by the app session, so changing pages or closing the window cannot
/// end a capture or interrupt a queued meeting.
@MainActor @Observable final class MeetingRecording {
    let settings: RecordingSettings
    let database: AppDatabase
    let receivedMeetingEditsEnabled: Bool
    let itemSyncEnabled: Bool
    private let request: () async -> RecordingDevices
    private let capture: (UInt32, MeetingStore, UUID) async throws -> any MeetingCapture
    private let now: () -> SuspendingClock.Instant
    private let microphoneUpdates: (() async -> AsyncStream<MicrophoneSample>)?
    @ObservationIgnored private var microphoneTask: Task<Void, Never>?
    @ObservationIgnored private var hintTask: Task<Void, Never>?
    @ObservationIgnored private var hintTracker = CallHintTracker()
    private(set) var callHints: [CallHint] = []
    var manualApplication: MicrophoneApplication? { activeID == nil ? hintTracker.manualApplication : nil }
    @ObservationIgnored private var detector: CallEndDetector?
    private(set) var question: CallEndDetector.Question?
    private(set) var secondsRemaining = 0
    @ObservationIgnored private var seenStopRestarts = 0

    struct StoppedCall {
        let id: UUID
        let original: UUID
        let meeting: CalendarMeeting?
        let title: String
        let application: MicrophoneApplication?
    }
    private(set) var stoppedCall: StoppedCall?
    private(set) var store: MeetingStore?
    private(set) var libraryUnavailable = false
    /// Interrupted recordings the library couldn't read on this open. Reopening retries them.
    private(set) var skippedRecordings = Set<UUID>()
    private(set) var scheduler: ProcessingScheduler?
    private(set) var activeID: UUID?
    private(set) var activeMeeting: CalendarMeeting?
    var activeMeetingID: UUID? { activeMeeting?.id }
    private(set) var initialTitle: String?
    @ObservationIgnored var onMeetingStarted: ((CalendarMeeting) -> Void)?
    @ObservationIgnored var calendarContext: (@MainActor (Date) async -> AppDatabase.SplitCalendarContext)?
    @ObservationIgnored var isSyncEnabled: () -> Bool = { false }
    @ObservationIgnored var syncAccountHash: () -> String? = { nil }
    @ObservationIgnored var onRecordingReady: ((UUID) -> Void)?
    @ObservationIgnored var onRecordingActiveChanged: (@Sendable (Bool) async -> Void)?
    @ObservationIgnored var onProcessingActiveChanged: (@Sendable (Bool) async -> Void)?
    @ObservationIgnored var ensureAudioAvailable: (@Sendable (UUID, Channel) async throws -> Void)?
    private var activeContinuation: RecordingContinuation?
    var activeNoteID: UUID? { (activeContinuation?.original ?? activeID).map(RecordingNote.id) }

    /// Why this card cannot be trimmed or split now: it or its continuation is being recorded,
    /// or a stopped continuation is still being joined into it.
    func continuationReason(card: UUID, recording: UUID?) -> String? {
        if activeNoteID == card || (activeID != nil && activeID == recording) { return TrimRules.recordingReason }
        if let recording, joiningRecordings.contains(recording) { return Self.processingReason }
        return nil
    }
    @ObservationIgnored private var pendingJoins = [UUID: [RecordingContinuation]]() {
        didSet {
            let originals = Set(pendingJoins.keys)
            if originals != joiningRecordings { joiningRecordings = originals }
        }
    }
    /// Originals whose stopped continuation is not yet joined into them (no trim or split meanwhile).
    private(set) var joiningRecordings = Set<UUID>()
    @ObservationIgnored private var joining = Set<UUID>()
    @ObservationIgnored private var continuationIDs = Set<UUID>()
    private(set) var busy = false
    private(set) var isStopping = false
    @ObservationIgnored private var busyWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var busyCompletions: [() -> Void] = []
    @ObservationIgnored private var stopCompletions: [(RecordingOutcome?) -> Void] = []
    @ObservationIgnored var onStopStateChanged: (() -> Void)?
    // Only source changes need to resize the floating panel, not every level sample.
    private(set) var sourceWarning: String?
    private(set) var progress = RecordingMeter() {
        didSet {
            if progress.warning != oldValue.warning { sourceWarning = progress.warning }
        }
    }
    private var session: (any MeetingCapture)?
    @ObservationIgnored private var polling: Task<Void, Never>?
    var startFailed = false
    var problem: String? {
        didSet { if problem == nil { startFailed = false } }
    }
    private(set) var resetting = false
    private var idle: Bool { !busy && activeID == nil && !resetting }
    /// True while audio capture is starting, active, paused, or finishing its save.
    var isProtectedFromTermination: Bool { activeID != nil || isStopping || busy }
    var canStart: Bool { idle && store != nil && scheduler != nil }
    var canRequestRecording: Bool { canStart || (idle && libraryUnavailable) }

    init(database: AppDatabase, settings: RecordingSettings,
         receivedMeetingEditsEnabled: Bool = ItemSync.enabled,
         itemSyncEnabled: Bool = ItemSync.enabled,
         now: @escaping () -> SuspendingClock.Instant = { .now },
         microphoneUpdates: (() async -> AsyncStream<MicrophoneSample>)? = nil,
         request: @escaping () async -> RecordingDevices = {
             await RecordingInputs.requestAccess()
             return await RecordingDevices.read()
         },
         capture: @escaping (UInt32, MeetingStore, UUID) async throws -> any MeetingCapture = { mic, store, id in
             try await CallRecording.start(microphoneID: mic, store: store, meetingID: id)
         }) {
        self.database = database
        self.settings = settings
        self.receivedMeetingEditsEnabled = receivedMeetingEditsEnabled
        self.itemSyncEnabled = itemSyncEnabled
        seenStopRestarts = settings.preferences.stopRestarts
        self.now = now
        self.microphoneUpdates = microphoneUpdates
        self.request = request
        self.capture = capture
        database.notesModel.recordings = self
    }

    deinit {
        hintTask?.cancel()
        microphoneTask?.cancel()
        polling?.cancel()
    }

    // The session owns this subscription even with no window. Each capture
    // still subscribes afresh so idle samples never confirm a call during recording.
    func observeCallHints() {
        guard hintTask == nil, let microphoneUpdates else { return }
        hintTask = Task { [weak self] in
            for await sample in await microphoneUpdates() {
                guard !Task.isCancelled, let self else { return }
                self.readCallHints(sample)
            }
        }
    }

    func readCallHints(_ sample: MicrophoneSample) {
        hintTracker.read(sample, at: now(), recording: activeID != nil)
        if callHints != hintTracker.hints { callHints = hintTracker.hints }
    }

    /// The cross on a call plate lasts until the app releases the microphone.
    func dismissCallHint(_ hint: CallHint) {
        mute(hint.application)
    }

    private func mute(_ app: MicrophoneApplication?) {
        guard let app else { return }
        hintTracker.mute(app)
        if callHints != hintTracker.hints { callHints = hintTracker.hints }
    }

    func start(_ meeting: CalendarMeeting) async -> UUID? {
        await start(at: Date(), callApp: nil) { meeting }
    }

    func start(at date: Date, callApp: String?, application: MicrophoneApplication? = nil, continuing original: UUID? = nil,
               resolveMeeting: () async -> CalendarMeeting?) async -> UUID? {
        guard canStart, let store, let scheduler else { return nil }
        busy = true
        defer {
            busy = false
            startFailed = activeID == nil
            resumeBusyWaiters()
            if activeID == nil { onStopStateChanged?() }
        }
        problem = nil
        let id = UUID()
        let meeting = await resolveMeeting()
        do {
            let devices = await request()
            settings.refreshDevices(devices)
            guard devices.microphoneAccess == .allowed else { throw RecordingPreferences.Failure.microphoneDenied }
            guard devices.macAccess == 0 else { throw RecordingPreferences.Failure.macAudioDenied }
            await settings.models.check()
            guard settings.models.state == .ready else {
                problem = "Speech models are not ready"
                return nil
            }
            await scheduler.setRecordingActive(true)
            await onRecordingActiveChanged?(true)
            session = try await settings.preferences.start(using: devices) { mic in
                let link = try await continuation(id, for: meeting, explicit: original, at: date, store: store)
                if link != nil {
                    await scheduler.exclude(meeting: id)
                    continuationIDs.insert(id)
                }
                let syncEligible = link == nil && isSyncEnabled()
                let accountHash = syncEligible ? syncAccountHash() : nil
                do {
                    try await database.beginRecording(id, for: meeting, at: date, callApp: application?.name ?? callApp,
                                                      continuation: link, syncEligible: syncEligible,
                                                      syncAccountHash: accountHash)
                } catch {
                    if link != nil { releaseUnstarted(id, scheduler: scheduler) }
                    throw error
                }
                do {
                    let session = try await capture(mic, store, id)
                    activeContinuation = link
                    return session
                } catch {
                    if let link {
                        await finishOrRetry(link, store: store, scheduler: scheduler)
                    } else {
                        // Ordinary calls retain their intent until launch if audio may exist.
                        switch error {
                        case is RecordingLock.Failure, RecordingFailure.microphoneDenied:
                            try await database.cancelRecordingIntent(id)
                        default: break
                        }
                    }
                    throw error
                }
            }
        } catch {
            await scheduler.setRecordingActive(false)
            await onRecordingActiveChanged?(false)
            switch error {
            case RecordingPreferences.Failure.microphoneDenied, RecordingFailure.microphoneDenied:
                problem = "Allow microphone access"
            case RecordingPreferences.Failure.macAudioDenied: problem = "Allow Mac audio access"
            case RecordingPreferences.Failure.microphoneUnavailable: problem = "Selected microphone unavailable"
            case RecordingLock.Failure.busy: problem = "Another recording is already in progress"
            default: problem = "Couldn’t start recording"
            }
            return nil
        }

        let previous = original != nil && original == stoppedCall?.original ? stoppedCall : nil
        activeMeeting = meeting ?? previous?.meeting
        initialTitle = meeting?.title ?? previous?.title ?? RecordingNote.callTitle(application?.name ?? callApp)
        stoppedCall = nil
        activeID = id
        hintTracker.recordingStarted()
        callHints = []
        if let meeting { onMeetingStarted?(meeting) }
        progress = RecordingMeter()
        detector = CallEndDetector(start: now(), application: application)
        if let microphoneUpdates {
            microphoneTask = Task { [weak self] in
                for await sample in await microphoneUpdates() {
                    guard !Task.isCancelled, let self, self.activeID == id else { return }
                    let instant = self.now()
                    self.detector?.read(sample, at: instant)
                    self.updateQuestion(at: instant)
                }
            }
        }
        polling = Task { [weak self] in
            while !Task.isCancelled, let session = self?.session {
                let value = await session.meter()
                guard !Task.isCancelled, self?.activeID == id else { return }
                self?.applyMeter(value)
                try? await Task.sleep(for: .milliseconds(125))
            }
        }
        if activeContinuation != nil { return id }
        do { try await database.attachRecording(id) }
        catch {
            // Keep controls available. Stop and launch reconciliation retry the binding.
            problem = "Recording started, but the meeting couldn’t be linked"
            return nil
        }
        return id
    }

    private func continuation(_ id: UUID, for meeting: CalendarMeeting?, explicit: UUID?, at date: Date,
                              store: MeetingStore) async throws -> RecordingContinuation? {
        let original: UUID
        guard explicit != nil || meeting != nil else { return nil }
        let received = try await database.receivedSyncRecordingIDs()
        let closed = try await store.closedMeetingIDs(excludingSynthetic: true)
        var available = Set<UUID>()
        for candidate in closed where !received.contains(candidate) {
            if try await store.hasLocalMeetingFolder(candidate) {
                available.insert(candidate)
            }
        }
        if let explicit {
            guard available.contains(explicit) else { throw MeetingAudioError.missingMeeting }
            original = explicit
        } else if let meeting, let latest = try await database.latestRecording(in: meeting.id, available: available.subtracting(deleting)) {
            original = latest
        } else { return nil }
        if deleting.contains(original) {
            if explicit != nil { throw MeetingAudioError.missingMeeting }
            return nil
        }
        let first = try await store.recording(original)
        guard first.outcome != .recording else { throw MeetingAudioError.recordingInProgress }
        let stop = try await store.lastRecordingStop(for: original) ?? date
        let gap = max(0, date.timeIntervalSince(stop))
        return RecordingContinuation(id: id, original: original, offsetUS: first.durationUS,
                                     gapUS: Int64((gap * 1_000_000).rounded()))
    }

    private func releaseUnstarted(_ id: UUID, scheduler: ProcessingScheduler) {
        continuationIDs.remove(id)
        scheduler.include(meeting: id)
    }

    private func finishOrRetry(_ link: RecordingContinuation, store: MeetingStore, scheduler: ProcessingScheduler) async {
        // Empty attempts do not depend on an older, possibly stalled join.
        // If cleanup itself fails, the durable queue below retries it.
        if pendingJoins[link.original] != nil,
           (try? await hasContinuationAudio(link.id, store: store, scheduler: scheduler)) == false { return }
        pendingJoins[link.original, default: []].append(link)
        do { try await drainContinuations(link.original, store: store, scheduler: scheduler) }
        catch {
            problem = "Couldn’t finish joining the recording. Retrying…"
        }
        failedUpdates.remove(link.original)
        scheduleUpdate([link.original])
    }

    // Stop and reconciliation can overlap while the library is doing I/O.
    // Only the current drain can advance the list, in capture order.
    private func drainContinuations(_ id: UUID, store: MeetingStore, scheduler: ProcessingScheduler) async throws {
        guard joining.insert(id).inserted else { return }
        defer { joining.remove(id) }
        while let link = pendingJoins[id]?.first {
            try await finishContinuation(link, store: store, scheduler: scheduler)
            pendingJoins[id]?.removeFirst()
        }
        pendingJoins[id] = nil
        scheduler.include(meeting: id)
    }

    private func hasContinuationAudio(_ id: UUID, store: MeetingStore, scheduler: ProcessingScheduler) async throws -> Bool {
        if try await store.recoverContinuation(id) { return true }
        try await database.cancelRecordingIntent(id)
        releaseUnstarted(id, scheduler: scheduler)
        return false
    }

    private func finishContinuation(_ link: RecordingContinuation, store: MeetingStore,
                                    scheduler: ProcessingScheduler) async throws {
        if try await store.hasJoined(link.id, to: link.original) {
            // The engine committed before Since could acknowledge the link.
            try await scheduler.delete(meeting: link.id)
        } else {
            guard try await hasContinuationAudio(link.id, store: store, scheduler: scheduler) else { return }
            await scheduler.exclude(meeting: link.original)
            let offset = try await store.recording(link.original).durationUS
            if offset != link.offsetUS {
                guard let stop = try await store.lastRecordingStop(for: link.original) else {
                    throw MeetingAudioError.unavailable
                }
                try await database.repositionContinuation(link, at: offset, after: stop)
            }
            try await store.appendRecording(link.id, to: link.original, at: offset)
        }
        try await database.completeContinuation(link)
    }

    private static let logger = Logger(subsystem: "SinceKit", category: "Recording")

    private func applyMeter(_ value: RecordingMeter) {
        progress = value
        let instant = now()
        detector?.meter(value, at: instant)
        updateQuestion(at: instant)
    }

    private func updateQuestion(at instant: SuspendingClock.Instant) {
        let preferences = settings.preferences
        let automatic = preferences.stopAutomatically
        if preferences.stopRestarts != seenStopRestarts {
            seenStopRestarts = preferences.stopRestarts
            if automatic, let open = question, open.id == detector?.question?.id {
                detector?.renewQuestion(at: instant)
                question = detector?.question
            }
        }
        if question != detector?.question {
            question = detector?.question
            switch question?.reason {
            case .silence:
                Self.logger.notice("Call ended: silence")
            case .microphone(let app, let released):
                Self.logger.notice("Call ended: microphone app=\(app.bundleID, privacy: .public) released=\(released.ISO8601Format(), privacy: .public)")
            case nil: secondsRemaining = 0
            }
        }
        guard let question else { return }
        // Without automatic stop the question waits for an answer, the call or speech.
        guard automatic else {
            if secondsRemaining != 0 { secondsRemaining = 0 }
            return
        }
        let remaining = question.remaining(at: instant)
        if secondsRemaining != remaining { secondsRemaining = remaining }
        if remaining == 0 && !busy {
            Task { await stop(answering: question.id) }
        }
    }

    func keepRecording(_ questionID: UUID) {
        guard !busy, question?.id == questionID else { return }
        detector?.keep(at: now())
        question = nil
        secondsRemaining = 0
    }

    func togglePause() async {
        guard let session, !busy else { return }
        busy = true
        defer {
            busy = false
            resumeBusyWaiters()
        }
        do {
            if progress.paused { try await session.resume() } else { try await session.pause() }
            applyMeter(await session.meter())
        } catch { problem = "Couldn’t change the recording pause" }
    }

    static let stopFailure = "Couldn’t finish saving the recording. Try Stop again."

    private func resumeBusyWaiters() {
        let waiters = busyWaiters
        busyWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        let completions = busyCompletions
        busyCompletions.removeAll()
        for completion in completions { completion() }
    }

    /// Registers a callback synchronously for the in-flight busy transition (such as recording start).
    func onCurrentBusyFinished(_ completion: @escaping () -> Void) -> Bool {
        guard busy else { return false }
        busyCompletions.append(completion)
        return true
    }

    /// Registers a callback synchronously for the in-flight stop, avoiding any Task-scheduling race.
    func onCurrentStopFinished(_ completion: @escaping (RecordingOutcome?) -> Void) -> Bool {
        guard isStopping else { return false }
        stopCompletions.append(completion)
        return true
    }

    /// Uses the same `stop()` path as the Stop button: joins an in-flight stop, or waits for a
    /// brief pause/start transition before calling `stop()`.
    func stopForQuit() async -> RecordingOutcome? {
        if isStopping {
            return await withCheckedContinuation { continuation in
                if !onCurrentStopFinished({ continuation.resume(returning: $0) }) {
                    continuation.resume(returning: activeID == nil ? .saved : nil)
                }
            }
        }
        while busy && !isStopping && activeID != nil {
            await withCheckedContinuation { busyWaiters.append($0) }
        }
        if isStopping {
            return await withCheckedContinuation { continuation in
                if !onCurrentStopFinished({ continuation.resume(returning: $0) }) {
                    continuation.resume(returning: activeID == nil ? .saved : nil)
                }
            }
        }
        guard activeID != nil else { return .saved }
        return await stop()
    }

    @discardableResult func stop(answering questionID: UUID? = nil) async -> RecordingOutcome? {
        guard let session, let id = activeID, !busy,
              questionID == nil || questionID == question?.id else { return nil }
        busy = true
        isStopping = true
        var outcome: RecordingOutcome?
        defer {
            busy = false
            isStopping = false
            let completions = stopCompletions
            stopCompletions.removeAll()
            resumeBusyWaiters()
            for completion in completions { completion(outcome) }
            onStopStateChanged?()
        }
        let stopped = StoppedCall(id: id, original: activeContinuation?.original ?? id, meeting: activeMeeting,
                                  title: initialTitle ?? "Call", application: detector?.application)
        do {
            let saved = try await session.stop()
            microphoneTask?.cancel()
            microphoneTask = nil
            detector = nil
            question = nil
            secondsRemaining = 0
            polling?.cancel()
            self.session = nil
            activeID = nil
            activeMeeting = nil
            initialTitle = nil
            progress = RecordingMeter()
            await scheduler?.setRecordingActive(false)
            await onRecordingActiveChanged?(false)
            // Continue stays on this note until the next start. Its app is
            // offered again only after it releases the microphone.
            stoppedCall = stopped
            mute(stopped.application)
            if questionID != nil { Self.logger.notice("Recording stopped after Call ended") }
            if problem == Self.stopFailure { problem = nil }
            if saved.outcome == .partial { problem = "Only part of the recording was saved" }
            if let link = activeContinuation, let scheduler, let store {
                activeContinuation = nil
                await finishOrRetry(link, store: store, scheduler: scheduler)
            } else {
                scheduleUpdate([saved.id])
            }
            outcome = saved.outcome
            return saved.outcome
        } catch {
            // Keep both inputs subscribed. An expired question must not retry on every meter tick.
            if question != nil {
                let instant = now()
                detector?.restart(at: instant)
                updateQuestion(at: instant)
            }
            problem = Self.stopFailure
            return nil
        }
    }

    func retry(_ id: UUID) async {
        guard let store, let scheduler else { return }
        if failedUpdates.remove(id) != nil {
            scheduleUpdate([id])
            return
        }
        do { scheduler.retry(try await store.analysisRun(for: id)) }
        catch { problem = "Couldn’t reopen this recording" }
    }

    private(set) var failedUpdates = Set<UUID>()

    // A failed insert may leave no card from which to retry.
    func retryFailedUpdates() {
        forgetFailed = false
        scheduleUpdate(Array(failedUpdates))
        failedUpdates.removeAll()
    }

    private var modelFailures = [UUID: ModelFailure]()
    private var failedRuns = [UUID: AnalysisRun]()
    func reason(for id: UUID) -> String {
        if failedUpdates.contains(id) { return "Couldn’t save the transcript in Since" }
        guard let run = failedRuns[id] else { return "Processing was interrupted" }
        switch modelFailures[run.id] {
        case .unavailable: return "Speech models are not ready"
        case .worker: return "The speech recognizer stopped"
        case nil:
            switch run.step {
            case .prepare: return "Couldn’t prepare the recording"
            case .microphone: return "Couldn’t process microphone audio"
            case .macAudio: return "Couldn’t process Mac audio"
            case .diarization: return "Couldn’t identify speakers"
            case .turns, nil: return "Couldn’t finish the transcript"
            }
        }
    }

    @ObservationIgnored private var pending = Set<UUID>()
    @ObservationIgnored private var signal: AsyncStream<Void>.Continuation?

    private func scheduleUpdate(_ ids: [UUID]) {
        pending.formUnion(ids)
        signal?.yield(())
    }

    func run(store supplied: MeetingStore? = nil, queue: ProcessingQueue? = nil,
             onReady: () -> Void = {}) async {
        if libraryUnavailable { problem = nil }
        var ownedStore: MeetingStore?
        libraryUnavailable = false
        let root = settings.directory.deletingLastPathComponent()
        do {
            let links = try await database.recordingContinuations()
            continuationIDs = Set(links.map(\.id))
            pendingJoins.removeAll()
            let opened: MeetingStore
            if let supplied { opened = supplied }
            else {
                opened = try await settings.openLibrary(continuations: continuationIDs)
                ownedStore = opened
            }
            try await recoverRecordingEdit(in: opened)
            try await database.migratePromiseQuoteSources(using: opened)
            schedulePieceExpiry(in: opened)
            defer { pieceExpiry?.cancel(); pieceExpiry = nil }
            let ids = try await opened.closedMeetingIDs(excludingSynthetic: true)
            let excluded = Set(try await opened.closedMeetingIDs()).subtracting(ids)
            skippedRecordings = opened.skippedRecordings
            let processor = ProcessingScheduler(queue: queue ?? ProcessingQueue(store: opened, kit: ModelKit(root: root),
                                                                                voiceNamingEnabled: settings.voiceNamingEnabled),
                                                excluding: excluded.union(continuationIDs),
                                                voiceMemoryEnabled: settings.voiceNamingEnabled)
            processor.onVoiceFingerprintsSaved = { [weak self] meetings in
                guard let self else { return }
                let includeReceived = self.receivedMeetingEditsEnabled
                let db = self.database
                Task {
                    for recordingID in meetings {
                        _ = try? await db.markSyncMeetingDirty(
                            RecordingNote.id(recordingID),
                            includeReceived: includeReceived
                        )
                    }
                }
            }
            // A skipped recording keeps its intent and continuation link for the next open.
            var keep = Set(ids).union(skippedRecordings)
            for link in links where !skippedRecordings.contains(link.id) {
                if !keep.contains(link.id) {
                    if try await opened.hasJoined(link.id, to: link.original) {
                        keep.insert(link.id)
                    } else {
                        releaseUnstarted(link.id, scheduler: processor)
                        continue
                    }
                }
                await processor.exclude(meeting: link.original)
                pendingJoins[link.original, default: []].append(link)
            }
            try await database.discardUnstartedIntents(keeping: keep)
            // Drain Since's committed deletions before either reconciliation or processing.
            // Completed deletions retain their tombstones, but have no work left in the store.
            let pendingDeletes = try await opened.pendingMeetingDeletions()
            let deleted = try await database.deletedRecordingIDs()
            let deletion = await finishDeletions(deleted.intersection(ids + pendingDeletes), using: processor, store: opened)
            if !deletion.complete {
                problem = Self.cleanupWarning
            }
            let (events, sink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            signal = sink
            let people = database.observeRecordingPeople(onError: { [weak self] _ in
                self?.problem = "Couldn’t read speaker names. Reopen Since."
            }, onChange: { [weak self] in self?.peopleChanged($0) })
            defer { people.cancel() }
            store = opened
            scheduler = processor
            processor.onProcessingActiveChanged = { [weak self] active in
                guard let handler = self?.onProcessingActiveChanged else { return }
                Task { await handler(active) }
            }
            settings.models.onVoiceModelReady = { [weak processor] in
                processor?.refreshVoiceMemory()
            }
            let voiceModelCheck: Task<Void, Never>? = settings.voiceNamingEnabled ? Task { [models = settings.models] in
                await models.ensureVoiceModelInBackground()
            } : nil
            failedUpdates.removeAll()
            scheduleUpdate(ids.filter { !deleted.contains($0) })
            onReady()
            let worker = Task {
                var previous = [UUID: AnalysisRun]()
                defer { sink.finish() }
                try await processor.run { event in
                    switch event {
                    case .runs(let runs):
                        // A completion can disappear between two observations.
                        // Read it once more, but don't reload unchanged transcripts.
                        let current = Dictionary(uniqueKeysWithValues: runs.map { ($0.key.meetingID, $0) })
                        let changed = Set(current.keys).union(previous.keys).filter { id in
                            current[id]?.id != previous[id]?.id || current[id]?.status != previous[id]?.status
                        }
                        previous = current
                        if !changed.isEmpty { self.scheduleUpdate(Array(changed)) }
                    case .modelFailure(let run, let failure): self.modelFailures[run] = failure
                    case .catalogUnavailable(true): self.problem = "Recording library unavailable"
                    case .catalogUnavailable(false): break
                    }
                }
            }
            defer {
                voiceModelCheck?.cancel()
                settings.models.onVoiceModelReady = nil
                processor.onProcessingActiveChanged = nil
                if let handler = onProcessingActiveChanged {
                    Task { await handler(false) }
                }
                worker.cancel()
                signal = nil
                scheduler = nil
                store = nil
            }
            // Serialize writes, coalescing wakeups without losing a completed
            // meeting that has already fallen out of the scheduler's short list.
            var retry: Task<Void, Never>?
            defer { retry?.cancel() }
            // One timer for the library. Events from a neighbouring recording
            // must not spend another recording's retries or postpone its deadline.
            let delays: [Duration] = [.seconds(1), .seconds(2)]
            var retries: [UUID: (attempt: Int, deadline: ContinuousClock.Instant)] = [:]
            for await _ in events {
                await forgetRemovedPeople(in: opened)
                var batch = pending.subtracting(retries.keys).subtracting(failedUpdates)
                pending.removeAll()
                let now = ContinuousClock.now
                for (id, plan) in retries where plan.deadline <= now { batch.insert(id) }
                guard !batch.isEmpty else { continue }
                retry?.cancel()
                var failed = Set<UUID>()
                do {
                    let eligible = Set(try await opened.closedMeetingIDs(excludingSynthetic: true))
                    for id in batch.intersection(eligible).subtracting(continuationIDs) {
                        try Task.checkCancellation()
                        do { try await reconcile(id, in: opened) }
                        catch { failed.insert(id) }
                    }
                } catch {
                    failed = batch
                }
                if Task.isCancelled { break }
                if !failed.isEmpty, retries.isEmpty, failedUpdates.isEmpty {
                    problem = "Couldn’t update a recording in Since. Retrying…"
                }
                for id in batch {
                    let attempt = retries.removeValue(forKey: id)?.attempt ?? 0
                    guard failed.contains(id) else { continue }
                    if attempt < delays.count {
                        retries[id] = (attempt + 1, .now + delays[attempt])
                    } else {
                        failedUpdates.insert(id)
                        problem = "Couldn’t update the recording in Since"
                    }
                }
                guard let deadline = retries.values.map(\.deadline).min() else { continue }
                retry = Task {
                    do { try await Task.sleep(until: deadline, clock: .continuous) }
                    catch { return }
                    sink.yield(())
                }
            }
            worker.cancel()
            try await worker.value
        } catch {
            // A reader can outlive a failed scheduler. Release our lease before exposing retry.
            if let ownedStore { try? await ownedStore.close() }
            guard !Task.isCancelled else { return }
            libraryUnavailable = true
            problem = error as? MeetingAudioError == .busy
                ? "Another app is using the recording library. Close it and reopen Since."
                : "Couldn’t open the recording library"
        }
    }

    @ObservationIgnored private var deleting = Set<UUID>()
    static let cleanupWarning = "Couldn’t finish deleting audio. Since will retry when you reopen it."
    enum DeletionError: Error { case cleanupPending }

    func delete(_ id: UUID, at date: Date = Date()) async throws {
        guard id != activeID, id != activeContinuation?.original else { throw MeetingAudioError.recordingInProgress }
        guard let scheduler, let store else { throw MeetingAudioError.unavailable }
        guard !resetting, deleting.insert(id).inserted else { throw ProcessingError.busy }
        defer { deleting.remove(id) }
        guard let note = try database.note(RecordingNote.id(id)), note.plaudID == RecordingNote.source(id) else {
            throw CardReadError.notFound
        }
        guard try await store.recording(id).outcome != .recording else { throw MeetingAudioError.recordingInProgress }
        try await database.commitNoteDeletion(note, at: date)
        if stoppedCall?.original == id { stoppedCall = nil }
        let deletion = await finishDeletions([id], using: scheduler, store: store)
        deleting.remove(id)
        if !deletion.complete {
            schedulePieceExpiry(in: store)
            throw DeletionError.cleanupPending
        }
        if deletion.waitingForTranscript {
            schedulePieceExpiry(in: store)
        }
    }

    func resetMeetingData() async throws {
        guard !resetting else { throw ProcessingError.busy }
        resetting = true
        defer { resetting = false }
        // A start may still be awaiting permissions. Never stop capture on behalf
        // of a reset, and keep Stop available until both tracks have closed.
        while busy || activeID != nil || !deleting.isEmpty {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let store, let scheduler else { throw MeetingAudioError.unavailable }
        let unfinished = try await store.unfinishedRecordings()
        let closed = try await store.closedMeetingIDs()
        guard pendingJoins.isEmpty, Set(unfinished).isSubset(of: closed) else {
            throw MeetingAudioError.recordingInProgress
        }
        let ids = Set(try await store.closedMeetingIDs(excludingSynthetic: true))
        let pendingDeletes = try await store.pendingMeetingDeletions()
        try await database.commitMeetingReset(recordings: ids)
        stoppedCall = nil
        guard await finishDeletions(ids.union(pendingDeletes), using: scheduler, store: store).complete else { throw DeletionError.cleanupPending }
    }

    private func finishDeletions(_ ids: Set<UUID>, using processor: ProcessingScheduler, store: MeetingStore) async -> (complete: Bool, waitingForTranscript: Bool) {
        var complete = true
        var waitingForTranscript = false
        for id in ids {
            pending.remove(id)
            failedUpdates.remove(id)
            if let run = failedRuns.removeValue(forKey: id) { modelFailures[run.id] = nil }
            linkedPeople[id] = nil
            transcriptVersions[id] = nil
            do { try await processor.delete(meeting: id) }
            catch { complete = false }
        }
        do {
            if !(try await database.finishRecordingErasures(using: store, showVoiceNames: settings.voiceNamingEnabled, itemSyncEnabled: itemSyncEnabled)) {
                waitingForTranscript = true
            }
        } catch {
            complete = false
        }
        return (complete, waitingForTranscript)
    }

    func reconcile(_ id: UUID, in store: MeetingStore) async throws {
        let cardID = RecordingNote.id(id)
        let state = try await database.writer.read { db -> (revision: Int64?, retiredSplit: Bool) in
            guard try !AppDatabase.editLocked(cardID, in: db) else { return (nil, false) }
            // An undone split's second part lives on in the first; the engine erases it at cleanup.
            guard try Int.fetchOne(db, sql: "SELECT 1 FROM recordingEdits WHERE kind='merge' AND target=?",
                                   arguments: [id.uuidString]) == nil else { return (nil, false) }
            // P1 #6: If a crash happened right after `since.sqlite` retired a split second part and before
            // `recordings.sqlite` deleted the recording, finish deleting it instead of resurrecting the card.
            if let sync = try AppDatabase.syncMeeting(cardID, in: db),
               let deletedAt = sync.deletedAt, !deletedAt.isEmpty,
               sync.minReader >= SyncMeetingFormat.receivedEditMinReader,
               try Int.fetchOne(db, sql: "SELECT 1 FROM notes WHERE id=?", arguments: [cardID.uuidString]) == nil {
                return (nil, true)
            }
            return (try AppDatabase.recordingRevision(id, in: db), false)
        }
        if state.retiredSplit {
            if (try? await store.isSplitChild(id)) == true {
                try await store.deleteRetiredSplitMeeting(id)
            }
            return
        }
        guard let revision = state.revision else { return }
        if try database.isDeleted(RecordingNote.source(id)) { return }
        if pendingJoins[id] != nil, let scheduler {
            guard !joining.contains(id) else { return }
            try await drainContinuations(id, store: store, scheduler: scheduler)
        }
        let recording = try await store.recording(id)
        let run = try await store.analysisRun(for: id)
        let durationUS = recording.durationUS
        if try !database.containsNote(for: RecordingNote.source(id)) {
            let retiredWhileInFlight = try await database.writer.read { db -> Bool in
                guard let sync = try AppDatabase.syncMeeting(cardID, in: db),
                      let deletedAt = sync.deletedAt, !deletedAt.isEmpty,
                      sync.minReader >= SyncMeetingFormat.receivedEditMinReader else {
                    return false
                }
                return true
            }
            if retiredWhileInFlight {
                if (try? await store.isSplitChild(id)) == true {
                    try? await store.deleteRetiredSplitMeeting(id)
                }
                return
            }
            let start: Date
            if let stop = try await store.firstRecordingStop(for: id) {
                start = stop.addingTimeInterval(-Double(durationUS) / 1_000_000)
            } else {
                start = await Self.earliestFileDate(recording)
            }
            try await database.attachRecording(id, recoveredStart: start)
        }
        let seconds = Int(durationUS / 1_000_000)
        failedRuns[id] = run.status == .failed ? run : nil
        switch run.status {
        case .complete:
            let review = try await store.review(run.key)
            let localNames = directory.names
            let voiceNamingEnabled = settings.voiceNamingEnabled
            let isItemSync = itemSyncEnabled
            let peopleContext = try await database.writer.read { db in
                try AppDatabase.transcriptPeopleContext(
                    for: RecordingNote.id(id),
                    review: review,
                    localNames: localNames,
                    showVoiceNames: voiceNamingEnabled,
                    itemSyncEnabled: isItemSync,
                    in: db
                )
            }
            if peopleContext.isForeign {
                linkedPeople[id] = nil
            } else {
                var linked = Set(review.meeting.people.compactMap { $0.externalID.flatMap(UUID.init(uuidString:)) })
                if peopleContext.showVoiceNames {
                    linked.formUnion(review.voiceNames.values.compactMap(UUID.init(uuidString:)))
                }
                linkedPeople[id] = linked
            }
            let text = try await RecordingTranscript(review: review, names: peopleContext.names,
                                                     showVoiceNames: peopleContext.showVoiceNames).text()
            try await database.updateRecording(id, status: .ready, seconds: seconds, text: text, revision: revision)
            transcriptVersions[id, default: 0] += 1
            onRecordingReady?(RecordingNote.id(id))
        case .failed:
            try await database.updateRecording(id, status: .failed, seconds: seconds, revision: revision)
        case .running, .queued:
            try await database.updateRecording(id, status: .processing, seconds: seconds, revision: revision)
        }
    }

    nonisolated private static func earliestFileDate(_ recording: StoredRecording) async -> Date {
        recording.tracks.flatMap(\.parts).compactMap {
            try? $0.file.resourceValues(forKeys: [.creationDateKey]).creationDate
        }.min() ?? .distantPast
    }

    @ObservationIgnored private var directory = AppDatabase.RecordingPeople()
    @ObservationIgnored private var linkedPeople = [UUID: Set<UUID>]()
    private(set) var transcriptVersions = [UUID: Int]()
    func bumpTranscriptVersion(for recordingID: UUID) {
        transcriptVersions[recordingID, default: 0] += 1
    }

    /// Ensures a track's audio is available locally before playback, downloading received remote audio
    /// on demand when automatic background download was deferred (e.g. < 1 GB free space, R4/AE1/AC3).
    func ensureAudioReady(for recordingID: UUID, channel: Channel) async throws {
        guard let store else { throw MeetingAudioError.unavailable }
        if let packed = try await store.packedAudio(for: recordingID, channel: channel) {
            if packed.state != .remote { return }
            // U2 / AC3: On the recording Mac after archive upload, original WAV parts remain on disk;
            // play directly from WAV without downloading the remote m4a back.
            if (try? await store.hasLocalPartFiles(recordingID, channel: channel)) == true {
                return
            }
        } else {
            let isReceived = (try? await database.isReceivedSyncMeeting(RecordingNote.id(recordingID))) ?? false
            if !isReceived { return }
        }
        guard let ensureAudioAvailable else { throw MeetingAudioError.audioNotDownloaded }
        try await ensureAudioAvailable(recordingID, channel)
    }
    private(set) var editingSpeaker = false
    @ObservationIgnored private var editingRecording = false
    @ObservationIgnored private var pieceExpiry: Task<Void, Never>?
    @ObservationIgnored var expiryRetryDelay: Duration = .seconds(30)
    private(set) var forgetFailed = false

    private func peopleChanged(_ next: AppDatabase.RecordingPeople) {
        let affected = linkedPeople.compactMap { meeting, people in
            people.contains { directory.names[$0] != next.names[$0] } ? meeting : nil
        }
        directory = next
        if !affected.isEmpty || !next.removed.isEmpty { scheduleUpdate(affected) }
    }

    // Both deletes and calendar cleanup leave a durable marker in the People transaction.
    // Consume it before publishing the next batch, even on the first launch after a crash.
    private func forgetRemovedPeople(in store: MeetingStore) async {
        guard !editingRecording, !editingSpeaker, !directory.removed.isEmpty, !forgetFailed else { return }
        editingSpeaker = true
        defer { editingSpeaker = false }
        for id in directory.removed {
            do {
                let affected = try await store.forget(externalID: id.uuidString)
                for recordingID in affected {
                    let noteID = RecordingNote.id(recordingID)
                    let isForeign = (try? await database.writer.read { db in
                        try AppDatabase.isForeignMeeting(noteID, itemSyncEnabled: itemSyncEnabled, in: db)
                    }) ?? false
                    if isForeign { continue }
                    _ = try? await database.markSyncMeetingDirty(
                        noteID,
                        includeReceived: receivedMeetingEditsEnabled
                    )
                }
                pending.formUnion(affected)
                try await database.finishForgetting(id)
            } catch {
                forgetFailed = true
                problem = "Couldn’t remove a name from recordings"
                return
            }
        }
    }

    private static func affects(_ edit: PendingSplit?, meeting id: UUID, includeCommitted: Bool = true) -> Bool {
        guard let edit, includeCommitted || !edit.appCommitted else { return false }
        return edit.source == id || ([.split, .merge].contains(edit.kind) && edit.meetingID == id)
    }

    func transcript(for id: UUID) async throws -> RecordingTranscript {
        guard let store else { throw MeetingAudioError.unavailable }
        let before = try await database.writer.read { db -> Int64? in
            guard try !AppDatabase.editLocked(RecordingNote.id(id), in: db) else { return nil }
            return try AppDatabase.recordingRevision(id, in: db)
        }
        guard let before, !Self.affects(try await store.pendingSplit(), meeting: id, includeCommitted: false) else {
            throw CardReadError.invalid(AppDatabase.editInProgress)
        }
        let run = try await store.analysisRun(for: id)
        guard run.status == .complete else { throw MeetingAudioError.unavailable }
        let review = try await store.review(run.key)
        let localNames = directory.names
        let voiceNamingEnabled = settings.voiceNamingEnabled
        let isItemSync = itemSyncEnabled
        let (after, peopleContext) = try await database.writer.read { db -> (Int64?, (names: [UUID: String], showVoiceNames: Bool, isForeign: Bool)) in
            guard try !AppDatabase.editLocked(RecordingNote.id(id), in: db) else {
                return (nil, ([:], false, false))
            }
            let rev = try AppDatabase.recordingRevision(id, in: db)
            let ctx = try AppDatabase.transcriptPeopleContext(
                for: RecordingNote.id(id),
                review: review,
                localNames: localNames,
                showVoiceNames: voiceNamingEnabled,
                itemSyncEnabled: isItemSync,
                in: db
            )
            return (rev, ctx)
        }
        guard after == before, !Self.affects(try await store.pendingSplit(), meeting: id, includeCommitted: false) else {
            throw CardReadError.invalid(AppDatabase.editInProgress)
        }
        // A gap at 0:00 is already in the card's start: a split or a cut at a continuation put it there.
        let gaps = try await database.recordingContinuations(completedFor: id).filter { $0.offsetUS > 0 }
        return try await RecordingTranscript(review: review, names: peopleContext.names, gaps: gaps, revision: before,
                                             showVoiceNames: peopleContext.showVoiceNames)
    }

    enum AssignmentError: Error { case personCreated }

    enum NameEdit {
        case assign(UUID, to: ReviewTarget)
        case create(String, for: ReviewTarget)
        case rejectVoice(Int, UUID)
        case undo
    }

    func edit(_ change: NameEdit, in transcript: RecordingTranscript) async throws {
        guard let store, !editingRecording, !editingSpeaker else { throw MeetingAudioError.unavailable }
        editingSpeaker = true
        defer {
            editingSpeaker = false
            if !directory.removed.isEmpty { signal?.yield(()) }
        }
        let key = transcript.key
        let revision = try await database.writer.read { db -> Int64? in
            guard try !AppDatabase.editLocked(RecordingNote.id(key.meetingID), in: db) else { return nil }
            return try AppDatabase.recordingRevision(key.meetingID, in: db)
        }
        if let pending = try await store.pendingSplit(), pending.appCommitted {
            try? await store.finishSplit(pending.operation, appCommitted: true)
        }
        guard let revision, !Self.affects(try await store.pendingSplit(), meeting: key.meetingID) else {
            throw CardReadError.invalid(AppDatabase.editInProgress)
        }
        guard revision == transcript.revision else { throw MeetingAudioError.invalidAssignment }
        let run = try await store.analysisRun(for: key.meetingID)
        guard run.key == key, run.status == .complete else { throw MeetingAudioError.invalidAssignment }
        switch change {
        case .undo:
            try await store.undoAssignment(in: key)
        case .rejectVoice(let voice, let personID):
            try await store.rejectVoiceName(personID.uuidString, for: voice, in: key)
        case .assign(let id, let target):
            let person = try await database.recordingPerson(id)
            try await assign(person, to: target, in: transcript, store: store)
        case .create(let name, let target):
            guard transcript.lines.contains(where: { line in
                line.target(onlyLine: false) == target || line.target(onlyLine: true) == target
            }) else { throw MeetingAudioError.invalidAssignment }
            let database = self.database
            let person = try await Task.detached { try database.createSpeaker(named: name) }.value
            do { try await assign(person, to: target, in: transcript, store: store) }
            catch { throw AssignmentError.personCreated }
        }
        _ = try? await database.markSyncMeetingDirty(
            RecordingNote.id(key.meetingID),
            includeReceived: receivedMeetingEditsEnabled
        )
        failedUpdates.remove(key.meetingID)
        scheduleUpdate([key.meetingID])
    }

    private func assign(_ person: PersonRecord, to target: ReviewTarget, in transcript: RecordingTranscript,
                        store: MeetingStore) async throws {
        let external = person.id.uuidString
        let existing = transcript.review.meeting.people.first { $0.externalID == external }
        let local = existing.map { MeetingPerson.existing($0.id) } ?? .new(person.displayName)
        try await store.assign(local, to: target, in: transcript.key, externalID: external)
    }
}

extension MeetingRecording {
    enum RecordingEdit {
        case split(at: Int64)
        case trim(TrimEdge, at: Int64)
        case restore(UUID)
        /// Joins the parts of the latest split this card belongs to.
        case undoSplit
    }

    nonisolated static let processingReason = "Wait for this recording to finish processing, then try again."
    nonisolated static let rejectedEdit = "Couldn’t save the edit. The original recording is unchanged. Try again."
    nonisolated static let editFinishesLater = "The edit is saved. It will finish when you reopen Since."
    /// Both journals keep the edit; Since couldn't finish it now (a full disk) and reopening finishes it.
    struct EditFinishesLater: Error {}

    /// Returns the new recording ID for a split, the joined first part for an undo, the piece ID otherwise.
    /// An unavailable undo throws its reason as `CardReadError.invalid`.
    @discardableResult
    /// `basis`: the transcript a boundary was chosen on (the trim window). An edit since then —
    /// including a remote timeline replacement that kept the same `runID` (P2 #10) — refuses
    /// the old boundary before anything is written (`AppDatabase.recordingChanged`).
    func editRecording(_ id: UUID, _ action: RecordingEdit, basis: (revision: Int64, key: ReviewKey, partsSignature: String?)? = nil,
                       now: Date = Date(), editedAt: Int64? = nil, writer: String? = nil) async throws -> UUID {
        guard let store else { throw MeetingAudioError.unavailable }
        if !receivedMeetingEditsEnabled {
            guard try await !database.isReceivedSyncMeeting(RecordingNote.id(id)) else {
                throw CardReadError.invalid(TrimRules.foreignReason)
            }
        }
        guard !resetting, !deleting.contains(id), !editingSpeaker, !editingRecording else {
            throw CardReadError.invalid(AppDatabase.editInProgress)
        }
        editingRecording = true
        defer {
            editingRecording = false
            signal?.yield(())
            schedulePieceExpiry(in: store)
        }
        if let basis {
            let revision = try await database.writer.read { try AppDatabase.recordingRevision(id, in: $0) }
            guard revision == basis.revision, try await store.analysisRun(for: id).key == basis.key else {
                throw CardReadError.invalid(AppDatabase.recordingChanged)
            }
            if let expectedParts = basis.partsSignature, !expectedParts.isEmpty {
                let currentParts = try await store.partsSignature(for: id)
                guard currentParts == expectedParts else {
                    throw CardReadError.invalid(AppDatabase.recordingChanged)
                }
            }
        }
        var undo: (first: UUID, second: UUID, people: [String: String])?
        if case .undoSplit = action {
            switch try await database.splitUndo(for: id) {
            case .available(let first, let second, let people): undo = (first, second, people)
            case .unavailable(let reason):
                problem = reason
                throw CardReadError.invalid(reason)
            case .notSplit: throw CardReadError.notFound
            }
        }
        let source = undo?.first ?? id
        let parts = [source] + (undo.map { [$0.second] } ?? [])
        guard !parts.contains(where: deleting.contains) else { throw CardReadError.invalid(AppDatabase.editInProgress) }
        let position = try await store.recordingEditPosition(source)
        for part in parts {
            let processing = part == source ? position.processing : try await store.recordingEditPosition(part).processing
            guard !processing, try await store.analysisRun(for: part).status == .complete else {
                problem = Self.processingReason
                throw CardReadError.invalid(Self.processingReason)
            }
            try await database.migratePromiseQuoteSources(using: store, recordingID: part)
        }
        if let undo, try await store.partProcessedAgainSinceSplit(undo.first, undo.second) {
            problem = AppDatabase.splitPartProcessedAgain
            throw CardReadError.invalid(AppDatabase.splitPartProcessedAgain)
        }
        let operation = UUID(), target = UUID()
        let second: UUID?
        if case .split = action { second = target } else { second = nil }
        if let undo {
            try await database.markRecordingMerge(operation, first: undo.first, second: undo.second, startUS: position.startUS)
        } else {
            try await database.markRecordingEdit(operation, source: id, second: second, startUS: position.startUS,
                                                 revision: basis?.revision)
        }
        let edit: PendingSplit
        do {
            try Task.checkCancellation()
            switch action {
            case .split(let cut):
                edit = try await store.splitRecording(id, at: cut, into: target, operation: operation,
                                                      editedAt: editedAt, writer: writer)
            case .trim(let edge, let cut):
                edit = try await store.trimRecording(id, edge, at: cut, operation: operation, now: now,
                                                     editedAt: editedAt, writer: writer)
            case .restore(let piece):
                edit = try await store.restorePiece(piece, to: id, operation: operation, now: now,
                                                    editedAt: editedAt, writer: writer)
            case .undoSplit:
                guard let undo else { throw CardReadError.notFound }
                edit = try await store.mergeRecording(undo.first, undo.second, people: undo.people, operation: operation,
                                                      now: now, editedAt: editedAt, writer: writer)
            }
        } catch {
            try await database.clearRecordingEdit(operation)
            problem = Self.rejectedEdit
            throw error
        }
        guard try await completeRecordingEdit(edit, in: store) else { throw CardReadError.invalid(Self.rejectedEdit) }
        let updated = [source] + (second.map { [$0] } ?? [])
        for recording in updated { transcriptVersions[recording, default: 0] += 1 }
        scheduleUpdate(updated)
        return undo == nil ? edit.meetingID : source
    }

    func recoverRecordingEdit(in store: MeetingStore) async throws {
        if let edit = try await store.pendingSplit() {
            _ = try await completeRecordingEdit(edit, in: store)
        }
        // Opening the engine already removed files belonging to an uncommitted preparation.
        try await database.writer.write { try $0.execute(sql: "DELETE FROM recordingEditLocks") }
    }

    private func completeRecordingEdit(_ edit: PendingSplit, in store: MeetingStore) async throws -> Bool {
        if edit.appCommitted {
            do { try await store.finishSplit(edit.operation, appCommitted: true) }
            catch { problem = "The edit was saved. Reopen Since to finish cleaning up the recording." }
            return true
        }
        do {
            guard !edit.appRejected else { throw CardReadError.notFound }
            try await database.applyRecordingEdit(edit, in: store, calendar: calendarContext,
                                                  showVoiceNames: settings.voiceNamingEnabled,
                                                  receivedMeetingEditsEnabled: receivedMeetingEditsEnabled,
                                                  itemSyncEnabled: itemSyncEnabled)
        } catch {
            // A transient write failure leaves both journals intact for launch recovery.
            let retry = (error as? DatabaseError).map {
                ![.SQLITE_CONSTRAINT, .SQLITE_MISMATCH, .SQLITE_ERROR].contains($0.resultCode)
            } ?? (error is CancellationError)
            if retry {
                problem = Self.editFinishesLater
                throw EditFinishesLater()
            }
            try await store.finishSplit(edit.operation, appCommitted: false)
            try await database.clearRecordingEdit(edit.operation)
            problem = Self.rejectedEdit
            return false
        }
        do { try await store.finishSplit(edit.operation, appCommitted: true) }
        catch { problem = "The edit was saved. Reopen Since to finish cleaning up the recording." }
        return true
    }
}

extension MeetingRecording {
    private func pendingEngineDeletions(in store: MeetingStore) async throws -> Set<UUID> {
        let deleted = try await database.deletedRecordingIDs()
        guard !deleted.isEmpty else { return [] }
        let ids = try await store.closedMeetingIDs()
        let pendingDeletes = try await store.pendingMeetingDeletions()
        return deleted.intersection(ids + pendingDeletes).subtracting(deleting)
    }

    func expireRecordingPieces(in store: MeetingStore, now: Date) async throws {
        var engineError: Error?
        do {
            try await store.expireCutPieces(now: now)
        } catch {
            if error as? MeetingAudioError == .closed { throw error }
            engineError = error
        }
        if let scheduler {
            let pendingDeletes = try await pendingEngineDeletions(in: store)
            for id in pendingDeletes {
                do { try await scheduler.delete(meeting: id) }
                catch {
                    if error as? MeetingAudioError == .closed { throw error }
                    if engineError == nil { engineError = error }
                }
            }
        }
        let remaining = try await store.remainingCutPieces()
        try await database.expireRecordingPieces(now: now, store: store, skipping: remaining,
                                                 showVoiceNames: settings.voiceNamingEnabled,
                                                 itemSyncEnabled: itemSyncEnabled)
        if let engineError { throw engineError }
    }

    func schedulePieceExpiry(in store: MeetingStore) {
        pieceExpiry?.cancel()
        pieceExpiry = Task { [weak self, database] in
            var retryAfterFailure = false
            while !Task.isCancelled {
                var slept = false
                do {
                    let pending = try await store.pendingExpiredPieces()
                    let pendingCleanup = try await store.pendingSplit()?.appCommitted == true
                    let hasPendingDeletes = try await !(self?.pendingEngineDeletions(in: store).isEmpty ?? true)
                    let now = Date().timeIntervalSince1970
                    let (deadline, hasPendingErasures) = try await database.writer.read { db -> (Double?, Bool) in
                        let rows = try Row.fetchAll(db, sql: """
                            SELECT piece,expiresAt FROM recordingPieces WHERE state='hidden'
                            AND NOT EXISTS (SELECT 1 FROM recordingEditLocks)
                            ORDER BY expiresAt
                            """)
                        let next = rows.first { row in
                            if let id = UUID(uuidString: row["piece"]), pending.contains(id) { return false }
                            if (pendingCleanup || retryAfterFailure), (row["expiresAt"] as Double) <= now { return false }
                            return true
                        }?["expiresAt"] as Double?
                        let erasures = try Int.fetchOne(db, sql: "SELECT 1 FROM recordingErasures") != nil
                        return (next, erasures)
                    }
                    let hasRetryWork = pendingCleanup || hasPendingDeletes || !pending.isEmpty || hasPendingErasures || retryAfterFailure
                    guard hasRetryWork || deadline != nil else { return }
                    let retryDelay = self?.expiryRetryDelay ?? .seconds(30)
                    let retrySeconds = Double(retryDelay.components.seconds)
                        + Double(retryDelay.components.attoseconds) / 1e18
                    let wait: Duration
                    if let deadline {
                        let pieceDelay = max(0, deadline - now)
                        wait = hasRetryWork && pieceDelay >= retrySeconds
                            ? retryDelay
                            : .seconds(min(pieceDelay, 365 * 86_400))
                    } else {
                        wait = retryDelay
                    }
                    try await Task.sleep(for: wait)
                    slept = true
                    guard let self else { return }
                    if self.editingRecording || self.resetting { return }
                    try await self.expireRecordingPieces(in: store, now: Date())
                    retryAfterFailure = false
                } catch is CancellationError {
                    return
                } catch {
                    self?.problem = Self.cleanupWarning
                    retryAfterFailure = true
                    if !slept {
                        let retryDelay = self?.expiryRetryDelay ?? .seconds(30)
                        try? await Task.sleep(for: retryDelay)
                    }
                }
            }
        }
    }
}
