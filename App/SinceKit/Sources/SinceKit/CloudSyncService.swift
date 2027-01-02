import CloudKit
import Foundation
import OSLog
import SinceCore
import SinceMeetings

public enum CloudSyncTrigger: Int, Equatable, Sendable {
    case startup = 1
    case toggleOn = 2
    case wake = 3
    case poll = 4
    case recordingReady = 5
    case retry = 6
    case manual = 7
    case accountChange = 8
    case localChange = 9
    case editCoalesced = 10
    case itemTypingSettled = 11
    case itemRefetch = 12
}

public enum CloudSyncLogKind: String, Equatable, Sendable {
    case started
    case stopped
    case zonesEnsured
    case uploadCompleted
    case uploadSkippedUnchanged
    case uploadConflict
    case uploadFailed
    case audioUploaded
    case audioVerified
    case audioVerifyFailed
    case audioUploadFailed
    case audioDeleted
    case audioDeleteFailed
    case audioDownloaded
    case audioDownloadDeferredLowSpace
    case audioDownloadFailed
    case fetchCompleted
    case fetchResetForSchema
    case fetchSkippedUnknownType
    case fetchNeedsUpdate
    case fetchFailed
    case retryScheduled
    case accountSignedIn
    case accountSignedOut
    case accountSwitched
    case accountRestricted
    case quotaWaitScheduled
    case encryptedDataReset
    case userDeletedZone
    case archiveDeferredLowSpace
    case archiveAdoptedRemote
    case archiveSkippedTombstone
    case archivePackedEvicted
    case itemKeyEnsured
    case itemKeyAdopted
    case itemUploaded
    case itemConflict
    case itemUploadFailed
    case itemApplied
    case itemChecksumMismatch
    case itemDeferredTyping
}

/// Privacy-safe sync log event (U15): strictly numeric fields and static enum tags.
/// Structurally incapable of recording meeting titles, participant names, note IDs,
/// recording IDs, account hashes, or container identifiers.
public struct CloudSyncLogEvent: Equatable, Sendable {
    public let kind: CloudSyncLogKind
    public let count: Int?
    public let revision: Int64?
    public let format: Int?
    public let minReader: Int?
    public let bytes: Int64?
    public let frames: Int64?
    public let errorDomain: String?
    public let errorCode: Int?
    public let errorCategory: CloudSyncErrorCategory?
    public let retryDelaySeconds: Int?
    public let triggerCode: Int?

    public init(
        kind: CloudSyncLogKind,
        count: Int? = nil,
        revision: Int64? = nil,
        format: Int? = nil,
        minReader: Int? = nil,
        bytes: Int64? = nil,
        frames: Int64? = nil,
        errorDomain: String? = nil,
        errorCode: Int? = nil,
        errorCategory: CloudSyncErrorCategory? = nil,
        retryDelaySeconds: Int? = nil,
        triggerCode: Int? = nil
    ) {
        self.kind = kind
        self.count = count
        self.revision = revision
        self.format = format
        self.minReader = minReader
        self.bytes = bytes
        self.frames = frames
        self.errorDomain = errorDomain
        self.errorCode = errorCode
        self.errorCategory = errorCategory
        self.retryDelaySeconds = retryDelaySeconds
        self.triggerCode = triggerCode
    }

    public var formattedLine: String {
        var parts = ["kind=\(kind.rawValue)"]
        if let triggerCode { parts.append("trigger=\(triggerCode)") }
        if let count { parts.append("count=\(count)") }
        if let revision { parts.append("rev=\(revision)") }
        if let format { parts.append("format=\(format)") }
        if let minReader { parts.append("minReader=\(minReader)") }
        if let bytes { parts.append("bytes=\(bytes)") }
        if let frames { parts.append("frames=\(frames)") }
        if let errorDomain { parts.append("domain=\(errorDomain)") }
        if let errorCode { parts.append("code=\(errorCode)") }
        if let errorCategory { parts.append("cat=\(errorCategory.rawValue)") }
        if let retryDelaySeconds { parts.append("retrySec=\(retryDelaySeconds)") }
        return parts.joined(separator: " ")
    }
}

public struct CloudSyncStatus: Equatable, Sendable {
    public static let updateRequiredMessage = "Update Since"
    public static let waitingForNetworkMessage = "Waiting for network"
    public static let waitingForICloudMessage = "Waiting for iCloud"
    public static let storageFullMessage = "iCloud storage is full"
    public static let signInRequiredMessage = "Sign in to iCloud in System Settings"
    public static let restrictedAccountMessage = "iCloud is restricted in System Settings"
    public static let cloudDataDeletedMessage = "iCloud data was deleted"

    public let waitReason: String?
    public let disabledByRemoteDeletion: Bool
    /// Verified hashed identifier of the active iCloud account in the current session,
    /// or `nil` when sync is off, signed out, restricted, or not yet verified.
    public let activeAccountHash: String?

    public init(
        waitReason: String? = nil,
        disabledByRemoteDeletion: Bool = false,
        activeAccountHash: String? = nil
    ) {
        self.waitReason = waitReason
        self.disabledByRemoteDeletion = disabledByRemoteDeletion
        self.activeAccountHash = activeAccountHash
    }

    public static let idle = CloudSyncStatus(waitReason: nil)
}

private struct SyncSchemaWatermark: Codable, Equatable, Sendable {
    var maxFormat: Int
    var maxItemFormat: Int?
    var recordTypes: [String]
}

private struct SyncItemRefetchEntry: Codable, Equatable, Sendable {
    let recordName: String
    var attemptCount: Int
    var nextRetryAt: Double
}

private struct SyncDeferredIncomingItem: Codable, Equatable, Sendable {
    let recordName: String
    let item: CloudSyncIncomingItem?
    let serverRecordArchive: Data?
}

/// Coordinates manual-mode iCloud meeting text sync (U2, U4, U6, U8, U14, U15).
/// Uploads own ready meetings newest-first and fetches incoming meetings on startup,
/// wake, toggle-on, and every 5 minutes, with self-managed retries on transient errors,
/// custom account/storage handlers that never delete local meeting data, 1-hour + startup
/// quota wait retries, key-reset re-uploads, and auto-disable on remote data deletion.
public actor CloudSyncService {
    public static let engineStateKey = "ck_engine_state"
    public static let writerIDKey = "sync_writer_id"
    public static let schemaWatermarkKey = "sync_schema_watermark"
    public static let needsUpdateIDsKey = "sync_needs_update_ids"
    public static let lastAccountHashKey = AppDatabase.lastSyncAccountHashKey
    public static let archiveAccountHashKey = AppDatabase.archiveSyncAccountHashKey
    public static let itemHomeAccountHashKey = AppDatabase.itemSyncHomeAccountHashKey
    public static let defaultPollInterval: Duration = .seconds(300)
    /// Coalescing window for bursts of local edits on already-synced meetings (AC2).
    public static let defaultEditCoalesceSeconds: Double = 60.0
    /// Quiet period after typing before `Item` exchange resumes (U7, R10).
    public static let defaultItemTypingPauseSeconds: Double = 10.0
    public static let defaultQuotaRetrySeconds: Double = 3600.0
    /// Minimum free disk reserve required for automatic background audio downloads (R4, AE1).
    public static let minimumFreeDiskBytes: Int64 = 1_073_741_824

    public static func systemAvailableDiskBytes(at url: URL) -> Int64? {
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            return capacity
        }
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let capacity = values.volumeAvailableCapacity {
            return Int64(capacity)
        }
        return nil
    }

    private struct AudioDownloadKey: Hashable, Sendable {
        let recordingID: UUID
        let channel: Channel
        let sha256: String
        let accountHash: String
    }

    private static let logger = Logger(subsystem: "SinceKit", category: "CloudSync")
    private static let maxConflictRetries = 3

    private let database: AppDatabase
    private let recordingStore: @Sendable () async -> MeetingStore?
    private let expectsRecordingStore: Bool
    private let transportFactory: @Sendable () -> any CloudSyncTransport
    private let pollInterval: Duration
    private let editCoalesceSeconds: Double
    private let retryBaseSeconds: Double
    private let retryMaxSeconds: Double
    private let quotaRetrySeconds: Double
    private let supportedFormat: Int
    private let supportedItemFormat: Int
    private let supportedRecordTypes: Set<String>
    private let receivedMeetingEditsEnabled: Bool
    private let itemSyncEnabled: Bool
    private let itemTypingPauseSeconds: Double
    private let acceptedModelVersion: String
    private let tempDirectory: URL
    private let availableDiskBytes: @Sendable (URL) -> Int64?
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private let logSink: @Sendable (CloudSyncLogEvent) -> Void
    private let onStatusChange: @Sendable (CloudSyncStatus) -> Void
    private let onMeetingImported: @Sendable (UUID) -> Void

    private var transport: (any CloudSyncTransport)?
    private var isEnabled = false
    private var disabledByRemoteDeletion = false
    private var recordingActive = false
    private var processingActive = false
    private var typingActive = false
    private var lastTypingActivityAt: Date?
    private var generation: UInt64 = 0
    private var pollTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var coalesceTask: Task<Void, Never>?
    private var coalesceDeadline: Date?
    private var itemTypingTask: Task<Void, Never>?
    private var itemTypingDeadline: Date?
    private var itemRefetchTask: Task<Void, Never>?
    private var itemRefetchDeadline: Date?
    private var deferredFetchDuringRecording = false
    private var quotaRetryTask: Task<Void, Never>?
    private var itemQuotaRetryTask: Task<Void, Never>?
    private var activePassTask: Task<Void, Never>?
    private var activePassGeneration: UInt64 = 0
    private var activePassTrigger: CloudSyncTrigger?
    private var activeArchiveTask: Task<Void, Error>?
    private var cancelledPassTask: Task<Void, Never>?
    private var activeAccountConfirmationTask: Task<Void, Never>?
    private var accountConfirmationPending = false
    private var pendingConfirmationPreviousHash: String?
    private var pendingConfirmationResumeTrigger: CloudSyncTrigger?
    private var didResetKeysInCurrentPass = false
    private var didSweepArchivePackedAudio = false
    private var quotaExceededInCurrentPass = false
    private var itemQuotaExceededInCurrentPass = false
    private var failedTextDrainNoteIDsInCurrentPass: Set<UUID> = []
    private var deferredFetchFailureNoteIDsInCurrentPass: Set<UUID> = []
    private var deferredDirtyPeopleNoteIDsInCurrentPass: Set<UUID> = []
    private var deferAllDirtyPeopleUploadsInCurrentPass = false
    private var inFlightAudioDownloads: [AudioDownloadKey: Task<Void, Error>] = [:]
    private var pendingPassTrigger: CloudSyncTrigger?
    private var consecutiveRetryCount = 0
    private var retryNotBefore: Date?
    private var quotaRetryNotBefore: Date?
    private var itemQuotaRetryNotBefore: Date?
    private var accountState: CloudSyncAccountState?
    private var activeAccountHash: String?
    private var needsUpdateIDs: Set<String> = []
    private var transientWaitReason: String?
    private var drainDirtyPersonLookupHook: (@Sendable (UUID) async -> Void)?

    func setDrainDirtyPersonLookupHook(_ hook: (@Sendable (UUID) async -> Void)?) {
        drainDirtyPersonLookupHook = hook
    }

    public init(
        database: AppDatabase,
        recordingStore: @escaping @Sendable () async -> MeetingStore?,
        expectsRecordingStore: Bool = true,
        transportFactory: @escaping @Sendable () -> any CloudSyncTransport,
        pollInterval: Duration = CloudSyncService.defaultPollInterval,
        editCoalesceSeconds: Double = CloudSyncService.defaultEditCoalesceSeconds,
        retryBaseSeconds: Double = 5.0,
        retryMaxSeconds: Double = 300.0,
        quotaRetrySeconds: Double = CloudSyncService.defaultQuotaRetrySeconds,
        supportedFormat: Int = SyncMeetingFormat.current,
        supportedItemFormat: Int = SyncItemFormat.current,
        supportedRecordTypes: Set<String>? = nil,
        receivedMeetingEditsEnabled: Bool = ItemSync.enabled,
        itemSyncEnabled: Bool = ItemSync.enabled,
        itemTypingPauseSeconds: Double = CloudSyncService.defaultItemTypingPauseSeconds,
        acceptedModelVersion: String = VoiceMemory.modelVersion,
        tempDirectory: URL = FileManager.default.temporaryDirectory,
        availableDiskBytes: @escaping @Sendable (URL) -> Int64? = { CloudSyncService.systemAvailableDiskBytes(at: $0) },
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        log: (@Sendable (CloudSyncLogEvent) -> Void)? = nil,
        onStatusChange: @escaping @Sendable (CloudSyncStatus) -> Void = { _ in },
        onMeetingImported: @escaping @Sendable (UUID) -> Void = { _ in }
    ) {
        self.database = database
        self.recordingStore = recordingStore
        self.expectsRecordingStore = expectsRecordingStore
        self.transportFactory = transportFactory
        self.pollInterval = pollInterval
        self.editCoalesceSeconds = max(0, editCoalesceSeconds)
        self.retryBaseSeconds = max(0.01, retryBaseSeconds)
        self.retryMaxSeconds = max(retryBaseSeconds, retryMaxSeconds)
        self.quotaRetrySeconds = max(0.01, quotaRetrySeconds)
        self.supportedFormat = max(1, supportedFormat)
        self.supportedItemFormat = max(1, supportedItemFormat)
        var resolvedTypes = supportedRecordTypes ?? [CloudSyncSchema.meetingRecordType]
        if itemSyncEnabled {
            resolvedTypes.insert(CloudSyncSchema.itemRecordType)
        }
        self.supportedRecordTypes = resolvedTypes
        self.receivedMeetingEditsEnabled = receivedMeetingEditsEnabled
        self.itemSyncEnabled = itemSyncEnabled
        self.itemTypingPauseSeconds = max(0, itemTypingPauseSeconds)
        self.acceptedModelVersion = acceptedModelVersion
        self.tempDirectory = tempDirectory
        self.availableDiskBytes = availableDiskBytes
        self.now = now
        self.sleep = sleep
        self.logSink = log ?? { event in
            Self.logger.notice("\(event.formattedLine, privacy: .public)")
        }
        self.onStatusChange = onStatusChange
        self.onMeetingImported = onMeetingImported
    }

    public static func live(
        containerIdentifier: String,
        database: AppDatabase,
        recordingStore: @escaping @Sendable () async -> MeetingStore?,
        onStatusChange: @escaping @Sendable (CloudSyncStatus) -> Void = { _ in },
        onMeetingImported: @escaping @Sendable (UUID) -> Void = { _ in }
    ) -> CloudSyncService {
        CloudSyncService(
            database: database,
            recordingStore: recordingStore,
            expectsRecordingStore: true,
            transportFactory: {
                CloudKitSyncTransport(
                    containerIdentifier: containerIdentifier,
                    loadState: { try? database.syncStateValue(forKey: Self.engineStateKey) },
                    persistState: { data in try? database.setSyncStateValue(data, forKey: Self.engineStateKey) }
                )
            },
            onStatusChange: onStatusChange,
            onMeetingImported: onMeetingImported
        )
    }

    public func currentStatus() -> CloudSyncStatus {
        if disabledByRemoteDeletion && !isEnabled {
            return CloudSyncStatus(
                waitReason: CloudSyncStatus.cloudDataDeletedMessage,
                disabledByRemoteDeletion: true,
                activeAccountHash: nil
            )
        }
        guard isEnabled else { return .idle }
        if accountState == .signedOut {
            return CloudSyncStatus(waitReason: CloudSyncStatus.signInRequiredMessage, activeAccountHash: nil)
        }
        if accountState == .restricted {
            return CloudSyncStatus(waitReason: CloudSyncStatus.restrictedAccountMessage, activeAccountHash: nil)
        }
        let verifiedHash = activeAccount()
        if !needsUpdateIDs.isEmpty {
            return CloudSyncStatus(waitReason: CloudSyncStatus.updateRequiredMessage, activeAccountHash: verifiedHash)
        }
        if quotaRetryNotBefore != nil || itemQuotaRetryNotBefore != nil {
            return CloudSyncStatus(waitReason: CloudSyncStatus.storageFullMessage, activeAccountHash: verifiedHash)
        }
        return CloudSyncStatus(waitReason: transientWaitReason, activeAccountHash: verifiedHash)
    }

    /// Returns the hashed identifier of the currently signed-in iCloud account when sync is active.
    public func activeAccount() -> String? {
        guard isEnabled, !disabledByRemoteDeletion,
              case .available(let hash) = accountState,
              !hash.isEmpty else {
            return nil
        }
        return hash
    }

    /// Gate for original WAV removal (U12, U14): sign-out, account switch, restriction, or disabling
    /// immediately stops original removal.
    public func isOriginalRemovalAllowed(forAccountHash accountHash: String) -> Bool {
        guard !accountHash.isEmpty,
              isEnabled,
              !disabledByRemoteDeletion,
              case .available(let current) = accountState else {
            return false
        }
        return current == accountHash
    }

    public func setEnabled(_ enabled: Bool, trigger: CloudSyncTrigger = .toggleOn) async {
        if trigger == .startup || enabled {
            CloudSyncSchema.cleanStaleTempFiles(in: tempDirectory, now: now())
        }
        if enabled == isEnabled {
            if !enabled && disabledByRemoteDeletion {
                disabledByRemoteDeletion = false
                publishStatus()
            }
            return
        }
        generation &+= 1
        let currentGen = generation
        clearPendingAccountConfirmation()
        if !enabled {
            isEnabled = false
            disabledByRemoteDeletion = false
            didSweepArchivePackedAudio = false
            cancelBackgroundTasks()
            accountState = nil
            activeAccountHash = nil
            transientWaitReason = nil
            consecutiveRetryCount = 0
            retryNotBefore = nil
            quotaRetryNotBefore = nil
            itemQuotaRetryNotBefore = nil
            emitLog(.init(kind: .stopped))
            publishStatus()
            return
        }

        isEnabled = true
        disabledByRemoteDeletion = false
        didSweepArchivePackedAudio = false
        accountState = nil
        activeAccountHash = nil
        consecutiveRetryCount = 0
        retryNotBefore = nil
        quotaRetryNotBefore = nil
        itemQuotaRetryNotBefore = nil
        if let lastHash = loadLastAccountHash() {
            loadPersistedNeedsUpdate(for: lastHash)
        } else {
            loadLegacyPersistedNeedsUpdate()
        }
        if itemSyncEnabled {
            ensureItemHomeAccountHash(confirmedAccountHash: nil)
            if !database.isItemSyncTrackingEnabled {
                try? database.configureItemSyncTracking(enabled: true)
            }
        }
        try? await database.recoverUploadingSyncMeetings(now: now())
        emitLog(.init(kind: .started, triggerCode: trigger.rawValue))
        publishStatus()
        startPollLoop(generation: currentGen)
        schedulePass(trigger: trigger, generation: currentGen)
    }

    /// Handles `CKSyncEngine.Event.accountChange` (or test-injected account events, U14).
    /// Never deletes or modifies local meetings, words, or audio files.
    public func handleAccountEvent(_ event: CloudSyncAccountEvent) async {
        guard isEnabled else { return }
        switch event {
        case .signOut:
            applySignedOut(resetTransportState: true)

        case .switchAccounts(let previousHash, let currentHash):
            guard !currentHash.isEmpty else { return }
            if let prior = previousHash ?? loadLastAccountHash(), !prior.isEmpty {
                persistArchiveAccountHashIfUnset(prior)
            }
            await applyAccountSwitch(to: currentHash, previousHash: previousHash)

        case .signIn(let currentHash):
            guard !currentHash.isEmpty else { return }
            if accountState == .available(accountHash: currentHash),
               activeAccountHash == currentHash,
               loadLastAccountHash() == currentHash {
                return
            }
            if let lastKnown = loadLastAccountHash(), lastKnown != currentHash {
                await applyAccountSwitch(to: currentHash, previousHash: lastKnown)
            } else {
                await applySignInSameOrInitialAccount(currentHash)
            }
        }
    }

    /// Handles `Notification.Name.CKAccountChanged` by revoking prior account confirmation
    /// synchronously before awaiting `currentAccount()`, cancelling any in-flight pass so neither
    /// items nor meetings can transfer during the confirmation window, and resuming only after
    /// confirmation completes (U14). A routine notification with no actual account change preserves
    /// any interrupted work without scheduling an unnecessary extra full pass.
    public func accountStatusDidChange() async {
        guard isEnabled else { return }
        let previousConfirmedHash = activeAccountHash ?? pendingConfirmationPreviousHash
        let interruptedTrigger = Self.mergedTrigger(
            pendingConfirmationResumeTrigger,
            Self.mergedTrigger(activePassTrigger, pendingPassTrigger)
        )
        generation &+= 1
        let confirmGen = generation
        accountConfirmationPending = true
        pendingConfirmationPreviousHash = previousConfirmedHash
        pendingConfirmationResumeTrigger = interruptedTrigger
        accountState = .temporarilyUnavailable
        activeAccountHash = nil
        activeAccountConfirmationTask?.cancel()
        cancelBackgroundTasks(includeActivePass: true)

        let task = Task { [weak self] in
            guard let self else { return }
            await self.completeAccountStatusConfirmation(generation: confirmGen)
        }
        activeAccountConfirmationTask = task
        await task.value
    }

    private func completeAccountStatusConfirmation(generation confirmGen: UInt64) async {
        defer {
            if generation == confirmGen {
                accountConfirmationPending = false
                activeAccountConfirmationTask = nil
            }
        }
        let activeTransport = await resolvedTransport()
        guard isEnabled, generation == confirmGen, !Task.isCancelled else { return }
        do {
            let state = try await activeTransport.currentAccount()
            guard isEnabled, generation == confirmGen, !Task.isCancelled else { return }
            let previousHash = pendingConfirmationPreviousHash
            let resumeTrigger = Self.mergedTrigger(pendingConfirmationResumeTrigger, pendingPassTrigger)
            accountConfirmationPending = false
            activeAccountConfirmationTask = nil
            pendingConfirmationPreviousHash = nil
            pendingConfirmationResumeTrigger = nil
            pendingPassTrigger = nil

            switch state {
            case .signedOut:
                await handleAccountEvent(.signOut(previousAccountHash: previousHash))
            case .restricted:
                applyRestricted()
            case .available(let hash):
                guard !hash.isEmpty else {
                    let error = CloudSyncTransportError(
                        domain: "ck",
                        code: CKError.accountTemporarilyUnavailable.rawValue,
                        category: .accountTemporarilyUnavailable
                    )
                    deferAccountConfirmation(for: error, generation: confirmGen)
                    return
                }
                if hash == previousHash, loadLastAccountHash() == hash {
                    accountState = .available(accountHash: hash)
                    activeAccountHash = hash
                    consecutiveRetryCount = 0
                    retryNotBefore = nil
                    transientWaitReason = nil
                    startPollLoop(generation: confirmGen)
                    if let resumeTrigger {
                        schedulePass(trigger: resumeTrigger, generation: confirmGen)
                    }
                } else {
                    await handleAccountEvent(.signIn(accountHash: hash))
                }
            case .temporarilyUnavailable:
                let error = CloudSyncTransportError(
                    domain: "ck",
                    code: CKError.accountTemporarilyUnavailable.rawValue,
                    category: .accountTemporarilyUnavailable
                )
                deferAccountConfirmation(for: error, generation: confirmGen)
            }
        } catch is CancellationError {
            guard isEnabled, generation == confirmGen, !Task.isCancelled else { return }
            let error = CloudSyncTransportError(
                domain: "ck",
                code: CKError.accountTemporarilyUnavailable.rawValue,
                category: .accountTemporarilyUnavailable
            )
            deferAccountConfirmation(for: error, generation: confirmGen)
        } catch {
            guard isEnabled, generation == confirmGen, !Task.isCancelled else { return }
            let previousHash = pendingConfirmationPreviousHash
            let classified = CloudSyncTransportError.classify(error)
            if classified.category == .notAuthenticated {
                accountConfirmationPending = false
                activeAccountConfirmationTask = nil
                pendingConfirmationPreviousHash = nil
                pendingConfirmationResumeTrigger = nil
                pendingPassTrigger = nil
                await handleAccountEvent(.signOut(previousAccountHash: previousHash))
            } else {
                deferAccountConfirmation(for: classified, generation: confirmGen)
            }
        }
    }

    /// Keeps polling alive and schedules a backed-off retry after any non-auth account-confirmation
    /// outcome (temporary outage, unknown error, empty hash, or inner cancellation), so sync always
    /// recovers automatically without tight-loop retries while `setEnabled(false)` still stops everything.
    private func deferAccountConfirmation(
        for error: CloudSyncTransportError,
        generation confirmGen: UInt64
    ) {
        guard isEnabled, generation == confirmGen, !Task.isCancelled else { return }
        accountConfirmationPending = false
        activeAccountConfirmationTask = nil
        pendingConfirmationPreviousHash = nil
        pendingConfirmationResumeTrigger = nil
        pendingPassTrigger = nil
        accountState = .temporarilyUnavailable
        activeAccountHash = nil
        transientWaitReason = waitReason(for: error)
        if pollTask == nil {
            startPollLoop(generation: confirmGen)
        }
        scheduleRetry(for: error, generation: confirmGen)
        publishStatus()
    }

    public func recordingStoreReady() async {
        guard isEnabled else { return }
        schedulePass(trigger: .startup, generation: generation)
    }

    public func localMeetingsChanged() async {
        guard isEnabled else { return }
        schedulePass(trigger: .localChange, generation: generation)
    }

    public func localItemsChanged() async {
        guard isEnabled, itemSyncEnabled else { return }
        if let active = activeAccount(), !isHomeItemAccount(active) { return }
        schedulePass(trigger: .localChange, generation: generation)
    }

    /// Pauses `Item` sync while the owner is actively typing in an editor and resumes
    /// `itemTypingPauseSeconds` (10 s) after typing stops (U7, R10).
    public func setTypingActive(_ active: Bool) async {
        if typingActive == active { return }
        typingActive = active
        lastTypingActivityAt = now()
        if active {
            itemTypingTask?.cancel()
            itemTypingTask = nil
            itemTypingDeadline = nil
        } else if isEnabled, itemSyncEnabled, !recordingActive {
            if itemTypingPauseSeconds <= 0 {
                schedulePass(trigger: .itemTypingSettled, generation: generation)
            } else {
                scheduleItemTypingWake(
                    until: now().addingTimeInterval(itemTypingPauseSeconds),
                    generation: generation
                )
            }
        }
    }

    /// Records a typing keystroke/edit event so `Item` exchange waits until `itemTypingPauseSeconds`
    /// (10 s) have elapsed with no further typing (U7, R10).
    public func recordTypingActivity() async {
        lastTypingActivityAt = now()
        guard isEnabled, itemSyncEnabled, !recordingActive, !typingActive else { return }
        if itemTypingPauseSeconds <= 0 {
            schedulePass(trigger: .itemTypingSettled, generation: generation)
        } else {
            scheduleItemTypingWake(
                until: now().addingTimeInterval(itemTypingPauseSeconds),
                generation: generation
            )
        }
    }

    /// Returns the locally persisted 256-bit `Item` naming key for `accountHash`, if established (U3).
    public func itemNamingKey(forAccountHash accountHash: String) -> Data? {
        loadItemNamingKey(for: accountHash)
    }

    public func recordingBecameReady(noteID: UUID) async {
        guard isEnabled else { return }
        guard let loaded = try? database.syncMeetingWithReadyDigests(noteID) else {
            return
        }
        let existing = loaded.record
        guard (existing.origin == .own || (receivedMeetingEditsEnabled && existing.origin == .received && existing.revision > 0)),
              existing.stage != .needsUpdate else {
            return
        }
        if let active = activeAccount(),
           existing.accountHash != active,
           existing.accountHash != AppDatabase.pendingSyncAccountHash {
            return
        }
        if existing.stage == .synced {
            guard existing.deletedAt == nil else { return }
            guard let store = await recordingStore() else {
                schedulePass(trigger: .recordingReady, generation: generation)
                return
            }
            let localWriter = try? loadOrCreateWriterID()
            if existing.archive && !existing.writer.isEmpty && existing.writer != localWriter {
                return
            }
            // Single-transaction metadata-only check (SQLite `parts`, `packedAudio`, and recording
            // state digest — zero WAV disk reads and zero export package assembly) so launch
            // reconciliation across all synced meetings stays fast while still catching unsent
            // local edits, reprocessing, and audio timeline changes.
            let wantsAudioCheck = existing.origin == .own && (loaded.partsDigest == nil || !existing.archive)
            let readySnapshot: MeetingStore.RecordingReadySnapshot?
            if let recordingID = loaded.recordingID {
                readySnapshot = try? await store.recordingReadySnapshot(
                    for: recordingID,
                    includeAudioSnapshot: wantsAudioCheck
                )
            } else {
                readySnapshot = nil
            }
            let currentSig = readySnapshot?.partsSignature
            let storedSig = loaded.partsDigest
            let currentRecSig = readySnapshot?.recordingStateSignature
            let storedRecSig = loaded.recordingDigest
            if existing.origin == .own, let storedSig, storedSig != currentSig {
                if let recordingID = loaded.recordingID {
                    try? await store.clearPackedAudioVerification(for: [recordingID])
                }
                let nextStage: SyncMeetingStage = existing.revision > 0 ? .audioPending : .pending
                try? await database.updateSyncMeetingStage(noteID, stage: nextStage, now: now())
            } else {
                let needsAudio: Bool
                if existing.origin == .own && (storedSig == nil || !existing.archive) {
                    needsAudio = (try? await meetingNeedsAudioSync(
                        noteID: noteID,
                        recordingID: loaded.recordingID,
                        publishedAudio: existing.audioRefs,
                        store: store,
                        snapshot: readySnapshot?.audio,
                        isArchive: existing.archive
                    )) ?? false
                } else {
                    needsAudio = false
                }
                if needsAudio {
                    let nextStage: SyncMeetingStage = existing.revision > 0 ? .audioPending : .pending
                    try? await database.updateSyncMeetingStage(noteID, stage: nextStage, now: now())
                } else {
                    if storedSig == nil, let currentSig {
                        persistPartsDigest(currentSig, for: noteID)
                    }
                    if let storedRecSig {
                        if storedRecSig != currentRecSig {
                            if existing.origin == .received {
                                _ = try? await database.markSyncMeetingDirty(noteID, at: now(), includeReceived: true)
                            } else {
                                try? await database.updateSyncMeetingStage(noteID, stage: .pending, now: now())
                            }
                        } else {
                            return
                        }
                    } else {
                        // First check after upgrading from a build without `recording_digest`:
                        // compare content without forcing a format/minReader bump so an unedited
                        // format-1 or format-2 received meeting never uploads or raises `minReader`.
                        var unsentLocalEdit = false
                        if let recordingID = loaded.recordingID {
                            if existing.origin == .received && existing.format < SyncMeetingFormat.current {
                                if let acceptedAssignSHA = existing.lastAccepted?.recordingAssignmentsSHA256,
                                   let liveSnap = try? await store.exportSyncRecording(recordingID, unreadableParts: []),
                                   let liveFP = try? await store.recordingFingerprints(for: liveSnap) {
                                    let hasLocalFingerprints = !(liveSnap.tables["voiceFingerprints"] ?? []).isEmpty
                                    let hasEditStamps = (liveSnap.tables["assignments"] ?? []).contains {
                                        ($0["editedAt"] != nil && $0["editedAt"] != .null)
                                        || ($0["writer"] != nil && $0["writer"] != .null)
                                    } || (liveSnap.tables["voiceRejections"] ?? []).contains {
                                        ($0["editedAt"] != nil && $0["editedAt"] != .null)
                                        || ($0["writer"] != nil && $0["writer"] != .null)
                                    }
                                    let matchesAccepted = liveFP.assignmentsSHA256 == acceptedAssignSHA
                                        || (!hasEditStamps && liveFP.legacyAssignmentsSHA256 == acceptedAssignSHA)
                                    unsentLocalEdit = !matchesAccepted || hasLocalFingerprints
                                }
                            } else if !existing.contentSHA256.isEmpty,
                                      let writerID = localWriter {
                                let knownUnreadable = existing.origin == .received
                                    ? []
                                    : ((try? await store.knownUnreadableParts(for: recordingID)) ?? [])
                                let transfer = SyncMeetingTransfer(
                                    database: database,
                                    store: store,
                                    receivedMeetingEditsEnabled: receivedMeetingEditsEnabled,
                                    itemSyncEnabled: itemSyncEnabled,
                                    itemHomeAccountHash: itemSyncEnabled ? loadItemHomeAccountHash() : nil
                                )
                                if let exported = try? await transfer.exportPackage(
                                    noteID: noteID,
                                    writer: writerID,
                                    revision: existing.revision + 1,
                                    audio: existing.audioRefs,
                                    unreadableParts: knownUnreadable,
                                    recordSpeakerBaseline: false,
                                    format: existing.format,
                                    minReader: existing.minReader
                                ), exported.metadata.contentSHA256 != existing.contentSHA256 {
                                    unsentLocalEdit = true
                                }
                            }
                        }
                        if unsentLocalEdit {
                            if existing.origin == .received {
                                _ = try? await database.markSyncMeetingDirty(noteID, at: now(), includeReceived: true)
                            } else {
                                try? await database.updateSyncMeetingStage(noteID, stage: .pending, now: now())
                            }
                        } else {
                            if let currentRecSig {
                                persistRecordingDigest(currentRecSig, for: noteID)
                            }
                            return
                        }
                    }
                }
            }
        }
        schedulePass(trigger: .recordingReady, generation: generation)
    }

    public func systemDidWake() async {
        guard isEnabled else { return }
        schedulePass(trigger: .wake, generation: generation)
    }

    /// Pauses background sync and cancels in-flight background transfers immediately while a call is recording (AC4).
    /// Returns without blocking recording start; cooperative cancellation stops active packing/verification promptly.
    /// Resumes automatically when recording stops.
    public func setRecordingActive(_ active: Bool) async {
        if recordingActive == active { return }
        recordingActive = active
        if active {
            retryTask?.cancel()
            retryTask = nil
            coalesceTask?.cancel()
            coalesceTask = nil
            coalesceDeadline = nil
            itemTypingTask?.cancel()
            itemTypingTask = nil
            itemTypingDeadline = nil
            itemRefetchTask?.cancel()
            itemRefetchTask = nil
            itemRefetchDeadline = nil
            pendingPassTrigger = nil
            let downloads = cancelInFlightAudioDownloads()
            let activeArchive = activeArchiveTask
            activeArchive?.cancel()
            activeArchiveTask = nil
            let activePass = activePassTask
            activePass?.cancel()
            activePassTask = nil
            if activePass != nil || activeArchive != nil || !downloads.isEmpty {
                let previous = cancelledPassTask
                cancelledPassTask = Task {
                    await previous?.value
                    _ = await activeArchive?.result
                    await activePass?.value
                    for download in downloads {
                        _ = await download.result
                    }
                }
            }
        } else if isEnabled {
            let resumeTrigger: CloudSyncTrigger = deferredFetchDuringRecording ? .wake : .recordingReady
            deferredFetchDuringRecording = false
            schedulePass(trigger: resumeTrigger, generation: generation)
        }
    }

    /// Yields archive migration immediately while `ProcessingScheduler` is busy processing a meeting (R2, U4, AC4).
    /// Resumes archive migration automatically once processing finishes.
    public func setProcessingActive(_ active: Bool) async {
        if processingActive == active { return }
        processingActive = active
        if active {
            if let activeArchive = activeArchiveTask {
                activeArchive.cancel()
                activeArchiveTask = nil
                let previous = cancelledPassTask
                cancelledPassTask = Task {
                    await previous?.value
                    _ = await activeArchive.result
                }
            }
        } else if isEnabled && !recordingActive {
            schedulePass(trigger: .recordingReady, generation: generation)
        }
    }

    /// Downloads and verifies a single received track on demand for playback, bypassing the 1 GB
    /// automatic background download reserve (R4, AE1, AC3). Never downloads audio for a different
    /// or unconfirmed account (U14).
    public func downloadAudioOnDemand(recordingID: UUID, channel: Channel) async throws {
        guard isEnabled else { throw MeetingAudioError.audioNotDownloaded }
        let currentGen = generation
        guard let store = await recordingStore() else { throw MeetingAudioError.unavailable }

        let activeTransport = await resolvedTransport()
        guard isEnabled, generation == currentGen else { throw MeetingAudioError.audioNotDownloaded }

        let accountHash: String
        if let active = activeAccount() {
            accountHash = active
        } else {
            do {
                guard let resolved = try await resolveAccount(using: activeTransport, generation: currentGen) else {
                    throw MeetingAudioError.audioNotDownloaded
                }
                accountHash = resolved
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw MeetingAudioError.audioNotDownloaded
            }
        }
        guard isEnabled, generation == currentGen, activeAccount() == accountHash else {
            throw MeetingAudioError.audioNotDownloaded
        }

        let noteID = RecordingNote.id(recordingID)
        var syncRecord = try database.syncMeeting(noteID)
        if let existing = syncRecord, existing.accountHash != accountHash {
            throw MeetingAudioError.audioNotDownloaded
        }
        var targetRef = syncRecord?.audioRefs.first(where: { $0.channel == channel.rawValue })

        // If text arrived before audio metadata (Rev 1 -> Rev 2), try one quick fetch when not recording.
        if targetRef == nil && !recordingActive && isEnabled && generation == currentGen {
            _ = try? await performFetch(
                using: activeTransport,
                store: store,
                accountHash: accountHash,
                trigger: .manual,
                generation: currentGen
            )
            syncRecord = try database.syncMeeting(noteID)
            if let existing = syncRecord, existing.accountHash != accountHash {
                throw MeetingAudioError.audioNotDownloaded
            }
            targetRef = syncRecord?.audioRefs.first(where: { $0.channel == channel.rawValue })
        }

        guard let ref = targetRef else {
            throw MeetingAudioError.audioNotDownloaded
        }
        guard isEnabled, generation == currentGen, activeAccount() == accountHash else {
            throw MeetingAudioError.audioNotDownloaded
        }

        if let existing = try await store.packedAudio(for: recordingID, channel: channel),
           Self.isDownloadedPackedAudioReady(existing, matching: ref) {
            return
        }

        try await downloadAndInstallAudio(
            noteID: noteID,
            recordingID: recordingID,
            channel: channel,
            ref: ref,
            accountHash: accountHash,
            transport: activeTransport,
            store: store,
            trigger: .manual,
            generation: currentGen
        )
    }

    /// Runs one full serialized sync pass (fetch + upload) and waits for completion.
    /// Does nothing when sync is turned off (AC1) or while a call is actively recording (AC4).
    public func syncNow(trigger: CloudSyncTrigger = .manual) async {
        guard isEnabled, !recordingActive else { return }
        let currentGen = generation
        schedulePass(trigger: trigger, generation: currentGen)
        await waitForIdle()
    }

    /// Waits for any currently scheduled, confirming, or cancelling pass to settle (helpful in tests).
    public func waitForIdle() async {
        while true {
            if let confirming = activeAccountConfirmationTask {
                await confirming.value
                continue
            }
            if let cancelled = cancelledPassTask {
                cancelledPassTask = nil
                await cancelled.value
                continue
            }
            if let active = activePassTask {
                await active.value
                continue
            }
            break
        }
    }

    // MARK: - Account Transitions (U14)

    private func clearPendingAccountConfirmation() {
        activeAccountConfirmationTask?.cancel()
        activeAccountConfirmationTask = nil
        accountConfirmationPending = false
        pendingConfirmationPreviousHash = nil
        pendingConfirmationResumeTrigger = nil
    }

    private static func mergedTrigger(_ lhs: CloudSyncTrigger?, _ rhs: CloudSyncTrigger?) -> CloudSyncTrigger? {
        guard let lhs else { return rhs }
        guard let rhs else { return lhs }
        if includesFetch(lhs) && !includesFetch(rhs) { return lhs }
        return rhs
    }

    private func applySignedOut(resetTransportState: Bool, cancelActivePass: Bool = true) {
        if accountState == .signedOut && activeAccountHash == nil && !accountConfirmationPending && pollTask == nil && (!cancelActivePass || activePassTask == nil) {
            return
        }
        generation &+= 1
        clearPendingAccountConfirmation()
        cancelBackgroundTasks(includeActivePass: cancelActivePass)
        accountState = .signedOut
        activeAccountHash = nil
        transientWaitReason = CloudSyncStatus.signInRequiredMessage
        consecutiveRetryCount = 0
        retryNotBefore = nil
        quotaRetryNotBefore = nil
        itemQuotaRetryNotBefore = nil

        if resetTransportState {
            let previousCancelled = cancelledPassTask
            let currentTransport = transport
            let db = database
            let clock = now
            cancelledPassTask = Task {
                await previousCancelled?.value
                try? await db.recoverUploadingSyncMeetings(now: clock())
                if let currentTransport {
                    await currentTransport.resetState()
                } else {
                    try? db.setSyncStateValue(nil, forKey: Self.engineStateKey)
                }
            }
        }
        emitLog(.init(kind: .accountSignedOut))
        publishStatus()
    }

    private func applyRestricted(cancelActivePass: Bool = true) {
        if accountState == .restricted && activeAccountHash == nil && !accountConfirmationPending && pollTask == nil && (!cancelActivePass || activePassTask == nil) {
            return
        }
        generation &+= 1
        clearPendingAccountConfirmation()
        cancelBackgroundTasks(includeActivePass: cancelActivePass)
        accountState = .restricted
        activeAccountHash = nil
        transientWaitReason = CloudSyncStatus.restrictedAccountMessage
        consecutiveRetryCount = 0
        retryNotBefore = nil
        quotaRetryNotBefore = nil
        itemQuotaRetryNotBefore = nil
        emitLog(.init(kind: .accountRestricted))
        publishStatus()
    }

    private func applyAccountSwitch(to currentHash: String, previousHash: String? = nil) async {
        if accountState == .available(accountHash: currentHash),
           activeAccountHash == currentHash,
           loadLastAccountHash() == currentHash {
            return
        }
        generation &+= 1
        let newGen = generation
        clearPendingAccountConfirmation()
        cancelBackgroundTasks(includeActivePass: true)
        let prior = previousHash ?? loadLastAccountHash()
        accountState = .available(accountHash: currentHash)
        activeAccountHash = currentHash
        if let prior, !prior.isEmpty {
            persistArchiveAccountHashIfUnset(prior)
        }
        if itemSyncEnabled {
            ensureItemHomeAccountHash(confirmedAccountHash: prior ?? currentHash)
            if !database.isItemSyncTrackingEnabled {
                try? database.configureItemSyncTracking(enabled: true)
            }
        }
        persistLastAccountHash(currentHash)
        loadPersistedNeedsUpdate(for: currentHash)
        transientWaitReason = nil
        consecutiveRetryCount = 0
        retryNotBefore = nil
        quotaRetryNotBefore = nil
        itemQuotaRetryNotBefore = nil

        let previousCancelled = cancelledPassTask
        let currentTransport = transport
        let db = database
        let clock = now
        cancelledPassTask = Task {
            await previousCancelled?.value
            try? await db.recoverUploadingSyncMeetings(now: clock())
            if let currentTransport {
                await currentTransport.resetState()
            } else {
                try? db.setSyncStateValue(nil, forKey: Self.engineStateKey)
            }
        }

        emitLog(.init(kind: .accountSwitched))
        publishStatus()
        _ = try? await database.claimPendingAccountSyncMeetings(for: currentHash, now: now())
        guard isEnabled, generation == newGen else { return }
        startPollLoop(generation: newGen)
        schedulePass(trigger: .accountChange, generation: newGen)
    }

    private func applySignInSameOrInitialAccount(_ currentHash: String) async {
        generation &+= 1
        let newGen = generation
        clearPendingAccountConfirmation()
        cancelBackgroundTasks(includeActivePass: true)
        let hadPriorAccount = loadLastAccountHash() != nil
        accountState = .available(accountHash: currentHash)
        activeAccountHash = currentHash
        persistArchiveAccountHashIfUnset(currentHash)
        if itemSyncEnabled {
            ensureItemHomeAccountHash(confirmedAccountHash: currentHash)
            if !database.isItemSyncTrackingEnabled {
                try? database.configureItemSyncTracking(enabled: true)
            }
        }
        persistLastAccountHash(currentHash)
        loadPersistedNeedsUpdate(for: currentHash, migrateLegacy: !hadPriorAccount)
        transientWaitReason = nil
        consecutiveRetryCount = 0
        retryNotBefore = nil
        quotaRetryNotBefore = nil
        itemQuotaRetryNotBefore = nil

        emitLog(.init(kind: .accountSignedIn))
        publishStatus()
        _ = try? await database.claimPendingAccountSyncMeetings(for: currentHash, now: now())
        guard isEnabled, generation == newGen else { return }
        startPollLoop(generation: newGen)
        schedulePass(trigger: .accountChange, generation: newGen)
    }

    private func resolveAccount(
        using transport: any CloudSyncTransport,
        generation currentGen: UInt64
    ) async throws -> String? {
        let state = try await transport.currentAccount()
        guard isEnabled, generation == currentGen, !Task.isCancelled else { return nil }
        switch state {
        case .signedOut:
            try? await database.recoverUploadingSyncMeetings(now: now())
            await transport.resetState()
            applySignedOut(resetTransportState: false, cancelActivePass: false)
            return nil

        case .restricted:
            applyRestricted(cancelActivePass: false)
            return nil

        case .temporarilyUnavailable:
            accountState = .temporarilyUnavailable
            activeAccountHash = nil
            throw CloudSyncTransportError(
                domain: "ck",
                code: CKError.accountTemporarilyUnavailable.rawValue,
                category: .accountTemporarilyUnavailable
            )

        case .available(let accountHash):
            guard !accountHash.isEmpty else {
                accountState = .temporarilyUnavailable
                activeAccountHash = nil
                throw CloudSyncTransportError(
                    domain: "ck",
                    code: CKError.accountTemporarilyUnavailable.rawValue,
                    category: .accountTemporarilyUnavailable
                )
            }
            let lastKnown = loadLastAccountHash()
            if lastKnown == nil {
                persistArchiveAccountHashIfUnset(accountHash)
                if itemSyncEnabled {
                    ensureItemHomeAccountHash(confirmedAccountHash: accountHash)
                    if !database.isItemSyncTrackingEnabled {
                        try? database.configureItemSyncTracking(enabled: true)
                    }
                }
                persistLastAccountHash(accountHash)
                accountState = .available(accountHash: accountHash)
                activeAccountHash = accountHash
                loadPersistedNeedsUpdate(for: accountHash, migrateLegacy: true)
                emitLog(.init(kind: .accountSignedIn))
                if pollTask == nil {
                    startPollLoop(generation: currentGen)
                }
                publishStatus()
            } else if lastKnown != accountHash {
                // Account changed while offline or before an explicit event fired (U14, AC2, AC3).
                if let lastKnown, !lastKnown.isEmpty {
                    persistArchiveAccountHashIfUnset(lastKnown)
                }
                if itemSyncEnabled {
                    ensureItemHomeAccountHash(confirmedAccountHash: lastKnown)
                    if !database.isItemSyncTrackingEnabled {
                        try? database.configureItemSyncTracking(enabled: true)
                    }
                }
                try? await database.recoverUploadingSyncMeetings(now: now())
                await transport.resetState()
                persistLastAccountHash(accountHash)
                accountState = .available(accountHash: accountHash)
                activeAccountHash = accountHash
                loadPersistedNeedsUpdate(for: accountHash)
                transientWaitReason = nil
                consecutiveRetryCount = 0
                retryNotBefore = nil
                quotaRetryNotBefore = nil
                quotaRetryTask?.cancel()
                quotaRetryTask = nil
                itemQuotaRetryNotBefore = nil
                itemQuotaRetryTask?.cancel()
                itemQuotaRetryTask = nil
                emitLog(.init(kind: .accountSwitched))
                if pollTask == nil {
                    startPollLoop(generation: currentGen)
                }
                publishStatus()
            } else if accountState != .available(accountHash: accountHash) || activeAccountHash != accountHash {
                persistArchiveAccountHashIfUnset(accountHash)
                if itemSyncEnabled {
                    ensureItemHomeAccountHash(confirmedAccountHash: accountHash)
                    if !database.isItemSyncTrackingEnabled {
                        try? database.configureItemSyncTracking(enabled: true)
                    }
                }
                accountState = .available(accountHash: accountHash)
                activeAccountHash = accountHash
                loadPersistedNeedsUpdate(for: accountHash)
                if transientWaitReason == CloudSyncStatus.signInRequiredMessage
                    || transientWaitReason == CloudSyncStatus.restrictedAccountMessage {
                    transientWaitReason = nil
                }
                emitLog(.init(kind: .accountSignedIn))
                if pollTask == nil {
                    startPollLoop(generation: currentGen)
                }
                publishStatus()
            } else if itemSyncEnabled {
                ensureItemHomeAccountHash(confirmedAccountHash: accountHash)
                if !database.isItemSyncTrackingEnabled {
                    try? database.configureItemSyncTracking(enabled: true)
                }
            }
            guard isEnabled, generation == currentGen, !Task.isCancelled else { return nil }
            _ = try? await database.claimPendingAccountSyncMeetings(for: accountHash, now: now())
            return accountHash
        }
    }

    // MARK: - Background scheduling

    @discardableResult
    private func cancelInFlightAudioDownloads() -> [Task<Void, Error>] {
        let tasks = Array(inFlightAudioDownloads.values)
        for task in tasks {
            task.cancel()
        }
        inFlightAudioDownloads.removeAll()
        return tasks
    }

    private func cancelBackgroundTasks(includeActivePass: Bool = true) {
        pollTask?.cancel()
        pollTask = nil
        retryTask?.cancel()
        retryTask = nil
        coalesceTask?.cancel()
        coalesceTask = nil
        coalesceDeadline = nil
        itemTypingTask?.cancel()
        itemTypingTask = nil
        itemTypingDeadline = nil
        itemRefetchTask?.cancel()
        itemRefetchTask = nil
        itemRefetchDeadline = nil
        deferredFetchDuringRecording = false
        quotaRetryTask?.cancel()
        quotaRetryTask = nil
        itemQuotaRetryTask?.cancel()
        itemQuotaRetryTask = nil
        let downloads = cancelInFlightAudioDownloads()
        let activeArchive = includeActivePass ? activeArchiveTask : nil
        if includeActivePass {
            activeArchiveTask?.cancel()
            activeArchiveTask = nil
        }
        let activeToCancel = includeActivePass ? activePassTask : nil
        if includeActivePass {
            activePassTask?.cancel()
            activePassTask = nil
            activePassTrigger = nil
        }
        if activeToCancel != nil || activeArchive != nil || !downloads.isEmpty {
            let previous = cancelledPassTask
            cancelledPassTask = Task {
                await previous?.value
                _ = await activeArchive?.result
                await activeToCancel?.value
                for download in downloads {
                    _ = await download.result
                }
            }
        }
        pendingPassTrigger = nil
    }

    private func startPollLoop(generation currentGen: UInt64) {
        pollTask?.cancel()
        let interval = pollInterval
        let sleeper = sleep
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await sleeper(interval)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                await self.pollTick(generation: currentGen)
            }
        }
    }

    private func pollTick(generation currentGen: UInt64) async {
        guard isEnabled, generation == currentGen else { return }
        schedulePass(trigger: .poll, generation: currentGen)
    }

    private static func includesFetch(_ trigger: CloudSyncTrigger) -> Bool {
        trigger != .recordingReady
            && trigger != .localChange
            && trigger != .editCoalesced
            && trigger != .itemTypingSettled
            && trigger != .itemRefetch
    }

    private func shouldFetch(for trigger: CloudSyncTrigger) -> Bool {
        Self.includesFetch(trigger)
    }

    private func schedulePass(trigger: CloudSyncTrigger, generation currentGen: UInt64) {
        guard isEnabled, generation == currentGen else { return }
        if accountConfirmationPending {
            pendingPassTrigger = Self.mergedTrigger(pendingPassTrigger, trigger)
            return
        }
        if recordingActive {
            if shouldFetch(for: trigger) {
                deferredFetchDuringRecording = true
            }
            return
        }
        if activePassTask != nil {
            pendingPassTrigger = Self.mergedTrigger(pendingPassTrigger, trigger)
            return
        }
        let previous = cancelledPassTask
        cancelledPassTask = nil
        activePassGeneration = currentGen
        activePassTrigger = trigger
        activePassTask = Task { [weak self] in
            guard let self else { return }
            await self.runPassLoop(initialTrigger: trigger, generation: currentGen, previousTask: previous)
        }
    }

    private func runPassLoop(initialTrigger: CloudSyncTrigger, generation currentGen: UInt64, previousTask: Task<Void, Never>?) async {
        if let previousTask {
            await previousTask.value
            try? await database.recoverUploadingSyncMeetings(now: now())
        }
        var nextTrigger: CloudSyncTrigger? = initialTrigger
        while let trigger = nextTrigger, isEnabled, !recordingActive, !accountConfirmationPending, generation == currentGen, !Task.isCancelled {
            activePassTrigger = trigger
            pendingPassTrigger = nil
            await runPass(trigger: trigger, generation: currentGen)
            nextTrigger = pendingPassTrigger
        }
        if activePassGeneration == currentGen {
            activePassTask = nil
            activePassTrigger = nil
        }
    }

    private func runPass(trigger: CloudSyncTrigger, generation currentGen: UInt64) async {
        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }

        // U14: Startup, explicit toggle-on, or manual sync clears quota wait cooldown so queued
        // meetings retry immediately on launch.
        if trigger == .startup || trigger == .toggleOn || trigger == .manual {
            quotaRetryNotBefore = nil
            quotaRetryTask?.cancel()
            quotaRetryTask = nil
            itemQuotaRetryNotBefore = nil
            itemQuotaRetryTask?.cancel()
            itemQuotaRetryTask = nil
        }
        if let deadline = retryNotBefore {
            let remaining = deadline.timeIntervalSince(now())
            if remaining > 0 {
                if retryTask == nil {
                    scheduleRetryWake(after: remaining, generation: currentGen)
                }
                return
            }
            retryNotBefore = nil
        }

        let store = await recordingStore()
        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
        if expectsRecordingStore && store == nil {
            return
        }
        if let store, trigger == .startup || trigger == .toggleOn {
            await sweepStaleArchivePackedAudio(store: store, includeDirectoryScan: true)
            didSweepArchivePackedAudio = true
        }

        let activeTransport = await resolvedTransport()
        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }

        // 0. Verify active iCloud account before any fetch or upload (U14, AC1, AC2, AC3).
        let accountHash: String
        do {
            guard let resolved = try await resolveAccount(using: activeTransport, generation: currentGen) else {
                return
            }
            accountHash = resolved
        } catch is CancellationError {
            guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
            let error = CloudSyncTransportError(
                domain: "ck",
                code: CKError.accountTemporarilyUnavailable.rawValue,
                category: .accountTemporarilyUnavailable
            )
            transientWaitReason = waitReason(for: error)
            if pollTask == nil {
                startPollLoop(generation: currentGen)
            }
            scheduleRetry(for: error, generation: currentGen)
            publishStatus()
            return
        } catch {
            guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
            let classified = CloudSyncTransportError.classify(error)
            if classified.category == .notAuthenticated {
                await activeTransport.resetState()
                applySignedOut(resetTransportState: false, cancelActivePass: false)
                return
            }
            transientWaitReason = waitReason(for: classified)
            if pollTask == nil {
                startPollLoop(generation: currentGen)
            }
            scheduleRetry(for: classified, generation: currentGen)
            publishStatus()
            return
        }

        var encounteredRetryableError: CloudSyncTransportError?
        var encounteredWaitReason: String?
        didResetKeysInCurrentPass = false
        quotaExceededInCurrentPass = false
        itemQuotaExceededInCurrentPass = false
        failedTextDrainNoteIDsInCurrentPass.removeAll()
        deferredFetchFailureNoteIDsInCurrentPass.removeAll()
        deferredDirtyPeopleNoteIDsInCurrentPass.removeAll()
        deferAllDirtyPeopleUploadsInCurrentPass = false

        // 0. Resolve any renamed/deleted people into dirty own meetings referencing them in recordings.sqlite.
        if let store {
            if case .retryWithBackoff = await drainDirtyPeople(store: store, generation: currentGen) {
                if encounteredRetryableError == nil {
                    encounteredRetryableError = CloudSyncTransportError(
                        domain: "drainDirtyPeople",
                        code: 1,
                        category: .networkTransient
                    )
                }
            }
        }

        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }

        // 1. Fetch incoming changes (skipped when triggered solely by local recording/edit events).
        var didFetchInCurrentPass = false
        var fetchFailedInCurrentPass = false
        var fetchDeferredInCurrentPass = false
        if shouldFetch(for: trigger) {
            do {
                let committed = try await performFetch(
                    using: activeTransport,
                    store: store,
                    accountHash: accountHash,
                    trigger: trigger,
                    generation: currentGen
                )
                didFetchInCurrentPass = committed
                fetchDeferredInCurrentPass = !committed
            } catch is CancellationError {
                return
            } catch {
                fetchFailedInCurrentPass = true
                guard isEnabled, generation == currentGen, !Task.isCancelled else { return }
                let classified = CloudSyncTransportError.classify(error)
                emitLog(.init(
                    kind: .fetchFailed,
                    errorDomain: classified.domain,
                    errorCode: classified.code,
                    errorCategory: classified.category,
                    triggerCode: trigger.rawValue
                ))
                if classified.category == .userDeletedZone {
                    await handleUserDeletedZone(using: activeTransport, trigger: trigger)
                    return
                }
                if classified.category == .notAuthenticated {
                    await activeTransport.resetState()
                    applySignedOut(resetTransportState: false, cancelActivePass: false)
                    return
                }
                if classified.category == .quotaExceeded {
                    scheduleQuotaRetry(for: classified, generation: currentGen)
                    publishStatus()
                    return
                }
                if classified.isRetryable {
                    encounteredRetryableError = classified
                }
                encounteredWaitReason = waitReason(for: classified)
            }
        }

        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }

        // 1.5. Drain durably held `Item` records (deferred during typing or restart) and re-fetch any
        //      corrupted `Item` records individually with backoff without blocking meetings (U1, U7).
        if isItemSyncAllowed(for: accountHash, generation: currentGen) {
            do {
                try await drainDeferredItems(
                    accountHash: accountHash,
                    trigger: trigger,
                    generation: currentGen
                )
                try await drainItemRefetchQueue(
                    using: activeTransport,
                    store: store,
                    accountHash: accountHash,
                    trigger: trigger,
                    generation: currentGen
                )
            } catch is CancellationError {
                return
            } catch {
                guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
                let classified = CloudSyncTransportError.classify(error)
                emitLog(.init(
                    kind: .fetchFailed,
                    errorDomain: classified.domain,
                    errorCode: classified.code,
                    errorCategory: classified.category,
                    triggerCode: trigger.rawValue
                ))
                if classified.category == .userDeletedZone {
                    await handleUserDeletedZone(using: activeTransport, trigger: trigger)
                    return
                }
                if classified.category == .notAuthenticated {
                    await activeTransport.resetState()
                    applySignedOut(resetTransportState: false, cancelActivePass: false)
                    return
                }
                if classified.isRetryable && encounteredRetryableError == nil {
                    encounteredRetryableError = classified
                }
                if encounteredWaitReason == nil {
                    encounteredWaitReason = waitReason(for: classified)
                }
            }
        }

        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }

        // 2. Drain pending own text uploads newest-first before audio so text never waits for audio (U8, U10),
        //    respecting 1-hour quota cooldown (U14, AC4).
        var attemptedUploads = false
        let inQuotaCooldown: Bool
        if let quotaDeadline = quotaRetryNotBefore {
            let remaining = quotaDeadline.timeIntervalSince(now())
            if remaining > 0 {
                if quotaRetryTask == nil {
                    scheduleQuotaRetryWake(after: remaining, generation: currentGen)
                }
                inQuotaCooldown = true
            } else {
                quotaRetryNotBefore = nil
                inQuotaCooldown = false
            }
        } else {
            inQuotaCooldown = false
        }

        if !inQuotaCooldown {
            if let store {
                await requeueModifiedOwnAudioMeetings(accountHash: accountHash, store: store)
            }
            attemptedUploads = true
            do {
                try await performUploads(
                    using: activeTransport,
                    store: store,
                    accountHash: accountHash,
                    trigger: trigger,
                    generation: currentGen
                )
            } catch is CancellationError {
                return
            } catch {
                guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
                let classified = CloudSyncTransportError.classify(error)
                emitLog(.init(
                    kind: .uploadFailed,
                    errorDomain: classified.domain,
                    errorCode: classified.code,
                    errorCategory: classified.category,
                    triggerCode: trigger.rawValue
                ))
                if classified.category == .userDeletedZone {
                    await handleUserDeletedZone(using: activeTransport, trigger: trigger)
                    return
                }
                if classified.category == .notAuthenticated {
                    await activeTransport.resetState()
                    applySignedOut(resetTransportState: false, cancelActivePass: false)
                    return
                }
                if classified.category == .quotaExceeded {
                    scheduleQuotaRetry(for: classified, generation: currentGen)
                } else {
                    if classified.isRetryable && encounteredRetryableError == nil {
                        encounteredRetryableError = classified
                    }
                    if encounteredWaitReason == nil {
                        encounteredWaitReason = waitReason(for: classified)
                    }
                }
            }
        }

        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }

        // 2.5. Upload pending `Item` records (people, companies, labels, spaces, ownerEmails) using the
        //      shared per-account HMAC key, yielding to active typing and 10 s quiet window (U1, U3, U7, U15).
        //      Item quota cooldown is isolated from meeting text/audio uploads.
        var attemptedItemUploads = false
        let inItemQuotaCooldown: Bool
        if let itemQuotaDeadline = itemQuotaRetryNotBefore {
            let remaining = itemQuotaDeadline.timeIntervalSince(now())
            if remaining > 0 {
                if itemQuotaRetryTask == nil {
                    scheduleItemQuotaRetryWake(after: remaining, generation: currentGen)
                }
                inItemQuotaCooldown = true
            } else {
                itemQuotaRetryNotBefore = nil
                inItemQuotaCooldown = false
            }
        } else {
            inItemQuotaCooldown = false
        }

        if isItemSyncAllowed(for: accountHash, generation: currentGen), !inItemQuotaCooldown, !inQuotaCooldown, !quotaExceededInCurrentPass {
            attemptedItemUploads = true
            do {
                if let perItemError = try await performItemUploads(
                    using: activeTransport,
                    store: store,
                    accountHash: accountHash,
                    trigger: trigger,
                    generation: currentGen
                ), encounteredWaitReason == nil {
                    encounteredWaitReason = waitReason(for: perItemError)
                }
            } catch is CancellationError {
                return
            } catch {
                guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
                let classified = CloudSyncTransportError.classify(error)
                emitLog(.init(
                    kind: .itemUploadFailed,
                    errorDomain: classified.domain,
                    errorCode: classified.code,
                    errorCategory: classified.category,
                    triggerCode: trigger.rawValue
                ))
                if classified.category == .userDeletedZone {
                    await handleUserDeletedZone(using: activeTransport, trigger: trigger)
                    return
                }
                if classified.category == .notAuthenticated {
                    await activeTransport.resetState()
                    applySignedOut(resetTransportState: false, cancelActivePass: false)
                    return
                }
                if classified.category == .quotaExceeded {
                    scheduleItemQuotaRetry(for: classified, generation: currentGen)
                } else {
                    if classified.isRetryable && encounteredRetryableError == nil {
                        encounteredRetryableError = classified
                    }
                    if encounteredWaitReason == nil {
                        encounteredWaitReason = waitReason(for: classified)
                    }
                }
            }
        }

        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }

        // 3. Pack, upload, readback-verify, and publish verified audio for own new meetings newest-first (U10, U14).
        if let store, !inQuotaCooldown, !quotaExceededInCurrentPass {
            do {
                try await performAudioUploads(
                    using: activeTransport,
                    store: store,
                    accountHash: accountHash,
                    trigger: trigger,
                    generation: currentGen
                )
            } catch is CancellationError {
                return
            } catch {
                guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
                let classified = CloudSyncTransportError.classify(error)
                emitLog(.init(
                    kind: .audioUploadFailed,
                    errorDomain: classified.domain,
                    errorCode: classified.code,
                    errorCategory: classified.category,
                    triggerCode: trigger.rawValue
                ))
                if classified.category == .userDeletedZone {
                    await handleUserDeletedZone(using: activeTransport, trigger: trigger)
                    return
                }
                if classified.category == .notAuthenticated {
                    await activeTransport.resetState()
                    applySignedOut(resetTransportState: false, cancelActivePass: false)
                    return
                }
                if classified.category == .quotaExceeded {
                    scheduleQuotaRetry(for: classified, generation: currentGen)
                } else {
                    if classified.isRetryable && encounteredRetryableError == nil {
                        encounteredRetryableError = classified
                    }
                    if encounteredWaitReason == nil {
                        encounteredWaitReason = waitReason(for: classified)
                    }
                }
            }
        }

        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }

        // 4. Delete superseded `Audio` records only after their replacement `Meeting` revision is saved (U10, U14)
        //    and only when server state has been freshly fetched (never delete on stale state after a failed or deferred fetch).
        if !fetchFailedInCurrentPass && !fetchDeferredInCurrentPass {
            do {
                try await performAudioDeletions(
                    using: activeTransport,
                    store: store,
                    accountHash: accountHash,
                    needsPreDeleteFetch: !didFetchInCurrentPass || attemptedUploads,
                    trigger: trigger,
                    generation: currentGen
                )
            } catch is CancellationError {
                return
            } catch {
                guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
                let classified = CloudSyncTransportError.classify(error)
                emitLog(.init(
                    kind: .audioDeleteFailed,
                    errorDomain: classified.domain,
                    errorCode: classified.code,
                    errorCategory: classified.category,
                    triggerCode: trigger.rawValue
                ))
                if classified.category == .userDeletedZone {
                    await handleUserDeletedZone(using: activeTransport, trigger: trigger)
                    return
                }
                if classified.category == .notAuthenticated {
                    await activeTransport.resetState()
                    applySignedOut(resetTransportState: false, cancelActivePass: false)
                    return
                }
                if classified.isRetryable && encounteredRetryableError == nil {
                    encounteredRetryableError = classified
                }
                if encounteredWaitReason == nil {
                    encounteredWaitReason = waitReason(for: classified)
                }
            }
        }

        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }

        // 5. Download received meeting audio newest-first for active account while keeping >= 1 GB free (R4, AE1, U10, U11, U14).
        if let store {
            do {
                try await performAudioDownloads(
                    using: activeTransport,
                    store: store,
                    accountHash: accountHash,
                    trigger: trigger,
                    generation: currentGen
                )
            } catch is CancellationError {
                return
            } catch {
                guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
                let classified = CloudSyncTransportError.classify(error)
                emitLog(.init(
                    kind: .audioDownloadFailed,
                    errorDomain: classified.domain,
                    errorCode: classified.code,
                    errorCategory: classified.category,
                    triggerCode: trigger.rawValue
                ))
                if classified.category == .userDeletedZone {
                    await handleUserDeletedZone(using: activeTransport, trigger: trigger)
                    return
                }
                if classified.category == .notAuthenticated {
                    await activeTransport.resetState()
                    applySignedOut(resetTransportState: false, cancelActivePass: false)
                    return
                }
                if classified.isRetryable && encounteredRetryableError == nil {
                    encounteredRetryableError = classified
                }
                if encounteredWaitReason == nil {
                    encounteredWaitReason = waitReason(for: classified)
                }
            }
        }

        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }

        // 6. Migrate old local meetings one at a time, newest-first, strictly after new meetings (U1-U6, U9).
        if !inQuotaCooldown, !quotaExceededInCurrentPass, !processingActive,
           isArchiveAllowed(for: accountHash) {
            let allowArchiveAudioDeletions = !fetchFailedInCurrentPass && !fetchDeferredInCurrentPass
            let archiveTask = Task<Void, Error> { [weak self] in
                guard let self else { return }
                try await self.performArchiveMigration(
                    using: activeTransport,
                    store: store,
                    accountHash: accountHash,
                    allowAudioDeletions: allowArchiveAudioDeletions,
                    trigger: trigger,
                    generation: currentGen
                )
            }
            activeArchiveTask = archiveTask
            let archiveResult = await withTaskCancellationHandler {
                await archiveTask.result
            } onCancel: {
                archiveTask.cancel()
            }
            if activeArchiveTask == archiveTask {
                activeArchiveTask = nil
            }
            if case .failure(let error) = archiveResult {
                if error is CancellationError {
                    guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
                    // Yielded cleanly to processingActive; leave pass status clean.
                } else {
                    guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
                    let classified = CloudSyncTransportError.classify(error)
                    emitLog(.init(
                        kind: .audioUploadFailed,
                        errorDomain: classified.domain,
                        errorCode: classified.code,
                        errorCategory: classified.category,
                        triggerCode: trigger.rawValue
                    ))
                    if classified.category == .userDeletedZone {
                        await handleUserDeletedZone(using: activeTransport, trigger: trigger)
                        return
                    }
                    if classified.category == .notAuthenticated {
                        await activeTransport.resetState()
                        applySignedOut(resetTransportState: false, cancelActivePass: false)
                        return
                    }
                    if classified.category == .quotaExceeded {
                        scheduleQuotaRetry(for: classified, generation: currentGen)
                    } else {
                        if classified.isRetryable && encounteredRetryableError == nil {
                            encounteredRetryableError = classified
                        }
                        if encounteredWaitReason == nil {
                            encounteredWaitReason = waitReason(for: classified)
                        }
                    }
                }
            }
        }

        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }

        if attemptedUploads && !quotaExceededInCurrentPass && encounteredRetryableError == nil && encounteredWaitReason == nil {
            quotaRetryNotBefore = nil
            quotaRetryTask?.cancel()
            quotaRetryTask = nil
        }
        if attemptedItemUploads && !itemQuotaExceededInCurrentPass && encounteredRetryableError == nil && encounteredWaitReason == nil {
            itemQuotaRetryNotBefore = nil
            itemQuotaRetryTask?.cancel()
            itemQuotaRetryTask = nil
        }

        if let retryable = encounteredRetryableError {
            transientWaitReason = encounteredWaitReason ?? waitReason(for: retryable)
            scheduleRetry(for: retryable, generation: currentGen)
        } else if let waitReason = encounteredWaitReason {
            transientWaitReason = waitReason
            retryNotBefore = nil
            retryTask?.cancel()
            retryTask = nil
        } else if quotaExceededInCurrentPass || quotaRetryNotBefore != nil || itemQuotaExceededInCurrentPass || itemQuotaRetryNotBefore != nil {
            consecutiveRetryCount = 0
            retryNotBefore = nil
            retryTask?.cancel()
            retryTask = nil
            transientWaitReason = CloudSyncStatus.storageFullMessage
        } else {
            consecutiveRetryCount = 0
            retryNotBefore = nil
            transientWaitReason = nil
            retryTask?.cancel()
            retryTask = nil
        }
        publishStatus()
    }

    // MARK: - Key Reset & Remote Data Deletion (U14)

    private func handleEncryptedDataReset(
        accountHash: String,
        using transport: any CloudSyncTransport,
        store: MeetingStore?,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws {
        guard isConfirmedAccount(accountHash, generation: currentGen) else { throw CancellationError() }
        emitLog(.init(kind: .encryptedDataReset, triggerCode: trigger.rawValue))
        failedTextDrainNoteIDsInCurrentPass.removeAll()
        deferredFetchFailureNoteIDsInCurrentPass.removeAll()
        deferredDirtyPeopleNoteIDsInCurrentPass.removeAll()
        deferAllDirtyPeopleUploadsInCurrentPass = false
        await transport.resetState()
        guard isConfirmedAccount(accountHash, generation: currentGen) else { throw CancellationError() }

        // U14 / AC5: Durably re-queue all own meetings for this account and restart the 7-day
        // verification countdown BEFORE recreating zones so a transient network failure during
        // `ensureZones()` can never lose the re-upload queue.
        let requeued = try await database.requeueOwnSyncMeetingsAfterKeyReset(accountHash: accountHash, now: now())
        guard isConfirmedAccount(accountHash, generation: currentGen) else { throw CancellationError() }
        if let store, !requeued.recordingIDs.isEmpty {
            try? await store.clearPackedAudioVerification(for: requeued.recordingIDs)
            guard isConfirmedAccount(accountHash, generation: currentGen) else { throw CancellationError() }
        }
        if isItemSyncAllowed(for: accountHash, generation: currentGen) {
            try database.requeueSyncItemsAfterKeyReset(accountHash: accountHash, now: now())
        }

        // Clear any stale quota cooldown so re-uploads start immediately into the recreated zone.
        quotaRetryNotBefore = nil
        quotaRetryTask?.cancel()
        quotaRetryTask = nil
        itemQuotaRetryNotBefore = nil
        itemQuotaRetryTask?.cancel()
        itemQuotaRetryTask = nil
        itemRefetchTask?.cancel()
        itemRefetchTask = nil
        itemRefetchDeadline = nil

        guard isConfirmedAccount(accountHash, generation: currentGen) else { throw CancellationError() }
        try await transport.ensureZones()
        guard isConfirmedAccount(accountHash, generation: currentGen) else { throw CancellationError() }
        emitLog(.init(kind: .zonesEnsured, triggerCode: trigger.rawValue))
    }

    private func handleUserDeletedZone(
        using transport: any CloudSyncTransport,
        trigger: CloudSyncTrigger
    ) async {
        // U14: When the owner deletes app data in iCloud Settings, turn sync OFF
        // without touching any local meetings, words, or audio files.
        let targetAccount = activeAccountHash ?? loadLastAccountHash()
        generation &+= 1
        clearPendingAccountConfirmation()
        isEnabled = false
        disabledByRemoteDeletion = true
        cancelBackgroundTasks(includeActivePass: false)
        if let targetAccount, isHomeItemAccount(targetAccount) {
            // Clear stale item naming key and server baselines/archives while keeping untouched
            // items clean (`markAllDirty: false`) so edits after re-enabling sync negotiate a
            // fresh insert-only naming key cleanly without hitting stale server change tags.
            try? database.requeueSyncItemsAfterKeyReset(
                accountHash: targetAccount,
                markAllDirty: false,
                preserveDeferredItems: false,
                now: now()
            )
        }
        accountState = nil
        activeAccountHash = nil
        transientWaitReason = nil
        consecutiveRetryCount = 0
        retryNotBefore = nil
        quotaRetryNotBefore = nil
        itemQuotaRetryNotBefore = nil
        try? await database.recoverUploadingSyncMeetings(now: now())
        await transport.resetState()
        emitLog(.init(kind: .userDeletedZone, triggerCode: trigger.rawValue))
        publishStatus()
    }

    // MARK: - Fetch

    @discardableResult
    private func performFetch(
        using transport: any CloudSyncTransport,
        store: MeetingStore?,
        accountHash: String,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64,
        forceReset: Bool = false
    ) async throws -> Bool {
        guard isEnabled, generation == currentGen, !Task.isCancelled else { return false }
        if recordingActive {
            deferredFetchDuringRecording = true
            return false
        }
        let resetForSchema = forceReset || needsSchemaResetFetch(for: accountHash)
        if resetForSchema && !forceReset {
            emitLog(.init(kind: .fetchResetForSchema, format: supportedFormat, triggerCode: trigger.rawValue))
        }

        let batch: CloudSyncFetchBatch
        do {
            batch = try await transport.fetchChanges(resetState: resetForSchema)
        } catch let error as CloudSyncTransportError where error.category == .encryptedDataReset {
            guard isConfirmedAccount(accountHash, generation: currentGen) else { throw CancellationError() }
            guard !didResetKeysInCurrentPass else { throw error }
            didResetKeysInCurrentPass = true
            try await handleEncryptedDataReset(accountHash: accountHash, using: transport, store: store, trigger: trigger, generation: currentGen)
            batch = try await transport.fetchChanges(resetState: true)
        }

        if recordingActive {
            deferredFetchDuringRecording = true
            await transport.rollbackFetchState()
            return false
        }
        guard isConfirmedAccount(accountHash, generation: currentGen) else {
            await transport.rollbackFetchState()
            return false
        }

        let writerID: String
        do {
            writerID = try loadOrCreateWriterID()
        } catch {
            await transport.rollbackFetchState()
            throw error
        }
        let transfer = SyncMeetingTransfer(
            database: database,
            store: store,
            receivedMeetingEditsEnabled: receivedMeetingEditsEnabled,
            itemSyncEnabled: itemSyncEnabled,
            itemHomeAccountHash: itemSyncEnabled ? loadItemHomeAccountHash() : nil
        )
        var appliedCount = 0
        var unknownTypeCount = 0
        var seenNeedsUpdateInFullReset: Set<String> = []
        var sawLocalImportFailure = false

        // Apply `Item` records (naming key first, then dependency order) ONLY when the active
        // confirmed account is this Mac's single home account (U1, U3, U7, U15).
        // On a confirmed foreign account, incoming `Item` records are ignored so meetings keep working
        // as in `main`; if the account switches away or becomes unconfirmed, roll back the fetch cursor
        // so home `Item` records are never skipped.
        let incomingItems = batch.records.filter {
            $0.zoneName == CloudSyncZones.contentZoneName && $0.recordType == CloudSyncSchema.itemRecordType
        }
        if !incomingItems.isEmpty {
            if !itemSyncEnabled || !supportedRecordTypes.contains(CloudSyncSchema.itemRecordType) {
                unknownTypeCount += incomingItems.count
            } else if isItemSyncAllowed(for: accountHash, generation: currentGen) {
                if let holdDeadline = typingHoldDeadline(at: now()) {
                    do {
                        try persistDeferredIncomingItems(incomingItems, accountHash: accountHash)
                        if !typingActive {
                            scheduleItemTypingWake(until: holdDeadline, generation: currentGen)
                        }
                        emitLog(.init(kind: .itemDeferredTyping, count: incomingItems.count, triggerCode: trigger.rawValue))
                    } catch {
                        // Cursor MUST NOT advance before held items are durably persisted to disk.
                        sawLocalImportFailure = true
                        let classified = CloudSyncTransportError.classify(error)
                        emitLog(.init(
                            kind: .fetchFailed,
                            errorDomain: classified.domain,
                            errorCode: classified.code,
                            errorCategory: classified.category,
                            triggerCode: trigger.rawValue
                        ))
                    }
                } else {
                    let orderedItems = Self.orderedIncomingItems(incomingItems)
                    let itemStore = ItemSyncStore(
                        database: database,
                        writer: writerID,
                        accountHash: accountHash,
                        enabled: true
                    )

                    for record in orderedItems {
                        if recordingActive {
                            deferredFetchDuringRecording = true
                            await transport.rollbackFetchState()
                            return false
                        }
                        guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                            await transport.rollbackFetchState()
                            return false
                        }
                        let outcome = applyIncomingItemRecord(
                            record,
                            itemStore: itemStore,
                            accountHash: accountHash,
                            trigger: trigger
                        )
                        switch outcome {
                        case .applied:
                            appliedCount += 1
                            removeItemRefetch(recordName: record.recordName, accountHash: accountHash)
                        case .unchanged:
                            removeItemRefetch(recordName: record.recordName, accountHash: accountHash)
                        case .requiresUpdate(let recordName):
                            seenNeedsUpdateInFullReset.insert(recordName)
                            removeItemRefetch(recordName: recordName, accountHash: accountHash)
                        case .corruptPayload:
                            // Do NOT roll back the batch; queue only this recordName for targeted re-fetch.
                            enqueueItemRefetch(recordName: record.recordName, accountHash: accountHash, generation: currentGen)
                        case .localWriteFailure:
                            sawLocalImportFailure = true
                        }
                        if sawLocalImportFailure { break }
                    }
                }
            } else if isConfirmedForeignAccount(accountHash, generation: currentGen) {
                // Confirmed foreign account: ignore foreign `Item` records completely and let B's
                // meetings advance normally.
                unknownTypeCount += incomingItems.count
            } else {
                // Account switched away, signed out, or unconfirmed: never advance cursor past skipped Items.
                await transport.rollbackFetchState()
                return false
            }
        }

        // Process non-tombstone records before tombstones so a merged parent recording arrives
        // before a retired split child's tombstone in the same fetch batch.
        let orderedRecords = sawLocalImportFailure ? [] : (
            batch.records.filter {
                $0.metadata?.deletedAt == nil || $0.metadata?.deletedAt?.isEmpty == true
            } + batch.records.filter {
                if let d = $0.metadata?.deletedAt { return !d.isEmpty }
                return false
            }
        )

        for record in orderedRecords {
            if recordingActive {
                deferredFetchDuringRecording = true
                await transport.rollbackFetchState()
                return false
            }
            guard isConfirmedAccount(accountHash, generation: currentGen) else {
                await transport.rollbackFetchState()
                return false
            }
            guard record.zoneName == CloudSyncZones.contentZoneName else { continue }
            if record.recordType == CloudSyncSchema.itemRecordType { continue }
            guard supportedRecordTypes.contains(record.recordType) else {
                unknownTypeCount += 1
                continue
            }
            guard record.recordType == CloudSyncSchema.meetingRecordType else { continue }
            guard let metadata = record.metadata else { continue }

            if metadata.minReader > supportedFormat {
                let idKey = metadata.noteID.uuidString
                needsUpdateIDs.insert(idKey)
                seenNeedsUpdateInFullReset.insert(idKey)
                persistNeedsUpdate(for: accountHash)
                try? await database.markSyncMeetingNeedsUpdate(metadata.noteID, minReader: metadata.minReader, now: now())
                emitLog(.init(kind: .fetchNeedsUpdate, minReader: metadata.minReader, triggerCode: trigger.rawValue))
                continue
            }

            let package = SyncMeetingPackage(metadata: metadata, compressedContent: record.compressedContent)
            do {
                let result = try await transfer.importPackage(
                    package,
                    accountHash: accountHash,
                    localWriter: writerID,
                    maxSupportedFormat: supportedFormat,
                    acceptedModelVersion: acceptedModelVersion,
                    now: now()
                )
                switch result {
                case .applied(let noteID):
                    // Persist serverRecordArchive ONLY after importPackage accepted the server record.
                    if let archive = record.serverRecordArchive {
                        try? database.setSyncStateValue(archive, forKey: Self.serverRecordKey(for: metadata.noteID))
                    }
                    if let store {
                        if let liveParts = await currentPartsDigest(for: noteID, store: store) {
                            persistPartsDigest(liveParts, for: noteID)
                        }
                        if let liveRec = await currentRecordingDigest(for: noteID, store: store) {
                            persistRecordingDigest(liveRec, for: noteID)
                        }
                    }
                    appliedCount += 1
                    needsUpdateIDs.remove(noteID.uuidString)
                    await reconcileReceivedAudioMetadata(noteID: noteID, audioRefs: metadata.audio, store: store)
                    await reconcileOwnAudioStageIfNeeded(noteID: noteID, accountHash: accountHash, localWriter: writerID, store: store)
                    onMeetingImported(noteID)
                case .unchanged(let noteID):
                    if didAcceptServerRecord(noteID, serverMeta: metadata) {
                        if let archive = record.serverRecordArchive {
                            try? database.setSyncStateValue(archive, forKey: Self.serverRecordKey(for: metadata.noteID))
                        }
                        if let store {
                            if let liveParts = await currentPartsDigest(for: noteID, store: store) {
                                persistPartsDigest(liveParts, for: noteID)
                            }
                            if let liveRec = await currentRecordingDigest(for: noteID, store: store) {
                                persistRecordingDigest(liveRec, for: noteID)
                            }
                        }
                        needsUpdateIDs.remove(noteID.uuidString)
                        await reconcileReceivedAudioMetadata(noteID: noteID, audioRefs: metadata.audio, store: store)
                        await reconcileOwnAudioStageIfNeeded(noteID: noteID, accountHash: accountHash, localWriter: writerID, store: store)
                    } else if (try? database.syncMeeting(noteID))?.archive == true {
                        // Stale/lower-revision foreign record was rejected: never cache its change tag so
                        // a queued archive meeting (e.g. after encryptedDataReset) cannot overwrite it.
                        try? database.setSyncStateValue(nil, forKey: Self.serverRecordKey(for: metadata.noteID))
                    }
                case .requiresUpdate(let noteID, let minReader):
                    let idKey = noteID.uuidString
                    needsUpdateIDs.insert(idKey)
                    seenNeedsUpdateInFullReset.insert(idKey)
                    persistNeedsUpdate(for: accountHash)
                    try? await database.markSyncMeetingNeedsUpdate(noteID, minReader: minReader, now: now())
                    emitLog(.init(kind: .fetchNeedsUpdate, minReader: minReader, triggerCode: trigger.rawValue))
                case .tombstoneIgnored:
                    // U9: Keep the local card intact, but record the remote tombstone in `syncMeetings`
                    // so archive migration never resurrects a deleted server record.
                    await recordRemoteTombstone(metadata, accountHash: accountHash)
                    emitLog(.init(kind: .archiveSkippedTombstone, revision: metadata.revision, triggerCode: trigger.rawValue))
                case .deletedNotShown, .locallyDeleted:
                    break
                case .recordingInProgress:
                    // Defer advancing fetch state while a local recording/continuation is processing
                    // so the peer update replays cleanly as soon as processing completes.
                    sawLocalImportFailure = true
                }
            } catch SyncTransferError.invalidPackage, SyncTransferError.checksumMismatch, SyncTransferError.compressionFailed {
                // Permanently malformed payload: skip without stalling subsequent records.
                let classified = CloudSyncTransportError.classify(SyncTransferError.checksumMismatch)
                emitLog(.init(
                    kind: .fetchFailed,
                    errorDomain: classified.domain,
                    errorCode: classified.code,
                    errorCategory: classified.category,
                    triggerCode: trigger.rawValue
                ))
            } catch is CancellationError {
                await transport.rollbackFetchState()
                throw CancellationError()
            } catch {
                // Local persistence/store failure: roll back fetch position so unimported records replay.
                deferredFetchFailureNoteIDsInCurrentPass.insert(metadata.noteID)
                sawLocalImportFailure = true
                let classified = CloudSyncTransportError.classify(error)
                emitLog(.init(
                    kind: .fetchFailed,
                    errorDomain: classified.domain,
                    errorCode: classified.code,
                    errorCategory: classified.category,
                    triggerCode: trigger.rawValue
                ))
                break
            }
        }

        if recordingActive {
            deferredFetchDuringRecording = true
            await transport.rollbackFetchState()
            return false
        }
        guard isEnabled, generation == currentGen, !Task.isCancelled, !sawLocalImportFailure,
              accountState == .available(accountHash: accountHash),
              activeAccountHash == accountHash else {
            await transport.rollbackFetchState()
            if sawLocalImportFailure {
                throw CloudSyncTransportError(domain: "transfer", code: 2, category: .networkTransient)
            }
            return false
        }

        if resetForSchema {
            needsUpdateIDs = seenNeedsUpdateInFullReset
        }
        persistNeedsUpdate(for: accountHash)

        // Commit CloudKit fetch checkpoint ONLY after every record in the batch was durably imported.
        await transport.commitFetchState(batch.stateSerialization)
        persistCurrentSchemaWatermark(for: accountHash)

        if unknownTypeCount > 0 {
            emitLog(.init(kind: .fetchSkippedUnknownType, count: unknownTypeCount, triggerCode: trigger.rawValue))
        }
        emitLog(.init(kind: .fetchCompleted, count: appliedCount, triggerCode: trigger.rawValue))
        return true
    }

    // MARK: - Dirty People Resolution & Upload

    private static let maxDirtyPeopleDrainPasses = 8

    private enum DrainDirtyPeopleOutcome {
        case drained
        case needsFollowUpPass
        case retryWithBackoff
    }

    private func drainDirtyPeople(store: MeetingStore, generation currentGen: UInt64) async -> DrainDirtyPeopleOutcome {
        let homeAccountForFilter = itemSyncEnabled ? loadItemHomeAccountHash() : nil
        var passes = 0
        var reachedPassCap = false
        var madeProgress = false
        var encounteredError = false
        while isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled {
            let dirtyPeople: [(personID: UUID, dirtyAt: String, ownOnly: Bool, version: Int64, manualVersion: Int64?)]
            do {
                dirtyPeople = try await database.pendingDirtyPeopleWithScope()
            } catch {
                encounteredError = true
                break
            }
            if dirtyPeople.isEmpty { return .drained }
            let recordingPeopleNames: [UUID: String]
            do {
                recordingPeopleNames = try await database.writer.read { try AppDatabase.recordingPeople($0).names }
            } catch {
                encounteredError = true
                break
            }
            passes += 1
            var anyVersionChanged = false
            var anyRemoved = false

            for entry in dirtyPeople {
                guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return .drained }
                let personKey = entry.personID.uuidString
                let recordings: [UUID]
                do {
                    recordings = try await store.meetingsReferencing(externalID: personKey)
                } catch {
                    encounteredError = true
                    continue
                }
                if let hook = drainDirtyPersonLookupHook {
                    await hook(entry.personID)
                }
                let localWriter: String?
                do {
                    localWriter = try loadOrCreateWriterID()
                } catch {
                    encounteredError = true
                    continue
                }
                let recordingNoteIDs = recordings.map(RecordingNote.id)
                let syncByNoteID: [UUID: SyncMeetingRecord]
                do {
                    syncByNoteID = try await database.writer.read { db in
                        var map: [UUID: SyncMeetingRecord] = [:]
                        for noteID in recordingNoteIDs {
                            if let sync = try AppDatabase.syncMeeting(noteID, in: db) {
                                map[noteID] = sync
                            }
                        }
                        return map
                    }
                } catch {
                    encounteredError = true
                    continue
                }

                let allowReceivedForEntry = receivedMeetingEditsEnabled && entry.manualVersion != nil
                var entryFailed = false
                for recordingID in recordings {
                    guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return .drained }
                    let noteID = RecordingNote.id(recordingID)
                    guard let sync = syncByNoteID[noteID],
                          !sync.accountHash.isEmpty,
                          !AppDatabase.isForeignMeetingAccount(sync.accountHash, homeAccount: homeAccountForFilter),
                          sync.stage != .needsUpdate,
                          !(sync.archive && !sync.writer.isEmpty && sync.writer != localWriter) else { continue }
                    let isSettledForEntry: Bool
                    if sync.origin == .received, let manualVer = entry.manualVersion {
                        isSettledForEntry = (sync.lastAccepted?.settledDirtyPeopleVersions?[personKey] ?? -1) >= manualVer
                    } else {
                        isSettledForEntry = false
                    }
                    let allowReceivedForSync = allowReceivedForEntry && !isSettledForEntry
                    let isPendingManualReceived = receivedMeetingEditsEnabled
                        && sync.origin == .received
                        && sync.revision > 0
                        && sync.stage == .pending
                        && sync.lastAccepted?.pendingManualPeople?[personKey] != nil
                    let shouldMarkDirty = sync.origin == .own
                        || (allowReceivedForSync && sync.origin == .received && sync.revision > 0)
                    guard shouldMarkDirty || isPendingManualReceived else { continue }
                    let revision: Int64?
                    do {
                        revision = try await database.writer.read { db -> Int64? in
                            guard try !AppDatabase.editLocked(noteID, in: db) else { return nil }
                            return try AppDatabase.recordingRevision(recordingID, in: db)
                        }
                    } catch {
                        encounteredError = true
                        entryFailed = true
                        break
                    }
                    if let revision,
                       let run = try? await store.analysisRun(for: recordingID),
                       run.status == .complete,
                       let review = try? await store.review(run.key),
                       let recording = try? await store.recording(recordingID) {
                        if let text = try? await RecordingTranscript(
                            review: review,
                            names: recordingPeopleNames,
                            showVoiceNames: true
                        ).text() {
                            let seconds = Int(recording.durationUS / 1_000_000)
                            do {
                                try await database.updateRecording(recordingID, status: .ready, seconds: seconds, text: text, revision: revision)
                            } catch {
                                encounteredError = true
                                entryFailed = true
                                break
                            }
                        }
                    }
                }
                if entryFailed {
                    continue
                }

                // Rule 2: Mark all eligible meetings dirty, clear settled versions, and remove the
                // queue entry atomically in ONE SQLite transaction so a DB failure never loses the entry.
                do {
                    let outcome = try await database.completeDirtyPersonDrain(
                        personID: entry.personID,
                        expectedVersion: entry.version,
                        manualVersion: entry.manualVersion,
                        dirtyAt: entry.dirtyAt,
                        recordingNoteIDs: recordingNoteIDs,
                        receivedMeetingEditsEnabled: receivedMeetingEditsEnabled,
                        localWriter: localWriter,
                        excludedForeignHomeAccount: homeAccountForFilter,
                        now: now()
                    )
                    switch outcome {
                    case .removed:
                        anyRemoved = true
                        madeProgress = true
                    case .versionChanged:
                        anyVersionChanged = true
                        madeProgress = true
                    }
                } catch {
                    encounteredError = true
                    continue
                }
            }

            if !anyVersionChanged && !(dirtyPeople.count == 100 && anyRemoved) {
                break
            }
            if passes >= Self.maxDirtyPeopleDrainPasses {
                reachedPassCap = true
                break
            }
        }

        // If any people still remain queued in `syncDirtyPeople` after draining, defer uploads of ALL
        // meetings referencing them so no package uploads with a newer `people.name` paired with an
        // outdated transcript. When draining stalled on a read/write error (rather than hitting the
        // pass cap with active progress), defer to the normal backoff retry loop instead of spinning.
        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return .drained }
        let remaining: [(personID: UUID, dirtyAt: String, ownOnly: Bool, version: Int64, manualVersion: Int64?)]
        do {
            remaining = try await database.pendingDirtyPeopleWithScope(limit: nil)
        } catch {
            deferAllDirtyPeopleUploadsInCurrentPass = true
            return .retryWithBackoff
        }
        guard !remaining.isEmpty else { return .drained }

        for entry in remaining {
            do {
                let recordings = try await store.meetingsReferencing(externalID: entry.personID.uuidString)
                for recordingID in recordings {
                    deferredDirtyPeopleNoteIDsInCurrentPass.insert(RecordingNote.id(recordingID))
                }
            } catch {
                deferAllDirtyPeopleUploadsInCurrentPass = true
                encounteredError = true
            }
            do {
                let calendarNoteIDs = try await database.calendarSyncNoteIDs(forPerson: entry.personID)
                deferredDirtyPeopleNoteIDsInCurrentPass.formUnion(calendarNoteIDs)
            } catch {
                deferAllDirtyPeopleUploadsInCurrentPass = true
                encounteredError = true
            }
        }

        // Rule: only schedule an immediate follow-up pass when this drain actually made progress
        // and did not stall on an error. Otherwise wait for the backoff retry timer or a new event.
        if !madeProgress || (!reachedPassCap && encounteredError) {
            return .retryWithBackoff
        }
        if pendingPassTrigger == nil {
            pendingPassTrigger = .localChange
        }
        return .needsFollowUpPass
    }

    private enum UploadMeetingOutcome: Equatable, Sendable {
        case saved(hasMoreDirty: Bool)
        case stoppedForRemote
        case needsAudioUpload
    }

    private func performUploads(
        using transport: any CloudSyncTransport,
        store: MeetingStore?,
        accountHash: String,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws {
        guard isEnabled, generation == currentGen, !Task.isCancelled else { return }
        var earliestReadyAt: Date?
        var firstLocalAudioError: Error?

        func recordCoalesceDeadline(_ date: Date) {
            if let existing = earliestReadyAt {
                if date < existing { earliestReadyAt = date }
            } else {
                earliestReadyAt = date
            }
        }

        while true {
            guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
            let queue = try await database.pendingUploadSyncMeetings(
                accountHash: accountHash,
                includeReceived: receivedMeetingEditsEnabled
            )
            let tombstones = receivedMeetingEditsEnabled
                ? (try await database.pendingRetirementTombstones(accountHash: accountHash))
                : []
            guard !queue.isEmpty || !tombstones.isEmpty else {
                coalesceTask?.cancel()
                coalesceTask = nil
                coalesceDeadline = nil
                return
            }

            let writerID = try loadOrCreateWriterID()
            let transfer = SyncMeetingTransfer(
                database: database,
                store: store,
                receivedMeetingEditsEnabled: receivedMeetingEditsEnabled,
                itemSyncEnabled: itemSyncEnabled,
                itemHomeAccountHash: itemSyncEnabled ? loadItemHomeAccountHash() : nil
            )
            earliestReadyAt = nil

            var shouldRestartAfterKeyReset = false
            for tombstone in tombstones {
                guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
                // Never advance/upload a retirement tombstone when fetching a late peer edit for this
                // same split child just failed transiently in this pass.
                if deferredFetchFailureNoteIDsInCurrentPass.contains(tombstone.noteID) {
                    continue
                }
                do {
                    try await uploadRetirementTombstone(
                        tombstone,
                        accountHash: accountHash,
                        writerID: writerID,
                        transport: transport,
                        trigger: trigger,
                        generation: currentGen
                    )
                } catch let error as CloudSyncTransportError where error.category == .encryptedDataReset {
                    guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { throw CancellationError() }
                    guard !didResetKeysInCurrentPass else { throw error }
                    didResetKeysInCurrentPass = true
                    try await handleEncryptedDataReset(accountHash: accountHash, using: transport, store: store, trigger: trigger, generation: currentGen)
                    shouldRestartAfterKeyReset = true
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw error
                }
            }
            if shouldRestartAfterKeyReset { continue }
            for queued in queue {
                guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
                // Re-read the fresh row so any meeting already uploaded (or updated) by a nested
                // `drainReadyTextUploads` during a prior item's audio pack never re-uploads with a stale revision.
                if deferAllDirtyPeopleUploadsInCurrentPass || deferredDirtyPeopleNoteIDsInCurrentPass.contains(queued.noteID) {
                    continue
                }
                guard let item = try? database.syncMeeting(queued.noteID),
                      (item.origin == .own || (receivedMeetingEditsEnabled && item.origin == .received && item.revision > 0 && item.dirtyAt != nil)),
                      item.accountHash == accountHash,
                      item.stage == .pending || item.stage == .uploading || item.stage == .quotaWait,
                      item.stage != .needsUpdate,
                      !needsUpdateIDs.contains(item.noteID.uuidString) else { continue }

                // U9 / AC8: Never overwrite an archive meeting whose adopted server version belongs to another writer.
                if item.archive && !item.writer.isEmpty && item.writer != writerID {
                    try? await database.clearDirtyAndMarkSynced(item.noteID, now: now())
                    continue
                }

                // AC2: Coalesce bursts of edits within `editCoalesceSeconds` into one upload.
                if editCoalesceSeconds > 0,
                   let dirtyAt = item.dirtyAt,
                   let dirtyDate = PlaudTime.parseUTC(dirtyAt) {
                    let readyAt = dirtyDate.addingTimeInterval(editCoalesceSeconds)
                    if readyAt > now() {
                        recordCoalesceDeadline(readyAt)
                        continue
                    }
                }

                // For an already-synced meeting whose audio changed (trim, split, restore, merge, continuation),
                // pack, upload, and readback-verify the new audio first so text + new audio publish in ONE new revision (AC1, U9, U10).
                // When `audioRefs` is empty (e.g. after key reset), upload text first so text never waits for audio (U10, U14).
                if (item.origin == .own || (receivedMeetingEditsEnabled && item.origin == .received)),
                   item.revision > 0,
                   !item.audioRefs.isEmpty,
                   let store,
                   (try? await meetingNeedsAudioSync(
                       noteID: item.noteID,
                       publishedAudio: item.audioRefs,
                       store: store,
                       isArchive: item.archive,
                       isReceived: item.origin == .received
                   )) == true {
                    let resetBefore = didResetKeysInCurrentPass
                    do {
                        try await uploadAudioForMeeting(
                            item,
                            accountHash: accountHash,
                            writerID: writerID,
                            transfer: transfer,
                            store: store,
                            transport: transport,
                            rollbackStage: .pending,
                            trigger: trigger,
                            generation: currentGen
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let error as CloudSyncTransportError where error.domain != "audio" {
                        throw error
                    } catch {
                        let classified = CloudSyncTransportError.classify(error)
                        emitLog(.init(
                            kind: .audioUploadFailed,
                            errorDomain: classified.domain,
                            errorCode: classified.code,
                            errorCategory: classified.category,
                            triggerCode: trigger.rawValue
                        ))
                        if firstLocalAudioError == nil { firstLocalAudioError = error }
                    }
                    if !resetBefore && didResetKeysInCurrentPass {
                        shouldRestartAfterKeyReset = true
                        break
                    }
                    if editCoalesceSeconds > 0,
                       let refreshed = try? database.syncMeeting(item.noteID),
                       refreshed.stage == .pending,
                       let dirtyAt = refreshed.dirtyAt,
                       let dirtyDate = PlaudTime.parseUTC(dirtyAt) {
                        let readyAt = dirtyDate.addingTimeInterval(editCoalesceSeconds)
                        if readyAt > now() { recordCoalesceDeadline(readyAt) }
                    }
                    continue
                }

                do {
                    let outcome = try await uploadOneMeeting(
                        item,
                        accountHash: accountHash,
                        writerID: writerID,
                        transfer: transfer,
                        store: store,
                        transport: transport,
                        trigger: trigger,
                        generation: currentGen
                    )
                    if case .saved(let hasMoreDirty) = outcome,
                       hasMoreDirty,
                       editCoalesceSeconds > 0,
                       let refreshed = try? database.syncMeeting(item.noteID),
                       let dirtyAt = refreshed.dirtyAt,
                       let dirtyDate = PlaudTime.parseUTC(dirtyAt) {
                        let readyAt = dirtyDate.addingTimeInterval(editCoalesceSeconds)
                        recordCoalesceDeadline(max(readyAt, now().addingTimeInterval(0.001)))
                    }
                } catch let error as CloudSyncTransportError where error.category == .encryptedDataReset {
                    guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { throw CancellationError() }
                    guard !didResetKeysInCurrentPass else { throw error }
                    didResetKeysInCurrentPass = true
                    try await handleEncryptedDataReset(accountHash: accountHash, using: transport, store: store, trigger: trigger, generation: currentGen)
                    shouldRestartAfterKeyReset = true
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    let classified = CloudSyncTransportError.classify(error)
                    if !Self.isPassWideUploadError(classified) {
                        failedTextDrainNoteIDsInCurrentPass.insert(item.noteID)
                    }
                    throw error
                }
            }
            if !shouldRestartAfterKeyReset {
                break
            }
        }

        if let earliestReadyAt {
            scheduleCoalesceWake(until: earliestReadyAt, generation: currentGen)
        } else {
            coalesceTask?.cancel()
            coalesceTask = nil
            coalesceDeadline = nil
        }

        if let firstLocalAudioError {
            throw firstLocalAudioError
        }
    }

    @discardableResult
    private func uploadOneMeeting(
        _ initial: SyncMeetingRecord,
        accountHash: String,
        writerID: String,
        transfer: SyncMeetingTransfer,
        store: MeetingStore?,
        transport: any CloudSyncTransport,
        forcedAudioRefs: [SyncAudioRef]? = nil,
        uploadedAudioRecordNames: Set<String> = [],
        expectedPartsDigest: String? = nil,
        rollbackStage: SyncMeetingStage = .pending,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws -> UploadMeetingOutcome {
        var current = initial
        var activeForcedAudioRefs = forcedAudioRefs
        var activeExpectedPartsDigest = expectedPartsDigest
        // P2 #9: If this meeting was converted into a retirement tombstone, let `uploadRetirementTombstone` handle it.
        if let deletedAt = current.deletedAt, !deletedAt.isEmpty {
            return .stoppedForRemote
        }
        // U9 / AC8: Never overwrite an archive meeting whose adopted server version belongs to another writer.
        if current.archive && !current.writer.isEmpty && current.writer != writerID {
            try? await database.clearDirtyAndMarkSynced(current.noteID, now: now())
            return .stoppedForRemote
        }
        var startingDirtySeq = current.dirtySeq
        var nextRevision: Int64 = current.revision == 0 ? 1 : current.revision + 1
        var baseRevision: Int64? = current.revision == 0 ? nil : current.revision
        var baseWriter: String? = current.revision == 0 ? nil : current.writer
        var activeAudio: [SyncAudioRef] = forcedAudioRefs ?? current.audioRefs
        var currentServerAudioRefs: [SyncAudioRef] = current.audioRefs
        var currentServerAudioNames = Set(current.audioRefs.map(\.recordName))
        var supersededAudioNames = Set(initial.audioRefs.map(\.recordName))
        // For an unconfirmed archive meeting (revision == 0) or non-own writer, never load a cached server
        // change tag so CloudKit enforces insert-only semantics (U9) and never overwrites a foreign record.
        var serverArchive: Data? = (current.archive && (current.revision == 0 || current.writer != writerID))
            ? nil
            : (try? database.syncStateValue(forKey: Self.serverRecordKey(for: current.noteID)))

        for attempt in 0...Self.maxConflictRetries {
            guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return .stoppedForRemote }

            if attempt > 0, let latest = try? database.syncMeeting(current.noteID) {
                startingDirtySeq = latest.dirtySeq
            }

            let liveBeforeExport = store != nil ? await currentPartsDigest(for: current.noteID, store: store!) : nil
            let liveRecBeforeExport = store != nil ? await currentRecordingDigest(for: current.noteID, store: store!) : nil
            if let activeExpectedPartsDigest, store != nil, liveBeforeExport != activeExpectedPartsDigest {
                // Parts changed after audio packing (e.g. concurrent trim before a zoneNotFound retry):
                // never publish stale `forcedAudioRefs` paired with newly edited text or digest.
                try? await database.updateSyncMeetingStage(current.noteID, stage: rollbackStage, now: now())
                return .stoppedForRemote
            }
            let exportedPartsDigest = activeExpectedPartsDigest ?? liveBeforeExport
            let exportedRecordingDigest = liveRecBeforeExport
            let package: SyncMeetingPackage
            do {
                package = try await transfer.exportPackage(
                    noteID: current.noteID,
                    writer: writerID,
                    revision: nextRevision,
                    baseRevision: baseRevision,
                    baseWriter: baseWriter,
                    audio: activeAudio
                )
            } catch SyncTransferError.notFound, SyncTransferError.notReady, SyncTransferError.recordingStoreRequired {
                return .stoppedForRemote
            } catch SyncTransferError.changedDuringAssembly {
                throw CloudSyncTransportError(domain: "transfer", code: 1, category: .networkTransient, retryAfterSeconds: 2.0)
            }
            if let store, await currentPartsDigest(for: current.noteID, store: store) != exportedPartsDigest {
                if activeExpectedPartsDigest != nil {
                    try? await database.updateSyncMeetingStage(current.noteID, stage: rollbackStage, now: now())
                    return .stoppedForRemote
                }
                throw CloudSyncTransportError(domain: "transfer", code: 1, category: .networkTransient, retryAfterSeconds: 1.0)
            }

            // Re-check after async export so disabling mid-export never writes `.uploading` or calls transport (AC1).
            guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return .stoppedForRemote }

            // U6: Identical content (and unchanged audio) is never re-uploaded.
            if activeForcedAudioRefs == nil,
               current.revision > 0,
               current.deletedAt == nil,
               !current.contentSHA256.isEmpty,
               package.metadata.contentSHA256 == current.contentSHA256,
               package.metadata.audio == current.audioRefs {
                let needsAudio = (current.origin == .own || receivedMeetingEditsEnabled)
                    ? ((try? await meetingNeedsAudioSync(
                        noteID: current.noteID,
                        publishedAudio: current.audioRefs,
                        store: store,
                        isArchive: current.archive,
                        isReceived: current.origin == .received
                    )) ?? false)
                    : false
                if !needsAudio {
                    let unchangedRecord = SyncMeetingRecord(
                        noteID: current.noteID,
                        accountHash: current.accountHash,
                        origin: current.origin,
                        revision: current.revision,
                        writer: current.writer,
                        baseRevision: current.baseRevision,
                        baseWriter: current.baseWriter,
                        contentSHA256: current.contentSHA256,
                        format: current.format,
                        minReader: current.minReader,
                        stage: .synced,
                        deletedAt: nil,
                        lastAccepted: current.lastAccepted,
                        sortTime: current.sortTime,
                        updatedAt: AppDatabase.timestamp(now()),
                        audioRefs: current.audioRefs,
                        archive: current.archive
                    )
                    let hasMore = try await database.saveSyncMeetingAfterUpload(
                        unchangedRecord,
                        startingDirtySeq: startingDirtySeq,
                        enqueueAudioDeletions: [],
                        now: now()
                    )
                    if let exportedPartsDigest {
                        persistPartsDigest(exportedPartsDigest, for: current.noteID)
                    }
                    if let exportedRecordingDigest {
                        persistRecordingDigest(exportedRecordingDigest, for: current.noteID)
                    }
                    emitLog(.init(kind: .uploadSkippedUnchanged, revision: current.revision, triggerCode: trigger.rawValue))
                    return .saved(hasMoreDirty: hasMore)
                }
            }

            // Never publish an audio link that is neither present in the latest known server version
            // of this meeting nor uploaded and readback-verified in this same pass.
            let confirmedServerAudioNames = currentServerAudioNames.union(uploadedAudioRecordNames)
            if package.metadata.audio.contains(where: { !confirmedServerAudioNames.contains($0.recordName) }) {
                let pendingAudioRecord = SyncMeetingRecord(
                    noteID: current.noteID,
                    accountHash: accountHash,
                    origin: current.origin,
                    revision: current.revision,
                    writer: current.writer,
                    baseRevision: current.baseRevision,
                    baseWriter: current.baseWriter,
                    contentSHA256: current.contentSHA256,
                    format: current.format,
                    minReader: current.minReader,
                    stage: .audioPending,
                    deletedAt: nil,
                    lastAccepted: current.lastAccepted,
                    sortTime: current.sortTime,
                    updatedAt: AppDatabase.timestamp(now()),
                    audioRefs: currentServerAudioRefs,
                    archive: current.archive,
                    dirtySeq: current.dirtySeq,
                    dirtyAt: current.dirtyAt
                )
                try? await database.saveSyncMeeting(pendingAudioRecord)
                return .needsAudioUpload
            }

            if activeForcedAudioRefs == nil {
                try await database.updateSyncMeetingStage(current.noteID, stage: .uploading, now: now())
                // Re-check after async stage write so disabling before transport never transmits a meeting (AC1).
                guard isConfirmedAccount(accountHash, generation: currentGen) else {
                    try? await database.updateSyncMeetingStage(current.noteID, stage: rollbackStage, now: now())
                    return .stoppedForRemote
                }
            }

            guard isConfirmedAccount(accountHash, generation: currentGen) else {
                if activeForcedAudioRefs == nil {
                    try? await database.updateSyncMeetingStage(current.noteID, stage: rollbackStage, now: now())
                }
                return .stoppedForRemote
            }

            let outgoing = CloudSyncOutgoingMeeting(
                metadata: package.metadata,
                compressedContent: package.compressedContent,
                serverRecordArchive: serverArchive
            )

            let saveResult: CloudSyncSaveResult
            do {
                saveResult = try await transport.saveMeeting(outgoing)
            } catch is CancellationError {
                try? await database.updateSyncMeetingStage(current.noteID, stage: rollbackStage, now: now())
                throw CancellationError()
            } catch let error as CloudSyncTransportError where error.category == .zoneNotFound {
                try? await database.updateSyncMeetingStage(current.noteID, stage: rollbackStage, now: now())
                guard isConfirmedAccount(accountHash, generation: currentGen) else { throw CancellationError() }
                try await transport.ensureZones()
                guard isConfirmedAccount(accountHash, generation: currentGen) else { throw CancellationError() }
                emitLog(.init(kind: .zonesEnsured, triggerCode: trigger.rawValue))
                if attempt < Self.maxConflictRetries {
                    continue
                }
                throw error
            } catch let error as CloudSyncTransportError where error.category == .quotaExceeded {
                guard isConfirmedAccount(accountHash, generation: currentGen) else {
                    try? await database.updateSyncMeetingStage(current.noteID, stage: rollbackStage, now: now())
                    throw CancellationError()
                }
                // U14 / AC4: Keep the meeting durably queued until space returns.
                let nextStage: SyncMeetingStage = (activeForcedAudioRefs == nil || rollbackStage == .pending) ? .quotaWait : .audioPending
                try? await database.updateSyncMeetingStage(current.noteID, stage: nextStage, now: now())
                throw error
            } catch {
                try? await database.updateSyncMeetingStage(current.noteID, stage: rollbackStage, now: now())
                throw error
            }

            guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else {
                try? await database.updateSyncMeetingStage(current.noteID, stage: rollbackStage, now: now())
                return .stoppedForRemote
            }

            switch saveResult {
            case .saved(let savedArchive, let stateData):
                if let savedArchive {
                    try? database.setSyncStateValue(savedArchive, forKey: Self.serverRecordKey(for: current.noteID))
                }
                if let stateData {
                    try? database.setSyncStateValue(stateData, forKey: Self.engineStateKey)
                }
                let livePartsDigest = store != nil ? await currentPartsDigest(for: current.noteID, store: store!) : nil
                let liveRecordingDigest = store != nil ? await currentRecordingDigest(for: current.noteID, store: store!) : nil
                let partsChangedDuringSave = (current.origin == .own || receivedMeetingEditsEnabled) && store != nil && livePartsDigest != exportedPartsDigest
                let recordingChangedDuringSave = store != nil && liveRecordingDigest != exportedRecordingDigest
                let finalStage: SyncMeetingStage
                if partsChangedDuringSave {
                    finalStage = .audioPending
                } else if recordingChangedDuringSave {
                    finalStage = .pending
                } else if activeForcedAudioRefs != nil {
                    finalStage = .synced
                } else if current.origin == .received {
                    let needsAudio = receivedMeetingEditsEnabled
                        ? ((try? await meetingNeedsAudioSync(
                            noteID: current.noteID,
                            publishedAudio: package.metadata.audio,
                            store: store,
                            isArchive: current.archive,
                            isReceived: true
                        )) ?? false)
                        : false
                    finalStage = needsAudio ? .audioPending : .synced
                } else {
                    let needsAudio = (try? await meetingNeedsAudioSync(
                        noteID: current.noteID,
                        publishedAudio: package.metadata.audio,
                        store: store,
                        isArchive: current.archive
                    )) ?? false
                    finalStage = needsAudio ? .audioPending : .synced
                }
                let uploadedAccepted = (try? await transfer.lastAccepted(
                    for: package,
                    existingSeenRevisions: current.lastAccepted?.seenRevisions ?? [:]
                )) ?? current.lastAccepted
                let updatedRecord = SyncMeetingRecord(
                    noteID: current.noteID,
                    accountHash: accountHash,
                    origin: current.origin,
                    revision: package.metadata.revision,
                    writer: writerID,
                    baseRevision: package.metadata.baseRevision,
                    baseWriter: package.metadata.baseWriter,
                    contentSHA256: package.metadata.contentSHA256,
                    format: package.metadata.format,
                    minReader: package.metadata.minReader,
                    stage: finalStage,
                    deletedAt: nil,
                    lastAccepted: uploadedAccepted,
                    sortTime: current.sortTime,
                    updatedAt: AppDatabase.timestamp(now()),
                    audioRefs: package.metadata.audio,
                    archive: current.archive
                )
                let toDelete: [String]
                if activeForcedAudioRefs != nil {
                    let kept = Set(package.metadata.audio.map(\.recordName))
                    toDelete = Array(supersededAudioNames.subtracting(kept)).sorted()
                } else {
                    toDelete = []
                }
                let hasMore = try await database.saveSyncMeetingAfterUpload(
                    updatedRecord,
                    startingDirtySeq: startingDirtySeq,
                    enqueueAudioDeletions: toDelete,
                    now: now()
                )
                if let exportedPartsDigest, (finalStage == .synced || partsChangedDuringSave) {
                    // Always record the digest of the snapshot that was ACTUALLY published, never a
                    // concurrent post-save edit, so subsequent passes detect any edit made in flight.
                    persistPartsDigest(exportedPartsDigest, for: current.noteID)
                }
                if let exportedRecordingDigest, (finalStage == .synced || recordingChangedDuringSave || partsChangedDuringSave) {
                    persistRecordingDigest(exportedRecordingDigest, for: current.noteID)
                }
                emitLog(.init(kind: .uploadCompleted, revision: updatedRecord.revision, triggerCode: trigger.rawValue))
                return .saved(hasMoreDirty: hasMore)

            case .conflict(let serverRecord, let stateData):
                if let stateData {
                    try? database.setSyncStateValue(stateData, forKey: Self.engineStateKey)
                }
                emitLog(.init(kind: .uploadConflict, revision: nextRevision, triggerCode: trigger.rawValue))

                if let serverMeta = serverRecord.metadata, serverMeta.minReader > supportedFormat {
                    if current.archive {
                        try? database.setSyncStateValue(nil, forKey: Self.serverRecordKey(for: current.noteID))
                    }
                    needsUpdateIDs.insert(current.noteID.uuidString)
                    persistNeedsUpdate(for: accountHash)
                    try? await database.markSyncMeetingNeedsUpdate(current.noteID, minReader: serverMeta.minReader, now: now())
                    emitLog(.init(kind: .fetchNeedsUpdate, minReader: serverMeta.minReader, triggerCode: trigger.rawValue))
                    return .stoppedForRemote
                }

                // U9 / C6 / AC8: Archive uploads NEVER overwrite an existing foreign, deleted, or unparseable
                // server record, and NEVER cache an unaccepted server change tag for retries.
                // Only our own record left after a crash (same `writer`, live, readable) adopts serverArchive.
                if current.archive {
                    guard let serverMeta = serverRecord.metadata else {
                        try? database.setSyncStateValue(nil, forKey: Self.serverRecordKey(for: current.noteID))
                        try? await database.updateSyncMeetingStage(current.noteID, stage: rollbackStage, now: now())
                        return .stoppedForRemote
                    }
                    if let deletedAt = serverMeta.deletedAt, !deletedAt.isEmpty {
                        try? database.setSyncStateValue(nil, forKey: Self.serverRecordKey(for: current.noteID))
                        await recordRemoteTombstone(serverMeta, accountHash: accountHash)
                        emitLog(.init(kind: .archiveSkippedTombstone, revision: serverMeta.revision, triggerCode: trigger.rawValue))
                        return .stoppedForRemote
                    }
                    if serverMeta.writer != writerID {
                        try? database.setSyncStateValue(nil, forKey: Self.serverRecordKey(for: current.noteID))
                        if let compressed = serverRecord.compressedContent {
                            let serverPackage = SyncMeetingPackage(metadata: serverMeta, compressedContent: compressed)
                            let importResult = try await transfer.importPackage(
                                serverPackage,
                                accountHash: accountHash,
                                localWriter: writerID,
                                maxSupportedFormat: supportedFormat,
                                now: now()
                            )
                            switch importResult {
                            case .applied(let noteID):
                                if let archive = serverRecord.serverRecordArchive {
                                    try? database.setSyncStateValue(archive, forKey: Self.serverRecordKey(for: current.noteID))
                                }
                                needsUpdateIDs.remove(noteID.uuidString)
                                onMeetingImported(noteID)
                                emitLog(.init(kind: .archiveAdoptedRemote, revision: serverMeta.revision, triggerCode: trigger.rawValue))
                            case .unchanged(let noteID):
                                if didAcceptServerRecord(noteID, serverMeta: serverMeta) {
                                    if let archive = serverRecord.serverRecordArchive {
                                        try? database.setSyncStateValue(archive, forKey: Self.serverRecordKey(for: current.noteID))
                                    }
                                    needsUpdateIDs.remove(noteID.uuidString)
                                    emitLog(.init(kind: .archiveAdoptedRemote, revision: serverMeta.revision, triggerCode: trigger.rawValue))
                                } else {
                                    // Foreign server record was rejected as stale (e.g. lower revision after zone reset):
                                    // keep server_record cleared and roll back `.uploading` so subsequent retries
                                    // never overwrite the foreign server record with a cached change tag (U9 / AC8).
                                    try? database.setSyncStateValue(nil, forKey: Self.serverRecordKey(for: current.noteID))
                                    try? await database.updateSyncMeetingStage(current.noteID, stage: rollbackStage, now: now())
                                }
                            case .requiresUpdate(let noteID, let minReader):
                                needsUpdateIDs.insert(noteID.uuidString)
                                persistNeedsUpdate(for: accountHash)
                                try? await database.markSyncMeetingNeedsUpdate(noteID, minReader: minReader, now: now())
                                emitLog(.init(kind: .fetchNeedsUpdate, minReader: minReader, triggerCode: trigger.rawValue))
                            case .tombstoneIgnored:
                                await recordRemoteTombstone(serverMeta, accountHash: accountHash)
                                emitLog(.init(kind: .archiveSkippedTombstone, revision: serverMeta.revision, triggerCode: trigger.rawValue))
                            case .deletedNotShown, .locallyDeleted, .recordingInProgress:
                                try? await database.updateSyncMeetingStage(current.noteID, stage: rollbackStage, now: now())
                            }
                        } else {
                            // CloudKit serverRecordChanged may omit CKAsset bytes: fetch the full server record
                            // instead of ever caching its change tag or writing over it.
                            try? await database.updateSyncMeetingStage(current.noteID, stage: rollbackStage, now: now())
                            _ = try? await performFetch(
                                using: transport,
                                store: store,
                                accountHash: accountHash,
                                trigger: trigger,
                                generation: currentGen,
                                forceReset: false
                            )
                            if (try? database.syncMeeting(current.noteID))?.stage != .synced {
                                _ = try? await performFetch(
                                    using: transport,
                                    store: store,
                                    accountHash: accountHash,
                                    trigger: trigger,
                                    generation: currentGen,
                                    forceReset: true
                                )
                            }
                        }
                        return .stoppedForRemote
                    }
                }

                // K2 U9: If the server record is a retirement tombstone (`minReader >= 2`, `deletedAt != nil`),
                // fetch first so any merged parent update arrives before retiring this child and transferring
                // its local speaker edits onto the parent.
                if receivedMeetingEditsEnabled,
                   let serverMeta = serverRecord.metadata,
                   let deletedAt = serverMeta.deletedAt, !deletedAt.isEmpty,
                   serverMeta.minReader >= SyncMeetingFormat.receivedEditMinReader {
                    try await performFetch(
                        using: transport,
                        store: store,
                        accountHash: accountHash,
                        trigger: trigger,
                        generation: currentGen,
                        forceReset: false
                    )
                    if (try? database.syncMeeting(current.noteID))?.deletedAt != nil {
                        return .stoppedForRemote
                    }
                    let tombstonePkg = SyncMeetingPackage(metadata: serverMeta, compressedContent: nil)
                    let tombstoneResult = try await transfer.importPackage(
                        tombstonePkg,
                        accountHash: accountHash,
                        localWriter: writerID,
                        maxSupportedFormat: supportedFormat,
                        acceptedModelVersion: acceptedModelVersion,
                        now: now()
                    )
                    if case .applied(let noteID) = tombstoneResult {
                        if let archive = serverRecord.serverRecordArchive {
                            try? database.setSyncStateValue(archive, forKey: Self.serverRecordKey(for: current.noteID))
                        }
                        onMeetingImported(noteID)
                        return .stoppedForRemote
                    }
                }

                // K2 U9: When another writer concurrently modified the server record (or received edits are enabled,
                // or the server record already requires K2 `minReader >= 2`), merge the full server record into
                // local state BEFORE persisting its change tag or publishing a higher revision — never overwrite
                // an unmerged peer revision.
                let requiresContentMerge = (
                    receivedMeetingEditsEnabled
                    || current.origin == .received
                    || (serverRecord.metadata?.minReader ?? SyncMeetingFormat.legacy) >= SyncMeetingFormat.receivedEditMinReader
                )
                if let serverMeta = serverRecord.metadata,
                   serverMeta.deletedAt == nil,
                   (requiresContentMerge || serverMeta.writer != writerID) {
                    if let compressed = serverRecord.compressedContent {
                        let serverPackage = SyncMeetingPackage(metadata: serverMeta, compressedContent: compressed)
                        let mergeResult = try await transfer.importPackage(
                            serverPackage,
                            accountHash: accountHash,
                            localWriter: writerID,
                            maxSupportedFormat: supportedFormat,
                            acceptedModelVersion: acceptedModelVersion,
                            now: now()
                        )
                        switch mergeResult {
                        case .applied(let noteID):
                            if let archive = serverRecord.serverRecordArchive {
                                serverArchive = archive
                                try? database.setSyncStateValue(archive, forKey: Self.serverRecordKey(for: current.noteID))
                            }
                            if let store {
                                if let liveParts = await currentPartsDigest(for: noteID, store: store) {
                                    persistPartsDigest(liveParts, for: noteID)
                                }
                                if let liveRec = await currentRecordingDigest(for: noteID, store: store) {
                                    persistRecordingDigest(liveRec, for: noteID)
                                }
                            }
                            needsUpdateIDs.remove(noteID.uuidString)
                            await reconcileReceivedAudioMetadata(noteID: noteID, audioRefs: serverMeta.audio, store: store)
                            onMeetingImported(noteID)
                        case .unchanged(let noteID):
                            if let archive = serverRecord.serverRecordArchive {
                                serverArchive = archive
                                try? database.setSyncStateValue(archive, forKey: Self.serverRecordKey(for: current.noteID))
                            }
                            needsUpdateIDs.remove(noteID.uuidString)
                        case .requiresUpdate(let noteID, let minReader):
                            needsUpdateIDs.insert(noteID.uuidString)
                            persistNeedsUpdate(for: accountHash)
                            try? await database.markSyncMeetingNeedsUpdate(noteID, minReader: minReader, now: now())
                            emitLog(.init(kind: .fetchNeedsUpdate, minReader: minReader, triggerCode: trigger.rawValue))
                            return .stoppedForRemote
                        case .tombstoneIgnored, .deletedNotShown, .locallyDeleted, .recordingInProgress:
                            return .stoppedForRemote
                        }
                        // If the incoming server timeline replaced our local timeline during conflict merge,
                        // our pre-packed `activeForcedAudioRefs` belong to our losing timeline: discard them,
                        // enqueue any unused losing server audio records uploaded in this pass for deletion,
                        // and adopt `serverMeta.audio`.
                        let livePartsAfterMerge = store != nil ? await currentPartsDigest(for: current.noteID, store: store!) : nil
                        if let expected = activeExpectedPartsDigest, livePartsAfterMerge != expected {
                            if let obsoleteRefs = activeForcedAudioRefs {
                                let serverNames = Set(serverMeta.audio.map(\.recordName))
                                let obsolete = obsoleteRefs.map(\.recordName).filter {
                                    uploadedAudioRecordNames.contains($0) && !serverNames.contains($0)
                                }
                                if !obsolete.isEmpty, let refreshed = try? database.syncMeeting(current.noteID) {
                                    try? await database.saveSyncMeeting(refreshed, enqueueAudioDeletions: obsolete, now: now())
                                }
                            }
                            activeForcedAudioRefs = nil
                            activeExpectedPartsDigest = nil
                        }
                        currentServerAudioRefs = serverMeta.audio
                        currentServerAudioNames = Set(serverMeta.audio.map(\.recordName))
                        if let refreshed = try? database.syncMeeting(current.noteID) {
                            current = refreshed
                            startingDirtySeq = refreshed.dirtySeq
                            if refreshed.stage == .synced && activeForcedAudioRefs == nil {
                                if let liveParts = livePartsAfterMerge {
                                    persistPartsDigest(liveParts, for: current.noteID)
                                }
                                if let liveRec = store != nil ? await currentRecordingDigest(for: current.noteID, store: store!) : nil {
                                    persistRecordingDigest(liveRec, for: current.noteID)
                                }
                                emitLog(.init(kind: .uploadSkippedUnchanged, revision: refreshed.revision, triggerCode: trigger.rawValue))
                                return .saved(hasMoreDirty: false)
                            }
                        }
                        baseRevision = serverMeta.revision
                        baseWriter = serverMeta.writer
                        nextRevision = max(nextRevision + 1, serverMeta.revision + 1)
                        if let activeForcedAudioRefs {
                            supersededAudioNames.formUnion(serverMeta.audio.map(\.recordName))
                            activeAudio = activeForcedAudioRefs
                        } else {
                            activeAudio = serverMeta.audio
                        }
                        continue
                    } else if requiresContentMerge {
                        // CloudKit `serverRecordChanged` omitted CKAsset bytes: do NOT persist the
                        // unmerged change tag and do NOT overwrite the server. Fetch and merge the
                        // full server record first (propagating fetch failures to retry backoff).
                        try? await database.updateSyncMeetingStage(current.noteID, stage: rollbackStage, now: now())
                        try await performFetch(
                            using: transport,
                            store: store,
                            accountHash: accountHash,
                            trigger: trigger,
                            generation: currentGen,
                            forceReset: false
                        )
                        if (try? database.syncMeeting(current.noteID))?.revision ?? 0 < serverMeta.revision {
                            try await performFetch(
                                using: transport,
                                store: store,
                                accountHash: accountHash,
                                trigger: trigger,
                                generation: currentGen,
                                forceReset: true
                            )
                        }
                        guard let refreshed = try? database.syncMeeting(current.noteID),
                              refreshed.revision >= serverMeta.revision else {
                            // Server record still not merged: stop without overwriting peer data.
                            return .stoppedForRemote
                        }
                        let livePartsAfterFetch = store != nil ? await currentPartsDigest(for: current.noteID, store: store!) : nil
                        if let expected = activeExpectedPartsDigest, livePartsAfterFetch != expected {
                            if let obsoleteRefs = activeForcedAudioRefs {
                                let serverNames = Set(refreshed.audioRefs.map(\.recordName))
                                let obsolete = obsoleteRefs.map(\.recordName).filter {
                                    uploadedAudioRecordNames.contains($0) && !serverNames.contains($0)
                                }
                                if !obsolete.isEmpty {
                                    try? await database.saveSyncMeeting(refreshed, enqueueAudioDeletions: obsolete, now: now())
                                }
                            }
                            activeForcedAudioRefs = nil
                            activeExpectedPartsDigest = nil
                        }
                        current = refreshed
                        currentServerAudioRefs = refreshed.audioRefs
                        currentServerAudioNames = Set(refreshed.audioRefs.map(\.recordName))
                        startingDirtySeq = refreshed.dirtySeq
                        if refreshed.stage == .synced && activeForcedAudioRefs == nil {
                            return .saved(hasMoreDirty: false)
                        }
                        if let fetchedArchive = try? database.syncStateValue(forKey: Self.serverRecordKey(for: current.noteID)) {
                            serverArchive = fetchedArchive
                        }
                        baseRevision = refreshed.revision
                        baseWriter = refreshed.writer
                        nextRevision = max(nextRevision + 1, refreshed.revision + 1)
                        if let activeForcedAudioRefs {
                            supersededAudioNames.formUnion(refreshed.audioRefs.map(\.recordName))
                            activeAudio = activeForcedAudioRefs
                        } else {
                            activeAudio = refreshed.audioRefs
                        }
                        continue
                    } else {
                        // K1 single-writer rebase (own meeting, received edits disabled, no CKAsset in conflict):
                        // preserve server archive, unknown fields, and existing audio refs.
                        if let archive = serverRecord.serverRecordArchive {
                            serverArchive = archive
                            try? database.setSyncStateValue(archive, forKey: Self.serverRecordKey(for: current.noteID))
                        }
                        currentServerAudioRefs = serverMeta.audio
                        currentServerAudioNames = Set(serverMeta.audio.map(\.recordName))
                        current = SyncMeetingRecord(
                            noteID: current.noteID,
                            accountHash: accountHash,
                            origin: current.origin,
                            revision: serverMeta.revision,
                            writer: serverMeta.writer,
                            baseRevision: serverMeta.baseRevision,
                            baseWriter: serverMeta.baseWriter,
                            contentSHA256: serverMeta.contentSHA256,
                            format: serverMeta.format,
                            minReader: serverMeta.minReader,
                            stage: rollbackStage,
                            deletedAt: serverMeta.deletedAt,
                            lastAccepted: current.lastAccepted,
                            sortTime: current.sortTime,
                            updatedAt: AppDatabase.timestamp(now()),
                            audioRefs: serverMeta.audio,
                            archive: current.archive,
                            dirtySeq: current.dirtySeq,
                            dirtyAt: current.dirtyAt
                        )
                        baseRevision = serverMeta.revision
                        baseWriter = serverMeta.writer
                        nextRevision = max(nextRevision + 1, serverMeta.revision + 1)
                        if let activeForcedAudioRefs {
                            supersededAudioNames.formUnion(serverMeta.audio.map(\.recordName))
                            activeAudio = activeForcedAudioRefs
                        } else {
                            activeAudio = serverMeta.audio
                        }
                        continue
                    }
                }

                // Confirmed safe to rebase onto server record (Project 1 non-archive, or own archive writer).
                if let archive = serverRecord.serverRecordArchive {
                    serverArchive = archive
                    try? database.setSyncStateValue(archive, forKey: Self.serverRecordKey(for: current.noteID))
                }

                // U6 / U9 (own writer): Rebase onto server record, preserve unknown fields, advance revision.
                if let serverMeta = serverRecord.metadata {
                    currentServerAudioRefs = serverMeta.audio
                    currentServerAudioNames = Set(serverMeta.audio.map(\.recordName))
                    // Identical content AND audio already exist on the server; adopt server version without re-uploading.
                    if serverMeta.deletedAt == nil && !serverMeta.contentSHA256.isEmpty
                        && serverMeta.contentSHA256 == package.metadata.contentSHA256
                        && serverMeta.audio == package.metadata.audio {
                        let livePartsDigest = store != nil ? await currentPartsDigest(for: current.noteID, store: store!) : nil
                        let liveRecordingDigest = store != nil ? await currentRecordingDigest(for: current.noteID, store: store!) : nil
                        let partsChangedDuringSave = current.origin == .own && store != nil && livePartsDigest != exportedPartsDigest
                        let recordingChangedDuringSave = store != nil && liveRecordingDigest != exportedRecordingDigest
                        let finalStage: SyncMeetingStage
                        if partsChangedDuringSave {
                            finalStage = .audioPending
                        } else if recordingChangedDuringSave {
                            finalStage = .pending
                        } else if forcedAudioRefs != nil || current.origin == .received {
                            finalStage = .synced
                        } else {
                            let needsAudio = (try? await meetingNeedsAudioSync(
                                noteID: current.noteID,
                                publishedAudio: serverMeta.audio,
                                store: store,
                                isArchive: current.archive
                            )) ?? false
                            finalStage = needsAudio ? .audioPending : .synced
                        }
                        let adoptedAccepted = (try? await transfer.lastAccepted(
                            for: package,
                            existingSeenRevisions: current.lastAccepted?.seenRevisions ?? [:]
                        )) ?? current.lastAccepted
                        let adopted = SyncMeetingRecord(
                            noteID: current.noteID,
                            accountHash: accountHash,
                            origin: current.origin,
                            revision: serverMeta.revision,
                            writer: serverMeta.writer,
                            baseRevision: serverMeta.baseRevision,
                            baseWriter: serverMeta.baseWriter,
                            contentSHA256: serverMeta.contentSHA256,
                            format: serverMeta.format,
                            minReader: serverMeta.minReader,
                            stage: finalStage,
                            deletedAt: nil,
                            lastAccepted: adoptedAccepted,
                            sortTime: current.sortTime,
                            updatedAt: AppDatabase.timestamp(now()),
                            audioRefs: serverMeta.audio,
                            archive: current.archive
                        )
                        let toDelete: [String]
                        if activeForcedAudioRefs != nil {
                            let kept = Set(serverMeta.audio.map(\.recordName))
                            toDelete = Array(supersededAudioNames.subtracting(kept)).sorted()
                        } else {
                            toDelete = []
                        }
                        let hasMore = try await database.saveSyncMeetingAfterUpload(
                            adopted,
                            startingDirtySeq: startingDirtySeq,
                            enqueueAudioDeletions: toDelete,
                            now: now()
                        )
                        if let exportedPartsDigest, (finalStage == .synced || partsChangedDuringSave) {
                            persistPartsDigest(exportedPartsDigest, for: current.noteID)
                        }
                        if let exportedRecordingDigest, (finalStage == .synced || recordingChangedDuringSave || partsChangedDuringSave) {
                            persistRecordingDigest(exportedRecordingDigest, for: current.noteID)
                        }
                        emitLog(.init(kind: .uploadSkippedUnchanged, revision: adopted.revision, triggerCode: trigger.rawValue))
                        return .saved(hasMoreDirty: hasMore)
                    }
                    baseRevision = serverMeta.revision
                    baseWriter = serverMeta.writer
                    nextRevision = max(nextRevision + 1, serverMeta.revision + 1)
                    if let activeForcedAudioRefs {
                        supersededAudioNames.formUnion(serverMeta.audio.map(\.recordName))
                        activeAudio = activeForcedAudioRefs
                    } else {
                        activeAudio = serverMeta.audio
                    }
                    current = SyncMeetingRecord(
                        noteID: current.noteID,
                        accountHash: accountHash,
                        origin: current.origin,
                        revision: serverMeta.revision,
                        writer: serverMeta.writer,
                        baseRevision: serverMeta.baseRevision,
                        baseWriter: serverMeta.baseWriter,
                        contentSHA256: serverMeta.contentSHA256,
                        format: serverMeta.format,
                        minReader: serverMeta.minReader,
                        stage: rollbackStage,
                        deletedAt: serverMeta.deletedAt,
                        lastAccepted: current.lastAccepted,
                        sortTime: current.sortTime,
                        updatedAt: AppDatabase.timestamp(now()),
                        audioRefs: serverMeta.audio,
                        archive: current.archive
                    )
                } else {
                    nextRevision += 1
                }
                try? await database.updateSyncMeetingStage(current.noteID, stage: rollbackStage, now: now())
            }
        }
        throw CloudSyncTransportError(domain: "ck", code: 14, category: .networkTransient, retryAfterSeconds: 5.0)
    }

    /// Uploads a retirement tombstone for an undone or conflict-superseded split second part (U9, AC2, AC3).
    private func uploadRetirementTombstone(
        _ initial: SyncMeetingRecord,
        accountHash: String,
        writerID: String,
        transport: any CloudSyncTransport,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws {
        guard let deletedAt = initial.deletedAt, !deletedAt.isEmpty else { return }
        var nextRevision: Int64 = max(1, initial.revision + 1)
        var baseRevision: Int64? = initial.revision > 0 ? initial.revision : nil
        var baseWriter: String? = initial.revision > 0 && !initial.writer.isEmpty ? initial.writer : nil
        var serverArchive: Data? = try? database.syncStateValue(forKey: Self.serverRecordKey(for: initial.noteID))
        var audioRefs = initial.audioRefs

        for attempt in 0...Self.maxConflictRetries {
            guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
            let metadata = SyncMeetingMetadata(
                noteID: initial.noteID,
                format: SyncMeetingFormat.current,
                minReader: max(SyncMeetingFormat.receivedEditMinReader, initial.minReader),
                revision: nextRevision,
                writer: writerID,
                baseRevision: baseRevision,
                baseWriter: baseWriter,
                deletedAt: deletedAt,
                contentSHA256: "",
                audio: audioRefs
            )
            let outgoing = CloudSyncOutgoingMeeting(
                metadata: metadata,
                compressedContent: nil,
                serverRecordArchive: serverArchive
            )
            guard isConfirmedAccount(accountHash, generation: currentGen) else { throw CancellationError() }
            let saveResult: CloudSyncSaveResult
            do {
                saveResult = try await transport.saveMeeting(outgoing)
            } catch let error as CloudSyncTransportError where error.category == .zoneNotFound {
                guard isConfirmedAccount(accountHash, generation: currentGen) else { throw CancellationError() }
                try await transport.ensureZones()
                guard isConfirmedAccount(accountHash, generation: currentGen) else { throw CancellationError() }
                emitLog(.init(kind: .zonesEnsured, triggerCode: trigger.rawValue))
                if attempt < Self.maxConflictRetries { continue }
                throw error
            } catch let error as CloudSyncTransportError where error.category == .quotaExceeded {
                try? await database.updateSyncMeetingStage(initial.noteID, stage: .quotaWait, now: now())
                throw error
            }
            guard isConfirmedAccount(accountHash, generation: currentGen) else { throw CancellationError() }

            switch saveResult {
            case .saved(let savedArchive, let stateData):
                if let savedArchive {
                    try? database.setSyncStateValue(savedArchive, forKey: Self.serverRecordKey(for: initial.noteID))
                }
                if let stateData {
                    try? database.setSyncStateValue(stateData, forKey: Self.engineStateKey)
                }
                let updated = SyncMeetingRecord(
                    noteID: initial.noteID,
                    accountHash: accountHash,
                    origin: .own,
                    revision: metadata.revision,
                    writer: writerID,
                    baseRevision: metadata.baseRevision,
                    baseWriter: metadata.baseWriter,
                    contentSHA256: "",
                    format: metadata.format,
                    minReader: metadata.minReader,
                    stage: .synced,
                    deletedAt: deletedAt,
                    lastAccepted: initial.lastAccepted,
                    sortTime: initial.sortTime,
                    updatedAt: AppDatabase.timestamp(now()),
                    audioRefs: audioRefs,
                    archive: false
                )
                try await database.saveSyncMeeting(updated)
                emitLog(.init(kind: .uploadCompleted, revision: updated.revision, triggerCode: trigger.rawValue))
                return
            case .conflict(let serverRecord, let stateData):
                if let stateData {
                    try? database.setSyncStateValue(stateData, forKey: Self.engineStateKey)
                }
                if let archive = serverRecord.serverRecordArchive {
                    serverArchive = archive
                    try? database.setSyncStateValue(archive, forKey: Self.serverRecordKey(for: initial.noteID))
                }
                if let serverMeta = serverRecord.metadata {
                    if let existingDel = serverMeta.deletedAt, !existingDel.isEmpty {
                        let adopted = SyncMeetingRecord(
                            noteID: initial.noteID,
                            accountHash: accountHash,
                            origin: .own,
                            revision: serverMeta.revision,
                            writer: serverMeta.writer,
                            baseRevision: serverMeta.baseRevision,
                            baseWriter: serverMeta.baseWriter,
                            contentSHA256: "",
                            format: serverMeta.format,
                            minReader: serverMeta.minReader,
                            stage: .synced,
                            deletedAt: existingDel,
                            lastAccepted: initial.lastAccepted,
                            sortTime: initial.sortTime,
                            updatedAt: AppDatabase.timestamp(now()),
                            audioRefs: serverMeta.audio,
                            archive: false
                        )
                        try await database.saveSyncMeeting(adopted)
                        return
                    }
                    // Peer published a late edit to this retired split child before our tombstone:
                    // absorb its speaker edits into the merged parent before advancing the tombstone.
                    // Transient failures propagate without overwriting the server record; permanent payload
                    // errors are skipped so a malformed packet never stalls tombstone retirement forever.
                    if receivedMeetingEditsEnabled, let store = await recordingStore() {
                        if let compressed = serverRecord.compressedContent {
                            let transfer = SyncMeetingTransfer(
                                database: database,
                                store: store,
                                receivedMeetingEditsEnabled: receivedMeetingEditsEnabled,
                                itemSyncEnabled: itemSyncEnabled,
                                itemHomeAccountHash: itemSyncEnabled ? loadItemHomeAccountHash() : nil
                            )
                            let latePkg = SyncMeetingPackage(metadata: serverMeta, compressedContent: compressed)
                            do {
                                if let parentCard = try await transfer.absorbLateSpeakersFromRetiredSplitChild(
                                    latePkg,
                                    existingChildSync: initial,
                                    accountHash: accountHash,
                                    localWriter: writerID,
                                    now: now()
                                ) {
                                    onMeetingImported(parentCard)
                                }
                            } catch where SyncMeetingTransfer.isPermanentLateSpeakerError(error) {
                                // Permanently malformed payload or absent parent: advance tombstone.
                            }
                        } else {
                            // CloudKit omitted CKAsset bytes on conflict: fetch full record to absorb late speakers.
                            try await performFetch(
                                using: transport,
                                store: store,
                                accountHash: accountHash,
                                trigger: trigger,
                                generation: currentGen,
                                forceReset: false
                            )
                        }
                    }
                    baseRevision = serverMeta.revision
                    baseWriter = serverMeta.writer
                    nextRevision = max(nextRevision + 1, serverMeta.revision + 1)
                    if !serverMeta.audio.isEmpty { audioRefs = serverMeta.audio }
                } else {
                    nextRevision += 1
                }
            }
        }
        throw CloudSyncTransportError(domain: "ck", code: 14, category: .networkTransient, retryAfterSeconds: 5.0)
    }

    // MARK: - Audio Upload, Verification & Deletion (U10)

    private func meetingNeedsAudioSync(
        noteID: UUID,
        recordingID suppliedRecordingID: UUID? = nil,
        publishedAudio: [SyncAudioRef],
        store: MeetingStore?,
        snapshot suppliedSnapshot: MeetingStore.AudioSyncSnapshot? = nil,
        isArchive: Bool = false,
        isReceived: Bool = false
    ) async throws -> Bool {
        guard let store else { return false }
        let recordingID: UUID
        if let suppliedRecordingID {
            recordingID = suppliedRecordingID
        } else if let note = try database.note(noteID),
                  let resolved = RecordingNote.recordingID(note.plaudID) {
            recordingID = resolved
        } else {
            return false
        }
        let snapshot: MeetingStore.AudioSyncSnapshot
        if let suppliedSnapshot {
            snapshot = suppliedSnapshot
        } else {
            guard let loaded = try? await store.audioSyncSnapshot(for: recordingID) else {
                return false
            }
            snapshot = loaded
        }
        let nonEmptyChannels = [Channel.mic, .remote].filter { snapshot.tracks[$0] != nil }
        let refsByChannel = Dictionary(uniqueKeysWithValues: publishedAudio.map { ($0.channel, $0) })
        let nonEmptyNames = Set(nonEmptyChannels.map(\.rawValue))
        // If a trim/split emptied a previously published audio channel, republish audioRefs without it.
        if publishedAudio.contains(where: { !nonEmptyNames.contains($0.channel) }) {
            return true
        }
        guard !nonEmptyChannels.isEmpty else { return false }
        for channel in nonEmptyChannels {
            guard let track = snapshot.tracks[channel], track.expectedFrames > 0 else {
                continue
            }
            let expectedFrames = track.expectedFrames
            let ref = refsByChannel[channel.rawValue]
            let packed = track.packed

            // Fast SQLite-only path (zero disk / WAV reads): already uploaded and verified for this timeline.
            if !isReceived,
               let ref, ref.frames == expectedFrames,
               let packed,
               packed.frames == expectedFrames,
               packed.sha256.lowercased() == ref.sha256.lowercased(),
               (packed.state != .remote || isArchive),
               packed.verifiedAt != nil {
                continue
            }
            if isReceived,
               let ref, ref.frames == expectedFrames,
               (packed == nil || packed?.state == .remote || packed?.sha256.lowercased() == ref.sha256.lowercased()) {
                continue
            }

            let hasWAV = (try? await store.hasLocalPartFiles(recordingID, channel: channel)) == true

            if isReceived {
                // Received meeting audio only needs upload when local audio was edited and exists on disk.
                if (packed != nil && packed?.state != .remote) || hasWAV {
                    return true
                }
                continue
            }

            if let ref, ref.frames == expectedFrames {
                if let packed,
                   packed.frames == expectedFrames,
                   packed.sha256.lowercased() == ref.sha256.lowercased() {
                    // Peer Mac published new audio for this own meeting (no local matching WAVs): download it, never re-upload.
                    if !hasWAV {
                        continue
                    }
                } else if !hasWAV && (packed == nil || packed?.state == .remote) {
                    // Server already holds matching audio for this timeline and this Mac has no local audio source:
                    // download from server rather than packing/uploading.
                    continue
                }
            }
            if isArchive {
                // U5: If no WAV part is readable (missing folder or all WAVs damaged), transfer text only.
                if (try? await store.hasReadableAudioParts(for: recordingID, channel: channel)) != true {
                    continue
                }
            }
            return true
        }
        return false
    }

    /// Restores `.audioPending` if an own meeting's text Rev 1 was fetched back from iCloud after a crash
    /// between server save and local stage commit, so its audio never gets dropped from the upload queue.
    /// Never flips a foreign-adopted server record (`sync.writer != localWriter`) back into upload.
    private func reconcileOwnAudioStageIfNeeded(
        noteID: UUID,
        accountHash: String,
        localWriter: String,
        store: MeetingStore?
    ) async {
        guard let store,
              let sync = try? database.syncMeeting(noteID),
              sync.origin == .own,
              sync.accountHash == accountHash,
              sync.stage == .synced,
              sync.deletedAt == nil,
              !(sync.archive && !sync.writer.isEmpty && sync.writer != localWriter) else {
            return
        }
        if receivedMeetingEditsEnabled && !sync.writer.isEmpty && sync.writer != localWriter && !sync.audioRefs.isEmpty {
            return
        }
        let needsAudio = (try? await meetingNeedsAudioSync(
            noteID: noteID,
            publishedAudio: sync.audioRefs,
            store: store,
            isArchive: sync.archive
        )) ?? false
        if needsAudio {
            try? await database.updateSyncMeetingStage(noteID, stage: .audioPending, now: now())
        }
    }

    private func recordRemoteTombstone(_ metadata: SyncMeetingMetadata, accountHash: String) async {
        let existing = try? database.syncMeeting(metadata.noteID)
        let sortTime: String
        if let existing, !existing.sortTime.isEmpty {
            sortTime = existing.sortTime
        } else if let note = try? database.note(metadata.noteID) {
            sortTime = note.start
        } else {
            sortTime = ""
        }
        let tombstoneRecord = SyncMeetingRecord(
            noteID: metadata.noteID,
            accountHash: accountHash,
            origin: existing?.origin ?? .own,
            revision: metadata.revision,
            writer: metadata.writer,
            baseRevision: metadata.baseRevision,
            baseWriter: metadata.baseWriter,
            contentSHA256: "",
            format: metadata.format,
            minReader: metadata.minReader,
            stage: .synced,
            deletedAt: metadata.deletedAt,
            lastAccepted: existing?.lastAccepted,
            sortTime: sortTime,
            updatedAt: AppDatabase.timestamp(now()),
            audioRefs: metadata.audio,
            archive: existing?.archive ?? true
        )
        try? await database.saveSyncMeeting(tombstoneRecord)
    }

    /// Returns true only for pass-wide transport/auth/quota/reset errors that should stop the
    /// active pass; per-meeting export/transfer/record rejections stay isolated to that meeting.
    private static func isPassWideUploadError(_ classified: CloudSyncTransportError) -> Bool {
        switch classified.category {
        case .encryptedDataReset, .quotaExceeded, .notAuthenticated, .userDeletedZone:
            return true
        case .networkTransient, .rateLimited, .accountTemporarilyUnavailable:
            return classified.domain != "transfer"
        case .serverRecordChanged, .zoneNotFound, .missingEntitlement, .unknownItem, .other:
            return false
        }
    }

    /// Uploads any ready text-only pending meetings between audio tracks so new meeting text
    /// never waits behind an existing audio upload/download queue (R2, U8, U10).
    /// Runs strictly serialized on the active pass's account and generation, respects edit
    /// coalescing, never recurses into audio packing, and isolates per-meeting failures so
    /// healthy audio uploads and downloads keep making progress.
    private func drainReadyTextUploads(
        excluding excludingNoteID: UUID? = nil,
        using transport: any CloudSyncTransport,
        store: MeetingStore?,
        accountHash: String,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws {
        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
        if let quotaDeadline = quotaRetryNotBefore, quotaDeadline.timeIntervalSince(now()) > 0 {
            return
        }
        let queue = try await database.pendingUploadSyncMeetings(
            accountHash: accountHash,
            includeReceived: receivedMeetingEditsEnabled
        )
        guard !queue.isEmpty else { return }

        let writerID = try loadOrCreateWriterID()
        let transfer = SyncMeetingTransfer(
            database: database,
            store: store,
            receivedMeetingEditsEnabled: receivedMeetingEditsEnabled,
            itemSyncEnabled: itemSyncEnabled,
            itemHomeAccountHash: itemSyncEnabled ? loadItemHomeAccountHash() : nil
        )
        var earliestReadyAt: Date?

        func recordCoalesceDeadline(_ date: Date) {
            if let existing = earliestReadyAt {
                if date < existing { earliestReadyAt = date }
            } else {
                earliestReadyAt = date
            }
        }

        for queued in queue {
            guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
            guard queued.noteID != excludingNoteID,
                  !failedTextDrainNoteIDsInCurrentPass.contains(queued.noteID),
                  !deferAllDirtyPeopleUploadsInCurrentPass,
                  !deferredDirtyPeopleNoteIDsInCurrentPass.contains(queued.noteID) else { continue }
            guard let item = try? database.syncMeeting(queued.noteID),
                  (item.origin == .own || (receivedMeetingEditsEnabled && item.origin == .received && item.revision > 0 && item.dirtyAt != nil)),
                  item.accountHash == accountHash,
                  item.stage == .pending || item.stage == .uploading || item.stage == .quotaWait,
                  item.stage != .needsUpdate,
                  !needsUpdateIDs.contains(item.noteID.uuidString) else { continue }

            if item.archive && !item.writer.isEmpty && item.writer != writerID {
                try? await database.clearDirtyAndMarkSynced(item.noteID, now: now())
                continue
            }

            if editCoalesceSeconds > 0,
               let dirtyAt = item.dirtyAt,
               let dirtyDate = PlaudTime.parseUTC(dirtyAt) {
                let readyAt = dirtyDate.addingTimeInterval(editCoalesceSeconds)
                if readyAt > now() {
                    recordCoalesceDeadline(readyAt)
                    continue
                }
            }

            // Skip edited meetings that require re-packing audio first; those run in the normal pass.
            if (item.origin == .own || (receivedMeetingEditsEnabled && item.origin == .received)),
               item.revision > 0,
               !item.audioRefs.isEmpty,
               let store,
               (try? await meetingNeedsAudioSync(
                   noteID: item.noteID,
                   publishedAudio: item.audioRefs,
                   store: store,
                   isArchive: item.archive,
                   isReceived: item.origin == .received
               )) == true {
                if pendingPassTrigger == nil {
                    pendingPassTrigger = .localChange
                }
                continue
            }

            do {
                let outcome = try await uploadOneMeeting(
                    item,
                    accountHash: accountHash,
                    writerID: writerID,
                    transfer: transfer,
                    store: store,
                    transport: transport,
                    trigger: trigger,
                    generation: currentGen
                )
                if case .saved(let hasMoreDirty) = outcome {
                    if hasMoreDirty,
                       editCoalesceSeconds > 0,
                       let refreshed = try? database.syncMeeting(item.noteID),
                       let dirtyAt = refreshed.dirtyAt,
                       let dirtyDate = PlaudTime.parseUTC(dirtyAt) {
                        let readyAt = dirtyDate.addingTimeInterval(editCoalesceSeconds)
                        recordCoalesceDeadline(max(readyAt, now().addingTimeInterval(0.001)))
                    }
                    if pendingPassTrigger == nil,
                       let refreshed = try? database.syncMeeting(item.noteID),
                       refreshed.stage == .audioPending || refreshed.deletedAt != nil {
                        pendingPassTrigger = .recordingReady
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let classified = CloudSyncTransportError.classify(error)
                if Self.isPassWideUploadError(classified) {
                    throw error
                }
                failedTextDrainNoteIDsInCurrentPass.insert(item.noteID)
                emitLog(.init(
                    kind: .uploadFailed,
                    errorDomain: classified.domain,
                    errorCode: classified.code,
                    errorCategory: classified.category,
                    triggerCode: trigger.rawValue
                ))
            }
        }

        if let earliestReadyAt,
           coalesceDeadline == nil || earliestReadyAt < coalesceDeadline! {
            scheduleCoalesceWake(until: earliestReadyAt, generation: currentGen)
        }
    }

    private func performAudioUploads(
        using transport: any CloudSyncTransport,
        store: MeetingStore,
        accountHash: String,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws {
        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
        let writerID = try loadOrCreateWriterID()
        let transfer = SyncMeetingTransfer(
            database: database,
            store: store,
            receivedMeetingEditsEnabled: receivedMeetingEditsEnabled,
            itemSyncEnabled: itemSyncEnabled,
            itemHomeAccountHash: itemSyncEnabled ? loadItemHomeAccountHash() : nil
        )
        let pageSize = 100
        var cursor: (sortTime: String, noteID: UUID)?
        var firstError: Error?

        while isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled {
            let queue = try await database.pendingAudioUploadSyncMeetings(
                accountHash: accountHash,
                after: cursor,
                limit: pageSize,
                includeReceived: receivedMeetingEditsEnabled
            )
            if queue.isEmpty { break }

            for item in queue {
                guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
                if deferAllDirtyPeopleUploadsInCurrentPass || deferredDirtyPeopleNoteIDsInCurrentPass.contains(item.noteID) {
                    continue
                }
                guard (item.origin == .own || (receivedMeetingEditsEnabled && item.origin == .received && item.revision > 0)),
                      item.accountHash == accountHash,
                      item.stage == .audioPending,
                      !needsUpdateIDs.contains(item.noteID.uuidString) else { continue }
                do {
                    try await drainReadyTextUploads(
                        excluding: item.noteID,
                        using: transport,
                        store: store,
                        accountHash: accountHash,
                        trigger: trigger,
                        generation: currentGen
                    )
                } catch let error as CloudSyncTransportError where error.category == .encryptedDataReset {
                    guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { throw CancellationError() }
                    guard !didResetKeysInCurrentPass else { throw error }
                    didResetKeysInCurrentPass = true
                    try await handleEncryptedDataReset(accountHash: accountHash, using: transport, store: store, trigger: trigger, generation: currentGen)
                    if pendingPassTrigger == nil { pendingPassTrigger = .retry }
                    return
                }
                guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
                do {
                    try await uploadAudioForMeeting(
                        item,
                        accountHash: accountHash,
                        writerID: writerID,
                        transfer: transfer,
                        store: store,
                        transport: transport,
                        trigger: trigger,
                        generation: currentGen
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as CloudSyncTransportError where error.domain != "audio" {
                    // Transport-wide CloudKit/network failure (offline, quota, rate limit, auth): stop this pass.
                    throw error
                } catch {
                    // Per-meeting local file or readback failure: record and continue so other healthy meetings upload.
                    let classified = CloudSyncTransportError.classify(error)
                    emitLog(.init(
                        kind: .audioUploadFailed,
                        errorDomain: classified.domain,
                        errorCode: classified.code,
                        errorCategory: classified.category,
                        triggerCode: trigger.rawValue
                    ))
                    if firstError == nil { firstError = error }
                }
            }

            guard queue.count == pageSize, let last = queue.last else { break }
            cursor = (last.sortTime, last.noteID)
        }

        if let firstError { throw firstError }
    }

    /// Shared track compression, upload, readback SHA-256 verification, and `verifiedAt` recording
    /// used by both new-meeting and archive-meeting audio uploads (U10).
    private func packAndVerifyAudioTracks(
        noteID: UUID,
        recordingID: UUID,
        channels: [Channel],
        existingServerRefs: [SyncAudioRef] = [],
        stopOnProcessing: Bool,
        accountHash: String,
        store: MeetingStore,
        transport: any CloudSyncTransport,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws -> (refs: [SyncAudioRef], uploadedRecordNames: Set<String>, partsDigest: String?)? {
        func shouldContinue() -> Bool {
            isEnabled && !recordingActive && (!stopOnProcessing || !processingActive) && generation == currentGen && !Task.isCancelled
        }
        let existingRefsByChannel = Dictionary(uniqueKeysWithValues: existingServerRefs.map { ($0.channel, $0) })
        let serverRecordNames = Set(existingServerRefs.map(\.recordName))
        let partsBefore = try? await store.partsSignature(for: recordingID)
        var verifiedRefs: [SyncAudioRef] = []
        var uploadedRecordNames: Set<String> = []
        for channel in channels {
            guard shouldContinue() else {
                if stopOnProcessing { throw CancellationError() }
                return nil
            }
            // If the server already holds audio for this exact timeline and we have no ready local packed copy
            // matching it, never degrade the good server copy when any source WAV is missing on disk.
            if let existingRef = existingRefsByChannel[channel.rawValue],
               let expectedFrames = try? await store.trackFrameCount(for: recordingID, channel: channel),
               existingRef.frames == expectedFrames {
                let localPacked = try? await store.packedAudio(for: recordingID, channel: channel)
                let hasIntactReady = localPacked != nil && localPacked?.state != .remote && localPacked?.frames == expectedFrames
                if !hasIntactReady,
                   (try? await store.hasAllLocalPartFiles(recordingID, channel: channel)) != true {
                    throw CloudSyncTransportError(domain: "audio", code: 6, category: .networkTransient)
                }
            }
            let packed: PackedAudio
            do {
                guard let ensured = try await store.ensurePackedTrack(recordingID, channel: channel) else { continue }
                packed = ensured
            } catch MeetingAudioError.recordingInProgress {
                if stopOnProcessing { throw CancellationError() }
                return nil
            } catch MeetingAudioError.busy {
                throw CloudSyncTransportError(domain: "audio", code: 3, category: .networkTransient, retryAfterSeconds: 2.0)
            } catch MeetingAudioError.audioNotDownloaded, MeetingAudioError.invalidWAV, MeetingAudioError.unavailable {
                // Missing or unreadable source audio: defer upload with standard exponential backoff
                // without ever uploading silence or overwriting server audio.
                throw CloudSyncTransportError(domain: "audio", code: 6, category: .networkTransient)
            }
            if let existingRef = existingRefsByChannel[channel.rawValue],
               existingRef.frames == packed.frames,
               packed.sha256.lowercased() != existingRef.sha256.lowercased(),
               !packed.unreadableParts.isEmpty {
                // Never overwrite a healthy server copy of this timeline with a degraded local pack.
                throw CloudSyncTransportError(domain: "audio", code: 6, category: .networkTransient)
            }

            guard shouldContinue() else {
                if stopOnProcessing { throw CancellationError() }
                return nil
            }
            let (localSHA, fileBytes) = try CloudSyncSchema.fileDigestAndSize(at: packed.file)
            guard localSHA == packed.sha256.lowercased(), fileBytes > 0 else {
                throw CloudSyncTransportError(domain: "audio", code: 4, category: .networkTransient, retryAfterSeconds: 2.0)
            }

            let recordName = SyncAudioRef.recordName(noteID: noteID, channel: channel.rawValue, sha256: localSHA)
            let audioMeta = CloudSyncAudioMetadata(
                format: SyncMeetingFormat.current,
                sha256: localSHA,
                bytes: fileBytes,
                frames: packed.frames
            )

            // `verifiedAt` alone does NOT prove the audio record still lives on the server (another Mac may
            // have replaced and deleted it). Skip uploading only when this exact `recordName` is present in
            // the last accepted server version of the meeting; otherwise verify live server presence first
            // (avoiding redundant re-upload after a crash before Rev 2) and upload + readback-verify if absent.
            if packed.verifiedAt == nil || !serverRecordNames.contains(recordName) {
                var confirmedLiveOnServer = false
                if packed.verifiedAt != nil {
                    do {
                        let existingReadback = try await transport.fetchAudio(recordName: recordName)
                        defer { try? FileManager.default.removeItem(at: existingReadback.fileURL) }
                        let (readbackSHA, readbackBytes) = try CloudSyncSchema.fileDigestAndSize(at: existingReadback.fileURL)
                        if existingReadback.metadata.sha256.lowercased() == localSHA,
                           existingReadback.metadata.bytes == fileBytes,
                           existingReadback.metadata.frames == packed.frames,
                           readbackSHA == localSHA,
                           readbackBytes == fileBytes {
                            confirmedLiveOnServer = true
                            uploadedRecordNames.insert(recordName)
                        }
                    } catch let error as CloudSyncTransportError where error.category == .unknownItem || error.category == .zoneNotFound {
                        confirmedLiveOnServer = false
                    }
                }

                if !confirmedLiveOnServer {
                    try await saveAudioWithZoneNotFoundRecovery(
                        recordName: recordName,
                        metadata: audioMeta,
                        fileURL: packed.file,
                        transport: transport,
                        trigger: trigger
                    )
                    emitLog(.init(kind: .audioUploaded, bytes: fileBytes, frames: packed.frames, triggerCode: trigger.rawValue))

                    guard shouldContinue() else {
                        if stopOnProcessing { throw CancellationError() }
                        return nil
                    }

                    // U10 / AC2: Read back the uploaded file from CloudKit into a temporary file and verify SHA-256
                    // before writing `verifiedAt` or advertising the track in `Meeting`.
                    let readback = try await transport.fetchAudio(recordName: recordName)
                    defer { try? FileManager.default.removeItem(at: readback.fileURL) }

                    let (readbackSHA, readbackBytes) = try CloudSyncSchema.fileDigestAndSize(at: readback.fileURL)
                    guard readback.metadata.sha256.lowercased() == localSHA,
                          readback.metadata.bytes == fileBytes,
                          readback.metadata.frames == packed.frames,
                          readbackSHA == localSHA,
                          readbackBytes == fileBytes else {
                        emitLog(.init(kind: .audioVerifyFailed, bytes: readbackBytes, frames: packed.frames, triggerCode: trigger.rawValue))
                        throw CloudSyncTransportError(domain: "audio", code: 2, category: .networkTransient)
                    }

                    guard shouldContinue() else {
                        if stopOnProcessing { throw CancellationError() }
                        return nil
                    }
                    try await store.markPackedAudioVerified(recordingID, channel: channel, sha256: localSHA, at: now())
                    uploadedRecordNames.insert(recordName)
                    emitLog(.init(kind: .audioVerified, bytes: fileBytes, frames: packed.frames, triggerCode: trigger.rawValue))
                }
            }

            verifiedRefs.append(SyncAudioRef(
                channel: channel.rawValue,
                recordName: recordName,
                sha256: localSHA,
                bytes: fileBytes,
                frames: packed.frames
            ))
            // Drain any newly ready meeting text immediately after each audio track finishes
            // so new text never waits behind remaining tracks or meetings in the audio queue.
            try await drainReadyTextUploads(
                excluding: noteID,
                using: transport,
                store: store,
                accountHash: accountHash,
                trigger: trigger,
                generation: currentGen
            )
        }
        guard shouldContinue() else {
            if stopOnProcessing { throw CancellationError() }
            return nil
        }
        return (verifiedRefs, uploadedRecordNames, partsBefore)
    }

    private func uploadAudioForMeeting(
        _ item: SyncMeetingRecord,
        accountHash: String,
        writerID: String,
        transfer: SyncMeetingTransfer,
        store: MeetingStore,
        transport: any CloudSyncTransport,
        rollbackStage: SyncMeetingStage = .audioPending,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws {
        guard item.accountHash == accountHash else { return }
        if item.archive && !item.writer.isEmpty && item.writer != writerID {
            try? await database.clearDirtyAndMarkSynced(item.noteID, now: now())
            return
        }
        guard let note = try database.note(item.noteID),
              let recordingID = RecordingNote.recordingID(note.plaudID) else {
            try await database.updateSyncMeetingStage(item.noteID, stage: .synced, now: now())
            return
        }
        let recording: StoredRecording
        do {
            recording = try await store.recording(recordingID)
        } catch MeetingAudioError.missingMeeting {
            return
        }
        guard recording.outcome != .recording else { return }

        if item.archive {
            // U3 / U6: Respect free-disk guard and conflicting edit journal before re-packing edited archive audio.
            if (try? await store.hasConflictingJournal(for: recordingID)) == true {
                return
            }
            if let estimate = try? await store.archiveAudioEstimate(for: recordingID) {
                guard let freeBytes = availableDiskBytes(store.storageRoot),
                      freeBytes > Self.minimumFreeDiskBytes,
                      freeBytes - estimate.estimatedBytes > Self.minimumFreeDiskBytes else {
                    try? await store.evictArchivePackedAudio(recordingID, channels: [.mic, .remote], markRemote: false)
                    emitLog(.init(kind: .archiveDeferredLowSpace, bytes: estimate.estimatedBytes, triggerCode: trigger.rawValue))
                    return
                }
            }
        }

        if !item.archive && !item.audioRefs.isEmpty {
            let stillNeedsAudio = (try? await meetingNeedsAudioSync(
                noteID: item.noteID,
                publishedAudio: item.audioRefs,
                store: store,
                isArchive: item.archive,
                isReceived: item.origin == .received
            )) ?? true
            if !stillNeedsAudio {
                try await database.updateSyncMeetingStage(item.noteID, stage: .synced, now: now())
                return
            }
        }

        var channels = [Channel.mic, .remote].filter { ch in
            recording.tracks.first(where: { $0.channel == ch })?.parts.isEmpty == false
        }
        if item.archive {
            var readable: [Channel] = []
            for ch in channels {
                if (try? await store.hasReadableAudioParts(for: recordingID, channel: ch)) == true {
                    readable.append(ch)
                }
            }
            channels = readable
        }
        if channels.isEmpty {
            if item.archive {
                let currentSig = try? await store.partsSignature(for: recordingID)
                _ = try await uploadOneMeeting(
                    item,
                    accountHash: accountHash,
                    writerID: writerID,
                    transfer: transfer,
                    store: store,
                    transport: transport,
                    forcedAudioRefs: [],
                    expectedPartsDigest: currentSig,
                    rollbackStage: rollbackStage,
                    trigger: trigger,
                    generation: currentGen
                )
                try? await store.evictArchivePackedAudio(recordingID, channels: [.mic, .remote], markRemote: false)
            } else {
                try await database.updateSyncMeetingStage(item.noteID, stage: .synced, now: now())
            }
            return
        }

        var didRecoverZoneReset = false
        for uploadAttempt in 0...Self.maxConflictRetries {
            do {
                let latestBeforePack = (try? database.syncMeeting(item.noteID)) ?? item
                guard let verified = try await packAndVerifyAudioTracks(
                    noteID: item.noteID,
                    recordingID: recordingID,
                    channels: channels,
                    existingServerRefs: latestBeforePack.audioRefs,
                    stopOnProcessing: item.archive,
                    accountHash: accountHash,
                    store: store,
                    transport: transport,
                    trigger: trigger,
                    generation: currentGen
                ) else {
                    if item.archive {
                        try? await store.evictArchivePackedAudio(recordingID, channels: [.mic, .remote], markRemote: false)
                    }
                    return
                }

                // If `parts` changed while packing, abort publication so mismatched audio+text is never saved.
                if (try? await store.partsSignature(for: recordingID)) != verified.partsDigest {
                    if item.archive {
                        try? await store.evictArchivePackedAudio(recordingID, channels: [.mic, .remote], markRemote: false)
                    }
                    throw CloudSyncTransportError(domain: "audio", code: 3, category: .networkTransient, retryAfterSeconds: 1.0)
                }

                // Publish updated `Meeting` revision carrying the verified `audio` refs (and enqueue old refs for deletion).
                let latest = (try? database.syncMeeting(item.noteID)) ?? latestBeforePack
                let outcome = try await uploadOneMeeting(
                    latest,
                    accountHash: accountHash,
                    writerID: writerID,
                    transfer: transfer,
                    store: store,
                    transport: transport,
                    forcedAudioRefs: verified.refs,
                    uploadedAudioRecordNames: verified.uploadedRecordNames,
                    expectedPartsDigest: verified.partsDigest,
                    rollbackStage: rollbackStage,
                    trigger: trigger,
                    generation: currentGen
                )
                if outcome == .needsAudioUpload {
                    if uploadAttempt < Self.maxConflictRetries {
                        continue
                    }
                    if item.archive {
                        try? await store.evictArchivePackedAudio(recordingID, channels: [.mic, .remote], markRemote: false)
                    }
                    throw CloudSyncTransportError(domain: "audio", code: 7, category: .networkTransient)
                }
                if item.archive {
                    let postSave = try? database.syncMeeting(item.noteID)
                    let audioPublished = (outcome != .stoppedForRemote)
                        && (postSave?.stage != .audioPending)
                        && (postSave?.audioRefs == verified.refs)
                    if audioPublished {
                        let wavChannels = (try? await store.localPartChannels(for: [recordingID])[recordingID]) ?? []
                        if !wavChannels.isEmpty {
                            try? await store.evictArchivePackedAudio(
                                recordingID,
                                channels: Array(wavChannels),
                                markRemote: true
                            )
                            emitLog(.init(kind: .archivePackedEvicted, count: wavChannels.count, triggerCode: trigger.rawValue))
                        }
                    } else {
                        try? await store.evictArchivePackedAudio(recordingID, channels: channels, markRemote: false)
                    }
                }
                return
            } catch let error as CloudSyncTransportError where error.category == .encryptedDataReset {
                if item.archive {
                    try? await store.evictArchivePackedAudio(recordingID, channels: [.mic, .remote], markRemote: false)
                }
                guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { throw CancellationError() }
                guard !didResetKeysInCurrentPass else { throw error }
                didResetKeysInCurrentPass = true
                // Zone keys were reset: re-queue own meetings for this account, wipe their verified state,
                // recreate zones, and re-verify ALL tracks from Track 1 so no reference from the deleted
                // zone can ever be published.
                try await handleEncryptedDataReset(accountHash: accountHash, using: transport, store: store, trigger: trigger, generation: currentGen)
                if !didRecoverZoneReset {
                    didRecoverZoneReset = true
                    continue
                }
                throw error
            } catch {
                if item.archive {
                    try? await store.evictArchivePackedAudio(recordingID, channels: [.mic, .remote], markRemote: false)
                }
                throw error
            }
        }
    }

    // MARK: - Archive Migration (U1-U6, U9)

    /// Metadata-only check (SQLite `parts` + `packedAudio`, zero WAV reads) that detects timeline edits
    /// (trim, split, restore, continuation join) on already-synced own meetings so new audio uploads (U6, AC7).
    /// Requeues directly to `.audioPending` when `revision > 0` so new trimmed text and new verified audio
    /// publish atomically together rather than publishing trimmed text with stale audio references.
    private func requeueModifiedOwnAudioMeetings(accountHash: String, store: MeetingStore) async {
        guard let writerID = try? loadOrCreateWriterID() else { return }
        guard let synced = try? await database.syncedOwnAudioDigestEntries(
            accountHash: accountHash,
            includeReceived: receivedMeetingEditsEnabled
        ), !synced.isEmpty else { return }
        let owned = synced.filter { !($0.archive && !$0.writer.isEmpty && $0.writer != writerID) }
        guard !owned.isEmpty else { return }
        guard let currentSignatures = try? await store.partsSignatures(for: owned.map(\.recordingID)) else { return }

        for entry in owned {
            let currentSig = currentSignatures[entry.recordingID]
            // Fast path: unchanged `parts` digest needs zero per-meeting store or disk checks.
            if let storedSig = entry.storedPartsDigest, storedSig == currentSig {
                continue
            }
            if (try? await store.hasConflictingJournal(for: entry.recordingID)) == true {
                continue
            }
            // Never requeue a meeting for audio upload while peer-published `.remote` audio is awaiting download.
            let audioSnapshot = try? await store.audioSyncSnapshot(for: entry.recordingID)
            var hasPendingRemoteDownload = false
            for ch in [Channel.mic, .remote] {
                if let packed = audioSnapshot?.tracks[ch]?.packed,
                   packed.state == .remote,
                   (try? await store.hasLocalPartFiles(entry.recordingID, channel: ch)) != true {
                    hasPendingRemoteDownload = true
                    break
                }
            }
            if hasPendingRemoteDownload { continue }
            let nextStage: SyncMeetingStage = entry.revision > 0 ? .audioPending : .pending
            if entry.storedPartsDigest != nil {
                try? await store.clearPackedAudioVerification(for: [entry.recordingID])
                try? await database.updateSyncMeetingStage(entry.noteID, stage: nextStage, now: now())
                continue
            }
            // Backfill baseline digest or detect an edit that already deleted/invalidated `packedAudio`.
            var invalidated = false
            if let record = try? database.syncMeeting(entry.noteID), !record.audioRefs.isEmpty {
                for ref in record.audioRefs {
                    guard let ch = Channel(rawValue: ref.channel) else { continue }
                    let track = audioSnapshot?.tracks[ch]
                    let packed = track?.packed
                    let expectedFrames = track?.expectedFrames
                    if packed == nil || expectedFrames != ref.frames || packed?.frames != ref.frames {
                        invalidated = true
                        break
                    }
                }
            }
            if invalidated {
                try? await store.clearPackedAudioVerification(for: [entry.recordingID])
                try? await database.updateSyncMeetingStage(entry.noteID, stage: nextStage, now: now())
            } else if let currentSig {
                persistPartsDigest(currentSig, for: entry.noteID)
            }
        }
    }

    /// Sweeps any local `.m4a` left behind after a crash between Rev 2 publication/DB update and eviction (U2, AC3).
    /// Only inspects synced own archive meetings and only evicts channels that still have original WAVs on disk,
    /// so a peer-trimmed or WAV-deleted archive meeting never loses its sole local `.m4a` copy.
    private func sweepStaleArchivePackedAudio(store: MeetingStore, includeDirectoryScan: Bool = true) async {
        guard let archiveIDs = try? await database.syncedOwnArchiveRecordingIDs(), !archiveIDs.isEmpty else { return }
        try? await store.sweepStaleArchivePackedAudio(for: archiveIDs, includeDirectoryScan: includeDirectoryScan)
    }

    private func performArchiveMigration(
        using transport: any CloudSyncTransport,
        store: MeetingStore?,
        accountHash: String,
        allowAudioDeletions: Bool = true,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws {
        guard isEnabled, !recordingActive, !processingActive, generation == currentGen, !Task.isCancelled else { return }
        if let store, !didSweepArchivePackedAudio {
            await sweepStaleArchivePackedAudio(store: store, includeDirectoryScan: true)
            didSweepArchivePackedAudio = true
        }

        let writerID = try loadOrCreateWriterID()
        let transfer = SyncMeetingTransfer(
            database: database,
            store: store,
            receivedMeetingEditsEnabled: receivedMeetingEditsEnabled,
            itemSyncEnabled: itemSyncEnabled,
            itemHomeAccountHash: itemSyncEnabled ? loadItemHomeAccountHash() : nil
        )
        var skippedInPass = Set<UUID>()
        var firstError: Error?

        while isEnabled, !recordingActive, !processingActive, generation == currentGen, !Task.isCancelled {
            if let store, (try? await store.hasActiveProcessing()) == true {
                return
            }
            // U1 / AC1: Always yield immediately if a new (`archive = false`) meeting needs uploading.
            // Do not re-trigger `pendingPassTrigger` here: Steps 2-3 already drained ready new meetings
            // for this pass, and any newly arriving recording calls `recordingBecameReady` directly.
            if (try? await database.hasPendingNewSyncMeetings(accountHash: accountHash)) == true {
                return
            }

            let excluded = skippedInPass.union(needsUpdateIDs.compactMap(UUID.init(uuidString:)))
            let candidates = try await database.nextArchiveSyncCandidates(
                accountHash: accountHash,
                excluding: excluded,
                limit: 25
            )
            guard !candidates.isEmpty else { break }

            var processedOne = false
            let skippedBefore = skippedInPass.count
            for candidate in candidates {
                guard isEnabled, !recordingActive, !processingActive, generation == currentGen, !Task.isCancelled else {
                    throw CancellationError()
                }
                if let store, (try? await store.hasActiveProcessing()) == true {
                    return
                }
                if (try? await database.hasPendingNewSyncMeetings(accountHash: accountHash)) == true {
                    return
                }

                let audioEstimate: MeetingStore.ArchiveAudioEstimate?
                if let recordingID = candidate.recordingID {
                    guard let store else {
                        skippedInPass.insert(candidate.noteID)
                        continue
                    }
                    // U1 / U6: Only closed, completed, non-synthetic, non-deleted meetings without conflicting journal.
                    let eligible = (try? await store.isArchiveEligible(recordingID)) ?? false
                    if !eligible {
                        skippedInPass.insert(candidate.noteID)
                        continue
                    }

                    // U3 / AC5: Require strictly more than 1 GB free beyond this meeting's compressed copy.
                    let estimate: MeetingStore.ArchiveAudioEstimate
                    do {
                        estimate = try await store.archiveAudioEstimate(for: recordingID)
                    } catch MeetingAudioError.missingMeeting {
                        skippedInPass.insert(candidate.noteID)
                        continue
                    }
                    guard let freeBytes = availableDiskBytes(store.storageRoot),
                          freeBytes > Self.minimumFreeDiskBytes,
                          freeBytes - estimate.estimatedBytes > Self.minimumFreeDiskBytes else {
                        // Clean up any leftover unpublished m4a from a prior interrupted attempt so it never sits on disk.
                        if candidate.existing != nil {
                            try? await store.evictArchivePackedAudio(recordingID, channels: [.mic, .remote], markRemote: false)
                        }
                        emitLog(.init(kind: .archiveDeferredLowSpace, bytes: estimate.estimatedBytes, triggerCode: trigger.rawValue))
                        if let firstError { throw firstError }
                        return
                    }
                    audioEstimate = estimate
                } else {
                    // U1 / U2 / U3 / U9: Audio-less PLAUD card migrates text-only with empty `audio`.
                    let diskURL = store?.storageRoot
                        ?? database.fileURL?.deletingLastPathComponent()
                        ?? FileManager.default.temporaryDirectory
                    guard let freeBytes = availableDiskBytes(diskURL),
                          freeBytes > Self.minimumFreeDiskBytes else {
                        emitLog(.init(kind: .archiveDeferredLowSpace, bytes: 0, triggerCode: trigger.rawValue))
                        if let firstError { throw firstError }
                        return
                    }
                    audioEstimate = nil
                }

                processedOne = true
                do {
                    if let recordingID = candidate.recordingID, let store, let estimate = audioEstimate {
                        try await uploadOneArchiveMeeting(
                            candidate,
                            recordingID: recordingID,
                            estimate: estimate,
                            accountHash: accountHash,
                            writerID: writerID,
                            transfer: transfer,
                            store: store,
                            transport: transport,
                            trigger: trigger,
                            generation: currentGen
                        )
                    } else {
                        try await uploadOneArchivePlaudMeeting(
                            candidate,
                            accountHash: accountHash,
                            writerID: writerID,
                            transfer: transfer,
                            store: store,
                            transport: transport,
                            trigger: trigger,
                            generation: currentGen
                        )
                    }
                    // If the meeting remains non-synced (e.g. unparseable conflict, missing-content remote
                    // record, or concurrent edit), skip it for the rest of this pass so other archive
                    // meetings make progress and this pass never loops indefinitely.
                    if (try? database.syncMeeting(candidate.noteID))?.stage != .synced {
                        skippedInPass.insert(candidate.noteID)
                    }
                    // Delete any superseded server Audio records right away (e.g. after editing an archived meeting),
                    // refreshing server state first so re-referenced records are never deleted.
                    if allowAudioDeletions,
                       candidate.recordingID != nil,
                       !(try await database.pendingAudioDeletions(limit: 1)).isEmpty {
                        try? await performAudioDeletions(
                            using: transport,
                            store: store,
                            accountHash: accountHash,
                            needsPreDeleteFetch: true,
                            trigger: trigger,
                            generation: currentGen
                        )
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch MeetingAudioError.diskFull {
                    emitLog(.init(kind: .archiveDeferredLowSpace, bytes: audioEstimate?.estimatedBytes ?? 0, triggerCode: trigger.rawValue))
                    if let firstError { throw firstError }
                    return
                } catch let error as CloudSyncTransportError where error.category == .encryptedDataReset {
                    guard isEnabled, !recordingActive, !processingActive, generation == currentGen, !Task.isCancelled else {
                        throw CancellationError()
                    }
                    guard !didResetKeysInCurrentPass else { throw error }
                    didResetKeysInCurrentPass = true
                    try await handleEncryptedDataReset(accountHash: accountHash, using: transport, store: store, trigger: trigger, generation: currentGen)
                    if (try? await database.hasPendingNewSyncMeetings(accountHash: accountHash)) == true {
                        pendingPassTrigger = .retry
                        return
                    }
                    skippedInPass.removeAll()
                    break
                } catch let error as CloudSyncTransportError where error.domain != "audio" && error.category != .other && error.category != .unknownItem {
                    // Transport-wide CloudKit failure (quota, auth, deleted zone, offline, rate limit): stop pass.
                    throw error
                } catch {
                    // U2 / AC3 / AC6: Per-meeting failure — local m4a already removed, meeting stays queued for retry,
                    // take the next archive meeting without stalling the rest of the archive.
                    let classified = CloudSyncTransportError.classify(error)
                    emitLog(.init(
                        kind: candidate.recordingID == nil ? .uploadFailed : .audioUploadFailed,
                        errorDomain: classified.domain,
                        errorCode: classified.code,
                        errorCategory: classified.category,
                        triggerCode: trigger.rawValue
                    ))
                    skippedInPass.insert(candidate.noteID)
                    if firstError == nil { firstError = error }
                }
                break
            }

            if !processedOne && skippedInPass.count == skippedBefore {
                break
            }
        }

        if let firstError { throw firstError }
    }

    private func uploadOneArchivePlaudMeeting(
        _ candidate: ArchiveSyncCandidate,
        accountHash: String,
        writerID: String,
        transfer: SyncMeetingTransfer,
        store: MeetingStore?,
        transport: any CloudSyncTransport,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws {
        let record = try await database.enqueueArchiveSyncMeeting(
            noteID: candidate.noteID,
            accountHash: accountHash,
            sortTime: candidate.sortTime,
            now: now()
        )
        guard record.origin == .own,
              record.accountHash == accountHash,
              record.archive,
              record.deletedAt == nil,
              (record.writer.isEmpty || record.writer == writerID) else {
            return
        }
        if record.stage == .synced {
            return
        }
        if record.stage == .audioPending {
            try await database.updateSyncMeetingStage(candidate.noteID, stage: .synced, now: now())
            return
        }
        guard record.stage == .pending || record.stage == .uploading || record.stage == .quotaWait else {
            return
        }
        _ = try await uploadOneMeeting(
            record,
            accountHash: accountHash,
            writerID: writerID,
            transfer: transfer,
            store: store,
            transport: transport,
            trigger: trigger,
            generation: currentGen
        )
    }

    private func uploadOneArchiveMeeting(
        _ candidate: ArchiveSyncCandidate,
        recordingID: UUID,
        estimate: MeetingStore.ArchiveAudioEstimate,
        accountHash: String,
        writerID: String,
        transfer: SyncMeetingTransfer,
        store: MeetingStore,
        transport: any CloudSyncTransport,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws {
        var record = try await database.enqueueArchiveSyncMeeting(
            noteID: candidate.noteID,
            accountHash: accountHash,
            sortTime: candidate.sortTime,
            now: now()
        )
        guard record.origin == .own,
              record.accountHash == accountHash,
              record.archive,
              (record.writer.isEmpty || record.writer == writerID) else {
            return
        }

        // U5: Identify channels that actually have readable WAV parts. Missing folder or all-unreadable
        // WAVs result in text-only transfer (`readableChannels == []`).
        var readableChannels: [Channel] = []
        if estimate.hasLocalFolder {
            for ch in estimate.channels {
                if (try? await store.hasReadableAudioParts(for: recordingID, channel: ch)) == true {
                    readableChannels.append(ch)
                }
            }
        }

        // Phase 1: Upload text Rev 1 (with U9 never-overwrite conflict handling).
        if record.stage == .pending || record.stage == .uploading || record.stage == .quotaWait {
            let outcome = try await uploadOneMeeting(
                record,
                accountHash: accountHash,
                writerID: writerID,
                transfer: transfer,
                store: store,
                transport: transport,
                trigger: trigger,
                generation: currentGen
            )
            if outcome == .stoppedForRemote {
                try? await store.evictArchivePackedAudio(recordingID, channels: [.mic, .remote], markRemote: false)
                return
            }
            guard let refreshed = try database.syncMeeting(candidate.noteID) else { return }
            record = refreshed
        }

        guard isEnabled, !recordingActive, !processingActive, generation == currentGen, !Task.isCancelled else {
            try? await store.evictArchivePackedAudio(recordingID, channels: [.mic, .remote], markRemote: false)
            throw CancellationError()
        }

        if record.stage == .synced {
            if !readableChannels.isEmpty {
                try? await store.evictArchivePackedAudio(recordingID, channels: readableChannels, markRemote: true)
            }
            return
        }
        guard record.stage == .audioPending else { return }
        guard record.writer.isEmpty || record.writer == writerID else { return }

        // U5: Text-only when no channel has readable audio (missing folder or all WAVs corrupted).
        if readableChannels.isEmpty {
            let currentSig = try? await store.partsSignature(for: recordingID)
            if !record.audioRefs.isEmpty || loadPartsDigest(for: candidate.noteID) != currentSig {
                _ = try await uploadOneMeeting(
                    record,
                    accountHash: accountHash,
                    writerID: writerID,
                    transfer: transfer,
                    store: store,
                    transport: transport,
                    forcedAudioRefs: [],
                    expectedPartsDigest: currentSig,
                    rollbackStage: .audioPending,
                    trigger: trigger,
                    generation: currentGen
                )
            } else {
                try await database.updateSyncMeetingStage(candidate.noteID, stage: .synced, now: now())
                if let currentSig {
                    persistPartsDigest(currentSig, for: candidate.noteID)
                }
            }
            try? await store.evictArchivePackedAudio(recordingID, channels: [.mic, .remote], markRemote: false)
            return
        }

        // U6: Re-check conflicting journal before packing.
        if (try? await store.hasConflictingJournal(for: recordingID)) == true {
            try? await store.evictArchivePackedAudio(recordingID, channels: [.mic, .remote], markRemote: false)
            throw CloudSyncTransportError(domain: "audio", code: 3, category: .networkTransient, retryAfterSeconds: 2.0)
        }

        // Phase 2: Pack, upload, readback-verify, publish Rev 2, then ALWAYS remove local m4a (U2, AC3).
        do {
            for uploadAttempt in 0...Self.maxConflictRetries {
                let latestBeforePack = (try? database.syncMeeting(candidate.noteID)) ?? record
                guard let verified = try await packAndVerifyAudioTracks(
                    noteID: candidate.noteID,
                    recordingID: recordingID,
                    channels: readableChannels,
                    existingServerRefs: latestBeforePack.audioRefs,
                    stopOnProcessing: true,
                    accountHash: accountHash,
                    store: store,
                    transport: transport,
                    trigger: trigger,
                    generation: currentGen
                ) else {
                    throw CancellationError()
                }

                // If `parts` changed while packing, discard the stale m4a and retry rather than publishing
                // new text paired with pre-edit audio.
                if (try? await store.partsSignature(for: recordingID)) != verified.partsDigest {
                    throw CloudSyncTransportError(domain: "audio", code: 3, category: .networkTransient, retryAfterSeconds: 1.0)
                }

                let latest = (try? database.syncMeeting(candidate.noteID)) ?? latestBeforePack
                guard latest.writer.isEmpty || latest.writer == writerID else {
                    try? await store.evictArchivePackedAudio(recordingID, channels: [.mic, .remote], markRemote: false)
                    return
                }
                let outcome = try await uploadOneMeeting(
                    latest,
                    accountHash: accountHash,
                    writerID: writerID,
                    transfer: transfer,
                    store: store,
                    transport: transport,
                    forcedAudioRefs: verified.refs,
                    uploadedAudioRecordNames: verified.uploadedRecordNames,
                    expectedPartsDigest: verified.partsDigest,
                    rollbackStage: .audioPending,
                    trigger: trigger,
                    generation: currentGen
                )
                if outcome == .needsAudioUpload {
                    if uploadAttempt < Self.maxConflictRetries {
                        continue
                    }
                    throw CloudSyncTransportError(domain: "audio", code: 7, category: .networkTransient)
                }
                let postSaveStage = (try? database.syncMeeting(candidate.noteID))?.stage
                if case .saved = outcome, postSaveStage == .synced {
                    // U2 / AC3: Mark packedAudio `.remote` (keeping verifiedAt, keepOriginal, unreadableParts)
                    // and remove local `.m4a` so both copies never stay on disk together.
                    try? await store.evictArchivePackedAudio(recordingID, channels: [.mic, .remote], markRemote: true)
                    emitLog(.init(kind: .archivePackedEvicted, count: verified.refs.count, triggerCode: trigger.rawValue))
                } else {
                    // Either foreign record stopped publication or a concurrent edit happened during `saveMeeting`
                    // (`postSaveStage == .audioPending`); remove the old m4a so the new edit packs fresh.
                    try? await store.evictArchivePackedAudio(recordingID, channels: [.mic, .remote], markRemote: false)
                }
                break
            }
        } catch {
            // U2 / AC3: Failed or cancelled upload MUST also remove local `.m4a`.
            try? await store.evictArchivePackedAudio(recordingID, channels: [.mic, .remote], markRemote: false)
            throw error
        }
    }

    private func saveAudioWithZoneNotFoundRecovery(
        recordName: String,
        metadata: CloudSyncAudioMetadata,
        fileURL: URL,
        transport: any CloudSyncTransport,
        trigger: CloudSyncTrigger
    ) async throws {
        for attempt in 0...1 {
            do {
                try await transport.saveAudio(recordName: recordName, metadata: metadata, fileURL: fileURL)
                return
            } catch let error as CloudSyncTransportError where error.category == .zoneNotFound {
                try await transport.ensureZones()
                emitLog(.init(kind: .zonesEnsured, triggerCode: trigger.rawValue))
                if attempt == 0 { continue }
                throw error
            }
        }
    }

    private func performAudioDeletions(
        using transport: any CloudSyncTransport,
        store: MeetingStore?,
        accountHash: String,
        needsPreDeleteFetch: Bool,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws {
        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
        var deletions = try await database.pendingAudioDeletions()
        guard !deletions.isEmpty else { return }
        // Refresh from the server before deleting queued Audio records whenever this pass skipped fetch
        // or ran uploads, so an audio record re-referenced by another Mac is never deleted on stale state.
        if needsPreDeleteFetch {
            let committed = try await performFetch(
                using: transport,
                store: store,
                accountHash: accountHash,
                trigger: trigger,
                generation: currentGen
            )
            guard committed, isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
            deletions = try await database.pendingAudioDeletions()
            guard !deletions.isEmpty else { return }
        }
        for recordName in deletions {
            guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
            if let noteID = UUID(uuidString: String(recordName.prefix(36))),
               let sync = try? database.syncMeeting(noteID),
               !sync.accountHash.isEmpty,
               sync.accountHash != accountHash {
                continue
            }
            if try await database.isAudioRecordReferenced(recordName) {
                try await database.removeAudioDeletion(recordName)
                continue
            }
            try await transport.deleteAudio(recordName: recordName)
            try await database.removeAudioDeletion(recordName)
            emitLog(.init(kind: .audioDeleted, triggerCode: trigger.rawValue))
        }
    }

    // MARK: - Audio Download (R4, AE1, U10, U11)

    /// Fast O(1) check against the already-verified `packedAudio` record so periodic polls
    /// never re-decode or re-hash files that already passed full verification on download.
    private static func isDownloadedPackedAudioReady(_ existing: PackedAudio, matching ref: SyncAudioRef) -> Bool {
        existing.state != .remote
            && existing.sha256.lowercased() == ref.sha256.lowercased()
            && existing.frames == ref.frames
            && FileManager.default.fileExists(atPath: existing.file.path)
    }

    private func reconcileReceivedAudioMetadata(
        noteID: UUID,
        audioRefs: [SyncAudioRef],
        store: MeetingStore?
    ) async {
        guard let store,
              !audioRefs.isEmpty,
              let sync = try? database.syncMeeting(noteID),
              // Never overwrite local edited/pending audio (e.g. during 60s edit coalesce window or `.audioPending`),
              // while still allowing `.pending` non-audio edits (speaker rename, manual title) whose `audioRefs`
              // match the server's accepted timeline audio to register `.remote`.
              (sync.stage == .synced || (sync.stage == .pending && sync.audioRefs == audioRefs)),
              sync.deletedAt == nil,
              (sync.origin == .received || (receivedMeetingEditsEnabled && sync.origin == .own)),
              let note = try? database.note(noteID),
              let recordingID = RecordingNote.recordingID(note.plaudID) else {
            return
        }
        let localWriter = (try? loadOrCreateWriterID()) ?? ""
        for ref in audioRefs {
            guard let channel = Channel(rawValue: ref.channel), ref.frames > 0 else { continue }
            guard (try? await store.trackFrameCount(for: recordingID, channel: channel)) == ref.frames else {
                continue
            }
            if sync.origin == .own,
               (sync.writer.isEmpty || sync.writer == localWriter || sync.archive),
               (try? await store.hasLocalPartFiles(recordingID, channel: channel)) == true {
                continue
            }
            if let existing = try? await store.packedAudio(for: recordingID, channel: channel) {
                if Self.isDownloadedPackedAudioReady(existing, matching: ref) {
                    continue
                }
                // Protect a locally packed edit (different SHA, same frame count) while `.pending`.
                if sync.stage == .pending && existing.state != .remote && existing.frames == ref.frames {
                    continue
                }
            }
            _ = try? await store.registerRemotePackedAudio(
                recordingID,
                channel: channel,
                sha256: ref.sha256,
                frames: ref.frames
            )
        }
    }

    private func performAudioDownloads(
        using transport: any CloudSyncTransport,
        store: MeetingStore,
        accountHash: String,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws {
        guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
        let pageSize = 100
        var cursor: (sortTime: String, noteID: UUID)?
        var firstError: Error?

        let localWriter = (try? loadOrCreateWriterID()) ?? ""
        while isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled {
            let meetings = try await database.receivedSyncMeetingsWithAudioPage(
                accountHash: accountHash,
                after: cursor,
                limit: pageSize,
                includeOwnRemoteAudio: receivedMeetingEditsEnabled
            )
            if meetings.isEmpty { break }

            let packedByMeeting = (try? await store.packedAudioMap(for: meetings.map(\.recordingID))) ?? [:]
            var ownNeedingWAVCheck: [UUID] = []
            for item in meetings where item.origin == .own && (item.writer.isEmpty || item.writer == localWriter || item.archive) {
                let packedForMeeting = packedByMeeting[item.recordingID]
                let allReady = item.audioRefs.allSatisfy { ref in
                    guard let ch = Channel(rawValue: ref.channel), ref.frames > 0 else { return true }
                    guard let existing = packedForMeeting?[ch] else { return false }
                    return Self.isDownloadedPackedAudioReady(existing, matching: ref)
                }
                if !allReady {
                    ownNeedingWAVCheck.append(item.recordingID)
                }
            }
            let localWAVChannels: [UUID: Set<Channel>] = ownNeedingWAVCheck.isEmpty
                ? [:]
                : ((try? await store.localPartChannels(for: ownNeedingWAVCheck)) ?? [:])

            for item in meetings {
                guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
                guard item.accountHash == accountHash else { continue }
                let recordingID = item.recordingID
                let packedForMeeting = packedByMeeting[recordingID]
                let ownSkippable = item.origin == .own && (item.writer.isEmpty || item.writer == localWriter || item.archive)
                let wavChannels = ownSkippable ? (localWAVChannels[recordingID] ?? []) : []
                let alreadySatisfied = item.audioRefs.allSatisfy { ref in
                    guard let ch = Channel(rawValue: ref.channel), ref.frames > 0 else { return true }
                    if ownSkippable && wavChannels.contains(ch) { return true }
                    guard let existing = packedForMeeting?[ch] else { return false }
                    return Self.isDownloadedPackedAudioReady(existing, matching: ref)
                }
                if alreadySatisfied { continue }

                // P1 #1: Re-read live `syncMeetings` per item so a local trim/edit that finished while an
                // earlier item in this page was downloading is never overwritten by stale page `audioRefs`.
                guard let liveItem = try? database.syncMeeting(item.noteID),
                      liveItem.accountHash == accountHash,
                      liveItem.stage == .synced,
                      liveItem.dirtyAt == nil,
                      liveItem.deletedAt == nil,
                      liveItem.audioRefs == item.audioRefs else {
                    continue
                }
                await reconcileReceivedAudioMetadata(noteID: liveItem.noteID, audioRefs: liveItem.audioRefs, store: store)

                for ref in liveItem.audioRefs {
                    guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { return }
                    guard let channel = Channel(rawValue: ref.channel), ref.frames > 0 else { continue }
                    guard isAudioRefStillCurrent(noteID: liveItem.noteID, accountHash: accountHash, ref: ref) else {
                        break
                    }

                    // P2 #11: Never re-download audio for an own meeting whose original WAVs are still on disk
                    // when the published version is our own (or archive-evicted cache). Only download onto an
                    // `.own` meeting when a peer published a newer version (`writer != localWriter`).
                    if liveItem.origin == .own,
                       (try? await store.hasLocalPartFiles(recordingID, channel: channel)) == true,
                       (liveItem.writer.isEmpty || liveItem.writer == localWriter || liveItem.archive) {
                        continue
                    }

                    if let existing = try? await store.packedAudio(for: recordingID, channel: channel),
                       Self.isDownloadedPackedAudioReady(existing, matching: ref) {
                        continue
                    }

                    // R4 / AE1 / AC3: Do not auto-download if less than 1 GB free space would remain.
                    guard let freeBytes = availableDiskBytes(store.storageRoot),
                          freeBytes >= Self.minimumFreeDiskBytes,
                          freeBytes - ref.bytes >= Self.minimumFreeDiskBytes else {
                        emitLog(.init(kind: .audioDownloadDeferredLowSpace, bytes: ref.bytes, triggerCode: trigger.rawValue))
                        if let firstError { throw firstError }
                        return
                    }

                    do {
                        try await downloadAndInstallAudio(
                            noteID: liveItem.noteID,
                            recordingID: recordingID,
                            channel: channel,
                            ref: ref,
                            accountHash: accountHash,
                            transport: transport,
                            store: store,
                            trigger: trigger,
                            generation: currentGen
                        )
                        do {
                            try await drainReadyTextUploads(
                                using: transport,
                                store: store,
                                accountHash: accountHash,
                                trigger: trigger,
                                generation: currentGen
                            )
                        } catch let error as CloudSyncTransportError where error.category == .quotaExceeded {
                            scheduleQuotaRetry(for: error, generation: currentGen)
                        } catch let error as CloudSyncTransportError where error.category == .encryptedDataReset {
                            guard isEnabled, !recordingActive, generation == currentGen, !Task.isCancelled else { throw CancellationError() }
                            guard !didResetKeysInCurrentPass else { throw error }
                            didResetKeysInCurrentPass = true
                            try await handleEncryptedDataReset(accountHash: accountHash, using: transport, store: store, trigger: trigger, generation: currentGen)
                            if pendingPassTrigger == nil { pendingPassTrigger = .retry }
                            return
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch MeetingAudioError.invalidPackedAudio {
                        // Corrupted remote file (AC2): leave `.remote`, keep trying other healthy tracks/meetings.
                        if firstError == nil {
                            firstError = CloudSyncTransportError(domain: "audio", code: 5, category: .networkTransient)
                        }
                    } catch {
                        let classified = CloudSyncTransportError.classify(error)
                        if classified.category == .unknownItem {
                            if firstError == nil { firstError = classified }
                            continue
                        }
                        throw error
                    }
                }
            }

            guard meetings.count == pageSize, let last = meetings.last else { break }
            cursor = (last.sortTime, last.noteID)
        }
        if let firstError { throw firstError }
    }

    private func isAudioRefStillCurrent(noteID: UUID, accountHash: String, ref: SyncAudioRef) -> Bool {
        guard let live = try? database.syncMeeting(noteID),
              live.accountHash == accountHash,
              live.stage == .synced,
              live.dirtyAt == nil,
              live.deletedAt == nil else {
            return false
        }
        return live.audioRefs.contains {
            $0.channel == ref.channel
                && $0.sha256.lowercased() == ref.sha256.lowercased()
                && $0.frames == ref.frames
        }
    }

    private func downloadAndInstallAudio(
        noteID: UUID,
        recordingID: UUID,
        channel: Channel,
        ref: SyncAudioRef,
        accountHash: String,
        transport: any CloudSyncTransport,
        store: MeetingStore,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws {
        let key = AudioDownloadKey(
            recordingID: recordingID,
            channel: channel,
            sha256: ref.sha256.lowercased(),
            accountHash: accountHash
        )
        if let existingTask = inFlightAudioDownloads[key] {
            try await existingTask.value
            return
        }

        let task = Task<Void, Error> { [weak self] in
            let downloaded = try await transport.fetchAudio(recordName: ref.recordName)
            defer { try? FileManager.default.removeItem(at: downloaded.fileURL) }

            try Task.checkCancellation()
            let (actualSHA, actualBytes) = try CloudSyncSchema.fileDigestAndSize(at: downloaded.fileURL)
            guard downloaded.metadata.sha256.lowercased() == ref.sha256.lowercased(),
                  downloaded.metadata.bytes == ref.bytes,
                  downloaded.metadata.frames == ref.frames,
                  actualSHA == ref.sha256.lowercased(),
                  actualBytes == ref.bytes else {
                await self?.emitLog(.init(
                    kind: .audioVerifyFailed,
                    bytes: actualBytes,
                    frames: ref.frames,
                    triggerCode: trigger.rawValue
                ))
                throw MeetingAudioError.invalidPackedAudio
            }

            try Task.checkCancellation()
            guard let stillActive = await self?.isDownloadGenerationActive(currentGen, accountHash: accountHash),
                  stillActive else {
                throw CancellationError()
            }
            // P1 #1: Re-check live `syncMeetings` right before overwriting disk so an edit/trim that
            // completed while this file was downloading is never clobbered by stale server audio.
            guard let stillCurrent = await self?.isAudioRefStillCurrent(noteID: noteID, accountHash: accountHash, ref: ref),
                  stillCurrent else {
                return
            }

            _ = try await store.installDownloadedPackedAudio(
                recordingID,
                channel: channel,
                from: downloaded.fileURL,
                expectedSHA256: ref.sha256,
                expectedFrames: ref.frames
            )
            await self?.emitLog(.init(
                kind: .audioDownloaded,
                bytes: ref.bytes,
                frames: ref.frames,
                triggerCode: trigger.rawValue
            ))
            self?.onMeetingImported(noteID)
        }
        inFlightAudioDownloads[key] = task
        defer {
            if inFlightAudioDownloads[key] == task {
                inFlightAudioDownloads[key] = nil
            }
        }
        try await task.value
    }

    private func isDownloadGenerationActive(_ expectedGen: UInt64, accountHash: String) -> Bool {
        isEnabled && generation == expectedGen && activeAccount() == accountHash
    }

    // MARK: - Helpers

    private func resolvedTransport() async -> any CloudSyncTransport {
        if let transport { return transport }
        let created = transportFactory()
        transport = created
        await created.setAccountEventHandler { [weak self] event in
            guard let self else { return }
            Task { await self.handleAccountEvent(event) }
        }
        return created
    }

    private func scheduleRetry(for error: CloudSyncTransportError, generation currentGen: UInt64) {
        consecutiveRetryCount += 1
        let delaySeconds: Double
        if let retryAfter = error.retryAfterSeconds, retryAfter > 0 {
            // Respect the full server-provided Retry-After window without truncating it.
            delaySeconds = retryAfter
        } else {
            let exponent = Double(max(0, consecutiveRetryCount - 1))
            delaySeconds = min(retryBaseSeconds * pow(2.0, exponent), retryMaxSeconds)
        }
        retryNotBefore = now().addingTimeInterval(delaySeconds)
        emitLog(.init(
            kind: .retryScheduled,
            errorDomain: error.domain,
            errorCode: error.code,
            errorCategory: error.category,
            retryDelaySeconds: Int(delaySeconds.rounded())
        ))
        scheduleRetryWake(after: delaySeconds, generation: currentGen)
    }

    private func scheduleRetryWake(after delaySeconds: Double, generation currentGen: UInt64) {
        retryTask?.cancel()
        let duration = Duration.seconds(max(0.001, delaySeconds))
        let sleeper = sleep
        retryTask = Task { [weak self] in
            do {
                try await sleeper(duration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.retryTick(generation: currentGen)
        }
    }

    private func scheduleCoalesceWake(until deadline: Date, generation currentGen: UInt64) {
        if let currentDeadline = coalesceDeadline,
           coalesceTask != nil,
           abs(currentDeadline.timeIntervalSince(deadline)) < 0.001 {
            return
        }
        coalesceTask?.cancel()
        coalesceDeadline = deadline
        let delaySeconds = max(0.001, deadline.timeIntervalSince(now()))
        let duration = Duration.seconds(delaySeconds)
        let sleeper = sleep
        coalesceTask = Task { [weak self] in
            do {
                try await sleeper(duration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.coalesceTick(generation: currentGen)
        }
    }

    private func coalesceTick(generation currentGen: UInt64) async {
        guard isEnabled, generation == currentGen else { return }
        coalesceTask = nil
        coalesceDeadline = nil
        schedulePass(trigger: .editCoalesced, generation: currentGen)
    }

    private func typingHoldDeadline(at currentTime: Date) -> Date? {
        if typingActive { return .distantFuture }
        guard itemTypingPauseSeconds > 0, let last = lastTypingActivityAt else { return nil }
        let deadline = last.addingTimeInterval(itemTypingPauseSeconds)
        return deadline > currentTime ? deadline : nil
    }

    private func scheduleItemTypingWake(until deadline: Date, generation currentGen: UInt64) {
        if let currentDeadline = itemTypingDeadline,
           itemTypingTask != nil,
           abs(currentDeadline.timeIntervalSince(deadline)) < 0.001 {
            return
        }
        itemTypingTask?.cancel()
        itemTypingDeadline = deadline
        let delaySeconds = max(0.001, deadline.timeIntervalSince(now()))
        let duration = Duration.seconds(delaySeconds)
        let sleeper = sleep
        itemTypingTask = Task { [weak self] in
            do {
                try await sleeper(duration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.itemTypingTick(generation: currentGen)
        }
    }

    private func itemTypingTick(generation currentGen: UInt64) async {
        guard isEnabled, itemSyncEnabled, generation == currentGen else { return }
        itemTypingTask = nil
        itemTypingDeadline = nil
        if let remainingDeadline = typingHoldDeadline(at: now()) {
            if !typingActive {
                scheduleItemTypingWake(until: remainingDeadline, generation: currentGen)
            }
            return
        }
        schedulePass(trigger: .itemTypingSettled, generation: currentGen)
    }

    // MARK: - Item Sync (U1, U3, U7, U13, U15)

    private enum ItemApplyOutcome {
        case applied
        case unchanged
        case requiresUpdate(recordName: String)
        case corruptPayload
        case localWriteFailure
    }

    private static func orderedIncomingItems(_ records: [CloudSyncIncomingRecord]) -> [CloudSyncIncomingRecord] {
        records.sorted { lhs, rhs in
            let lIsKey = lhs.recordName == CloudSyncSchema.namingKeyRecordName
                && lhs.item?.metadata.kind == ItemSyncKind.namingKey
            let rIsKey = rhs.recordName == CloudSyncSchema.namingKeyRecordName
                && rhs.item?.metadata.kind == ItemSyncKind.namingKey
            if lIsKey != rIsKey { return lIsKey }
            let lRank = ItemSyncKind.sortRank(lhs.item?.metadata.kind ?? "")
            let rRank = ItemSyncKind.sortRank(rhs.item?.metadata.kind ?? "")
            if lRank != rRank { return lRank < rRank }
            return lhs.recordName < rhs.recordName
        }
    }

    private func loadItemHomeAccountHash() -> String? {
        database.itemSyncHomeAccountHash()
    }

    @discardableResult
    private func ensureItemHomeAccountHash(confirmedAccountHash: String?) -> String? {
        try? database.resolveOrPersistItemSyncHomeAccount(confirmedAccountHash)
    }

    private func isHomeItemAccount(_ accountHash: String) -> Bool {
        itemSyncEnabled && !accountHash.isEmpty && loadItemHomeAccountHash() == accountHash
    }

    /// Single shared confirmation gate for both meetings and items: verifies sync is active,
    /// not paused for recording or account re-confirmation, still on `currentGen`, and bound
    /// to `expectedAccountHash`.
    private func isConfirmedAccount(
        _ expectedAccountHash: String,
        generation currentGen: UInt64
    ) -> Bool {
        guard isEnabled,
              !disabledByRemoteDeletion,
              !recordingActive,
              !accountConfirmationPending,
              generation == currentGen,
              !Task.isCancelled,
              !expectedAccountHash.isEmpty,
              case .available(let current) = accountState,
              current == expectedAccountHash,
              activeAccountHash == expectedAccountHash else {
            return false
        }
        return true
    }

    /// Single centralized gate checked before every `Item` upload/apply and repeated after every `await`.
    private func isItemSyncAllowed(
        for expectedAccountHash: String,
        generation currentGen: UInt64
    ) -> Bool {
        isConfirmedAccount(expectedAccountHash, generation: currentGen) && isHomeItemAccount(expectedAccountHash)
    }

    private func isConfirmedForeignAccount(
        _ expectedAccountHash: String,
        generation currentGen: UInt64
    ) -> Bool {
        guard isConfirmedAccount(expectedAccountHash, generation: currentGen),
              let home = loadItemHomeAccountHash() else {
            return false
        }
        return home != expectedAccountHash
    }

    private func persistDeferredIncomingItems(
        _ records: [CloudSyncIncomingRecord],
        accountHash: String
    ) throws {
        var entries: [(key: String, value: Data?)] = []
        entries.reserveCapacity(records.count)
        for record in records {
            let deferred = SyncDeferredIncomingItem(
                recordName: record.recordName,
                item: record.item,
                serverRecordArchive: record.serverRecordArchive
            )
            let data = try Self.encodeItemJSON(deferred)
            entries.append((
                key: Self.deferredItemKey(accountHash: accountHash, recordName: record.recordName),
                value: data
            ))
        }
        try database.setSyncStateValues(entries)
    }

    private func drainDeferredItems(
        accountHash: String,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws {
        guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
            return
        }
        let prefix = Self.deferredItemPrefix(accountHash: accountHash)
        let stored = try database.syncStateValues(withPrefix: prefix)
        guard !stored.isEmpty else { return }

        if let holdDeadline = typingHoldDeadline(at: now()) {
            if !typingActive {
                scheduleItemTypingWake(until: holdDeadline, generation: currentGen)
            }
            emitLog(.init(kind: .itemDeferredTyping, count: stored.count, triggerCode: trigger.rawValue))
            return
        }

        let decoder = JSONDecoder()
        var decodedRecords: [(storageKey: String, record: CloudSyncIncomingRecord)] = []
        var malformedKeys: [String] = []
        for (storageKey, data) in stored {
            if let deferred = try? decoder.decode(SyncDeferredIncomingItem.self, from: data) {
                let record = CloudSyncIncomingRecord(
                    recordName: deferred.recordName,
                    recordType: CloudSyncSchema.itemRecordType,
                    zoneName: CloudSyncZones.contentZoneName,
                    item: deferred.item,
                    serverRecordArchive: deferred.serverRecordArchive
                )
                decodedRecords.append((storageKey: storageKey, record: record))
            } else {
                malformedKeys.append(storageKey)
            }
        }
        if !malformedKeys.isEmpty {
            try? database.setSyncStateValues(malformedKeys.map { ($0, nil) })
        }
        guard !decodedRecords.isEmpty else { return }

        let writerID = try loadOrCreateWriterID()
        let itemStore = ItemSyncStore(
            database: database,
            writer: writerID,
            accountHash: accountHash,
            enabled: true
        )
        let keyByRecordName = Dictionary(uniqueKeysWithValues: decodedRecords.map { ($0.record.recordName, $0.storageKey) })
        let ordered = Self.orderedIncomingItems(decodedRecords.map(\.record))

        for record in ordered {
            guard isItemSyncAllowed(for: accountHash, generation: currentGen) else { return }
            if let holdDeadline = typingHoldDeadline(at: now()) {
                if !typingActive {
                    scheduleItemTypingWake(until: holdDeadline, generation: currentGen)
                }
                emitLog(.init(kind: .itemDeferredTyping, triggerCode: trigger.rawValue))
                return
            }
            let outcome = applyIncomingItemRecord(
                record,
                itemStore: itemStore,
                accountHash: accountHash,
                trigger: trigger
            )
            switch outcome {
            case .applied, .unchanged, .requiresUpdate:
                removeItemRefetch(recordName: record.recordName, accountHash: accountHash)
                if let storageKey = keyByRecordName[record.recordName] {
                    try? database.setSyncStateValue(nil, forKey: storageKey)
                }
            case .corruptPayload:
                enqueueItemRefetch(recordName: record.recordName, accountHash: accountHash, generation: currentGen)
                if let storageKey = keyByRecordName[record.recordName] {
                    try? database.setSyncStateValue(nil, forKey: storageKey)
                }
            case .localWriteFailure:
                throw CloudSyncTransportError(domain: "transfer", code: 2, category: .networkTransient)
            }
        }
    }

    private func loadItemRefetchQueue(for accountHash: String) -> [String: SyncItemRefetchEntry] {
        guard let data = try? database.syncStateValue(forKey: Self.itemRefetchQueueKey(for: accountHash)),
              let decoded = try? JSONDecoder().decode([SyncItemRefetchEntry].self, from: data) else {
            return [:]
        }
        return Dictionary(uniqueKeysWithValues: decoded.map { ($0.recordName, $0) })
    }

    private func saveItemRefetchQueue(_ queue: [String: SyncItemRefetchEntry], for accountHash: String) {
        let key = Self.itemRefetchQueueKey(for: accountHash)
        if queue.isEmpty {
            try? database.setSyncStateValue(nil, forKey: key)
            return
        }
        let sorted = queue.values.sorted { $0.recordName < $1.recordName }
        if let data = try? Self.encodeItemJSON(sorted) {
            try? database.setSyncStateValue(data, forKey: key)
        }
    }

    private func enqueueItemRefetch(
        recordName: String,
        accountHash: String,
        generation currentGen: UInt64
    ) {
        guard !recordName.isEmpty else { return }
        var queue = loadItemRefetchQueue(for: accountHash)
        let nextAttempt = (queue[recordName]?.attemptCount ?? 0) + 1
        let delay = min(retryBaseSeconds * pow(2.0, Double(max(0, nextAttempt - 1))), retryMaxSeconds)
        let nextAt = now().addingTimeInterval(delay)
        queue[recordName] = SyncItemRefetchEntry(
            recordName: recordName,
            attemptCount: nextAttempt,
            nextRetryAt: nextAt.timeIntervalSince1970
        )
        saveItemRefetchQueue(queue, for: accountHash)
        scheduleItemRefetchWake(until: nextAt, generation: currentGen)
    }

    private func removeItemRefetch(recordName: String, accountHash: String) {
        var queue = loadItemRefetchQueue(for: accountHash)
        guard queue.removeValue(forKey: recordName) != nil else { return }
        saveItemRefetchQueue(queue, for: accountHash)
    }

    private func scheduleItemRefetchWake(until deadline: Date, generation currentGen: UInt64) {
        if let currentDeadline = itemRefetchDeadline,
           itemRefetchTask != nil,
           currentDeadline <= deadline {
            return
        }
        itemRefetchTask?.cancel()
        itemRefetchDeadline = deadline
        let delaySeconds = max(0.001, deadline.timeIntervalSince(now()))
        let duration = Duration.seconds(delaySeconds)
        let sleeper = sleep
        itemRefetchTask = Task { [weak self] in
            do {
                try await sleeper(duration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.itemRefetchTick(generation: currentGen)
        }
    }

    private func itemRefetchTick(generation currentGen: UInt64) async {
        guard isEnabled, itemSyncEnabled, generation == currentGen else { return }
        let deadline = itemRefetchDeadline
        itemRefetchTask = nil
        itemRefetchDeadline = nil
        if let deadline, now() < deadline {
            scheduleItemRefetchWake(until: deadline, generation: currentGen)
            return
        }
        schedulePass(trigger: .itemRefetch, generation: currentGen)
    }

    private func drainItemRefetchQueue(
        using transport: any CloudSyncTransport,
        store: MeetingStore?,
        accountHash: String,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws {
        guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
            return
        }
        var queue = loadItemRefetchQueue(for: accountHash)
        guard !queue.isEmpty else { return }
        if let holdDeadline = typingHoldDeadline(at: now()) {
            if !typingActive {
                scheduleItemTypingWake(until: holdDeadline, generation: currentGen)
            }
            return
        }

        let writerID = try loadOrCreateWriterID()
        let itemStore = ItemSyncStore(
            database: database,
            writer: writerID,
            accountHash: accountHash,
            enabled: true
        )

        let entries = queue.values.sorted { lhs, rhs in
            if lhs.recordName == CloudSyncSchema.namingKeyRecordName { return true }
            if rhs.recordName == CloudSyncSchema.namingKeyRecordName { return false }
            return lhs.recordName < rhs.recordName
        }

        var earliestRemaining: Date?
        for entry in entries {
            guard isItemSyncAllowed(for: accountHash, generation: currentGen) else { return }
            if let holdDeadline = typingHoldDeadline(at: now()) {
                if !typingActive {
                    scheduleItemTypingWake(until: holdDeadline, generation: currentGen)
                }
                return
            }
            let dueDate = Date(timeIntervalSince1970: entry.nextRetryAt)
            if dueDate > now() {
                if earliestRemaining == nil || dueDate < earliestRemaining! {
                    earliestRemaining = dueDate
                }
                continue
            }

            let fetched: CloudSyncIncomingRecord?
            do {
                fetched = try await transport.fetchItem(recordName: entry.recordName)
            } catch let error as CloudSyncTransportError where error.category == .encryptedDataReset {
                guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                    throw CancellationError()
                }
                guard !didResetKeysInCurrentPass else { throw error }
                didResetKeysInCurrentPass = true
                try await handleEncryptedDataReset(accountHash: accountHash, using: transport, store: store, trigger: trigger, generation: currentGen)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard isItemSyncAllowed(for: accountHash, generation: currentGen) else { return }
                let classified = CloudSyncTransportError.classify(error)
                if Self.isPassWideUploadError(classified) {
                    throw classified
                }
                let nextAttempt = entry.attemptCount + 1
                let delay = min(retryBaseSeconds * pow(2.0, Double(max(0, nextAttempt - 1))), retryMaxSeconds)
                let nextDate = now().addingTimeInterval(delay)
                queue[entry.recordName] = SyncItemRefetchEntry(
                    recordName: entry.recordName,
                    attemptCount: nextAttempt,
                    nextRetryAt: nextDate.timeIntervalSince1970
                )
                saveItemRefetchQueue(queue, for: accountHash)
                if earliestRemaining == nil || nextDate < earliestRemaining! {
                    earliestRemaining = nextDate
                }
                continue
            }

            guard isItemSyncAllowed(for: accountHash, generation: currentGen) else { return }
            guard let record = fetched else {
                queue.removeValue(forKey: entry.recordName)
                saveItemRefetchQueue(queue, for: accountHash)
                continue
            }

            let outcome = applyIncomingItemRecord(
                record,
                itemStore: itemStore,
                accountHash: accountHash,
                trigger: trigger
            )
            switch outcome {
            case .applied, .unchanged, .requiresUpdate:
                queue.removeValue(forKey: entry.recordName)
                saveItemRefetchQueue(queue, for: accountHash)
            case .corruptPayload:
                let nextAttempt = entry.attemptCount + 1
                let delay = min(retryBaseSeconds * pow(2.0, Double(max(0, nextAttempt - 1))), retryMaxSeconds)
                let nextDate = now().addingTimeInterval(delay)
                queue[entry.recordName] = SyncItemRefetchEntry(
                    recordName: entry.recordName,
                    attemptCount: nextAttempt,
                    nextRetryAt: nextDate.timeIntervalSince1970
                )
                saveItemRefetchQueue(queue, for: accountHash)
                if earliestRemaining == nil || nextDate < earliestRemaining! {
                    earliestRemaining = nextDate
                }
            case .localWriteFailure:
                throw CloudSyncTransportError(domain: "transfer", code: 2, category: .networkTransient)
            }
        }

        if let earliestRemaining {
            scheduleItemRefetchWake(until: earliestRemaining, generation: currentGen)
        }
    }

    private func applyIncomingItemRecord(
        _ record: CloudSyncIncomingRecord,
        itemStore: ItemSyncStore,
        accountHash: String,
        trigger: CloudSyncTrigger
    ) -> ItemApplyOutcome {
        guard let incomingItem = record.item else {
            emitLog(.init(kind: .fetchFailed, triggerCode: trigger.rawValue))
            return .corruptPayload
        }
        switch CloudSyncSchema.resolveItemPayload(from: incomingItem, maxSupportedFormat: supportedItemFormat) {
        case .requiresUpdate(let minReader):
            needsUpdateIDs.insert(record.recordName)
            persistNeedsUpdate(for: accountHash)
            emitLog(.init(kind: .fetchNeedsUpdate, minReader: minReader, triggerCode: trigger.rawValue))
            return .requiresUpdate(recordName: record.recordName)

        case .checksumMismatch:
            emitLog(.init(kind: .itemChecksumMismatch, triggerCode: trigger.rawValue))
            return .corruptPayload

        case .invalid:
            emitLog(.init(kind: .fetchFailed, triggerCode: trigger.rawValue))
            return .corruptPayload

        case .payload(let payloadData):
            if incomingItem.metadata.kind == ItemSyncKind.namingKey {
                guard record.recordName == CloudSyncSchema.namingKeyRecordName,
                      let decoded = try? JSONDecoder().decode(SyncItemNamingKeyPayload.self, from: payloadData),
                      let keyData = decoded.keyData else {
                    emitLog(.init(kind: .fetchFailed, triggerCode: trigger.rawValue))
                    return .corruptPayload
                }
                let existingKey = loadItemNamingKey(for: accountHash)
                if existingKey != keyData {
                    if existingKey != nil {
                        // Server naming key rotated (e.g. peer Mac recovered from encryptedDataReset
                        // and recreated the zone): atomically reset stale per-account item baselines
                        // and persist the new key while preserving any remaining durably deferred
                        // items in `sync_deferred_item` so crash or write failure mid-drain never loses them.
                        do {
                            try database.requeueSyncItemsAfterKeyReset(
                                accountHash: accountHash,
                                markAllDirty: true,
                                preserveDeferredItems: true,
                                newNamingKey: keyData,
                                now: now()
                            )
                        } catch {
                            let classified = CloudSyncTransportError.classify(error)
                            emitLog(.init(
                                kind: .fetchFailed,
                                errorDomain: classified.domain,
                                errorCode: classified.code,
                                errorCategory: classified.category,
                                triggerCode: trigger.rawValue
                            ))
                            return .localWriteFailure
                        }
                    } else {
                        persistItemNamingKey(keyData, for: accountHash)
                    }
                    emitLog(.init(kind: .itemKeyAdopted, triggerCode: trigger.rawValue))
                }
                if let archive = record.serverRecordArchive {
                    persistItemServerRecordArchive(archive, accountHash: accountHash, recordName: record.recordName)
                }
                needsUpdateIDs.remove(record.recordName)
                return .unchanged
            }

            if ItemSyncKind.supportedKinds.contains(incomingItem.metadata.kind) {
                guard var itemRecord = try? JSONDecoder().decode(ItemRecord.self, from: payloadData),
                      itemRecord.kind == incomingItem.metadata.kind,
                      !itemRecord.id.isEmpty else {
                    emitLog(.init(kind: .fetchFailed, triggerCode: trigger.rawValue))
                    return .corruptPayload
                }
                itemRecord.version = ItemSyncVersion(
                    revision: incomingItem.metadata.revision,
                    writer: incomingItem.metadata.writer
                )
                let currentKey = loadItemNamingKey(for: accountHash)
                let isCanonicalRecord = currentKey.map {
                    CloudSyncSchema.itemRecordName(kind: itemRecord.kind, id: itemRecord.id, key: $0) == record.recordName
                } ?? false
                do {
                    let result = try itemStore.applyRemote(itemRecord, isCanonicalServerRecord: isCanonicalRecord)
                    if result.applied {
                        if isCanonicalRecord, let archive = record.serverRecordArchive {
                            persistItemServerRecordArchive(archive, accountHash: accountHash, recordName: record.recordName)
                        }
                        needsUpdateIDs.remove(record.recordName)
                        emitLog(.init(
                            kind: .itemApplied,
                            revision: incomingItem.metadata.revision,
                            triggerCode: trigger.rawValue
                        ))
                        return .applied
                    }
                    return .unchanged
                } catch {
                    let classified = CloudSyncTransportError.classify(error)
                    emitLog(.init(
                        kind: .fetchFailed,
                        errorDomain: classified.domain,
                        errorCode: classified.code,
                        errorCategory: classified.category,
                        triggerCode: trigger.rawValue
                    ))
                    return .localWriteFailure
                }
            }

            // Unknown item kind: preserve verbatim without applying or overwriting (U1).
            // Non-canonical (old-key) unknown-kind records preserve their raw payload under their
            // own recordName without overwriting the canonical current-key record in `syncItems`.
            var isCanonicalUnknown = false
            if var itemRecord = try? JSONDecoder().decode(ItemRecord.self, from: payloadData),
               itemRecord.kind == incomingItem.metadata.kind,
               !itemRecord.id.isEmpty {
                itemRecord.version = ItemSyncVersion(
                    revision: incomingItem.metadata.revision,
                    writer: incomingItem.metadata.writer
                )
                if let currentKey = loadItemNamingKey(for: accountHash),
                   CloudSyncSchema.itemRecordName(kind: itemRecord.kind, id: itemRecord.id, key: currentKey) == record.recordName {
                    isCanonicalUnknown = true
                    do {
                        _ = try itemStore.applyRemote(itemRecord, isCanonicalServerRecord: true)
                    } catch {
                        return .localWriteFailure
                    }
                }
            }
            try? database.setSyncStateValue(
                payloadData,
                forKey: Self.unknownItemPayloadKey(accountHash: accountHash, recordName: record.recordName)
            )
            if isCanonicalUnknown, let archive = record.serverRecordArchive {
                persistItemServerRecordArchive(archive, accountHash: accountHash, recordName: record.recordName)
            }
            needsUpdateIDs.remove(record.recordName)
            return .unchanged
        }
    }

    @discardableResult
    private func performItemUploads(
        using transport: any CloudSyncTransport,
        store: MeetingStore?,
        accountHash: String,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws -> CloudSyncTransportError? {
        guard isItemSyncAllowed(for: accountHash, generation: currentGen) else { return nil }
        var firstPerItemError: CloudSyncTransportError?

        while true {
            guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                return firstPerItemError
            }
            if let holdDeadline = typingHoldDeadline(at: now()) {
                if !typingActive {
                    scheduleItemTypingWake(until: holdDeadline, generation: currentGen)
                }
                emitLog(.init(kind: .itemDeferredTyping, triggerCode: trigger.rawValue))
                return firstPerItemError
            }

            let writerID = try loadOrCreateWriterID()
            let hasForeignMeetings = try database.hasAnyForeignMeeting(homeAccount: accountHash)
            let itemStore = ItemSyncStore(
                database: database,
                writer: writerID,
                accountHash: accountHash,
                enabled: true,
                hasForeignMeetings: hasForeignMeetings
            )

            let namingKey: Data
            if let existing = loadItemNamingKey(for: accountHash) {
                namingKey = existing
            } else {
                do {
                    guard let resolved = try await ensureItemNamingKey(
                        using: transport,
                        store: store,
                        accountHash: accountHash,
                        writerID: writerID,
                        trigger: trigger,
                        generation: currentGen
                    ) else {
                        return firstPerItemError
                    }
                    guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                        return firstPerItemError
                    }
                    namingKey = resolved
                } catch let error as CloudSyncTransportError where error.category == .encryptedDataReset {
                    guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                        throw CancellationError()
                    }
                    guard !didResetKeysInCurrentPass else { throw error }
                    didResetKeysInCurrentPass = true
                    try await handleEncryptedDataReset(
                        accountHash: accountHash,
                        using: transport,
                        store: store,
                        trigger: trigger,
                        generation: currentGen
                    )
                    continue
                }
            }

            guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                return firstPerItemError
            }
            let dirtyKeys = try itemStore.dirtyItemKeys()
            guard !dirtyKeys.isEmpty else { return firstPerItemError }

            var shouldRestartAfterKeyReset = false
            for key in dirtyKeys {
                guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                    return firstPerItemError
                }
                if let holdDeadline = typingHoldDeadline(at: now()) {
                    if !typingActive {
                        scheduleItemTypingWake(until: holdDeadline, generation: currentGen)
                    }
                    emitLog(.init(kind: .itemDeferredTyping, triggerCode: trigger.rawValue))
                    return firstPerItemError
                }
                let recordName = CloudSyncSchema.itemRecordName(kind: key.kind, id: key.id, key: namingKey)
                guard !needsUpdateIDs.contains(recordName) else { continue }

                do {
                    let itemUploadOutcome = try await uploadOneItem(
                        key: key,
                        recordName: recordName,
                        itemStore: itemStore,
                        writerID: writerID,
                        accountHash: accountHash,
                        transport: transport,
                        store: store,
                        trigger: trigger,
                        generation: currentGen
                    )
                    guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                        return firstPerItemError
                    }
                    if itemUploadOutcome == .keyRotated {
                        shouldRestartAfterKeyReset = true
                        break
                    }
                } catch let error as CloudSyncTransportError where error.category == .encryptedDataReset {
                    guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                        throw CancellationError()
                    }
                    guard !didResetKeysInCurrentPass else { throw error }
                    didResetKeysInCurrentPass = true
                    try await handleEncryptedDataReset(
                        accountHash: accountHash,
                        using: transport,
                        store: store,
                        trigger: trigger,
                        generation: currentGen
                    )
                    shouldRestartAfterKeyReset = true
                    break
                } catch let error as CloudSyncTransportError where error.category == .zoneNotFound {
                    guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                        throw CancellationError()
                    }
                    // Recreate missing zone and reset stale item baselines/key before re-uploading.
                    try database.requeueSyncItemsAfterKeyReset(accountHash: accountHash, now: now())
                    try await transport.ensureZones()
                    guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                        throw CancellationError()
                    }
                    emitLog(.init(kind: .zonesEnsured, triggerCode: trigger.rawValue))
                    if !didResetKeysInCurrentPass {
                        didResetKeysInCurrentPass = true
                        shouldRestartAfterKeyReset = true
                        break
                    }
                    throw error
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                        return firstPerItemError
                    }
                    let classified = CloudSyncTransportError.classify(error)
                    if Self.isPassWideUploadError(classified) {
                        throw classified
                    }
                    // Per-item rejection stays isolated so remaining healthy items still upload.
                    emitLog(.init(
                        kind: .itemUploadFailed,
                        errorDomain: classified.domain,
                        errorCode: classified.code,
                        errorCategory: classified.category,
                        triggerCode: trigger.rawValue
                    ))
                    if firstPerItemError == nil {
                        firstPerItemError = classified
                    }
                }
            }
            if !shouldRestartAfterKeyReset {
                break
            }
        }
        return firstPerItemError
    }

    /// Obtains or creates the shared per-account HMAC key (`item-key`) via insert-only save
    /// so the first saved key always wins concurrent launches (U3, AC2).
    private func ensureItemNamingKey(
        using transport: any CloudSyncTransport,
        store: MeetingStore?,
        accountHash: String,
        writerID: String,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws -> Data? {
        guard isItemSyncAllowed(for: accountHash, generation: currentGen) else { return nil }
        if let existing = loadItemNamingKey(for: accountHash) {
            return existing
        }
        guard !needsUpdateIDs.contains(CloudSyncSchema.namingKeyRecordName) else { return nil }

        let candidateKey = CloudSyncSchema.generateNamingKey()
        let payloadData = try Self.encodeItemJSON(SyncItemNamingKeyPayload(key: candidateKey))
        let metadata = SyncItemMetadata(
            recordName: CloudSyncSchema.namingKeyRecordName,
            format: SyncItemFormat.current,
            minReader: SyncItemFormat.current,
            revision: 1,
            writer: writerID,
            baseRevision: nil,
            baseWriter: nil,
            deletedAt: nil,
            kind: ItemSyncKind.namingKey,
            contentSHA256: nil
        )
        let outgoing = CloudSyncOutgoingItem(
            metadata: metadata,
            payloadData: payloadData,
            serverRecordArchive: nil
        )

        for attempt in 0...Self.maxConflictRetries {
            guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                throw CancellationError()
            }
            if let holdDeadline = typingHoldDeadline(at: now()) {
                if !typingActive {
                    scheduleItemTypingWake(until: holdDeadline, generation: currentGen)
                }
                emitLog(.init(kind: .itemDeferredTyping, triggerCode: trigger.rawValue))
                return nil
            }
            let result: CloudSyncSaveResult
            do {
                result = try await transport.saveItem(outgoing)
            } catch let error as CloudSyncTransportError where error.category == .zoneNotFound {
                guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                    throw CancellationError()
                }
                try await transport.ensureZones()
                guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                    throw CancellationError()
                }
                emitLog(.init(kind: .zonesEnsured, triggerCode: trigger.rawValue))
                if attempt < Self.maxConflictRetries { continue }
                throw error
            }

            guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                throw CancellationError()
            }

            switch result {
            case .saved(let savedArchive, let stateData):
                if let stateData {
                    try? database.setSyncStateValue(stateData, forKey: Self.engineStateKey)
                }
                persistItemNamingKey(candidateKey, for: accountHash)
                if let savedArchive {
                    persistItemServerRecordArchive(
                        savedArchive,
                        accountHash: accountHash,
                        recordName: CloudSyncSchema.namingKeyRecordName
                    )
                }
                emitLog(.init(kind: .itemKeyEnsured, triggerCode: trigger.rawValue))
                return candidateKey

            case .conflict(let serverRecord, let stateData):
                if let stateData {
                    try? database.setSyncStateValue(stateData, forKey: Self.engineStateKey)
                }
                if let incomingItem = serverRecord.item {
                    switch CloudSyncSchema.resolveItemPayload(from: incomingItem, maxSupportedFormat: supportedItemFormat) {
                    case .requiresUpdate(let minReader):
                        needsUpdateIDs.insert(CloudSyncSchema.namingKeyRecordName)
                        persistNeedsUpdate(for: accountHash)
                        emitLog(.init(kind: .fetchNeedsUpdate, minReader: minReader, triggerCode: trigger.rawValue))
                        return nil

                    case .payload(let serverPayload):
                        if let decoded = try? JSONDecoder().decode(SyncItemNamingKeyPayload.self, from: serverPayload),
                           let adoptedKey = decoded.keyData {
                            persistItemNamingKey(adoptedKey, for: accountHash)
                            if let archive = serverRecord.serverRecordArchive {
                                persistItemServerRecordArchive(
                                    archive,
                                    accountHash: accountHash,
                                    recordName: CloudSyncSchema.namingKeyRecordName
                                )
                            }
                            emitLog(.init(kind: .itemKeyAdopted, triggerCode: trigger.rawValue))
                            return adoptedKey
                        }

                    case .checksumMismatch, .invalid:
                        break
                    }
                }
                // Fallback when serverRecordChanged omitted payload/asset: fetch the key from server.
                try await performFetch(
                    using: transport,
                    store: store,
                    accountHash: accountHash,
                    trigger: trigger,
                    generation: currentGen,
                    forceReset: false
                )
                guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                    throw CancellationError()
                }
                if let adopted = loadItemNamingKey(for: accountHash) {
                    return adopted
                }
                try await performFetch(
                    using: transport,
                    store: store,
                    accountHash: accountHash,
                    trigger: trigger,
                    generation: currentGen,
                    forceReset: true
                )
                guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                    throw CancellationError()
                }
                if let adopted = loadItemNamingKey(for: accountHash) {
                    return adopted
                }
                throw CloudSyncTransportError(
                    domain: "ck",
                    code: CKError.serviceUnavailable.rawValue,
                    category: .networkTransient,
                    retryAfterSeconds: 5.0
                )
            }
        }
        return nil
    }

    private enum ItemUploadOutcome {
        case done
        case keyRotated
    }

    private func uploadOneItem(
        key: ItemSyncKey,
        recordName: String,
        itemStore: ItemSyncStore,
        writerID: String,
        accountHash: String,
        transport: any CloudSyncTransport,
        store: MeetingStore?,
        trigger: CloudSyncTrigger,
        generation currentGen: UInt64
    ) async throws -> ItemUploadOutcome {
        for attempt in 0...Self.maxConflictRetries {
            guard isItemSyncAllowed(for: accountHash, generation: currentGen) else { return .done }
            guard !needsUpdateIDs.contains(recordName) else { return .done }
            if let holdDeadline = typingHoldDeadline(at: now()) {
                if !typingActive {
                    scheduleItemTypingWake(until: holdDeadline, generation: currentGen)
                }
                emitLog(.init(kind: .itemDeferredTyping, triggerCode: trigger.rawValue))
                return .done
            }

            guard let outgoingRecord = try itemStore.prepareUpload(kind: key.kind, id: key.id) else {
                return .done
            }
            let state = try database.syncItemState(kind: key.kind, id: key.id)
            let baseVersion = state?.baseline?.accepted?.version
            let payloadData = try Self.encodeItemJSON(outgoingRecord)
            let contentSHA256 = payloadData.count > CloudSyncSchema.itemInlinePayloadLimit
                ? CloudSyncSchema.sha256Hex(payloadData)
                : nil
            let metadata = SyncItemMetadata(
                recordName: recordName,
                format: SyncItemFormat.current,
                minReader: SyncItemFormat.current,
                revision: outgoingRecord.version?.revision ?? 1,
                writer: outgoingRecord.version?.writer ?? writerID,
                baseRevision: baseVersion?.revision,
                baseWriter: baseVersion?.writer,
                deletedAt: outgoingRecord.tombstone.map { AppDatabase.syncTimestamp(microseconds: $0.deletedAt) },
                kind: outgoingRecord.kind,
                contentSHA256: contentSHA256
            )
            // Never attach a cached change tag when no accepted baseline exists (e.g. after returning
            // to an account whose local baseline was cleared): insert-only forces a conflict + merge
            // instead of overwriting a higher server revision with revision 1.
            let serverArchive: Data? = baseVersion != nil
                ? loadItemServerRecordArchive(accountHash: accountHash, recordName: recordName)
                : nil
            let outgoing = CloudSyncOutgoingItem(
                metadata: metadata,
                payloadData: payloadData,
                serverRecordArchive: serverArchive
            )

            guard isItemSyncAllowed(for: accountHash, generation: currentGen) else { return .done }

            let saveResult: CloudSyncSaveResult
            do {
                saveResult = try await transport.saveItem(outgoing)
            } catch let error as CloudSyncTransportError where error.category == .unknownItem && serverArchive != nil {
                guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                    throw CancellationError()
                }
                // Cached server record vanished (for example, another Mac recreated the zone after
                // an encrypted data key reset or iCloud data deletion).
                // Verify `item-key` on the server BEFORE clearing `item_server_record` so any
                // transient fetch error propagates cleanly and never permits a duplicate insert
                // under the stale key (even after an app restart).
                let serverKeyRecord = try await transport.fetchItem(recordName: CloudSyncSchema.namingKeyRecordName)
                guard isItemSyncAllowed(for: accountHash, generation: currentGen) else {
                    throw CancellationError()
                }
                guard let serverKeyRecord else {
                    // Server explicitly confirmed `item-key` is absent (`CKError.unknownItem`) alongside
                    // this previously synced item (e.g. after iCloud data deletion and re-enable):
                    // reset stale baselines/archives while keeping pending/dirty items queued, then
                    // restart the upload pass to recreate `item-key` insert-only (first saved wins).
                    try database.requeueSyncItemsAfterKeyReset(
                        accountHash: accountHash,
                        markAllDirty: false,
                        preserveDeferredItems: true,
                        now: now()
                    )
                    return .keyRotated
                }
                guard let serverKeyItem = serverKeyRecord.item,
                      case .payload(let keyPayload) = CloudSyncSchema.resolveItemPayload(from: serverKeyItem, maxSupportedFormat: supportedItemFormat),
                      let decoded = try? JSONDecoder().decode(SyncItemNamingKeyPayload.self, from: keyPayload),
                      let keyData = decoded.keyData else {
                    throw CloudSyncTransportError(
                        domain: "ck",
                        code: CKError.serviceUnavailable.rawValue,
                        category: .networkTransient,
                        retryAfterSeconds: 5.0
                    )
                }
                if loadItemNamingKey(for: accountHash) != keyData {
                    try database.requeueSyncItemsAfterKeyReset(
                        accountHash: accountHash,
                        markAllDirty: true,
                        preserveDeferredItems: true,
                        newNamingKey: keyData,
                        now: now()
                    )
                    if let archive = serverKeyRecord.serverRecordArchive {
                        persistItemServerRecordArchive(
                            archive,
                            accountHash: accountHash,
                            recordName: CloudSyncSchema.namingKeyRecordName
                        )
                    }
                    emitLog(.init(kind: .itemKeyAdopted, triggerCode: trigger.rawValue))
                    _ = try await performFetch(
                        using: transport,
                        store: store,
                        accountHash: accountHash,
                        trigger: trigger,
                        generation: currentGen,
                        forceReset: true
                    )
                    return .keyRotated
                }
                // Key is confirmed unchanged; only this record was missing on the server, so clear
                // its stale archive and retry insert-only under the verified key.
                try? database.setSyncStateValue(nil, forKey: Self.itemServerRecordKey(accountHash: accountHash, recordName: recordName))
                if attempt < Self.maxConflictRetries {
                    continue
                }
                throw error
            }

            guard isItemSyncAllowed(for: accountHash, generation: currentGen) else { return .done }

            switch saveResult {
            case .saved(let savedArchive, let stateData):
                if let savedArchive {
                    persistItemServerRecordArchive(savedArchive, accountHash: accountHash, recordName: recordName)
                }
                if let stateData {
                    try? database.setSyncStateValue(stateData, forKey: Self.engineStateKey)
                }
                try itemStore.confirmUpload(outgoingRecord)
                emitLog(.init(
                    kind: .itemUploaded,
                    revision: metadata.revision,
                    bytes: Int64(payloadData.count),
                    triggerCode: trigger.rawValue
                ))
                // If local edits landed while the upload was in flight, upload the follow-up right away.
                if (try? database.syncItemState(kind: key.kind, id: key.id)?.dirty) == true,
                   attempt < Self.maxConflictRetries {
                    continue
                }
                return .done

            case .conflict(let serverRecord, let stateData):
                if let stateData {
                    try? database.setSyncStateValue(stateData, forKey: Self.engineStateKey)
                }
                emitLog(.init(kind: .itemConflict, revision: metadata.revision, triggerCode: trigger.rawValue))

                if let incomingItem = serverRecord.item {
                    switch CloudSyncSchema.resolveItemPayload(from: incomingItem, maxSupportedFormat: supportedItemFormat) {
                    case .requiresUpdate(let minReader):
                        needsUpdateIDs.insert(recordName)
                        persistNeedsUpdate(for: accountHash)
                        emitLog(.init(kind: .fetchNeedsUpdate, minReader: minReader, triggerCode: trigger.rawValue))
                        return .done

                    case .payload(let serverPayload):
                        guard var serverItem = try? JSONDecoder().decode(ItemRecord.self, from: serverPayload),
                              serverItem.kind == key.kind,
                              serverItem.id == key.id else {
                            throw CloudSyncTransportError(domain: "ck", code: 14, category: .networkTransient, retryAfterSeconds: 5.0)
                        }
                        serverItem.version = ItemSyncVersion(
                            revision: incomingItem.metadata.revision,
                            writer: incomingItem.metadata.writer
                        )
                        let applyResult = try itemStore.applyRemote(serverItem)
                        guard applyResult.applied else {
                            return .done
                        }
                        if let archive = serverRecord.serverRecordArchive {
                            persistItemServerRecordArchive(archive, accountHash: accountHash, recordName: recordName)
                        }
                        if !applyResult.needsUpload {
                            return .done
                        }
                        continue

                    case .checksumMismatch:
                        emitLog(.init(kind: .itemChecksumMismatch, triggerCode: trigger.rawValue))
                        // CloudKit conflict error may omit CKAsset bytes or return a corrupt asset:
                        // fetch the full server record before retrying so we never overwrite unmerged changes.
                        try await performFetch(
                            using: transport,
                            store: store,
                            accountHash: accountHash,
                            trigger: trigger,
                            generation: currentGen,
                            forceReset: false
                        )
                        guard isItemSyncAllowed(for: accountHash, generation: currentGen) else { return .done }
                        let revAfterIncremental = (try? database.syncItemState(kind: key.kind, id: key.id)?.serverRevision) ?? 0
                        if revAfterIncremental < incomingItem.metadata.revision {
                            try await performFetch(
                                using: transport,
                                store: store,
                                accountHash: accountHash,
                                trigger: trigger,
                                generation: currentGen,
                                forceReset: true
                            )
                            guard isItemSyncAllowed(for: accountHash, generation: currentGen) else { return .done }
                        }
                        let latestState = try? database.syncItemState(kind: key.kind, id: key.id)
                        guard latestState?.dirty == true || latestState?.baseline?.pendingUpload != nil else {
                            return .done
                        }
                        continue

                    case .invalid:
                        throw CloudSyncTransportError(domain: "ck", code: 14, category: .networkTransient, retryAfterSeconds: 5.0)
                    }
                }
                throw CloudSyncTransportError(domain: "ck", code: 14, category: .networkTransient, retryAfterSeconds: 5.0)
            }
        }
        throw CloudSyncTransportError(domain: "ck", code: 14, category: .networkTransient, retryAfterSeconds: 5.0)
    }

    private static func encodeItemJSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private func loadItemNamingKey(for accountHash: String) -> Data? {
        guard !accountHash.isEmpty,
              let data = try? database.syncStateValue(forKey: Self.itemNamingKeyKey(for: accountHash)),
              data.count == 32 else {
            return nil
        }
        return data
    }

    private func persistItemNamingKey(_ key: Data, for accountHash: String) {
        guard !accountHash.isEmpty, key.count == 32 else { return }
        try? database.setSyncStateValue(key, forKey: Self.itemNamingKeyKey(for: accountHash))
    }

    private func loadItemServerRecordArchive(accountHash: String, recordName: String) -> Data? {
        try? database.syncStateValue(forKey: Self.itemServerRecordKey(accountHash: accountHash, recordName: recordName))
    }

    private func persistItemServerRecordArchive(_ archive: Data, accountHash: String, recordName: String) {
        try? database.setSyncStateValue(
            archive,
            forKey: Self.itemServerRecordKey(accountHash: accountHash, recordName: recordName)
        )
    }

    private static func itemNamingKeyKey(for accountHash: String) -> String {
        "sync_item_naming_key:\(accountHash)"
    }

    private static func itemServerRecordKey(accountHash: String, recordName: String) -> String {
        "item_server_record:\(accountHash):\(recordName)"
    }

    private static func unknownItemPayloadKey(accountHash: String, recordName: String) -> String {
        "sync_unknown_item:\(accountHash):\(recordName)"
    }

    private static func deferredItemPrefix(accountHash: String) -> String {
        "sync_deferred_item:\(accountHash):"
    }

    private static func deferredItemKey(accountHash: String, recordName: String) -> String {
        "sync_deferred_item:\(accountHash):\(recordName)"
    }

    private static func itemRefetchQueueKey(for accountHash: String) -> String {
        "sync_item_refetch_queue:\(accountHash)"
    }

    private func scheduleItemQuotaRetry(for error: CloudSyncTransportError, generation currentGen: UInt64) {
        itemQuotaExceededInCurrentPass = true
        let delaySeconds = max(quotaRetrySeconds, error.retryAfterSeconds ?? 0)
        itemQuotaRetryNotBefore = now().addingTimeInterval(delaySeconds)
        emitLog(.init(
            kind: .quotaWaitScheduled,
            errorDomain: error.domain,
            errorCode: error.code,
            errorCategory: error.category,
            retryDelaySeconds: Int(delaySeconds.rounded())
        ))
        scheduleItemQuotaRetryWake(after: delaySeconds, generation: currentGen)
    }

    private func scheduleItemQuotaRetryWake(after delaySeconds: Double, generation currentGen: UInt64) {
        itemQuotaRetryTask?.cancel()
        let duration = Duration.seconds(max(0.001, delaySeconds))
        let sleeper = sleep
        itemQuotaRetryTask = Task { [weak self] in
            do {
                try await sleeper(duration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.itemQuotaRetryTick(generation: currentGen)
        }
    }

    private func itemQuotaRetryTick(generation currentGen: UInt64) async {
        guard isEnabled, itemSyncEnabled, generation == currentGen else { return }
        itemQuotaRetryTask = nil
        if let deadline = itemQuotaRetryNotBefore, now() < deadline {
            scheduleItemQuotaRetryWake(after: deadline.timeIntervalSince(now()), generation: currentGen)
            return
        }
        itemQuotaRetryNotBefore = nil
        schedulePass(trigger: .localChange, generation: currentGen)
    }

    private func retryTick(generation currentGen: UInt64) async {
        guard isEnabled, generation == currentGen else { return }
        retryTask = nil
        if let deadline = retryNotBefore, now() < deadline {
            scheduleRetryWake(after: deadline.timeIntervalSince(now()), generation: currentGen)
            return
        }
        retryNotBefore = nil
        schedulePass(trigger: .retry, generation: currentGen)
    }

    private func scheduleQuotaRetry(for error: CloudSyncTransportError, generation currentGen: UInt64) {
        quotaExceededInCurrentPass = true
        let delaySeconds = max(quotaRetrySeconds, error.retryAfterSeconds ?? 0)
        quotaRetryNotBefore = now().addingTimeInterval(delaySeconds)
        transientWaitReason = CloudSyncStatus.storageFullMessage
        emitLog(.init(
            kind: .quotaWaitScheduled,
            errorDomain: error.domain,
            errorCode: error.code,
            errorCategory: error.category,
            retryDelaySeconds: Int(delaySeconds.rounded())
        ))
        scheduleQuotaRetryWake(after: delaySeconds, generation: currentGen)
    }

    private func scheduleQuotaRetryWake(after delaySeconds: Double, generation currentGen: UInt64) {
        quotaRetryTask?.cancel()
        let duration = Duration.seconds(max(0.001, delaySeconds))
        let sleeper = sleep
        quotaRetryTask = Task { [weak self] in
            do {
                try await sleeper(duration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.quotaRetryTick(generation: currentGen)
        }
    }

    private func quotaRetryTick(generation currentGen: UInt64) async {
        guard isEnabled, generation == currentGen else { return }
        quotaRetryTask = nil
        if let deadline = quotaRetryNotBefore, now() < deadline {
            scheduleQuotaRetryWake(after: deadline.timeIntervalSince(now()), generation: currentGen)
            return
        }
        quotaRetryNotBefore = nil
        schedulePass(trigger: .retry, generation: currentGen)
    }

    private func waitReason(for error: CloudSyncTransportError) -> String {
        switch error.category {
        case .networkTransient: CloudSyncStatus.waitingForNetworkMessage
        case .rateLimited, .zoneNotFound, .encryptedDataReset, .userDeletedZone, .serverRecordChanged, .accountTemporarilyUnavailable, .missingEntitlement, .unknownItem, .other:
            CloudSyncStatus.waitingForICloudMessage
        case .quotaExceeded: CloudSyncStatus.storageFullMessage
        case .notAuthenticated: CloudSyncStatus.signInRequiredMessage
        }
    }

    private func loadOrCreateWriterID() throws -> String {
        if let existing = try database.syncStateValue(forKey: Self.writerIDKey),
           let text = String(data: existing, encoding: .utf8),
           !text.isEmpty {
            return text
        }
        let created = UUID().uuidString
        try database.setSyncStateValue(Data(created.utf8), forKey: Self.writerIDKey)
        return created
    }

    private func loadLastAccountHash() -> String? {
        guard let data = try? database.syncStateValue(forKey: Self.lastAccountHashKey),
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    private func persistLastAccountHash(_ accountHash: String) {
        guard !accountHash.isEmpty else { return }
        try? database.setSyncStateValue(Data(accountHash.utf8), forKey: Self.lastAccountHashKey)
    }

    private func loadArchiveAccountHash() -> String? {
        guard let data = try? database.syncStateValue(forKey: Self.archiveAccountHashKey),
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    private func persistArchiveAccountHashIfUnset(_ accountHash: String) {
        guard !accountHash.isEmpty, loadArchiveAccountHash() == nil else { return }
        try? database.setSyncStateValue(Data(accountHash.utf8), forKey: Self.archiveAccountHashKey)
    }

    private func isArchiveAllowed(for accountHash: String) -> Bool {
        guard !accountHash.isEmpty, let archiveHash = loadArchiveAccountHash() else { return false }
        return archiveHash == accountHash
    }

    private func loadPartsDigest(for noteID: UUID) -> String? {
        guard let data = try? database.syncStateValue(forKey: Self.partsDigestKey(for: noteID)),
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    private func persistPartsDigest(_ digest: String, for noteID: UUID) {
        try? database.setSyncStateValue(Data(digest.utf8), forKey: Self.partsDigestKey(for: noteID))
    }

    private func currentPartsDigest(for noteID: UUID, store: MeetingStore) async -> String? {
        guard let note = try? database.note(noteID),
              let recordingID = RecordingNote.recordingID(note.plaudID) else {
            return nil
        }
        return try? await store.partsSignature(for: recordingID)
    }

    private static func partsDigestKey(for noteID: UUID) -> String {
        "parts_digest:\(noteID.uuidString)"
    }

    private func loadRecordingDigest(for noteID: UUID) -> String? {
        guard let data = try? database.syncStateValue(forKey: Self.recordingDigestKey(for: noteID)),
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    private func persistRecordingDigest(_ digest: String, for noteID: UUID) {
        try? database.setSyncStateValue(Data(digest.utf8), forKey: Self.recordingDigestKey(for: noteID))
    }

    private func currentRecordingDigest(for noteID: UUID, store: MeetingStore) async -> String? {
        guard let note = try? database.note(noteID),
              let recordingID = RecordingNote.recordingID(note.plaudID) else {
            return nil
        }
        return try? await store.recordingStateSignature(for: recordingID)
    }

    private static func recordingDigestKey(for noteID: UUID) -> String {
        "recording_digest:\(noteID.uuidString)"
    }

    private func needsSchemaResetFetch(for accountHash: String) -> Bool {
        let raw = (try? database.syncStateValue(forKey: Self.schemaWatermarkKey(for: accountHash)))
            ?? (try? database.syncStateValue(forKey: Self.schemaWatermarkKey))
        guard let data = raw,
              let stored = try? JSONDecoder().decode(SyncSchemaWatermark.self, from: data) else {
            return false
        }
        let storedTypes = Set(stored.recordTypes)
        let tracksItems = isHomeItemAccount(accountHash)
        let expectedTypes = tracksItems
            ? supportedRecordTypes
            : supportedRecordTypes.subtracting([CloudSyncSchema.itemRecordType])
        let itemFormatUpgraded = tracksItems && supportedItemFormat > (stored.maxItemFormat ?? 0)
        return supportedFormat > stored.maxFormat
            || !expectedTypes.isSubset(of: storedTypes)
            || itemFormatUpgraded
    }

    private func persistCurrentSchemaWatermark(for accountHash: String) {
        let tracksItems = isHomeItemAccount(accountHash)
        let effectiveTypes = tracksItems
            ? supportedRecordTypes
            : supportedRecordTypes.subtracting([CloudSyncSchema.itemRecordType])
        let watermark = SyncSchemaWatermark(
            maxFormat: supportedFormat,
            maxItemFormat: tracksItems ? supportedItemFormat : nil,
            recordTypes: effectiveTypes.sorted()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(watermark) {
            try? database.setSyncStateValue(data, forKey: Self.schemaWatermarkKey(for: accountHash))
        }
    }

    private func loadLegacyPersistedNeedsUpdate() {
        if let data = try? database.syncStateValue(forKey: Self.needsUpdateIDsKey),
           let ids = try? JSONDecoder().decode([String].self, from: data) {
            needsUpdateIDs = Set(ids)
        } else {
            needsUpdateIDs = []
        }
    }

    private func loadPersistedNeedsUpdate(for accountHash: String, migrateLegacy: Bool = false) {
        if let data = try? database.syncStateValue(forKey: Self.needsUpdateKey(for: accountHash)),
           let ids = try? JSONDecoder().decode([String].self, from: data) {
            needsUpdateIDs = Set(ids)
            return
        }
        if migrateLegacy,
           let legacyData = try? database.syncStateValue(forKey: Self.needsUpdateIDsKey),
           let ids = try? JSONDecoder().decode([String].self, from: legacyData) {
            needsUpdateIDs = Set(ids)
            persistNeedsUpdate(for: accountHash)
            try? database.setSyncStateValue(nil, forKey: Self.needsUpdateIDsKey)
            return
        }
        needsUpdateIDs = []
    }

    private func persistNeedsUpdate(for accountHash: String) {
        let key = Self.needsUpdateKey(for: accountHash)
        if needsUpdateIDs.isEmpty {
            try? database.setSyncStateValue(nil, forKey: key)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(needsUpdateIDs.sorted()) {
            try? database.setSyncStateValue(data, forKey: key)
        }
    }

    private static func schemaWatermarkKey(for accountHash: String) -> String {
        "sync_schema_watermark:\(accountHash)"
    }

    private static func needsUpdateKey(for accountHash: String) -> String {
        "sync_needs_update_ids:\(accountHash)"
    }

    /// True only when local `syncMeetings` actually holds the exact `(writer, revision, deletedAt)`
    /// of `serverMeta`, distinguishing an already-accepted identical server version from a rejected
    /// stale/lower-revision foreign record (U9 / AC8).
    private func didAcceptServerRecord(_ noteID: UUID, serverMeta: SyncMeetingMetadata) -> Bool {
        guard let local = try? database.syncMeeting(noteID) else { return false }
        return local.writer == serverMeta.writer
            && local.revision == serverMeta.revision
            && local.deletedAt == serverMeta.deletedAt
    }

    private static func serverRecordKey(for noteID: UUID) -> String {
        "server_record:\(noteID.uuidString)"
    }

    private func emitLog(_ event: CloudSyncLogEvent) {
        logSink(event)
    }

    private func publishStatus() {
        onStatusChange(currentStatus())
    }
}
