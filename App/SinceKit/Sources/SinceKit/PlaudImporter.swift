import Foundation

public struct SyncPolicy: Sendable {
    public let firstLaunch: Date
    public let lastSync: Date?
    public let lastFullScan: Date?
    public init(firstLaunch: Date, lastSync: Date?, lastFullScan: Date?) {
        self.firstLaunch = firstLaunch; self.lastSync = lastSync; self.lastFullScan = lastFullScan
    }
    public func needsFullScan(now: Date, manual: Bool) -> Bool {
        manual || lastFullScan == nil || now.timeIntervalSince(lastFullScan ?? .distantPast) >= 86_400
    }
    public func cutoff(now: Date, manual: Bool) -> Date {
        needsFullScan(now: now, manual: manual) ? firstLaunch : max(firstLaunch, (lastSync ?? firstLaunch).addingTimeInterval(-3 * 86_400))
    }
}

public struct ImportProgress: Equatable, Sendable {
    public let completed: Int
    public let total: Int
}
public struct SyncResult: Sendable { public let completedAt: Date; public let fullScan: Bool }
public struct RecordingImportFailure: Sendable {
    public let recordingID: String
    public let error: any Error
}

/// Caller owns scheduling and operation cancellation. This actor rejects concurrent imports.
public actor PlaudImporter {
    private let source: any PlaudSource
    private let database: MeetDatabase
    private let matchRecording: @Sendable (PlaudRecording) async -> Void
    private var busy = false
    private var failedRecords: [String: PlaudRecording] = [:]
    private var unreadableRecords: [String: PlaudRecording] = [:]
    /// Recordings whose transcript failed on its own (see PlaudError.isRecordingScoped).
    public var unreadableRecordings: [PlaudRecording] {
        unreadableRecords.values.sorted { $0.start == $1.start ? $0.id < $1.id : $0.start > $1.start }
    }
    /// Why each unreadable recording failed, by recording id.
    public private(set) var unreadableReasons: [String: PlaudError] = [:]
    public private(set) var failures: [RecordingImportFailure] = []
    /// One recording's whole transcript read, all pages together. Each MCP call has its
    /// own 30 s limit; this bounds a recording with many pages so it cannot stall the sync.
    private let recordingTimeout: TimeInterval
    /// Plaud answers an empty transcript while it is still transcribing. Once the
    /// recording ended this long ago, an empty answer means Plaud is not making one.
    static let transcriptionGrace: TimeInterval = 86_400
    /// `restored`: the unreadable recordings of the last launch. They are listed
    /// again at once and retried by the next sync, like failures of this launch.
    public init(source: any PlaudSource, database: MeetDatabase, recordingTimeout: TimeInterval = 180,
                restored: [StoredUnreadableRecording] = [],
                matchRecording: @escaping @Sendable (PlaudRecording) async -> Void = { _ in }) {
        self.source = source; self.database = database; self.matchRecording = matchRecording
        self.recordingTimeout = recordingTimeout
        for stored in restored {
            guard let record = stored.recording, !record.id.hasPrefix(RecordingNote.prefix) else { continue }
            failedRecords[record.id] = record
            unreadableRecords[record.id] = record
            unreadableReasons[record.id] = stored.error
        }
    }
    /// The unreadable recordings as Settings › Integrations keeps them across launches.
    public var storedUnreadable: [StoredUnreadableRecording] {
        unreadableRecordings.map { StoredUnreadableRecording($0, reason: unreadableReasons[$0.id] ?? .unreadableTranscript) }
    }

    public func sync(policy: SyncPolicy, now: Date, manual: Bool = false,
                     didSave: @Sendable () async -> Void = {}) async throws -> SyncResult {
        guard !busy else { throw PlaudError.invalidRequest }
        busy = true; defer { busy = false }
        failures = []
        let full = policy.needsFullScan(now: now, manual: manual)
        let cutoff = policy.cutoff(now: now, manual: manual)
        var candidates = failedRecords
        var firstError: Error?
        var pageNumber = 1
        var seenPages = Set<String>()
        var budget = PaginationBudget(limitError: .incompleteSync)
        while true {
            try Task.checkCancellation()
            do { try budget.beginPage() }
            catch {
                failures.append(RecordingImportFailure(recordingID: "remaining recordings", error: error))
                firstError = error
                break
            }
            do {
                let page = try await source.recordings(.init(page: pageNumber, pageSize: 100))
                try Task.checkCancellation()
                budget.decodedPage()
                let signature = page.paginationKey ?? page.data.map(\.id).joined(separator: "\u{0}")
                if page.rawCount > 0, !seenPages.insert(signature).inserted {
                    failures.append(RecordingImportFailure(recordingID: "list page \(pageNumber)", error: PlaudError.invalidResponse))
                    firstError = firstError ?? PlaudError.invalidResponse
                    break
                }
                for record in page.data where !record.id.hasPrefix(RecordingNote.prefix) && record.start >= policy.firstLaunch { candidates[record.id] = record }
                if page.errors.contains(.rateLimited) { throw PlaudError.rateLimited }
                let pageErrors = page.errors.isEmpty && page.invalidRecordCount > 0 ? [.invalidResponse] : page.errors
                for error in pageErrors {
                    failures.append(RecordingImportFailure(recordingID: "list page \(pageNumber)", error: error))
                    firstError = firstError ?? error
                }
                if page.rawCount < 100 || page.data.contains(where: { $0.start < cutoff }) { break }
            } catch {
                try Self.propagateCancellation(error)
                if error as? PlaudError == .rateLimited { throw error }
                failures.append(RecordingImportFailure(recordingID: "list page \(pageNumber)", error: error))
                firstError = firstError ?? error
                if error as? PlaudError == .invalidResponse {
                    do { try budget.unparseablePage() }
                    catch {
                        failures.append(RecordingImportFailure(recordingID: "remaining recordings", error: error))
                        firstError = error
                        break
                    }
                    pageNumber += 1
                    continue
                }
                break // Import known records, but do not advance successful-sync timestamps.
            }
            pageNumber += 1
        }
        let existing = try database.noteSummaries().filter { !$0.plaudID.hasPrefix(RecordingNote.prefix) }
        let known = Dictionary(existing.map { ($0.plaudID, $0) }, uniquingKeysWith: { first, _ in first })
        // Processing notes retry even when outside the current list window; notes Plaud
        // had no transcript for are checked again once a day, on the full scan.
        for note in existing where note.transcriptStatus == .processing || (full && note.transcriptStatus == TranscriptStatus.none) ||
            (full && note.date >= now.addingTimeInterval(-7 * 86_400)) {
            if candidates[note.plaudID] == nil {
                do { candidates[note.plaudID] = try PlaudRecording(id: note.plaudID, name: note.plaudTitle, start: note.date, duration: Double(note.durationSeconds)) }
                catch {
                    failures.append(RecordingImportFailure(recordingID: note.plaudID, error: error)); firstError = firstError ?? error
                }
            }
        }
        for record in candidates.values.sorted(by: { $0.start > $1.start }) {
            try Task.checkCancellation()
            let old = known[record.id]
            let stale: Bool = switch old?.transcriptStatus {
            case nil, .some(.processing): true
            case .some(.none): full
            case .some(.ready), .some(.recording), .some(.failed): false
            }
            let refresh = failedRecords[record.id] != nil || stale || (full && record.start >= now.addingTimeInterval(-7 * 86_400))
            guard refresh else { continue }
            if let error = try await importIsolated(record, now: now, didSave: didSave) { firstError = firstError ?? error }
        }
        try Task.checkCancellation()
        if let firstError { throw firstError }
        return SyncResult(completedAt: now, fullScan: full)
    }

    /// Inclusive local dates. The adapter returns the entire padded date-filtered range.
    public func importPeriod(from: Date, through: Date, timeZone: TimeZone, now: Date = Date(),
                             progress: @Sendable (ImportProgress) async -> Void = { _ in },
                             didSave: @Sendable () async -> Void = {}) async throws {
        guard !busy else { throw PlaudError.invalidRequest }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        let lower = calendar.startOfDay(for: from)
        let upperDay = calendar.startOfDay(for: through)
        guard lower <= upperDay,
              let upper = calendar.date(byAdding: .day, value: 1, to: upperDay),
              let paddedLower = calendar.date(byAdding: .day, value: -1, to: lower),
              let paddedUpper = calendar.date(byAdding: .day, value: 1, to: upperDay) else { throw PlaudError.invalidRequest }
        busy = true; defer { busy = false }
        failures = []
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar; formatter.timeZone = timeZone; formatter.dateFormat = "yyyy-MM-dd"
        try Task.checkCancellation()
        let page = try await source.recordings(.init(dateFrom: formatter.string(from: paddedLower), dateTo: formatter.string(from: paddedUpper)))
        try Task.checkCancellation()
        var ids = Set<String>()
        let records = page.data.filter { !$0.id.hasPrefix(RecordingNote.prefix) && $0.start >= lower && $0.start < upper && ids.insert($0.id).inserted }.sorted { $0.start < $1.start }
        if page.errors.contains(.rateLimited) { throw PlaudError.rateLimited }
        let pageErrors = page.errors.isEmpty && page.invalidRecordCount > 0 ? [.invalidResponse] : page.errors
        // A capped range is incomplete even if earlier bad pages also failed.
        var firstError: Error? = pageErrors.first { $0 == .incompleteRange } ?? pageErrors.first
        for error in pageErrors { failures.append(RecordingImportFailure(recordingID: "period list", error: error)) }
        await progress(ImportProgress(completed: 0, total: records.count))
        for (index, record) in records.enumerated() {
            try Task.checkCancellation()
            if let error = try await importIsolated(record, now: now, didSave: didSave) { firstError = firstError ?? error }
            try Task.checkCancellation()
            await progress(ImportProgress(completed: index + 1, total: records.count))
        }
        try Task.checkCancellation()
        if let firstError { throw firstError }
    }

    private static func propagateCancellation(_ error: Error) throws {
        if error is CancellationError || error as? PlaudError == .cancelled { throw error }
        try Task.checkCancellation()
    }

    /// Imports one recording. A failure scoped to this recording is recorded and kept for
    /// a retry, and the caller moves on; any other failure is returned for the caller to
    /// report at the end. Cancellation and rate limiting throw: they stop the caller at once.
    private func importIsolated(_ record: PlaudRecording, now: Date, didSave: @Sendable () async -> Void) async throws -> Error? {
        do {
            try await importRecording(record, now: now, didSave: didSave)
            failedRecords.removeValue(forKey: record.id)
            unreadableRecords.removeValue(forKey: record.id)
            unreadableReasons.removeValue(forKey: record.id)
            return nil
        }
        catch {
            try Self.propagateCancellation(error)
            let plaud = error as? PlaudError
            if plaud == .rateLimited { throw error }
            failedRecords[record.id] = record
            failures.append(RecordingImportFailure(recordingID: record.id, error: error))
            guard let plaud, plaud.isRecordingScoped else { return error }
            unreadableRecords[record.id] = record
            unreadableReasons[record.id] = plaud
            return nil
        }
    }

    private func importRecording(_ record: PlaudRecording, now: Date, didSave: @Sendable () async -> Void) async throws {
        guard try !database.isDeleted(record.id) else { return }
        let isNewRecording = try !database.containsNote(for: record.id)
        if isNewRecording {
            // Publish metadata before any slow transcript request.
            try Task.checkCancellation()
            _ = try database.save(recording: record, transcript: nil)
            await matchRecording(record)
            await didSave()
        }
        try Task.checkCancellation()
        let text: String, gone: Bool
        do { text = try await readTranscript(record.id); gone = false }
        catch PlaudError.recordingNotFound { text = ""; gone = true } // Keep the note and any saved text.
        try Task.checkCancellation()
        // Empty long after the recording ended: Plaud never transcribed it. Saved as
        // `none`, so it stops reading as processing; full scans still look again.
        let aged = now >= record.start.addingTimeInterval(record.duration + Self.transcriptionGrace)
        let empty: EmptyTranscript = gone ? .gone : aged ? .notTranscribed : .pending
        _ = try database.save(recording: record, transcript: text.isEmpty ? nil : text, empty: empty)
        if !isNewRecording { await matchRecording(record) }
        await didSave()
    }

    private func readTranscript(_ id: String) async throws -> String {
        let source = source, timeout = recordingTimeout
        let segments = try await withThrowingTaskGroup(of: [PlaudSegment].self) { group in
            group.addTask { try await PlaudTranscriptReader.read(source: source, recordingID: id) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw PlaudError.timeout
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw PlaudError.timeout }
            return first
        }
        return try segments.filter { !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { try TranscriptFormat.line(speaker: $0.speaker, seconds: $0.start, text: $0.content) }.joined(separator: "\n")
    }
}

public enum TranscriptFormat {
    static func line(speaker: String, seconds: Double, text: String) throws -> String {
        "**\(escapeSpeaker(speaker))** · \(try timecode(seconds))\n\(text)\n"
    }

    public static func timecode(_ seconds: Double) throws -> String {
        guard seconds.isFinite, seconds >= 0, let whole = Int(exactly: seconds.rounded(.towardZero)) else { throw PlaudError.invalidResponse }
        let minutes = String(whole / 60), seconds = String(whole % 60)
        return (minutes.count < 2 ? "0" + minutes : minutes) + ":" + (seconds.count < 2 ? "0" + seconds : seconds)
    }
    static func escapeSpeaker(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "*", with: "\\*")
            .replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
    }
}

/// The importer and diagnostic probe read the same complete transcript.
/// Plaud's counters are hints: repeated segments are dropped by uid, an off total
/// is accepted when the cursor ends normally, and a bad start takes the previous
/// segment's start. Only an endless cursor loop, a page budget overrun, or a
/// transcript with no text at all is a failure.
enum PlaudTranscriptReader {
    /// Largest start the importer formats, about 285 years; anything larger is noise.
    static let maximumStartMilliseconds = Double(Int32.max) * 1_000

    static func read(source: any PlaudSource, recordingID id: String) async throws -> [PlaudSegment] {
        var cursor: String?
        var visited = Set<String>()
        var seenSegments = Set<String>()
        var segments: [PlaudSegment] = []
        var reportedTotal = 0
        var budget = PaginationBudget(limitError: .incompleteTranscript)
        while true {
            try Task.checkCancellation()
            try budget.beginPage()
            let page = try await source.transcript(recordingID: id, cursor: cursor, limit: 500)
            reportedTotal = max(reportedTotal, page.total)
            for segment in page.segments {
                if let uid = segment.segmentUID, !seenSegments.insert(uid).inserted { continue }
                let previous = segments.last?.startMilliseconds ?? 0
                let start = segment.startMilliseconds
                let valid = start.isFinite && start >= 0 && start <= maximumStartMilliseconds
                segments.append(valid ? segment : segment.withStart(start.isFinite && start < 0 ? 0 : previous))
            }
            guard let next = page.nextCursor else { break }
            // A cursor seen before can only lead back to the same pages.
            guard visited.insert(next).inserted else { throw PlaudError.unreadableTranscript }
            cursor = next
        }
        // total 0 with no segments is a transcript Plaud is still writing.
        let hasText = segments.contains { !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !hasText && (reportedTotal > 0 || !segments.isEmpty) { throw PlaudError.unreadableTranscript }
        return segments
    }
}
