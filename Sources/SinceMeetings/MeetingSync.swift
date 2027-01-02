import CryptoKit
import Foundation
import GRDB
import SinceCore

/// Typed SQLite column value for sync JSON serialization (U5).
/// Unknown future columns are skipped by readers; missing columns fall back to schema defaults.
public enum SyncValue: Equatable, Hashable, Sendable, Codable {
    case null
    case int(Int64)
    case double(Double)
    case string(String)
    case blob(Data)

    private enum BlobKey: String, CodingKey { case blob = "$blob" }

    public init(_ dbValue: DatabaseValue) {
        switch dbValue.storage {
        case .null: self = .null
        case .int64(let value): self = .int(value)
        case .double(let value): self = .double(value)
        case .string(let value): self = .string(value)
        case .blob(let data): self = .blob(data)
        }
    }

    public var databaseValue: DatabaseValue {
        switch self {
        case .null: return .null
        case .int(let value): return value.databaseValue
        case .double(let value): return value.databaseValue
        case .string(let value): return value.databaseValue
        case .blob(let data): return data.databaseValue
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var int64Value: Int64? {
        switch self {
        case .int(let value): return value
        case .double(let value): return Int64(exactly: value)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    public var blobValue: Data? {
        if case .blob(let data) = self { return data }
        return nil
    }

    public init(from decoder: Decoder) throws {
        if let container = try? decoder.container(keyedBy: BlobKey.self),
           container.allKeys == [.blob] {
            let encoded = try container.decode(String.self, forKey: .blob)
            guard let data = Data(base64Encoded: encoded) else {
                throw DecodingError.dataCorruptedError(forKey: .blob, in: container, debugDescription: "Invalid base64 blob")
            }
            self = .blob(data)
            return
        }
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else {
            throw DecodingError.typeMismatch(SyncValue.self, .init(codingPath: decoder.codingPath, debugDescription: "Unsupported sync JSON value"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .null:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        case .int(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .double(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .string(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .blob(let data):
            var container = encoder.container(keyedBy: BlobKey.self)
            try container.encode(data.base64EncodedString(), forKey: .blob)
        }
    }

    /// Treats integral doubles and equal integers as equivalent so SQLite REAL/INTEGER round-trips match cleanly.
    func isEquivalent(to other: SyncValue) -> Bool {
        if self == other { return true }
        switch (self, other) {
        case (.int(let lhs), .double(let rhs)):
            return Double(lhs) == rhs && Int64(exactly: rhs) == lhs
        case (.double(let lhs), .int(let rhs)):
            return lhs == Double(rhs) && Int64(exactly: lhs) == rhs
        default:
            return false
        }
    }
}

public typealias SyncRow = [String: SyncValue]

/// Identifies a part file that failed read-only verification and must be exported as an unreadable gap (U9).
public struct SyncUnreadablePart: Equatable, Hashable, Sendable {
    public let channel: Channel
    public let number: Int

    public init(channel: Channel, number: Int) {
        self.channel = channel
        self.number = number
    }
}

/// Complete recording-side payload for one published run of a meeting (U5).
public struct SyncRecordingSnapshot: Equatable, Sendable, Codable {
    public var tables: [String: [SyncRow]]

    public init(tables: [String: [SyncRow]]) {
        self.tables = tables
    }

    public var recordingID: UUID? {
        tables["meetings"]?.first?["id"]?.stringValue.flatMap(UUID.init(uuidString:))
    }

    /// External Since person UUIDs referenced by speaker assignments, voice names, or voice rejections.
    public var mentionedExternalPersonIDs: Set<UUID> {
        var ids = Set<UUID>()
        for table in ["people", "voiceNames", "voiceRejections"] {
            for row in tables[table] ?? [] {
                if let raw = row["externalID"]?.stringValue, let id = UUID(uuidString: raw) {
                    ids.insert(id)
                }
            }
        }
        return ids
    }
}

public struct SyncRecordingFingerprints: Equatable, Sendable {
    public let contentSHA256: String
    public let assignmentsSHA256: String
    /// Canonical SHA-256 of `(people, assignments, voiceRejections)` projected onto schema v24
    /// (excluding `editedAt` and `writer` edit-stamp columns added in v25).
    public let legacyAssignmentsSHA256: String?
    public let timelineSHA256: String?
    public let groupAssignmentDigests: [String: String]?
    public let lineEditDigests: [String]?
    public let sourceLineEditDigests: [String]?
    public let voiceRejectionDigests: [String]?

    public init(contentSHA256: String,
                assignmentsSHA256: String,
                legacyAssignmentsSHA256: String? = nil,
                timelineSHA256: String? = nil,
                groupAssignmentDigests: [String: String]? = nil,
                lineEditDigests: [String]? = nil,
                sourceLineEditDigests: [String]? = nil,
                voiceRejectionDigests: [String]? = nil) {
        self.contentSHA256 = contentSHA256
        self.assignmentsSHA256 = assignmentsSHA256
        self.legacyAssignmentsSHA256 = legacyAssignmentsSHA256
        self.timelineSHA256 = timelineSHA256
        self.groupAssignmentDigests = groupAssignmentDigests
        self.lineEditDigests = lineEditDigests
        self.sourceLineEditDigests = sourceLineEditDigests
        self.voiceRejectionDigests = voiceRejectionDigests
    }
}

/// Conflict resolution policy for speaker edits on the same run during sync import.
public enum SyncSpeakerMergePolicy: Equatable, Sendable {
    /// K1 one-way mode: receiving Mac keeps local edits on same-voice conflict.
    case preserveLocal
    /// K2 multi-Mac mode (U9, U5, R2): 3-way merge by voice / `(voice, externalID)` with deterministic LWW.
    case lastWriteWins
}

/// Describes how a recording's timeline (`parts`/`tracks`/`words`/`recordingRanges`/`meetingTimeline`)
/// resolved during sync import (U9, AC1-AC4).
public enum SyncRecordingTimelineOutcome: Equatable, Sendable {
    /// Local and incoming share the same timeline, or this was a first import.
    case unchanged
    /// Local had a newer timeline edit; local timeline was kept and peer speaker edits were merged onto it.
    case keptLocal
    /// Incoming had a newer timeline edit; local timeline was replaced and local speaker edits were merged onto it.
    /// `winningHistory` carries the winning meeting's applied timeline operation IDs so losing local splits can retire.
    case replacedByIncoming(winningHistory: Set<String>)
}

public enum SyncRecordingImportResult: Equatable, Sendable {
    case applied(SyncRecordingFingerprints, hadLocalSpeakerEdits: Bool = false, needsUpload: Bool = false)
    case unchanged(SyncRecordingFingerprints, hasLocalSpeakerEdits: Bool = false, needsUpload: Bool = false)
    case locallyDeleted
    case recordingInProgress
}

public struct SyncRecordingImportOutcome: Equatable, Sendable {
    public let result: SyncRecordingImportResult
    public let timelineOutcome: SyncRecordingTimelineOutcome

    public init(result: SyncRecordingImportResult, timelineOutcome: SyncRecordingTimelineOutcome = .unchanged) {
        self.result = result
        self.timelineOutcome = timelineOutcome
    }
}

extension MeetingStore {
    /// Checks every registered part file's SHA-256 and sample count (falling back to an intact
    /// local `packedAudio` copy, or a `.remote` packed track that has not been downloaded yet)
    /// without calling `readPart` and without mutating `recordings.sqlite` (U9, U11).
    public func unreadableParts(for meeting: UUID) async throws -> Set<SyncUnreadablePart> {
        try await Self.io {
            let recording = try disk.snapshot(meeting)
            var unreadable = Set<SyncUnreadablePart>()
            for track in recording.tracks {
                let packed = try? disk.packedAudio(meeting, track.channel)
                var verifiedLocalPacked: Bool?
                func hasIntactLocalPacked() -> Bool {
                    if let verifiedLocalPacked { return verifiedLocalPacked }
                    let ok: Bool
                    if let packed,
                       packed.state != .remote,
                       (try? PackedAudioCodec.verifyIntegrity(
                           file: packed.file,
                           expectedSHA256: packed.sha256,
                           expectedFrames: packed.frames
                       )) != nil {
                        ok = true
                    } else {
                        ok = false
                    }
                    verifiedLocalPacked = ok
                    return ok
                }

                for part in track.parts {
                    if let inspected = try? PartFile.inspect(part.file, channel: track.channel),
                       inspected.sha256 == part.sha256,
                       inspected.sampleCount == part.sampleCount {
                        continue
                    }
                    if let packed,
                       !packed.unreadableParts.contains(part.number),
                       let partStart = try? PCMClock.frame(part.startUS),
                       partStart + Int64(part.sampleCount) <= packed.frames {
                        if packed.state == .remote || hasIntactLocalPacked() {
                            continue
                        }
                    }
                    unreadable.insert(SyncUnreadablePart(channel: track.channel, number: part.number))
                }
            }
            return unreadable
        }
    }

    /// True if at least one non-empty track has at least one registered WAV part file present on disk
    /// with its expected byte size (`lstat` metadata only, zero WAV content reads).
    public func hasLocalPartFiles(_ meeting: UUID) async throws -> Bool {
        try await Self.io {
            guard let recording = try? disk.snapshot(meeting) else { return false }
            return recording.tracks.contains { track in
                !track.parts.isEmpty && track.parts.contains { Self.partFileMatchesSizeOnDisk($0) }
            }
        }
    }

    /// True if `channel` has parts and at least one registered WAV part file exists on disk
    /// with its expected byte size (`lstat` metadata only, zero WAV content reads).
    public func hasLocalPartFiles(_ meeting: UUID, channel: Channel) async throws -> Bool {
        try await Self.io {
            guard let recording = try? disk.snapshot(meeting),
                  let track = recording.tracks.first(where: { $0.channel == channel }),
                  !track.parts.isEmpty else {
                return false
            }
            return track.parts.contains { Self.partFileMatchesSizeOnDisk($0) }
        }
    }

    /// True if `channel` has parts and EVERY registered WAV part file exists on disk
    /// with its expected byte size (`lstat` metadata only, zero WAV content reads).
    public func hasAllLocalPartFiles(_ meeting: UUID, channel: Channel) async throws -> Bool {
        try await Self.io {
            guard let recording = try? disk.snapshot(meeting),
                  let track = recording.tracks.first(where: { $0.channel == channel }),
                  !track.parts.isEmpty else {
                return false
            }
            return track.parts.allSatisfy { Self.partFileMatchesSizeOnDisk($0) }
        }
    }

    /// Snapshot of a closed recording's non-empty audio tracks and packed-audio rows,
    /// fetched in a single SQLite read transaction with zero WAV disk reads.
    public struct AudioSyncSnapshot: Sendable {
        public struct Track: Sendable {
            public let expectedFrames: Int64
            public let packed: PackedAudio?

            public init(expectedFrames: Int64, packed: PackedAudio?) {
                self.expectedFrames = expectedFrames
                self.packed = packed
            }
        }

        public let tracks: [Channel: Track]

        public init(tracks: [Channel: Track]) {
            self.tracks = tracks
        }
    }

    /// Combined SQLite-only launch/reconciliation snapshot for one recording:
    /// `partsSignature`, `recordingStateSignature`, and closed-track `AudioSyncSnapshot`
    /// computed in one read transaction with zero WAV disk reads.
    public struct RecordingReadySnapshot: Sendable {
        public let partsSignature: String?
        public let recordingStateSignature: String?
        public let audio: AudioSyncSnapshot?

        public init(
            partsSignature: String?,
            recordingStateSignature: String?,
            audio: AudioSyncSnapshot?
        ) {
            self.partsSignature = partsSignature
            self.recordingStateSignature = recordingStateSignature
            self.audio = audio
        }
    }

    /// Batched `lstat`-only check returning channels that have at least one local WAV part file
    /// matching its expected byte size on disk (zero WAV content reads).
    public func localPartChannels(for ids: [UUID]) async throws -> [UUID: Set<Channel>] {
        guard !ids.isEmpty else { return [:] }
        return try await Self.io {
            try disk.db.read { db in
                var result: [UUID: Set<Channel>] = [:]
                let chunkSize = 500
                var start = 0
                while start < ids.count {
                    let end = min(start + chunkSize, ids.count)
                    let batch = Array(ids[start..<end])
                    start = end
                    let keys = batch.map(\.uuidString)
                    let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ",")

                    var journalMeetings = Set<UUID>()
                    if try db.tableExists("splitJournal") {
                        let journalRows = try String.fetchAll(db, sql: """
                            SELECT DISTINCT source FROM splitJournal
                            WHERE source IN (\(placeholders)) AND state != 'prepared'
                            """, arguments: StatementArguments(keys))
                        for raw in journalRows {
                            if let id = UUID(uuidString: raw) { journalMeetings.insert(id) }
                        }
                    }

                    for id in journalMeetings {
                        if let recording = try? disk.snapshot(id, in: db) {
                            var channels = Set<Channel>()
                            for track in recording.tracks where !track.parts.isEmpty {
                                if track.parts.contains(where: { Self.partFileMatchesSizeOnDisk($0) }) {
                                    channels.insert(track.channel)
                                }
                            }
                            if !channels.isEmpty { result[id] = channels }
                        }
                    }

                    let directKeys = keys.filter { raw in
                        guard let id = UUID(uuidString: raw) else { return false }
                        return !journalMeetings.contains(id)
                    }
                    guard !directKeys.isEmpty else { continue }
                    let directPlaceholders = Array(repeating: "?", count: directKeys.count).joined(separator: ",")
                    let rows = try Row.fetchAll(db, sql: """
                        SELECT meeting, channel, number, startUS, samples
                        FROM parts
                        WHERE meeting IN (\(directPlaceholders))
                        """, arguments: StatementArguments(directKeys))
                    for row in rows {
                        guard let rawID: String = row["meeting"],
                              let uuid = UUID(uuidString: rawID),
                              let rawCh: String = row["channel"],
                              let ch = Channel(rawValue: rawCh) else { continue }
                        if result[uuid]?.contains(ch) == true { continue }
                        let number: Int = row["number"]
                        let startUS: Int64 = row["startUS"]
                        let sampleCount: Int = row["samples"]
                        let file = disk.folder(uuid, ch).appending(path: PartFile.name(ch, number, startUS))
                        if Self.partFileMatchesSizeOnDisk(path: file.path, sampleCount: sampleCount) {
                            result[uuid, default: []].insert(ch)
                        }
                    }
                }
                return result
            }
        }
    }

    /// Batched SQLite-only read of `packedAudio` rows for `ids` (zero WAV disk reads).
    public func packedAudioMap(for ids: [UUID]) async throws -> [UUID: [Channel: PackedAudio]] {
        guard !ids.isEmpty else { return [:] }
        return try await Self.io {
            try disk.db.read { db in
                guard try db.tableExists("packedAudio") else { return [:] }
                var result: [UUID: [Channel: PackedAudio]] = [:]
                let hasJournalTable = try db.tableExists("splitJournal")
                let chunkSize = 500
                var start = 0
                while start < ids.count {
                    let end = min(start + chunkSize, ids.count)
                    let batch = Array(ids[start..<end])
                    start = end
                    let keys = batch.map(\.uuidString)
                    let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ",")

                    var stagedOpByMeeting: [UUID: String] = [:]
                    if hasJournalTable {
                        let jRows = try Row.fetchAll(db, sql: """
                            SELECT source, id FROM splitJournal
                            WHERE source IN (\(placeholders)) AND kind != 'expire' AND state != 'prepared'
                            """, arguments: StatementArguments(keys))
                        for row in jRows {
                            if let raw: String = row["source"],
                               let uuid = UUID(uuidString: raw),
                               stagedOpByMeeting[uuid] == nil,
                               let opID: String = row["id"] {
                                stagedOpByMeeting[uuid] = opID
                            }
                        }
                    }

                    let rows = try Row.fetchAll(db, sql: """
                        SELECT meeting, channel, sha256, frames, verifiedAt, state, keepOriginal, unreadableParts
                        FROM packedAudio
                        WHERE meeting IN (\(placeholders))
                        """, arguments: StatementArguments(keys))
                    for row in rows {
                        guard let rawID: String = row["meeting"],
                              let uuid = UUID(uuidString: rawID),
                              let rawCh: String = row["channel"],
                              let ch = Channel(rawValue: rawCh),
                              let rawState: String = row["state"],
                              let state = PackedAudioState(rawValue: rawState) else { continue }
                        let unreadable: Set<Int>
                        if let raw: String = row["unreadableParts"], !raw.isEmpty,
                           let decoded = try? JSONDecoder().decode([Int].self, from: Data(raw.utf8)) {
                            unreadable = Set(decoded)
                        } else {
                            unreadable = []
                        }
                        var file = MeetingDatabase.packedFile(root: disk.root, meeting: uuid, channel: ch)
                        if let opID = stagedOpByMeeting[uuid] {
                            let staged = disk.root.appending(path: "Meetings").appending(path: rawID)
                                .appending(path: "stage-" + opID).appending(path: "\(ch.rawValue).m4a")
                            if FileManager.default.fileExists(atPath: staged.path) {
                                file = staged
                            }
                        }
                        let keepOriginal: Int = row["keepOriginal"] ?? 0
                        result[uuid, default: [:]][ch] = PackedAudio(
                            meeting: uuid,
                            channel: ch,
                            file: file,
                            sha256: row["sha256"],
                            frames: row["frames"],
                            verifiedAt: row["verifiedAt"],
                            state: state,
                            keepOriginal: keepOriginal != 0,
                            unreadableParts: unreadable
                        )
                    }
                }
                return result
            }
        }
    }

    /// Reads closed-track frame counts and `packedAudio` metadata in one SQLite read transaction.
    public func audioSyncSnapshot(for id: UUID) async throws -> AudioSyncSnapshot? {
        try await Self.io {
            try disk.db.read { db in
                try Self.readAudioSyncSnapshot(for: id, disk: disk, in: db)
            }
        }
    }

    /// Computes `partsSignature`, `recordingStateSignature`, and optionally `AudioSyncSnapshot`
    /// for `id` in a single SQLite read transaction (zero WAV disk reads).
    public func recordingReadySnapshot(
        for id: UUID,
        includeAudioSnapshot: Bool = true
    ) async throws -> RecordingReadySnapshot {
        try await Self.io {
            try disk.db.read { db in
                let key = id.uuidString
                let partRows = try Row.fetchAll(db, sql: """
                    SELECT channel, number, startUS, samples, sha256 FROM parts
                    WHERE meeting=? ORDER BY channel ASC, number ASC
                    """, arguments: [key])
                let partsSig = Self.computePartsSignature(from: partRows)
                let recSig = try Self.computeRecordingStateSignature(for: key, partRows: partRows, in: db)
                let audio = includeAudioSnapshot ? (try? Self.readAudioSyncSnapshot(for: id, disk: disk, in: db)) : nil
                return RecordingReadySnapshot(
                    partsSignature: partsSig,
                    recordingStateSignature: recSig,
                    audio: audio
                )
            }
        }
    }

    private static func readAudioSyncSnapshot(
        for id: UUID,
        disk: MeetingDatabase,
        in db: Database
    ) throws -> AudioSyncSnapshot? {
        let recording: StoredRecording
        do {
            recording = try disk.snapshot(id, in: db)
        } catch {
            return nil
        }
        guard recording.outcome != .recording else { return nil }
        var tracks: [Channel: AudioSyncSnapshot.Track] = [:]
        for ch in [Channel.mic, .remote] {
            guard let track = recording.tracks.first(where: { $0.channel == ch }),
                  let position = recording.positions.first(where: { $0.channel == ch }),
                  !track.parts.isEmpty else {
                continue
            }
            let expectedFrames = (try? PackedAudioCodec.trackFrameCount(track, position: position)) ?? 0
            let packed = try? MeetingDatabase.packedAudio(db, meeting: id, channel: ch, root: disk.root)
            tracks[ch] = AudioSyncSnapshot.Track(expectedFrames: expectedFrames, packed: packed)
        }
        return AudioSyncSnapshot(tracks: tracks)
    }

    private static func computePartsSignature(from rows: [Row]) -> String? {
        guard !rows.isEmpty else { return nil }
        let lines = rows.map { row -> String in
            let ch: String = row["channel"]
            let num: Int = row["number"]
            let startUS: Int64 = row["startUS"]
            let samples: Int = row["samples"]
            let sha: String = row["sha256"]
            return "\(ch)|\(num)|\(startUS)|\(samples)|\(sha)"
        }
        let payload = lines.joined(separator: "\n")
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func computeRecordingStateSignature(
        for key: String,
        partRows: [Row],
        in db: Database
    ) throws -> String? {
        guard let outcome = try String.fetchOne(db, sql: "SELECT outcome FROM meetings WHERE id=?", arguments: [key]),
              outcome != "recording" else {
            return nil
        }
        guard let runRow = try Row.fetchOne(db, sql: """
            SELECT id, publication FROM visibleRuns WHERE meeting=? AND status='complete'
            """, arguments: [key]) else {
            return nil
        }
        let runID: String = runRow["id"]
        let publication: Int64 = runRow["publication"] ?? 1
        var hasher = SHA256()
        func feed(_ line: String) {
            hasher.update(data: Data(line.utf8))
            hasher.update(data: Data([0x0A]))
        }
        feed("m|\(outcome)|\(runID)|\(publication)")
        for row in partRows {
            feed("p|\(row["channel"] as String)|\(row["number"] as Int)|\(row["startUS"] as Int64)|\(row["samples"] as Int)|\(row["sha256"] as String)")
        }
        for row in try Row.fetchAll(db, sql: """
            SELECT id, name, externalID, linkedAtAssignment FROM people
            WHERE meeting=? ORDER BY id ASC
            """, arguments: [key]) {
            let ext: String = row["externalID"] ?? ""
            let linked: String = (row["linkedAtAssignment"] as Int64?).map(String.init) ?? ""
            feed("pe|\(row["id"] as String)|\(row["name"] as String)|\(ext)|\(linked)")
        }
        for row in try Row.fetchAll(db, sql: """
            SELECT id, voice, turn, lastWord, person, transferred, selectedWords, editedAt, writer FROM assignments
            WHERE run=? ORDER BY id ASC
            """, arguments: [runID]) {
            let voice: String = (row["voice"] as Int64?).map(String.init) ?? ""
            let turn: String = row["turn"] ?? ""
            let lastWord: String = (row["lastWord"] as Int64?).map(String.init) ?? ""
            let selected: String = (row["selectedWords"] as Data?).map { $0.base64EncodedString() } ?? ""
            let editedAt: String = (row["editedAt"] as Int64?).map(String.init) ?? ""
            let writer: String = row["writer"] ?? ""
            feed("a|\(row["id"] as Int64)|\(voice)|\(turn)|\(lastWord)|\(row["person"] as String)|\(row["transferred"] as Int)|\(selected)|\(editedAt)|\(writer)")
        }
        for row in try Row.fetchAll(db, sql: """
            SELECT voice, externalID FROM voiceNames
            WHERE run=? ORDER BY voice ASC
            """, arguments: [runID]) {
            feed("vn|\(row["voice"] as Int64)|\(row["externalID"] as String)")
        }
        for row in try Row.fetchAll(db, sql: """
            SELECT id, voice, externalID, transferred, editedAt, writer FROM voiceRejections
            WHERE run=? ORDER BY id ASC
            """, arguments: [runID]) {
            let editedAt: String = (row["editedAt"] as Int64?).map(String.init) ?? ""
            let writer: String = row["writer"] ?? ""
            feed("vr|\(row["id"] as Int64)|\(row["voice"] as Int64)|\(row["externalID"] as String)|\(row["transferred"] as Int)|\(editedAt)|\(writer)")
        }
        if try db.tableExists("voiceFingerprints") {
            for row in try Row.fetchAll(db, sql: """
                SELECT voice, modelVersion, inputHash, mixed, vector FROM voiceFingerprints
                WHERE run=? ORDER BY voice ASC
                """, arguments: [runID]) {
                let vecHash = SHA256.hash(data: row["vector"] as Data).map { String(format: "%02x", $0) }.joined()
                feed("vf|\(row["voice"] as Int64)|\(row["modelVersion"] as String)|\(row["inputHash"] as String)|\(row["mixed"] as Int)|\(vecHash)")
            }
        }
        if try db.tableExists("meetingTimeline"),
           let row = try Row.fetchOne(db, sql: """
               SELECT editedAt, writer, editID, history FROM meetingTimeline WHERE meeting=?
               """, arguments: [key]) {
            let editedAt: String = (row["editedAt"] as Int64?).map(String.init) ?? ""
            let writer: String = row["writer"] ?? ""
            let editID: String = row["editID"] ?? ""
            let history: String = row["history"] ?? "[]"
            feed("tl|\(editedAt)|\(writer)|\(editID)|\(history)")
        }
        for row in try Row.fetchAll(db, sql: """
            SELECT j.part, j.offsetUS FROM recordingJoins j JOIN runs r ON r.id=j.run
            WHERE r.meeting=? AND r.publication <= ?
            ORDER BY j.offsetUS ASC, j.part ASC
            """, arguments: [key, publication]) {
            feed("j|\(row["offsetUS"] as Int64)|\(row["part"] as String)")
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func partFileMatchesSizeOnDisk(_ part: AudioPart) -> Bool {
        partFileMatchesSizeOnDisk(path: part.file.path, sampleCount: part.sampleCount)
    }

    static func partFileMatchesSizeOnDisk(path: String, sampleCount: Int) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        return Int64(info.st_size) == Int64(44 + 2 * sampleCount)
    }

    /// Fast SQLite-only digest of `parts` rows per meeting (zero WAV disk reads) for detecting
    /// audio edits (trim, split, restore, continuation join) across hundreds of archived meetings (U6).
    public func partsSignatures(for ids: [UUID]) async throws -> [UUID: String] {
        guard !ids.isEmpty else { return [:] }
        return try await Self.io {
            try disk.db.read { db in
                var grouped: [UUID: [String]] = [:]
                let chunkSize = 500
                var start = 0
                while start < ids.count {
                    let end = min(start + chunkSize, ids.count)
                    let batch = Array(ids[start..<end])
                    start = end
                    let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                    let rows = try Row.fetchAll(db, sql: """
                        SELECT meeting, channel, number, startUS, samples, sha256
                        FROM parts
                        WHERE meeting IN (\(placeholders))
                        ORDER BY meeting ASC, channel ASC, number ASC
                        """, arguments: StatementArguments(batch.map(\.uuidString)))
                    for row in rows {
                        guard let rawID: String = row["meeting"], let uuid = UUID(uuidString: rawID) else { continue }
                        let ch: String = row["channel"]
                        let num: Int = row["number"]
                        let startUS: Int64 = row["startUS"]
                        let samples: Int = row["samples"]
                        let sha: String = row["sha256"]
                        grouped[uuid, default: []].append("\(ch)|\(num)|\(startUS)|\(samples)|\(sha)")
                    }
                }
                var result: [UUID: String] = [:]
                result.reserveCapacity(grouped.count)
                for (uuid, lines) in grouped {
                    let payload = lines.joined(separator: "\n")
                    let digest = SHA256.hash(data: Data(payload.utf8))
                    result[uuid] = digest.map { String(format: "%02x", $0) }.joined()
                }
                return result
            }
        }
    }

    public func partsSignature(for id: UUID) async throws -> String? {
        try await partsSignatures(for: [id])[id]
    }

    /// SQLite-only lookup of unreadable part numbers already recorded in `packedAudio` (zero WAV reads).
    public func knownUnreadableParts(for meeting: UUID) async throws -> Set<SyncUnreadablePart> {
        try await Self.io {
            try disk.db.read { db in
                var result = Set<SyncUnreadablePart>()
                for ch in [Channel.mic, .remote] {
                    if let packed = try MeetingDatabase.packedAudio(db, meeting: meeting, channel: ch, root: disk.root) {
                        for number in packed.unreadableParts {
                            result.insert(SyncUnreadablePart(channel: ch, number: number))
                        }
                    }
                }
                return result
            }
        }
    }

    /// Fast SQLite-only digest of a closed recording's published run, speaker assignments,
    /// people, voice names/rejections, parts, and continuation joins (zero WAV disk reads,
    /// zero `words` reads). Detects local speaker edits, reprocessing, or audio edits on
    /// launch without calling `unreadableParts` or building an export package.
    public func recordingStateSignature(for id: UUID) async throws -> String? {
        try await Self.io {
            try disk.db.read { db in
                let key = id.uuidString
                let partRows = try Row.fetchAll(db, sql: """
                    SELECT channel, number, startUS, samples, sha256 FROM parts
                    WHERE meeting=? ORDER BY channel ASC, number ASC
                    """, arguments: [key])
                return try Self.computeRecordingStateSignature(for: key, partRows: partRows, in: db)
            }
        }
    }

    /// True if this store created a local `Meetings/<id>` directory on disk (own recording on this Mac).
    /// Synced recordings imported without local capture have no meeting folder on disk.
    public func hasLocalMeetingFolder(_ meeting: UUID) async throws -> Bool {
        try await Self.io {
            FileManager.default.fileExists(atPath: disk.folder(meeting).path)
        }
    }

    public func isRecordingLocallyDeleted(_ meeting: UUID) async throws -> Bool {
        try await Self.io {
            try disk.db.read { db in
                try Int.fetchOne(db, sql: "SELECT 1 FROM deletedMeetings WHERE id=?",
                                 arguments: [meeting.uuidString]) != nil
            }
        }
    }

    /// Exports one closed, processed recording's published run, `splitTables` (without `cutPieces`),
    /// speaker `people`, continuation `recordingJoins`, and `voiceFingerprints` (U5, U10).
    /// Never modifies `recordings.sqlite`, even when `unreadableParts` overlays unreadable gaps (U5, U8, U9).
    public func exportSyncRecording(_ meeting: UUID,
                                    unreadableParts: Set<SyncUnreadablePart> = [],
                                    writer: String? = nil) async throws -> SyncRecordingSnapshot {
        try await Self.io {
            try disk.db.read { db in
                try MeetingDatabase.exportSyncRecording(meeting, unreadableParts: unreadableParts, writer: writer, in: db)
            }
        }
    }

    /// Computes canonical SHA-256 content and speaker assignment digests for a snapshot without writing.
    public func recordingFingerprints(for snapshot: SyncRecordingSnapshot) async throws -> SyncRecordingFingerprints {
        try await Self.io {
            try disk.db.read { db in
                try MeetingDatabase.fingerprints(for: snapshot, in: db)
            }
        }
    }

    /// Returns whether `snapshot` (after person-ID remapping) matches a legacy v24 `lastAccepted`
    /// `(recordingContentSHA256, recordingAssignmentsSHA256)` pair computed before `meetingTimeline`,
    /// `voiceFingerprints`, and `assignments`/`voiceRejections` edit-stamp columns were added.
    public func matchesLegacyV24RecordingFingerprints(
        _ snapshot: SyncRecordingSnapshot,
        personIDRemap: [String: String] = [:],
        contentSHA256: String?,
        assignmentsSHA256: String?
    ) async throws -> Bool {
        try await Self.io {
            try disk.db.read { db in
                try MeetingDatabase.matchesLegacyV24Fingerprints(
                    snapshot,
                    personIDRemap: personIDRemap,
                    contentSHA256: contentSHA256,
                    assignmentsSHA256: assignmentsSHA256,
                    in: db
                )
            }
        }
    }

    /// Atomically imports one published recording snapshot into `recordings.sqlite` (U5, U7, U9, U10, U13).
    /// Re-issues database-assigned IDs (`assignments.id`, `voiceRejections.id`, `people.linkedAtAssignment`),
    /// skips unknown columns, applies schema defaults for missing columns, merges speaker edits and
    /// accepts matching `voiceFingerprints` without recomputation, and writes zero rows when identical.
    public func importSyncRecording(_ snapshot: SyncRecordingSnapshot,
                                    personIDRemap: [String: String] = [:],
                                    lastAccepted: SyncRecordingFingerprints? = nil,
                                    allowResetReimport: Bool = false,
                                    preserveOwnLocal: Bool = false,
                                    preserveLocalSpeakerSuperset: Bool = false,
                                    exportedBaseline: SyncRecordingFingerprints? = nil,
                                    localWriter: String? = nil,
                                    mergePolicy: SyncSpeakerMergePolicy = .preserveLocal,
                                    acceptedModelVersion: String = VoiceMemory.modelVersion,
                                    incomingPackedAudio: [Channel: (sha256: String, frames: Int64)] = [:]) async throws -> SyncRecordingImportResult {
        try await importSyncRecordingWithOutcome(
            snapshot,
            personIDRemap: personIDRemap,
            lastAccepted: lastAccepted,
            allowResetReimport: allowResetReimport,
            preserveOwnLocal: preserveOwnLocal,
            preserveLocalSpeakerSuperset: preserveLocalSpeakerSuperset,
            exportedBaseline: exportedBaseline,
            localWriter: localWriter,
            mergePolicy: mergePolicy,
            acceptedModelVersion: acceptedModelVersion,
            incomingPackedAudio: incomingPackedAudio
        ).result
    }

    public func importSyncRecordingWithOutcome(_ snapshot: SyncRecordingSnapshot,
                                               personIDRemap: [String: String] = [:],
                                               lastAccepted: SyncRecordingFingerprints? = nil,
                                               allowResetReimport: Bool = false,
                                               preserveOwnLocal: Bool = false,
                                               preserveLocalSpeakerSuperset: Bool = false,
                                               exportedBaseline: SyncRecordingFingerprints? = nil,
                                               localWriter: String? = nil,
                                               mergePolicy: SyncSpeakerMergePolicy = .preserveLocal,
                                               acceptedModelVersion: String = VoiceMemory.modelVersion,
                                               incomingPackedAudio: [Channel: (sha256: String, frames: Int64)] = [:]) async throws -> SyncRecordingImportOutcome {
        let (outcome, cleanup): (SyncRecordingImportOutcome, MeetingDatabase.StaleAudioCleanup?) = try await Self.io {
            let imported = try disk.db.write { db in
                try MeetingDatabase.importSyncRecordingWithCleanup(
                    snapshot,
                    personIDRemap: personIDRemap,
                    lastAccepted: lastAccepted,
                    allowResetReimport: allowResetReimport,
                    preserveOwnLocal: preserveOwnLocal,
                    preserveLocalSpeakerSuperset: preserveLocalSpeakerSuperset,
                    exportedBaseline: exportedBaseline,
                    localWriter: localWriter,
                    mergePolicy: mergePolicy,
                    acceptedModelVersion: acceptedModelVersion,
                    incomingPackedAudio: incomingPackedAudio,
                    audioRoot: disk.root,
                    in: db
                )
            }
            if let cleanup = imported.cleanup {
                try? disk.removeStaleAudioFilesAfterTimelineReplacement(cleanup)
            }
            return imported
        }
        if let cleanup {
            for ch in cleanup.invalidatedChannels {
                await levels.close(cleanup.recordingID, channel: ch)
            }
        }
        return outcome
    }

    /// Merges late speaker edits (group assignments, line overrides, and voice rejections) from a retired
    /// split second part onto its surviving merged parent recording using standard LWW speaker-merge rules.
    /// Returns `true` when parent speaker state changed (writes nothing when already converged).
    public func mergeRetiredSplitChildSpeakers(
        _ childSnapshot: SyncRecordingSnapshot,
        into parentRecordingID: UUID,
        personIDRemap: [String: String] = [:],
        childLastAccepted: SyncRecordingFingerprints? = nil,
        localWriter: String? = nil
    ) async throws -> Bool {
        try await Self.io {
            try disk.db.write { db in
                try MeetingDatabase.mergeRetiredSplitChildSpeakers(
                    childSnapshot,
                    into: parentRecordingID,
                    personIDRemap: personIDRemap,
                    childLastAccepted: childLastAccepted,
                    localWriter: localWriter,
                    in: db
                )
            }
        }
    }
}

extension MeetingDatabase {
    private static let meetingKeyedSyncTables: Set<String> = [
        "meetingTimeline", "tracks", "parts", "gaps", "meetingDevices", "recordingRanges"
    ]

    private static let syncOrderBy: [String: String] = [
        "meetingTimeline": "meeting",
        "tracks": "channel",
        "parts": "channel, number",
        "gaps": "channel, startUS",
        "meetingDevices": "role, startUS, name, connection, latencyUS",
        "recordingRanges": "startUS, origin, endUS, frames",
        "words": "channel, ordinal",
        "activity": "speaker, startUS, endUS",
        "echoParts": "startUS",
        "turns": "channel, startUS, id",
        "assignments": "id",
        "clippedWords": "channel, startUS, endUS",
        "voiceGroups": "speaker",
        "voiceNames": "voice",
        "voiceRejections": "id",
        "recordingJoins": "offsetUS, part",
        "voiceFingerprints": "voice"
    ]

    struct StaleAudioCleanup: Sendable {
        let recordingID: UUID
        let invalidatedChannels: [Channel]
        let emptiedChannels: [Channel]
        let removedCutPieceIDs: [String]
    }

    func staleAudioFolder(_ meeting: UUID, _ channel: Channel) -> URL {
        folder(meeting).appending(path: ".stale-\(channel.rawValue)", directoryHint: .isDirectory)
    }

    func removeStaleAudioFilesAfterTimelineReplacement(_ cleanup: StaleAudioCleanup) throws {
        let fm = FileManager.default
        let meetingDir = folder(cleanup.recordingID)
        guard try Self.hasDirectory(meetingDir) else { return }
        var changed = false
        for pieceID in cleanup.removedCutPieceIDs {
            if let uuid = UUID(uuidString: pieceID) {
                let pieceDir = pieceFolder(cleanup.recordingID, uuid)
                if try Self.hasDirectory(pieceDir) {
                    try? fm.removeItem(at: pieceDir)
                    changed = true
                }
            }
        }
        let emptiedSet = Set(cleanup.emptiedChannels)
        // Only remove audio files immediately for channels that are now legitimately empty (0 parts).
        for ch in cleanup.emptiedChannels {
            let wavDir = folder(cleanup.recordingID, ch)
            if try Self.hasDirectory(wavDir) {
                try? fm.removeItem(at: wavDir)
                changed = true
            }
            let staleDir = staleAudioFolder(cleanup.recordingID, ch)
            if try Self.hasDirectory(staleDir) {
                try? fm.removeItem(at: staleDir)
                changed = true
            }
            let packed = packedFile(cleanup.recordingID, ch)
            if fm.fileExists(atPath: packed.path) {
                try? fm.removeItem(at: packed)
                changed = true
            }
        }
        // Non-empty invalidated channels retain their existing WAV bytes on disk in a sibling
        // `.stale-<channel>` directory until `installDownloadedPackedAudio` verifies, renames,
        // and commits the replacement m4a in SQLite. Moving out of the active `<channel>/` folder
        // ensures `hasLocalPartFiles`, `readPart`, and `packTrack` never mistake stale pre-replacement
        // WAVs for current parts without reading any WAV bytes.
        for ch in cleanup.invalidatedChannels where !emptiedSet.contains(ch) {
            let wavDir = folder(cleanup.recordingID, ch)
            let staleDir = staleAudioFolder(cleanup.recordingID, ch)
            if try Self.hasDirectory(wavDir), !(try Self.hasDirectory(staleDir)) {
                if rename(wavDir.path, staleDir.path) == 0 {
                    changed = true
                }
            }
        }
        if changed {
            try? PartFile.syncDirectory(meetingDir)
        }
    }

    private static var allExportedRecordingTables: [String] {
        ["meetings", "runs", "people"] + syncTables + ["recordingJoins", "voiceFingerprints"]
    }

    private static var nonFingerprintExportedRecordingTables: [String] {
        ["meetings", "runs", "people"] + syncTables + ["recordingJoins"]
    }

    private static var nonSpeakerExportedRecordingTables: [String] {
        (["meetings", "runs"] + syncTables + ["recordingJoins"])
            .filter { $0 != "assignments" && $0 != "voiceRejections" }
    }

    static func syncRow(_ row: Row) -> SyncRow {
        var result: SyncRow = [:]
        result.reserveCapacity(row.count)
        for (column, value) in row {
            result[column] = SyncValue(value)
        }
        return result
    }

    static func exportSyncRecording(_ meeting: UUID,
                                    unreadableParts: Set<SyncUnreadablePart>,
                                    writer: String? = nil,
                                    in db: Database) throws -> SyncRecordingSnapshot {
        let key = meeting.uuidString
        guard try !hasConflictingJournal(db, meetings: [key]) else { throw MeetingAudioError.busy }
        guard let meetingRow = try Row.fetchOne(db, sql: "SELECT * FROM meetings WHERE id=?", arguments: [key]) else {
            throw MeetingAudioError.missingMeeting
        }
        guard (meetingRow["outcome"] as String) != "recording" else {
            throw MeetingAudioError.recordingInProgress
        }
        guard let runRow = try Row.fetchOne(db, sql: """
            SELECT * FROM visibleRuns WHERE meeting=? AND status='complete'
            """, arguments: [key]) else {
            throw MeetingAudioError.unavailable
        }
        let runID: String = runRow["id"]
        let stampWriter = writer?.isEmpty == false ? writer : nil

        var exportedMeeting = syncRow(meetingRow)
        var exportedRun = syncRow(runRow)
        // `creationOrder` comes from the `visibleRuns` view (`r.rowid`); drop synthetic view columns.
        exportedRun.removeValue(forKey: "creationOrder")
        // Previous runs are not exported (U5); clear `baseRun` so no dangling reference is shipped.
        exportedRun["baseRun"] = .null
        exportedRun["status"] = .string("complete")
        exportedRun["nextStep"] = .int(Int64(ProcessingStep.allCases.count))

        var tables: [String: [SyncRow]] = [:]
        tables["runs"] = [exportedRun]
        tables["people"] = try Row.fetchAll(db, sql: "SELECT * FROM people WHERE meeting=? ORDER BY id", arguments: [key])
            .map(syncRow)

        var removedParts: [(channel: Channel, number: Int, startUS: Int64, samples: Int)] = []
        let publishedPublication: Int64 = runRow["publication"] ?? 1
        for table in syncTables + ["recordingJoins"] {
            let order = syncOrderBy[table].map { " ORDER BY \($0)" } ?? ""
            let rows: [Row]
            if table == "recordingJoins" {
                // Carry all continuation join boundaries up to the published run (even across multiple continuations),
                // re-parented to the single exported published run (U5).
                rows = try Row.fetchAll(db, sql: """
                    SELECT j.part, ? AS run, j.offsetUS
                    FROM recordingJoins j JOIN runs r ON r.id=j.run
                    WHERE r.meeting=? AND r.publication <= ?
                    ORDER BY j.offsetUS, j.part
                    """, arguments: [runID, key, publishedPublication])
            } else if meetingKeyedSyncTables.contains(table) {
                if table == "recordingRanges" {
                    rows = try Row.fetchAll(db, sql: "SELECT * FROM recordingRanges WHERE meeting=? AND piece=''\(order)", arguments: [key])
                } else {
                    rows = try Row.fetchAll(db, sql: "SELECT * FROM \(table) WHERE meeting=?\(order)", arguments: [key])
                }
            } else {
                rows = try Row.fetchAll(db, sql: "SELECT * FROM \(table) WHERE run=?\(order)", arguments: [runID])
            }
            if table == "parts", !unreadableParts.isEmpty {
                var kept: [SyncRow] = []
                for row in rows {
                    guard let ch = Channel(rawValue: row["channel"]) else { throw MeetingAudioError.unavailable }
                    let number: Int = row["number"]
                    if unreadableParts.contains(SyncUnreadablePart(channel: ch, number: number)) {
                        removedParts.append((ch, number, row["startUS"], row["samples"]))
                    } else {
                        kept.append(syncRow(row))
                    }
                }
                tables[table] = kept
            } else if table == "meetingTimeline", let stampWriter {
                tables[table] = rows.map { row in
                    var mapped = syncRow(row)
                    if mapped["editedAt"] != nil && mapped["editedAt"] != .null,
                       (mapped["writer"] == nil || mapped["writer"] == .null || mapped["writer"]?.stringValue?.isEmpty == true) {
                        mapped["writer"] = .string(stampWriter)
                    }
                    return mapped
                }
            } else if (table == "assignments" || table == "voiceRejections"), let stampWriter {
                tables[table] = rows.map { row in
                    var mapped = syncRow(row)
                    if mapped["writer"] == nil || mapped["writer"] == .null || mapped["writer"]?.stringValue?.isEmpty == true {
                        mapped["writer"] = .string(stampWriter)
                    }
                    return mapped
                }
            } else {
                tables[table] = rows.map(syncRow)
            }
        }

        // U10: carry `voiceFingerprints` for the published run of non-synthetic meetings.
        // When unreadable parts are projected into gaps during export (e.g. original WAV deleted
        // with no packedAudio), project the exported `inputHash` for already-valid stored
        // fingerprints without mutating `recordings.sqlite` (AC3, U9, U10).
        let isSynthetic = try Int.fetchOne(db, sql: "SELECT 1 FROM syntheticVoiceMeetings WHERE meeting=?",
                                           arguments: [key]) != nil
        if !isSynthetic, try db.tableExists("voiceFingerprints") {
            let rawFPRows = try Row.fetchAll(db, sql: "SELECT * FROM voiceFingerprints WHERE run=? ORDER BY voice",
                                             arguments: [runID]).map(syncRow)
            let removedRemoteNumbers = Set(removedParts.filter { $0.channel == .remote }.map(\.number))
            if !removedRemoteNumbers.isEmpty, let runUUID = UUID(uuidString: runID), !rawFPRows.isEmpty {
                let dummyRoot = URL(filePath: "/")
                let realHashes = try MeetingStore.desiredFingerprintInputHashes(
                    in: db, meeting: meeting, run: runUUID, audioRoot: dummyRoot
                )
                let projectedHashes = try MeetingStore.desiredFingerprintInputHashes(
                    in: db, meeting: meeting, run: runUUID, audioRoot: dummyRoot,
                    excludingRemoteParts: removedRemoteNumbers
                )
                tables["voiceFingerprints"] = rawFPRows.map { row in
                    var updated = row
                    if let voice = row["voice"]?.int64Value.map(Int.init),
                       row["modelVersion"]?.stringValue == VoiceMemory.modelVersion,
                       let realHash = realHashes[voice],
                       row["inputHash"]?.stringValue == realHash,
                       let projectedHash = projectedHashes[voice] {
                        updated["inputHash"] = .string(projectedHash)
                    }
                    return updated
                }
            } else {
                tables["voiceFingerprints"] = rawFPRows
            }
        } else {
            tables["voiceFingerprints"] = []
        }

        if !removedParts.isEmpty {
            var gaps = tables["gaps"] ?? []
            for part in removedParts {
                let endUS = PCMClock.time(try PCMClock.frame(part.startUS) + Int64(part.samples))
                gaps = overlayUnreadableGap(in: gaps, meeting: key, channel: part.channel,
                                            startUS: part.startUS, endUS: endUS, partNumber: part.number)
            }
            tables["gaps"] = sortGapRows(gaps)
            if exportedMeeting["outcome"] == .string("saved") {
                exportedMeeting["outcome"] = .string("partial")
            }
        }
        tables["meetings"] = [exportedMeeting]
        return SyncRecordingSnapshot(tables: tables)
    }

    private static func overlayUnreadableGap(in rows: [SyncRow], meeting: String, channel: Channel,
                                             startUS: Int64, endUS: Int64, partNumber: Int) -> [SyncRow] {
        guard startUS < endUS else { return rows }
        var result: [SyncRow] = []
        for row in rows {
            guard row["channel"]?.stringValue == channel.rawValue,
                  let lo = row["startUS"]?.int64Value,
                  let hi = row["endUS"]?.int64Value else {
                result.append(row)
                continue
            }
            if hi <= startUS || lo >= endUS {
                result.append(row)
                continue
            }
            if lo < startUS {
                var left = row
                left["startUS"] = .int(lo)
                left["endUS"] = .int(startUS)
                result.append(left)
            }
            if endUS < hi {
                var right = row
                right["startUS"] = .int(endUS)
                right["endUS"] = .int(hi)
                result.append(right)
            }
        }
        result.append([
            "meeting": .string(meeting),
            "channel": .string(channel.rawValue),
            "startUS": .int(startUS),
            "endUS": .int(endUS),
            "kind": .string(AudioGap.Kind.loss.rawValue),
            "reason": .string(AudioGap.Reason.unreadable.rawValue),
            "unreadablePart": .int(Int64(partNumber))
        ])
        return result
    }

    private static func sortGapRows(_ rows: [SyncRow]) -> [SyncRow] {
        rows.sorted { lhs, rhs in
            let lc = lhs["channel"]?.stringValue ?? "", rc = rhs["channel"]?.stringValue ?? ""
            if lc != rc { return lc < rc }
            return (lhs["startUS"]?.int64Value ?? 0) < (rhs["startUS"]?.int64Value ?? 0)
        }
    }

    static func importSyncRecording(_ snapshot: SyncRecordingSnapshot,
                                    personIDRemap: [String: String],
                                    lastAccepted: SyncRecordingFingerprints?,
                                    allowResetReimport: Bool = false,
                                    preserveOwnLocal: Bool = false,
                                    preserveLocalSpeakerSuperset: Bool = false,
                                    exportedBaseline: SyncRecordingFingerprints? = nil,
                                    localWriter: String? = nil,
                                    mergePolicy: SyncSpeakerMergePolicy = .preserveLocal,
                                    acceptedModelVersion: String = VoiceMemory.modelVersion,
                                    audioRoot: URL,
                                    in db: Database) throws -> SyncRecordingImportResult {
        try importSyncRecordingWithCleanup(
            snapshot,
            personIDRemap: personIDRemap,
            lastAccepted: lastAccepted,
            allowResetReimport: allowResetReimport,
            preserveOwnLocal: preserveOwnLocal,
            preserveLocalSpeakerSuperset: preserveLocalSpeakerSuperset,
            exportedBaseline: exportedBaseline,
            localWriter: localWriter,
            mergePolicy: mergePolicy,
            acceptedModelVersion: acceptedModelVersion,
            audioRoot: audioRoot,
            in: db
        ).outcome.result
    }

    static func importSyncRecordingWithCleanup(_ snapshot: SyncRecordingSnapshot,
                                               personIDRemap: [String: String],
                                               lastAccepted: SyncRecordingFingerprints?,
                                               allowResetReimport: Bool = false,
                                               preserveOwnLocal: Bool = false,
                                               preserveLocalSpeakerSuperset: Bool = false,
                                               exportedBaseline: SyncRecordingFingerprints? = nil,
                                               localWriter: String? = nil,
                                               mergePolicy: SyncSpeakerMergePolicy = .preserveLocal,
                                               acceptedModelVersion: String = VoiceMemory.modelVersion,
                                               incomingPackedAudio: [Channel: (sha256: String, frames: Int64)] = [:],
                                               audioRoot: URL,
                                               in db: Database) throws -> (outcome: SyncRecordingImportOutcome, cleanup: StaleAudioCleanup?) {
        guard let meetingRows = snapshot.tables["meetings"], meetingRows.count == 1,
              let meetingRow = meetingRows.first,
              let recordingKey = meetingRow["id"]?.stringValue,
              let recordingID = UUID(uuidString: recordingKey) else {
            throw MeetingAudioError.invalidBuffer
        }
        let outcome = meetingRow["outcome"]?.stringValue ?? "saved"
        guard outcome != "recording", RecordingOutcome(rawValue: outcome) != nil else {
            throw MeetingAudioError.invalidBuffer
        }
        guard let runRows = snapshot.tables["runs"], runRows.count == 1,
              let incomingRun = runRows.first,
              let runKey = incomingRun["id"]?.stringValue,
              let incomingRunUUID = UUID(uuidString: runKey) else {
            throw MeetingAudioError.invalidBuffer
        }
        if let runMeeting = incomingRun["meeting"]?.stringValue, runMeeting != recordingKey {
            throw MeetingAudioError.invalidBuffer
        }
        guard (incomingRun["status"]?.stringValue ?? "complete") == "complete" else {
            throw MeetingAudioError.invalidBuffer
        }

        // U7 / AC5: local deletion tombstone prevents an individually deleted meeting from returning;
        // after a completed full data reset (`allowResetReimport` + `pending == 0`), clear the reset marker.
        if let pending = try Int.fetchOne(db, sql: "SELECT pending FROM deletedMeetings WHERE id=?", arguments: [recordingKey]) {
            if allowResetReimport && pending == 0 {
                try db.execute(sql: "DELETE FROM deletedMeetings WHERE id=? AND pending=0", arguments: [recordingKey])
            } else {
                return (.init(result: .locallyDeleted), nil)
            }
        }
        guard try !hasConflictingJournal(db, meetings: [recordingKey]) else {
            throw MeetingAudioError.busy
        }

        let existingOutcome = try String.fetchOne(db, sql: "SELECT outcome FROM meetings WHERE id=?", arguments: [recordingKey])
        if existingOutcome == "recording" {
            return (.init(result: .recordingInProgress), nil)
        }
        // Defer incoming updates while a local processing or continuation run is still queued/running,
        // so `eraseImportedChildren` never destroys an unfinished continuation.
        if existingOutcome != nil,
           try Int.fetchOne(db, sql: """
               SELECT 1 FROM visibleRuns WHERE meeting=? AND status != 'complete' LIMIT 1
               """, arguments: [recordingKey]) != nil {
            return (.init(result: .recordingInProgress), nil)
        }

        // Validate scope isolation and apply person ID remapping before comparing or writing.
        let prepared = try prepareIncomingSnapshot(snapshot, recordingKey: recordingKey, runKey: runKey,
                                                   outcome: outcome, personIDRemap: personIDRemap, in: db)
        let incomingFingerprints = try fingerprints(for: prepared, in: db)
        let existingLocal = existingOutcome != nil
            ? (try? exportSyncRecording(recordingID, unreadableParts: [], writer: localWriter, in: db))
            : nil

        // R5/U13: if the recording payload did not change since the last accepted version,
        // keep the local recording untouched (including any local speaker assignments or fingerprints).
        if existingOutcome != nil,
           let lastAccepted,
           lastAccepted.contentSHA256 == incomingFingerprints.contentSHA256 {
            let localStateDiff = try localHasUnsentDiffComparedToIncoming(
                existingLocal: existingLocal,
                incoming: prepared,
                incomingFingerprints: incomingFingerprints,
                acceptedModelVersion: acceptedModelVersion,
                in: db
            )
            let localTL = existingLocal.map { timelineState(from: $0, fallbackWriter: localWriter ?? "") }
            let incTL = timelineState(from: prepared, fallbackWriter: "")
            let keptLocalTimeline = (localTL?.stamp ?? TimelineEditStamp.none) != incTL.stamp
            return (
                .init(
                    result: .unchanged(
                        incomingFingerprints,
                        hasLocalSpeakerEdits: localStateDiff.speakersDiffer,
                        needsUpload: localStateDiff.needsUpload || keptLocalTimeline
                    ),
                    timelineOutcome: keptLocalTimeline ? .keptLocal : .unchanged
                ),
                nil
            )
        }

        // AC8: first import of an own exported file on the same Mac must never overwrite
        // newer local edits made after export.
        if existingOutcome != nil, lastAccepted == nil, preserveOwnLocal {
            return (.init(result: .unchanged(incomingFingerprints, hasLocalSpeakerEdits: false, needsUpload: false)), nil)
        }

        let existingRunID = existingLocal?.tables["runs"]?.first?["id"]?.stringValue
        let existingLocalFingerprintsByVoice = try localVoiceFingerprintsByVoice(
            runKey: runKey,
            acceptedModelVersion: acceptedModelVersion,
            in: db
        )

        // U9: When both Macs hold different published runs, the newer run replaces the older one
        // and speaker edits from the older run transfer onto the newer run via AssignmentTransfer.
        if let existingLocal,
           let existingRunID,
           existingRunID != runKey,
           let localRunUUID = UUID(uuidString: existingRunID),
           shouldKeepLocalRun(localRun: existingLocal.tables["runs"]?.first,
                              incomingRun: prepared.tables["runs"]?.first,
                              localRunID: existingRunID,
                              incomingRunID: runKey,
                              mergePolicy: mergePolicy) {
            let incomingEdits = captureSnapshotSpeakerEdits(
                from: prepared,
                lastAccepted: lastAccepted ?? exportedBaseline,
                fallbackWriter: nil
            )
            let appliedAny = try replayLocalSpeakerEdits(
                incomingEdits,
                onto: ReviewKey(meetingID: recordingID, runID: localRunUUID),
                before: .max,
                mergePolicy: mergePolicy,
                in: db
            )
            if appliedAny {
                try pruneInvalidVoiceFingerprints(
                    meetingID: recordingID,
                    runUUID: localRunUUID,
                    acceptedModelVersion: acceptedModelVersion,
                    audioRoot: audioRoot,
                    in: db
                )
            }
            return (
                .init(
                    result: appliedAny
                        ? .applied(incomingFingerprints, hadLocalSpeakerEdits: true, needsUpload: true)
                        : .unchanged(incomingFingerprints, hasLocalSpeakerEdits: true, needsUpload: true),
                    timelineOutcome: .keptLocal
                ),
                nil
            )
        }

        // U9 (AC1-AC4): On the SAME published run in K2 mode, trim/split/restore/undo-split is a single
        // LWW field (`meetingTimeline`: `(editedAt, writer, editID)`). The later timeline edit wins,
        // and speaker edits from the losing timeline merge onto the winning timeline.
        let localTimelineInfo = existingLocal.map { timelineState(from: $0, fallbackWriter: localWriter ?? "") }
        let incomingTimelineInfo = timelineState(from: prepared, fallbackWriter: "")
        var timelineOutcome: SyncRecordingTimelineOutcome = .unchanged

        if let existingLocal,
           existingRunID == runKey,
           mergePolicy == .lastWriteWins,
           let localTL = localTimelineInfo {
            let sameTimeline = try matchesSameRunContentOrUnreadableProjection(
                existingLocal: existingLocal,
                effective: prepared,
                recordingID: recordingID,
                localWriter: localWriter,
                in: db
            )
            if !sameTimeline {
                if localTL.stamp > incomingTimelineInfo.stamp {
                    // Local timeline edit is newer: keep local timeline & audio, merge incoming speaker edits onto local!
                    let (mergedOnLocal, mergedDiffersFromLocal) = try mergeLocalSpeakersLWW(
                        local: existingLocal,
                        onto: prepared,
                        winningIsLocal: true,
                        lastAccepted: lastAccepted ?? exportedBaseline,
                        localWriter: localWriter,
                        recordingKey: recordingKey,
                        runKey: runKey,
                        in: db
                    )
                    if mergedDiffersFromLocal {
                        try applyInPlaceSpeakerTables(
                            people: mergedOnLocal.tables["people"] ?? [],
                            assignments: mergedOnLocal.tables["assignments"] ?? [],
                            rejections: mergedOnLocal.tables["voiceRejections"] ?? [],
                            recordingKey: recordingKey,
                            runKey: runKey,
                            in: db
                        )
                    }
                    let fpOutcome = try reconcileVoiceFingerprints(
                        meetingID: recordingID,
                        runUUID: incomingRunUUID,
                        incomingRows: prepared.tables["voiceFingerprints"] ?? [],
                        existingLocalByVoice: existingLocalFingerprintsByVoice,
                        acceptedModelVersion: acceptedModelVersion,
                        audioRoot: audioRoot,
                        in: db
                    )
                    return (
                        .init(
                            result: (mergedDiffersFromLocal || fpOutcome.changed)
                                ? .applied(incomingFingerprints, hadLocalSpeakerEdits: true, needsUpload: true)
                                : .unchanged(incomingFingerprints, hasLocalSpeakerEdits: true, needsUpload: true),
                            timelineOutcome: .keptLocal
                        ),
                        nil
                    )
                } else {
                    timelineOutcome = .replacedByIncoming(winningHistory: incomingTimelineInfo.history)
                }
            } else if incomingTimelineInfo.stamp != .none,
                      incomingTimelineInfo.stamp.writer != (localWriter ?? ""),
                      (lastAccepted?.timelineSHA256 ?? lastAccepted?.contentSHA256) != incomingFingerprints.timelineSHA256 {
                // Retry after a crash between Step 1 (`recordings.sqlite`) and Step 2 (`since.sqlite`):
                // local already matches a peer-authored incoming timeline that Since has not yet accepted,
                // so still inform Since to finish applying the winning timeline metadata and retiring any
                // losing local split parts (P1 #5). Never fires on speaker-only updates with identical timeline.
                timelineOutcome = .replacedByIncoming(winningHistory: incomingTimelineInfo.history)
            }
        }

        // R5/U9/U13/AC1: Merge speaker assignments on the same run or transfer across a new run.
        var effective = prepared
        var localEditsToTransfer: LocalRunSpeakerEdits?
        var hadLocalSpeakerEdits = false
        var speakersNeedUpload = false
        var continuationLimit: Int64 = .max

        if let existingLocal, existingRunID == runKey, mergePolicy == .lastWriteWins {
            let (merged, differsFromIncoming) = try mergeLocalSpeakersLWW(
                local: existingLocal,
                onto: effective,
                winningIsLocal: false,
                lastAccepted: lastAccepted ?? exportedBaseline,
                localWriter: localWriter,
                recordingKey: recordingKey,
                runKey: runKey,
                in: db
            )
            effective = merged
            hadLocalSpeakerEdits = differsFromIncoming
            speakersNeedUpload = differsFromIncoming
        } else {
            if let existingLocal, lastAccepted == nil, preserveLocalSpeakerSuperset, existingRunID == runKey {
                let localFingerprints = try fingerprints(for: existingLocal, in: db)
                let localDiffersFromIncoming = localFingerprints.assignmentsSHA256 != incomingFingerprints.assignmentsSHA256
                if localDiffersFromIncoming {
                    let localVoiceNameIDs = Set((existingLocal.tables["voiceNames"] ?? []).compactMap { $0["externalID"]?.stringValue })
                    let incomingVoiceNameIDs = Set((prepared.tables["voiceNames"] ?? []).compactMap { $0["externalID"]?.stringValue })
                    let forgottenExternalIDs = localVoiceNameIDs.subtracting(incomingVoiceNameIDs)
                    let baselineIntactInIncoming = exportedBaseline.map {
                        speakerDigestsContained($0, in: incomingFingerprints)
                    } ?? true

                    if forgottenExternalIDs.isEmpty,
                       baselineIntactInIncoming,
                       speakerDigestsContained(incomingFingerprints, in: localFingerprints) {
                        effective.tables["people"] = existingLocal.tables["people"]
                        effective.tables["assignments"] = existingLocal.tables["assignments"]
                        effective.tables["voiceRejections"] = existingLocal.tables["voiceRejections"]
                        hadLocalSpeakerEdits = true
                        speakersNeedUpload = true
                    } else if let merged = try mergeDisjointLocalSpeakers(
                        local: existingLocal,
                        onto: effective,
                        recordingKey: recordingKey,
                        runKey: runKey,
                        forgottenExternalIDs: forgottenExternalIDs,
                        exportedBaseline: exportedBaseline,
                        in: db
                    ) {
                        effective = merged
                        hadLocalSpeakerEdits = true
                        speakersNeedUpload = true
                    }
                }
            }
            if let existingLocal, let lastAccepted {
                let localFingerprints = try fingerprints(for: existingLocal, in: db)
                let localDiffersFromAccepted = localFingerprints.assignmentsSHA256 != lastAccepted.assignmentsSHA256
                let localDiffersFromIncoming = localFingerprints.assignmentsSHA256 != incomingFingerprints.assignmentsSHA256
                if localDiffersFromAccepted || localDiffersFromIncoming {
                    hadLocalSpeakerEdits = localDiffersFromIncoming || localDiffersFromAccepted
                    if existingRunID == runKey {
                        if localDiffersFromAccepted {
                            if lastAccepted.groupAssignmentDigests != nil {
                                effective = try mergeLocalSpeakersWithAccepted(
                                    local: existingLocal,
                                    onto: effective,
                                    lastAccepted: lastAccepted,
                                    localFingerprints: localFingerprints,
                                    recordingKey: recordingKey,
                                    runKey: runKey,
                                    in: db
                                )
                            } else {
                                effective.tables["people"] = existingLocal.tables["people"]
                                effective.tables["assignments"] = existingLocal.tables["assignments"]
                                effective.tables["voiceRejections"] = existingLocal.tables["voiceRejections"]
                            }
                            speakersNeedUpload = localDiffersFromIncoming
                        }
                    } else if localDiffersFromAccepted, let existingRunID, let oldRunUUID = UUID(uuidString: existingRunID) {
                        let oldJoinOffsets = Set((existingLocal.tables["recordingJoins"] ?? []).compactMap { $0["offsetUS"]?.int64Value })
                        let newJoinOffsets = (effective.tables["recordingJoins"] ?? [])
                            .compactMap { $0["offsetUS"]?.int64Value }
                            .filter { $0 > 0 && !oldJoinOffsets.contains($0) }
                        continuationLimit = newJoinOffsets.min() ?? .max
                        localEditsToTransfer = try captureLocalSpeakerEdits(
                            meetingID: recordingID,
                            runID: oldRunUUID,
                            lastAccepted: lastAccepted,
                            fallbackWriter: localWriter,
                            in: db
                        )
                    }
                }
            } else if let existingLocal, mergePolicy == .lastWriteWins, let existingRunID, existingRunID != runKey,
                      let oldRunUUID = UUID(uuidString: existingRunID) {
                let oldJoinOffsets = Set((existingLocal.tables["recordingJoins"] ?? []).compactMap { $0["offsetUS"]?.int64Value })
                let newJoinOffsets = (effective.tables["recordingJoins"] ?? [])
                    .compactMap { $0["offsetUS"]?.int64Value }
                    .filter { $0 > 0 && !oldJoinOffsets.contains($0) }
                continuationLimit = newJoinOffsets.min() ?? .max
                let captured = try captureLocalSpeakerEdits(
                    meetingID: recordingID,
                    runID: oldRunUUID,
                    lastAccepted: exportedBaseline,
                    fallbackWriter: localWriter,
                    in: db
                )
                if !captured.groupAssignments.isEmpty || !captured.lineEdits.isEmpty || !captured.voiceRejections.isEmpty {
                    localEditsToTransfer = captured
                }
            }
        }

        // Fast path 1: when all non-fingerprint tables already match local on the same run,
        // reconcile only `voiceFingerprints` in place (zero SQLite writes when already identical).
        if let existingLocal,
           existingRunID == runKey,
           snapshotsEquivalent(existingLocal, effective, tables: nonFingerprintExportedRecordingTables, in: db) {
            let fpOutcome = try reconcileVoiceFingerprints(
                meetingID: recordingID,
                runUUID: incomingRunUUID,
                incomingRows: prepared.tables["voiceFingerprints"] ?? [],
                existingLocalByVoice: existingLocalFingerprintsByVoice,
                acceptedModelVersion: acceptedModelVersion,
                audioRoot: audioRoot,
                in: db
            )
            let needsUpload = speakersNeedUpload || fpOutcome.needsUpload
            return (
                .init(
                    result: fpOutcome.changed
                        ? .applied(incomingFingerprints, hadLocalSpeakerEdits: hadLocalSpeakerEdits, needsUpload: needsUpload)
                        : .unchanged(incomingFingerprints, hasLocalSpeakerEdits: hadLocalSpeakerEdits, needsUpload: needsUpload),
                    timelineOutcome: timelineOutcome
                ),
                nil
            )
        }

        // Fast path 2: when only speaker edits (`people`, `assignments`, `voiceRejections`) and/or
        // `voiceFingerprints` changed on the SAME published run — including when `effective` carries
        // our own unreadable-part projection (missing WAV without packedAudio) coming back from a peer —
        // update speaker tables and fingerprints in place without calling `eraseImportedChildren`,
        // preserving earlier processing runs, `baseRun`, `reviewEvents`, `parts`, `cutPieces`, `packedAudio`,
        // and valid local fingerprints (even when the peer ran a different voice model).
        if let existingLocal,
           existingRunID == runKey,
           localEditsToTransfer == nil,
           try matchesSameRunContentOrUnreadableProjection(
               existingLocal: existingLocal,
               effective: effective,
               recordingID: recordingID,
               localWriter: localWriter,
               in: db
           ) {
            try applyInPlaceSpeakerTables(
                people: effective.tables["people"] ?? [],
                assignments: effective.tables["assignments"] ?? [],
                rejections: effective.tables["voiceRejections"] ?? [],
                recordingKey: recordingKey,
                runKey: runKey,
                in: db
            )
            let fpOutcome = try reconcileVoiceFingerprints(
                meetingID: recordingID,
                runUUID: incomingRunUUID,
                incomingRows: prepared.tables["voiceFingerprints"] ?? [],
                existingLocalByVoice: existingLocalFingerprintsByVoice,
                acceptedModelVersion: acceptedModelVersion,
                audioRoot: audioRoot,
                in: db
            )
            let needsUpload = speakersNeedUpload || fpOutcome.needsUpload
            return (
                .init(
                    result: .applied(incomingFingerprints, hadLocalSpeakerEdits: hadLocalSpeakerEdits, needsUpload: needsUpload),
                    timelineOutcome: timelineOutcome
                ),
                nil
            )
        }

        // Preserve local `packedAudio` rows across updates when the channel's `parts` are unchanged,
        // and remove them before deleting `tracks` to satisfy the foreign key constraint.
        let preservedPackedAudio: [SyncRow]
        var invalidatedChannels: [Channel] = []
        var emptiedChannels: [Channel] = []
        if existingOutcome != nil {
            let oldParts = try partSignaturesByChannel(recordingKey: recordingKey, in: db)
            let newParts = partSignaturesByChannel(from: effective.tables["parts"] ?? [])
            for ch in [Channel.mic, .remote] where oldParts[ch.rawValue] != newParts[ch.rawValue] {
                invalidatedChannels.append(ch)
                if newParts[ch.rawValue]?.isEmpty ?? true {
                    emptiedChannels.append(ch)
                }
            }
            if try db.tableExists("packedAudio") {
                let existingPacked = try Row.fetchAll(db, sql: "SELECT * FROM packedAudio WHERE meeting=?",
                                                      arguments: [recordingKey]).map(syncRow)
                let newChannels = Set((effective.tables["tracks"] ?? []).compactMap { $0["channel"]?.stringValue })
                preservedPackedAudio = existingPacked.filter { row in
                    guard let channel = row["channel"]?.stringValue, newChannels.contains(channel) else { return false }
                    return oldParts[channel] == newParts[channel]
                }
            } else {
                preservedPackedAudio = []
            }
        } else {
            preservedPackedAudio = []
        }

        // Preserve `people` rows referenced by surviving `cut_assignments` so restoring a retained cut piece
        // within 30 days never fails the `assignments.person` foreign key (P1 #2).
        var preservedCutPeople: [SyncRow] = []
        var removedCutPieceIDs: [String] = []
        if existingOutcome != nil {
            if existingOutcome != outcome {
                try db.execute(sql: "UPDATE meetings SET outcome=? WHERE id=?", arguments: [outcome, recordingKey])
            }
            if case .replacedByIncoming = timelineOutcome, try db.tableExists("cutPieces") {
                // Only erase cut pieces that are superseded by the winning timeline (their ranges overlap
                // the winning active ranges, or their cut rows belong to a different run). Sequential trims
                // by another Mac keep disjoint cut pieces intact for the full 30-day retention window (P1 #2).
                let incomingActiveRanges = (effective.tables["recordingRanges"] ?? [])
                    .filter { ($0["piece"]?.stringValue ?? "").isEmpty }
                    .compactMap { row -> (origin: String, startUS: Int64, endUS: Int64)? in
                        guard let origin = row["origin"]?.stringValue,
                              let startUS = row["startUS"]?.int64Value,
                              let endUS = row["endUS"]?.int64Value,
                              startUS < endUS else { return nil }
                        return (origin, startUS, endUS)
                    }
                let pieces = try String.fetchAll(db, sql: "SELECT id FROM cutPieces WHERE meeting=?", arguments: [recordingKey])
                for piece in pieces {
                    let pieceRanges = try Row.fetchAll(db, sql: """
                        SELECT origin, startUS, endUS FROM recordingRanges WHERE meeting=? AND piece=?
                        """, arguments: [recordingKey, piece])
                    let overlapsWinning = pieceRanges.contains { row in
                        let origin: String = row["origin"]
                        let startUS: Int64 = row["startUS"]
                        let endUS: Int64 = row["endUS"]
                        return incomingActiveRanges.contains { active in
                            active.origin == origin && startUS < active.endUS && active.startUS < endUS
                        }
                    }
                    let sameRun = existingRunID == runKey
                    if !sameRun || pieceRanges.isEmpty || overlapsWinning {
                        try erasePieceRows(db, piece)
                        removedCutPieceIDs.append(piece)
                    }
                }
            }
            if try db.tableExists("cut_assignments") {
                let rows = try Row.fetchAll(db, sql: """
                    SELECT DISTINCT p.id, p.meeting, p.name, p.externalID FROM people p
                    JOIN cut_assignments ca ON ca.person = p.id
                    WHERE p.meeting = ?
                    """, arguments: [recordingKey])
                for row in rows {
                    let id: String = row["id"]
                    let name: String = row["name"]
                    let externalID: String? = row["externalID"]
                    preservedCutPeople.append([
                        "id": .string(id),
                        "meeting": .string(recordingKey),
                        "name": .string(name),
                        "externalID": externalID.map(SyncValue.string) ?? .null,
                        "linkedAtAssignment": .null
                    ])
                }
            }
            try eraseImportedChildren(recordingKey: recordingKey, in: db)
        } else {
            try db.execute(sql: "INSERT INTO meetings(id, outcome) VALUES (?, ?)", arguments: [recordingKey, outcome])
        }

        // U13: re-issue database-assigned IDs (`assignments.id`, `voiceRejections.id`) together
        // with references to them (`people.linkedAtAssignment`), preserving relative order.
        let (remappedPeople, remappedAssignments, remappedRejections) = try remapAssignedIDs(
            people: effective.tables["people"] ?? [],
            assignments: effective.tables["assignments"] ?? [],
            rejections: effective.tables["voiceRejections"] ?? [],
            in: db
        )

        var allPeople = remappedPeople
        if !preservedCutPeople.isEmpty {
            let existingIDs = Set(allPeople.compactMap { $0["id"]?.stringValue })
            for person in preservedCutPeople {
                if let id = person["id"]?.stringValue, !existingIDs.contains(id) {
                    allPeople.append(person)
                }
            }
        }

        var tablesToInsert = effective.tables
        tablesToInsert["people"] = allPeople
        tablesToInsert["assignments"] = remappedAssignments
        tablesToInsert["voiceRejections"] = remappedRejections

        // Insert in parent-before-child order so foreign keys always hold.
        let insertOrder = [
            "meetingTimeline",
            "tracks", "parts", "gaps", "meetingDevices", "recordingRanges",
            "runs", "people",
            "words", "activity", "echoParts", "turns",
            "voiceGroups", "voiceNames", "clippedWords", "recordingJoins",
            "assignments", "voiceRejections"
        ]
        for table in insertOrder {
            guard let rows = tablesToInsert[table], !rows.isEmpty else { continue }
            try insertFilteredRows(rows, into: table, in: db)
        }
        if !preservedPackedAudio.isEmpty {
            try insertFilteredRows(preservedPackedAudio, into: "packedAudio", in: db)
        }
        // Atomically register incoming remote packed audio for non-empty invalidated channels
        // (and newly imported recordings) so `packedAudio.state == .remote` is visible immediately
        // even when a local non-audio edit (speaker rename, title) keeps the meeting `.pending`.
        if !incomingPackedAudio.isEmpty, try db.tableExists("packedAudio") {
            let preservedChannels = Set(preservedPackedAudio.compactMap { $0["channel"]?.stringValue })
            let emptiedSet = Set(emptiedChannels)
            let nonEmptyChannels = Set((effective.tables["parts"] ?? []).compactMap { $0["channel"]?.stringValue })
            for (ch, ref) in incomingPackedAudio {
                guard !preservedChannels.contains(ch.rawValue),
                      !emptiedSet.contains(ch),
                      nonEmptyChannels.contains(ch.rawValue),
                      ref.frames > 0,
                      ref.sha256.count == 64,
                      ref.sha256.allSatisfy({ $0.isHexDigit }) else { continue }
                try db.execute(sql: """
                    INSERT OR REPLACE INTO packedAudio(meeting, channel, sha256, frames, verifiedAt, state, keepOriginal, unreadableParts)
                    VALUES (?, ?, ?, ?, NULL, ?, 0, NULL)
                    """, arguments: [recordingKey, ch.rawValue, ref.sha256.lowercased(), ref.frames, PackedAudioState.remote.rawValue])
            }
        }
        var transferredEditsApplied = false
        if let edits = localEditsToTransfer {
            transferredEditsApplied = try replayLocalSpeakerEdits(
                edits,
                onto: ReviewKey(meetingID: recordingID, runID: incomingRunUUID),
                before: continuationLimit,
                mergePolicy: mergePolicy,
                in: db
            )
            if transferredEditsApplied {
                hadLocalSpeakerEdits = true
                speakersNeedUpload = true
            }
        }
        let fpOutcome = try reconcileVoiceFingerprints(
            meetingID: recordingID,
            runUUID: incomingRunUUID,
            incomingRows: prepared.tables["voiceFingerprints"] ?? [],
            existingLocalByVoice: existingRunID == runKey ? existingLocalFingerprintsByVoice : [:],
            acceptedModelVersion: acceptedModelVersion,
            audioRoot: audioRoot,
            in: db
        )
        let cleanup: StaleAudioCleanup?
        if case .replacedByIncoming = timelineOutcome, (!invalidatedChannels.isEmpty || !removedCutPieceIDs.isEmpty) {
            cleanup = StaleAudioCleanup(
                recordingID: recordingID,
                invalidatedChannels: invalidatedChannels,
                emptiedChannels: emptiedChannels,
                removedCutPieceIDs: removedCutPieceIDs
            )
        } else {
            cleanup = nil
        }
        return (
            .init(
                result: .applied(
                    incomingFingerprints,
                    hadLocalSpeakerEdits: hadLocalSpeakerEdits,
                    needsUpload: speakersNeedUpload || fpOutcome.needsUpload
                ),
                timelineOutcome: timelineOutcome
            ),
            cleanup
        )
    }

    private struct TimelineEditStamp: Equatable, Comparable {
        let editedAt: Int64?
        let writer: String
        let editID: String

        static let none = TimelineEditStamp(editedAt: nil, writer: "", editID: "")

        static func < (lhs: Self, rhs: Self) -> Bool {
            switch (lhs.editedAt, rhs.editedAt) {
            case (.none, .some): return true
            case (.some, .none): return false
            case (.some(let l), .some(let r)) where l != r: return l < r
            default: break
            }
            if lhs.writer != rhs.writer { return lhs.writer.utf8.lexicographicallyPrecedes(rhs.writer.utf8) }
            return lhs.editID.utf8.lexicographicallyPrecedes(rhs.editID.utf8)
        }
    }

    private static func timelineState(from snapshot: SyncRecordingSnapshot, fallbackWriter: String) -> (stamp: TimelineEditStamp, history: Set<String>) {
        guard let row = snapshot.tables["meetingTimeline"]?.first else {
            return (.none, [])
        }
        let editedAt = row["editedAt"]?.int64Value
        let rawWriter = row["writer"]?.stringValue ?? ""
        let writer = rawWriter.isEmpty && editedAt != nil ? fallbackWriter : rawWriter
        let editID = row["editID"]?.stringValue ?? ""
        var history = Set<String>()
        if let rawHistory = row["history"]?.stringValue,
           let decoded = try? JSONDecoder().decode([String].self, from: Data(rawHistory.utf8)) {
            history = Set(decoded)
        }
        if !editID.isEmpty { history.insert(editID) }
        return (TimelineEditStamp(editedAt: editedAt, writer: writer, editID: editID), history)
    }

    private struct SpeakerEditStamp: Equatable, Comparable {
        let editedAt: Int64?
        let writer: String
        let tieBreaker: String

        static func < (lhs: Self, rhs: Self) -> Bool {
            switch (lhs.editedAt, rhs.editedAt) {
            case (.none, .some): return true
            case (.some, .none): return false
            case (.some(let l), .some(let r)) where l != r: return l < r
            default: break
            }
            if lhs.writer != rhs.writer { return lhs.writer.utf8.lexicographicallyPrecedes(rhs.writer.utf8) }
            return lhs.tieBreaker.utf8.lexicographicallyPrecedes(rhs.tieBreaker.utf8)
        }
    }

    private static func shouldKeepLocalRun(localRun: SyncRow?,
                                           incomingRun: SyncRow?,
                                           localRunID: String,
                                           incomingRunID: String,
                                           mergePolicy: SyncSpeakerMergePolicy) -> Bool {
        let localPub = localRun?["publication"]?.int64Value ?? 1
        let incomingPub = incomingRun?["publication"]?.int64Value ?? 1
        if localPub != incomingPub {
            return localPub > incomingPub
        }
        guard mergePolicy == .lastWriteWins else { return false }
        let localStopped = localRun?["stoppedAt"]?.doubleValue ?? 0
        let incomingStopped = incomingRun?["stoppedAt"]?.doubleValue ?? 0
        if localStopped != incomingStopped {
            return localStopped > incomingStopped
        }
        return localRunID > incomingRunID
    }

    private static func localVoiceFingerprintsByVoice(runKey: String,
                                                      acceptedModelVersion: String,
                                                      in db: Database) throws -> [Int: SyncRow] {
        guard try db.tableExists("voiceFingerprints") else { return [:] }
        var map: [Int: SyncRow] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT * FROM voiceFingerprints WHERE run=? ORDER BY voice",
                                    arguments: [runKey]) {
            let sync = syncRow(row)
            guard let voice = sync["voice"]?.int64Value.map(Int.init),
                  sync["modelVersion"]?.stringValue == acceptedModelVersion,
                  let data = sync["vector"]?.blobValue,
                  VoiceMemory.decodeVector(data) != nil else { continue }
            map[voice] = sync
        }
        return map
    }

    private static func voiceFingerprintPrecedes(_ lhs: SyncRow, _ rhs: SyncRow) -> Bool {
        let lMixed = lhs["mixed"]?.int64Value ?? 0
        let rMixed = rhs["mixed"]?.int64Value ?? 0
        if lMixed != rMixed { return lMixed < rMixed }
        let lBytes = lhs["vector"]?.blobValue ?? Data()
        let rBytes = rhs["vector"]?.blobValue ?? Data()
        return lBytes.lexicographicallyPrecedes(rBytes)
    }

    private static func voiceFingerprintsEqual(_ lhs: SyncRow, _ rhs: SyncRow) -> Bool {
        lhs["voice"]?.int64Value == rhs["voice"]?.int64Value
            && lhs["modelVersion"]?.stringValue == rhs["modelVersion"]?.stringValue
            && lhs["inputHash"]?.stringValue == rhs["inputHash"]?.stringValue
            && (lhs["mixed"]?.int64Value ?? 0) == (rhs["mixed"]?.int64Value ?? 0)
            && lhs["vector"]?.blobValue == rhs["vector"]?.blobValue
    }

    /// Validates incoming `voiceFingerprints` against `acceptedModelVersion` and the merged run's
    /// SQLite-derived `inputHash` (U10), merges with valid existing local fingerprints so missing
    /// audio never deletes a valid fingerprint, and reports whether `voiceFingerprints` changed
    /// or needs uploading.
    private static func reconcileVoiceFingerprints(meetingID: UUID,
                                                   runUUID: UUID,
                                                   incomingRows: [SyncRow],
                                                   existingLocalByVoice: [Int: SyncRow],
                                                   acceptedModelVersion: String,
                                                   audioRoot: URL,
                                                   in db: Database) throws -> (changed: Bool, needsUpload: Bool) {
        guard try db.tableExists("voiceFingerprints") else { return (false, false) }
        let runKey = runUUID.uuidString
        let desiredHashes = try MeetingStore.desiredFingerprintInputHashes(
            in: db,
            meeting: meetingID,
            run: runUUID,
            audioRoot: audioRoot
        )

        var incomingMatchingByVoice: [Int: SyncRow] = [:]
        var incomingSameModelAnyHashByVoice: [Int: SyncRow] = [:]
        var incomingOtherModelVoices = Set<Int>()
        for row in incomingRows {
            guard let voice = row["voice"]?.int64Value.map(Int.init),
                  let model = row["modelVersion"]?.stringValue else { continue }
            if model != acceptedModelVersion {
                incomingOtherModelVoices.insert(voice)
                continue
            }
            guard let mixed = row["mixed"]?.int64Value, mixed == 0 || mixed == 1,
                  let data = row["vector"]?.blobValue,
                  VoiceMemory.decodeVector(data) != nil else { continue }
            incomingSameModelAnyHashByVoice[voice] = row
            guard let expectedHash = desiredHashes[voice],
                  row["inputHash"]?.stringValue == expectedHash else { continue }
            incomingMatchingByVoice[voice] = [
                "run": .string(runKey),
                "voice": .int(Int64(voice)),
                "modelVersion": .string(model),
                "inputHash": .string(expectedHash),
                "mixed": .int(mixed),
                "vector": .blob(data)
            ]
        }

        var mergedByVoice: [Int: SyncRow] = [:]
        var needsUpload = false
        for voice in desiredHashes.keys.sorted() {
            let expectedHash = desiredHashes[voice]!
            let incomingValid = incomingMatchingByVoice[voice]
            let localValid: SyncRow? = existingLocalByVoice[voice].flatMap { row in
                guard row["modelVersion"]?.stringValue == acceptedModelVersion,
                      row["inputHash"]?.stringValue == expectedHash,
                      let mixed = row["mixed"]?.int64Value, mixed == 0 || mixed == 1,
                      let data = row["vector"]?.blobValue,
                      VoiceMemory.decodeVector(data) != nil else { return nil }
                return [
                    "run": .string(runKey),
                    "voice": .int(Int64(voice)),
                    "modelVersion": .string(acceptedModelVersion),
                    "inputHash": .string(expectedHash),
                    "mixed": .int(mixed),
                    "vector": .blob(data)
                ]
            }
            let chosen: SyncRow?
            switch (localValid, incomingValid) {
            case (.some(let l), .some(let s)):
                chosen = voiceFingerprintPrecedes(l, s) ? s : l
            case (.some(let l), .none):
                chosen = l
            case (.none, .some(let s)):
                chosen = s
            case (.none, .none):
                chosen = nil
            }
            if let chosen {
                mergedByVoice[voice] = chosen
                if let incomingValid {
                    if !voiceFingerprintsEqual(chosen, incomingValid) {
                        needsUpload = true
                    }
                } else if let projectedPeer = incomingSameModelAnyHashByVoice[voice],
                          (projectedPeer["mixed"]?.int64Value ?? 0) == (chosen["mixed"]?.int64Value ?? 0),
                          projectedPeer["vector"]?.blobValue == chosen["vector"]?.blobValue {
                    // Peer already carries the identical fingerprint vector under an unreadable-gap
                    // projected `inputHash` (AC3); keep local hash without triggering a bounce upload.
                } else if !incomingOtherModelVoices.contains(voice) {
                    needsUpload = true
                }
            }
        }

        // Compare against current rows in DB for this run so we write ZERO rows when identical.
        let currentRows = try Row.fetchAll(db, sql: "SELECT * FROM voiceFingerprints WHERE run=? ORDER BY voice",
                                           arguments: [runKey]).map(syncRow)
        let desiredRows = mergedByVoice.keys.sorted().compactMap { mergedByVoice[$0] }
        let unchangedInDB = currentRows.count == desiredRows.count
            && zip(currentRows, desiredRows).allSatisfy(voiceFingerprintsEqual)
        if unchangedInDB {
            return (false, needsUpload)
        }
        try db.execute(sql: "DELETE FROM voiceFingerprints WHERE run=?", arguments: [runKey])
        if !desiredRows.isEmpty {
            try insertFilteredRows(desiredRows, into: "voiceFingerprints", in: db)
        }
        return (true, needsUpload)
    }

    /// Replaces `assignments`, `voiceRejections`, and unreferenced `people` for one published run
    /// in place without touching prior runs, `reviewEvents`, `cutPieces`, or `packedAudio`.
    private static func applyInPlaceSpeakerTables(people: [SyncRow],
                                                  assignments: [SyncRow],
                                                  rejections: [SyncRow],
                                                  recordingKey: String,
                                                  runKey: String,
                                                  in db: Database) throws {
        try db.execute(sql: "DELETE FROM assignments WHERE run=?", arguments: [runKey])
        try db.execute(sql: "DELETE FROM voiceRejections WHERE run=?", arguments: [runKey])

        // Keep `people` rows still referenced by other (historical/cut) runs of this meeting.
        var keptPeopleIDs = Set(try String.fetchAll(db, sql: """
            SELECT DISTINCT a.person FROM assignments a
            JOIN people p ON p.id = a.person
            WHERE p.meeting = ? AND a.run != ?
            """, arguments: [recordingKey, runKey]))
        if try db.tableExists("cut_assignments") {
            let cutRefs = try String.fetchAll(db, sql: """
                SELECT DISTINCT ca.person FROM cut_assignments ca
                JOIN people p ON p.id = ca.person
                WHERE p.meeting = ?
                """, arguments: [recordingKey])
            keptPeopleIDs.formUnion(cutRefs)
        }

        let existingPeople = try Row.fetchAll(db, sql: "SELECT id, name, externalID FROM people WHERE meeting=?",
                                              arguments: [recordingKey])
        var keptPeopleByID: [String: (name: String, externalID: String?)] = [:]
        for row in existingPeople {
            let id: String = row["id"]
            if keptPeopleIDs.contains(id) {
                keptPeopleByID[id] = (row["name"], row["externalID"])
            } else {
                try db.execute(sql: "DELETE FROM people WHERE id=?", arguments: [id])
            }
        }

        let (remappedPeople, remappedAssignments, remappedRejections) = try remapAssignedIDs(
            people: people,
            assignments: assignments,
            rejections: rejections,
            in: db
        )

        // Avoid primary-key collisions with kept historical `people` rows: reuse when identical,
        // or allocate a fresh local UUID when the kept row differs.
        var personIDCollisionMap: [String: String] = [:]
        var peopleToInsert: [SyncRow] = []
        for var row in remappedPeople {
            guard let id = row["id"]?.stringValue else { continue }
            if let kept = keptPeopleByID[id] {
                let incomingName = row["name"]?.stringValue ?? ""
                let incomingExt = row["externalID"]?.stringValue
                if kept.name == incomingName && kept.externalID == incomingExt {
                    continue
                }
                let freshID = UUID().uuidString
                personIDCollisionMap[id] = freshID
                row["id"] = .string(freshID)
                peopleToInsert.append(row)
            } else {
                peopleToInsert.append(row)
            }
        }
        let finalAssignments: [SyncRow] = personIDCollisionMap.isEmpty ? remappedAssignments : remappedAssignments.map { row in
            var copy = row
            if let pid = copy["person"]?.stringValue, let mapped = personIDCollisionMap[pid] {
                copy["person"] = .string(mapped)
            }
            return copy
        }

        if !peopleToInsert.isEmpty {
            try insertFilteredRows(peopleToInsert, into: "people", in: db)
        }
        if !finalAssignments.isEmpty {
            try insertFilteredRows(finalAssignments, into: "assignments", in: db)
        }
        if !remappedRejections.isEmpty {
            try insertFilteredRows(remappedRejections, into: "voiceRejections", in: db)
        }
    }

    /// True when `effective` matches `existingLocal` on all non-speaker, non-fingerprint tables
    /// directly, OR after projecting the exact subset of local `parts` absent from `effective` as
    /// unreadable gaps (handles a peer returning speaker edits for a meeting whose WAV was deleted
    /// without `packedAudio` on the origin Mac).
    private static func matchesSameRunContentOrUnreadableProjection(
        existingLocal: SyncRecordingSnapshot,
        effective: SyncRecordingSnapshot,
        recordingID: UUID,
        localWriter: String?,
        in db: Database
    ) throws -> Bool {
        if snapshotsEquivalent(existingLocal, effective, tables: nonSpeakerExportedRecordingTables, in: db) {
            return true
        }
        let localParts = existingLocal.tables["parts"] ?? []
        let incomingParts = effective.tables["parts"] ?? []
        guard incomingParts.count < localParts.count else { return false }

        func partKey(_ row: SyncRow) -> SyncUnreadablePart? {
            guard let rawCh = row["channel"]?.stringValue,
                  let ch = Channel(rawValue: rawCh),
                  let num = row["number"]?.int64Value.map(Int.init) else { return nil }
            return SyncUnreadablePart(channel: ch, number: num)
        }

        let localKeys = Set(localParts.compactMap(partKey))
        let incomingKeys = Set(incomingParts.compactMap(partKey))
        guard incomingKeys.isSubset(of: localKeys) else { return false }
        let missingParts = localKeys.subtracting(incomingKeys)
        guard !missingParts.isEmpty else { return false }

        guard let projected = try? exportSyncRecording(
            recordingID,
            unreadableParts: missingParts,
            writer: localWriter,
            in: db
        ) else { return false }
        return snapshotsEquivalent(projected, effective, tables: nonSpeakerExportedRecordingTables, in: db)
    }

    private static func pruneInvalidVoiceFingerprints(meetingID: UUID,
                                                      runUUID: UUID,
                                                      acceptedModelVersion: String,
                                                      audioRoot: URL,
                                                      in db: Database) throws {
        guard try db.tableExists("voiceFingerprints") else { return }
        let desired = try MeetingStore.desiredFingerprintInputHashes(
            in: db,
            meeting: meetingID,
            run: runUUID,
            audioRoot: audioRoot
        )
        let runKey = runUUID.uuidString
        for row in try Row.fetchAll(db, sql: "SELECT voice, modelVersion, inputHash FROM voiceFingerprints WHERE run=?",
                                    arguments: [runKey]) {
            let voice: Int = row["voice"]
            let model: String = row["modelVersion"]
            let hash: String = row["inputHash"]
            if model == acceptedModelVersion && desired[voice] != hash {
                try db.execute(sql: "DELETE FROM voiceFingerprints WHERE run=? AND voice=?",
                               arguments: [runKey, voice])
            }
        }
    }

    private static func localHasUnsentDiffComparedToIncoming(existingLocal: SyncRecordingSnapshot?,
                                                             incoming: SyncRecordingSnapshot,
                                                             incomingFingerprints: SyncRecordingFingerprints,
                                                             acceptedModelVersion: String,
                                                             in db: Database) throws -> (speakersDiffer: Bool, needsUpload: Bool) {
        guard let existingLocal else { return (false, false) }
        let localRunID = existingLocal.tables["runs"]?.first?["id"]?.stringValue
        let incomingRunID = incoming.tables["runs"]?.first?["id"]?.stringValue
        if localRunID != incomingRunID {
            return (true, true)
        }
        let localFP = try fingerprints(for: existingLocal, in: db)
        let speakersDiffer = localFP.assignmentsSHA256 != incomingFingerprints.assignmentsSHA256
        if speakersDiffer {
            return (true, true)
        }
        let incomingOtherModels = Set((incoming.tables["voiceFingerprints"] ?? []).compactMap { row -> Int64? in
            guard let model = row["modelVersion"]?.stringValue, model != acceptedModelVersion else { return nil }
            return row["voice"]?.int64Value
        })
        var incomingSameModel: [Int64: SyncRow] = [:]
        for row in incoming.tables["voiceFingerprints"] ?? [] {
            guard row["modelVersion"]?.stringValue == acceptedModelVersion,
                  let voice = row["voice"]?.int64Value else { continue }
            incomingSameModel[voice] = row
        }
        for row in existingLocal.tables["voiceFingerprints"] ?? [] {
            guard row["modelVersion"]?.stringValue == acceptedModelVersion,
                  let voice = row["voice"]?.int64Value else { continue }
            if let incomingRow = incomingSameModel[voice] {
                if !voiceFingerprintsEqual(row, incomingRow) { return (false, true) }
            } else if !incomingOtherModels.contains(voice) {
                return (false, true)
            }
        }
        return (false, false)
    }

    private struct LocalRunSpeakerEdits {
        struct PersonInfo {
            let id: String
            let name: String
            let externalID: String?

            var digest: String {
                MeetingDatabase.personEditDigest(name: name, externalID: externalID)
            }
        }
        struct StampedGroup {
            let person: PersonInfo
            let editedAt: Int64?
            let writer: String?

            var stamp: SpeakerEditStamp {
                SpeakerEditStamp(editedAt: editedAt, writer: writer ?? "", tieBreaker: person.digest)
            }
        }
        struct StampedRejection {
            let voice: Int
            let externalID: String
            let editedAt: Int64?
            let writer: String?
        }
        struct Utterance {
            let turn: Turn
            let ordinals: [Int]
            let words: [(span: Span, text: String)]
        }
        struct LineEdit {
            let words: [(span: Span, text: String)]
            let utteranceSpan: Span
            let isWholeTurn: Bool
            let person: PersonInfo
            let editedAt: Int64?
            let writer: String?
        }
        let turns: [Turn]
        let utterances: [Utterance]
        let peopleByID: [String: PersonInfo]
        let groupAssignments: [Int: StampedGroup]
        let lineEdits: [LineEdit]
        let voiceRejections: [StampedRejection]
    }

    private static func personEditDigest(name: String, externalID: String?) -> String {
        let raw = externalID.map { "ext:\($0)" } ?? "name:\(name)"
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func lineEditDigest(words: [(span: Span, text: String)], personDigest: String) -> String {
        let joined = words.map { "\($0.span.startUS):\($0.span.endUS):\($0.text)" }.joined(separator: "\u{1f}")
        let raw = "\(personDigest)|\(joined)"
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func voiceRejectionDigest(voice: Int, externalID: String) -> String {
        let raw = "\(voice):\(externalID)"
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func remoteTurnWordRanges(turns: [Turn], remote: [TranscriptLines.NumberedWord]) -> [(turn: Turn, ordinals: [Int])] {
        let remoteTurns = turns.filter { $0.channel == .remote }.sorted { lhs, rhs in
            if lhs.span.startUS != rhs.span.startUS { return lhs.span.startUS < rhs.span.startUS }
            return lhs.id < rhs.id
        }
        var starts: [(turn: Turn, start: Int)] = []
        for turn in remoteTurns {
            if turn.id.hasPrefix("remote-"), let ordinal = Int(turn.id.dropFirst("remote-".count)) {
                starts.append((turn, ordinal))
            }
        }
        starts.sort { $0.start < $1.start }
        var result: [(turn: Turn, ordinals: [Int])] = []
        for (index, item) in starts.enumerated() {
            let nextStart = index + 1 < starts.count ? starts[index + 1].start : Int.max
            let ordinals = remote.compactMap { entry -> Int? in
                guard entry.number >= item.start && entry.number < nextStart else { return nil }
                return entry.number
            }
            if !ordinals.isEmpty {
                result.append((item.turn, ordinals))
            }
        }
        return result
    }

    /// Computes unedited remote utterances split at `recordingJoins` boundaries (matching `MeetingStore.readLines`),
    /// so continuation boundaries without long pauses keep the preceding utterance's exact span and words.
    private static func uneditedRemoteUtterances(key: ReviewKey,
                                                 sourceTurns: [Turn],
                                                 remoteWords: [TranscriptLines.NumberedWord],
                                                 in db: Database) throws -> [LocalRunSpeakerEdits.Utterance] {
        let run = key.runID.uuidString
        let echo = try String.fetchOne(db, sql: "SELECT echo FROM runs WHERE id=?", arguments: [run])
        let micWords = try MeetingStore.numberedWords(db, run: run, channel: echo?.isEmpty == false ? "micClean" : "mic")
        let boundaries = try Int64.fetchAll(db, sql: """
            SELECT j.offsetUS FROM recordingJoins j JOIN runs r ON r.id=j.run
            WHERE r.meeting=? AND r.publication <= coalesce((SELECT publication FROM runs WHERE id=?), r.publication)
            ORDER BY j.offsetUS
            """, arguments: [key.meetingID.uuidString, run])
        let rendered = TranscriptLines.build(
            turns: sourceTurns,
            microphone: micWords,
            remote: remoteWords,
            corrections: [],
            boundaries: boundaries
        )
        let wordsByNumber = Dictionary(uniqueKeysWithValues: remoteWords.map { ($0.number, $0.word) })
        return rendered.lines.filter { $0.channel == .remote }.compactMap { line in
            let words = line.words.compactMap { num -> (span: Span, text: String)? in
                guard let w = wordsByNumber[num] else { return nil }
                return (w.span, w.text)
            }
            guard !words.isEmpty, words.count == line.words.count else { return nil }
            return LocalRunSpeakerEdits.Utterance(turn: line.turn, ordinals: line.words, words: words)
        }
    }

    /// Extracts final effective per-word person overrides after applying all corrections in order,
    /// discarding overwritten history entries (Finding 4).
    private static func effectiveLineOverrideRuns(remoteWords: [TranscriptLines.NumberedWord],
                                                  authors: [TranscriptLines.Author]) -> [(ordinals: [Int], personID: String)] {
        guard remoteWords.count == authors.count else { return [] }
        var runs: [(ordinals: [Int], personID: String)] = []
        var currentOrdinals: [Int] = []
        var currentPerson: String?
        for (entry, author) in zip(remoteWords, authors) {
            if case .person(let personID) = author {
                if currentPerson == personID {
                    currentOrdinals.append(entry.number)
                } else {
                    if let prev = currentPerson, !currentOrdinals.isEmpty {
                        runs.append((currentOrdinals, prev))
                    }
                    currentPerson = personID
                    currentOrdinals = [entry.number]
                }
            } else {
                if let prev = currentPerson, !currentOrdinals.isEmpty {
                    runs.append((currentOrdinals, prev))
                }
                currentPerson = nil
                currentOrdinals = []
            }
        }
        if let prev = currentPerson, !currentOrdinals.isEmpty {
            runs.append((currentOrdinals, prev))
        }
        return runs
    }

    private static func captureLocalSpeakerEdits(meetingID: UUID,
                                                 runID: UUID,
                                                 lastAccepted: SyncRecordingFingerprints?,
                                                 fallbackWriter: String? = nil,
                                                 in db: Database) throws -> LocalRunSpeakerEdits {
        let key = ReviewKey(meetingID: meetingID, runID: runID)
        let run = runID.uuidString
        let turns = try MeetingStore.sourceTurns(key, db)
        let words = try MeetingStore.numberedWords(db, run: run, channel: "remote")
        let wordsByNumber = Dictionary(uniqueKeysWithValues: words.map { ($0.number, $0.word) })
        let utterances = try uneditedRemoteUtterances(key: key, sourceTurns: turns, remoteWords: words, in: db)
        let utteranceByOrdinals: [[Int]: LocalRunSpeakerEdits.Utterance] = Dictionary(
            utterances.map { ($0.ordinals, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var peopleByID: [String: LocalRunSpeakerEdits.PersonInfo] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id, name, externalID FROM people WHERE meeting=?", arguments: [meetingID.uuidString]) {
            let id: String = row["id"]
            peopleByID[id] = LocalRunSpeakerEdits.PersonInfo(id: id, name: row["name"], externalID: row["externalID"])
        }

        let acceptedGroups = lastAccepted?.groupAssignmentDigests
        var groupAssignments: [Int: LocalRunSpeakerEdits.StampedGroup] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT voice, person, editedAt, writer FROM assignments WHERE run=? AND voice IS NOT NULL ORDER BY id", arguments: [run]) {
            if let voice: Int = row["voice"], let person = peopleByID[row["person"] as String] {
                let rowWriter = (row["writer"] as String?).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackWriter
                groupAssignments[voice] = LocalRunSpeakerEdits.StampedGroup(
                    person: person,
                    editedAt: row["editedAt"],
                    writer: rowWriter
                )
            }
        }
        if let acceptedGroups {
            groupAssignments = groupAssignments.filter { voice, entry in
                acceptedGroups[String(voice)] != entry.person.digest
            }
        }

        let acceptedLines = lastAccepted?.lineEditDigests.map(Set.init)
        let corrections = try MeetingStore.corrections(db, run: run, turns: turns, lastRemote: words.last?.number)
        var lineStampsByID: [Int64: (editedAt: Int64?, writer: String?)] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id, editedAt, writer FROM assignments WHERE run=? AND turn IS NOT NULL",
                                    arguments: [run]) {
            let rowWriter = (row["writer"] as String?).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackWriter
            lineStampsByID[row["id"]] = (row["editedAt"], rowWriter)
        }
        var editsState = TranscriptLines.RemoteEdits(turns: turns, remote: words)
        var lastIDByOrdinal: [Int: Int64] = [:]
        for (id, correction) in corrections {
            let applied = editsState.apply(correction)
            for ord in applied { lastIDByOrdinal[ord] = id }
        }
        // Compute final effective per-word person overrides, split at utterance boundaries so
        // adjacent whole-utterance edits match independently and overwritten history is ignored.
        var lineEdits: [LocalRunSpeakerEdits.LineEdit] = []
        let utteranceByOrdinal: [Int: Int] = {
            var map: [Int: Int] = [:]
            for (idx, utt) in utterances.enumerated() {
                for ord in utt.ordinals { map[ord] = idx }
            }
            return map
        }()
        for rawRun in effectiveLineOverrideRuns(remoteWords: words, authors: editsState.authors) {
            guard let person = peopleByID[rawRun.personID] else { continue }
            var subRuns: [[Int]] = []
            var current: [Int] = []
            var currentUtt: Int?
            for ord in rawRun.ordinals {
                let uttIdx = utteranceByOrdinal[ord]
                if !current.isEmpty && uttIdx != currentUtt {
                    subRuns.append(current)
                    current = []
                }
                current.append(ord)
                currentUtt = uttIdx
            }
            if !current.isEmpty { subRuns.append(current) }

            for selected in subRuns {
                let matchedWords = selected.compactMap { num -> (span: Span, text: String)? in
                    guard let w = wordsByNumber[num] else { return nil }
                    return (w.span, w.text)
                }
                guard !matchedWords.isEmpty else { continue }
                if let acceptedLines, acceptedLines.contains(lineEditDigest(words: matchedWords, personDigest: person.digest)) {
                    continue
                }
                let wholeUtterance = utteranceByOrdinals[selected]
                let span: Span
                if let wholeUtterance {
                    span = wholeUtterance.turn.span
                } else if let computed = Span(matchedWords.first!.span.startUS, matchedWords.last!.span.endUS) {
                    span = computed
                } else {
                    continue
                }
                let maxID = selected.compactMap { lastIDByOrdinal[$0] }.max()
                let stamp = maxID.flatMap { lineStampsByID[$0] }
                lineEdits.append(LocalRunSpeakerEdits.LineEdit(
                    words: matchedWords,
                    utteranceSpan: span,
                    isWholeTurn: wholeUtterance != nil,
                    person: person,
                    editedAt: stamp?.editedAt,
                    writer: stamp?.writer
                ))
            }
        }

        let acceptedRejections = lastAccepted?.voiceRejectionDigests.map(Set.init)
        let rejections = try Row.fetchAll(db, sql: """
            SELECT vr.voice, vr.externalID, vr.editedAt, vr.writer FROM voiceRejections vr
            WHERE vr.run=? AND \(MeetingStore.activeVoiceRejectionSQL)
            ORDER BY vr.id
            """, arguments: [run]).compactMap { row -> LocalRunSpeakerEdits.StampedRejection? in
                let voice: Int = row["voice"]
                let externalID: String = row["externalID"]
                if let acceptedRejections, acceptedRejections.contains(voiceRejectionDigest(voice: voice, externalID: externalID)) {
                    return nil
                }
                let rowWriter = (row["writer"] as String?).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackWriter
                return LocalRunSpeakerEdits.StampedRejection(
                    voice: voice,
                    externalID: externalID,
                    editedAt: row["editedAt"],
                    writer: rowWriter
                )
            }

        return LocalRunSpeakerEdits(
            turns: turns,
            utterances: utterances,
            peopleByID: peopleByID,
            groupAssignments: groupAssignments,
            lineEdits: lineEdits,
            voiceRejections: rejections
        )
    }

    private static func captureSnapshotSpeakerEdits(from snapshot: SyncRecordingSnapshot,
                                                    lastAccepted: SyncRecordingFingerprints?,
                                                    fallbackWriter: String?) -> LocalRunSpeakerEdits {
        let context = snapshotRemoteContext(from: snapshot)
        var peopleByID: [String: LocalRunSpeakerEdits.PersonInfo] = [:]
        for row in snapshot.tables["people"] ?? [] {
            guard let id = row["id"]?.stringValue else { continue }
            peopleByID[id] = LocalRunSpeakerEdits.PersonInfo(
                id: id,
                name: row["name"]?.stringValue ?? "",
                externalID: row["externalID"]?.stringValue
            )
        }

        let utterances: [LocalRunSpeakerEdits.Utterance] = {
            let micChannel = (snapshot.tables["runs"]?.first?["echo"]?.stringValue?.isEmpty == false) ? "micClean" : "mic"
            let micWords: [TranscriptLines.NumberedWord] = (snapshot.tables["words"] ?? [])
                .compactMap { row -> TranscriptLines.NumberedWord? in
                    guard row["channel"]?.stringValue == micChannel,
                          let ordinal = row["ordinal"]?.int64Value,
                          let text = row["text"]?.stringValue,
                          let startUS = row["startUS"]?.int64Value,
                          let endUS = row["endUS"]?.int64Value,
                          let span = Span(startUS, endUS) else { return nil }
                    return TranscriptLines.NumberedWord(number: Int(ordinal), word: TimedWord(text: text, span: span))
                }
                .sorted { $0.number < $1.number }
            let boundaries = (snapshot.tables["recordingJoins"] ?? []).compactMap { $0["offsetUS"]?.int64Value }.sorted()
            let rendered = TranscriptLines.build(
                turns: context.turns,
                microphone: micWords,
                remote: context.remoteWords,
                corrections: [],
                boundaries: boundaries
            )
            return rendered.lines.filter { $0.channel == .remote }.compactMap { line in
                let words = line.words.compactMap { num -> (span: Span, text: String)? in
                    guard let w = context.wordsByNumber[num] else { return nil }
                    return (w.span, w.text)
                }
                guard !words.isEmpty, words.count == line.words.count else { return nil }
                return LocalRunSpeakerEdits.Utterance(turn: line.turn, ordinals: line.words, words: words)
            }
        }()
        let utteranceByOrdinals: [[Int]: LocalRunSpeakerEdits.Utterance] = Dictionary(
            utterances.map { ($0.ordinals, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        let sortedAssignments = (snapshot.tables["assignments"] ?? []).sorted {
            ($0["id"]?.int64Value ?? 0) < ($1["id"]?.int64Value ?? 0)
        }
        let acceptedGroups = lastAccepted?.groupAssignmentDigests
        var groupAssignments: [Int: LocalRunSpeakerEdits.StampedGroup] = [:]
        var latestGroupExternalByVoice: [Int: String] = [:]
        for row in sortedAssignments {
            guard let voice = row["voice"]?.int64Value.map(Int.init),
                  let personID = row["person"]?.stringValue,
                  let person = peopleByID[personID] else { continue }
            let rowWriter = row["writer"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackWriter
            groupAssignments[voice] = LocalRunSpeakerEdits.StampedGroup(
                person: person,
                editedAt: row["editedAt"]?.int64Value,
                writer: rowWriter
            )
            if let ext = person.externalID {
                latestGroupExternalByVoice[voice] = ext
            } else {
                latestGroupExternalByVoice.removeValue(forKey: voice)
            }
        }
        if let acceptedGroups {
            groupAssignments = groupAssignments.filter { voice, entry in
                acceptedGroups[String(voice)] != entry.person.digest
            }
        }

        let acceptedLines = lastAccepted?.lineEditDigests.map(Set.init)
        var assignmentStampByID: [Int64: (editedAt: Int64?, writer: String?)] = [:]
        for row in sortedAssignments {
            if let id = row["id"]?.int64Value {
                let rowWriter = row["writer"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackWriter
                assignmentStampByID[id] = (row["editedAt"]?.int64Value, rowWriter)
            }
        }
        var lineEdits: [LocalRunSpeakerEdits.LineEdit] = []
        for subRun in effectiveLineSubRuns(sortedAssignments: sortedAssignments, context: context) {
            guard let person = peopleByID[subRun.personID] else { continue }
            let matchedWords = subRun.ordinals.compactMap { num -> (span: Span, text: String)? in
                guard let w = context.wordsByNumber[num] else { return nil }
                return (w.span, w.text)
            }
            guard !matchedWords.isEmpty else { continue }
            if let acceptedLines, acceptedLines.contains(lineEditDigest(words: matchedWords, personDigest: person.digest)) {
                continue
            }
            let wholeUtterance = utteranceByOrdinals[subRun.ordinals]
            let span: Span
            if let wholeUtterance {
                span = wholeUtterance.turn.span
            } else if let computed = Span(matchedWords.first!.span.startUS, matchedWords.last!.span.endUS) {
                span = computed
            } else {
                continue
            }
            let stamp = assignmentStampByID[subRun.lastID]
            lineEdits.append(LocalRunSpeakerEdits.LineEdit(
                words: matchedWords,
                utteranceSpan: span,
                isWholeTurn: wholeUtterance != nil,
                person: person,
                editedAt: stamp?.editedAt,
                writer: stamp?.writer
            ))
        }

        let acceptedRejections = lastAccepted?.voiceRejectionDigests.map(Set.init)
        let rejections = (snapshot.tables["voiceRejections"] ?? [])
            .sorted { ($0["id"]?.int64Value ?? 0) < ($1["id"]?.int64Value ?? 0) }
            .compactMap { row -> LocalRunSpeakerEdits.StampedRejection? in
                guard let voice = row["voice"]?.int64Value.map(Int.init),
                      let externalID = row["externalID"]?.stringValue else { return nil }
                if latestGroupExternalByVoice[voice] == externalID { return nil }
                if let acceptedRejections, acceptedRejections.contains(voiceRejectionDigest(voice: voice, externalID: externalID)) {
                    return nil
                }
                let rowWriter = row["writer"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackWriter
                return LocalRunSpeakerEdits.StampedRejection(
                    voice: voice,
                    externalID: externalID,
                    editedAt: row["editedAt"]?.int64Value,
                    writer: rowWriter
                )
            }

        return LocalRunSpeakerEdits(
            turns: context.turns,
            utterances: utterances,
            peopleByID: peopleByID,
            groupAssignments: groupAssignments,
            lineEdits: lineEdits,
            voiceRejections: rejections
        )
    }

    private static func utterancesMatch(_ lhs: LocalRunSpeakerEdits.Utterance, _ rhs: LocalRunSpeakerEdits.Utterance) -> Bool {
        guard lhs.turn.span == rhs.turn.span, lhs.words.count == rhs.words.count else { return false }
        for (l, r) in zip(lhs.words, rhs.words) {
            if l.span != r.span || l.text != r.text { return false }
        }
        return true
    }

    @discardableResult
    private static func replayLocalSpeakerEdits(_ edits: LocalRunSpeakerEdits,
                                                onto newKey: ReviewKey,
                                                before limit: Int64,
                                                mergePolicy: SyncSpeakerMergePolicy = .preserveLocal,
                                                in db: Database) throws -> Bool {
        let meeting = newKey.meetingID.uuidString
        let run = newKey.runID.uuidString
        let targetTurns = try MeetingStore.sourceTurns(newKey, db)
        let targetWords = try MeetingStore.numberedWords(db, run: run, channel: "remote")
        let targetUtterances = try uneditedRemoteUtterances(key: newKey, sourceTurns: targetTurns, remoteWords: targetWords, in: db)
        var appliedAny = false

        var existingTargetGroupByVoice: [Int: (digest: String, stamp: SpeakerEditStamp)] = [:]
        if mergePolicy == .lastWriteWins {
            var targetPeopleDigests: [String: String] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT id, name, externalID FROM people WHERE meeting=?", arguments: [meeting]) {
                let id: String = row["id"]
                targetPeopleDigests[id] = personEditDigest(name: row["name"], externalID: row["externalID"])
            }
            for row in try Row.fetchAll(db, sql: "SELECT voice, person, editedAt, writer FROM assignments WHERE run=? AND voice IS NOT NULL ORDER BY id",
                                        arguments: [run]) {
                if let voice: Int = row["voice"],
                   let digest = targetPeopleDigests[row["person"] as String] {
                    existingTargetGroupByVoice[voice] = (
                        digest: digest,
                        stamp: SpeakerEditStamp(
                            editedAt: row["editedAt"],
                            writer: (row["writer"] as String?) ?? "",
                            tieBreaker: digest
                        )
                    )
                }
            }
        }

        func ensurePerson(_ info: LocalRunSpeakerEdits.PersonInfo) throws -> String {
            if let ext = info.externalID,
               let existing = try String.fetchOne(db, sql: "SELECT id FROM people WHERE meeting=? AND externalID=? LIMIT 1",
                                                  arguments: [meeting, ext]) {
                return existing
            }
            if try Int.fetchOne(db, sql: "SELECT 1 FROM people WHERE id=?", arguments: [info.id]) != nil {
                return info.id
            }
            let id = UUID().uuidString
            try db.execute(sql: "INSERT INTO people(id, meeting, name, externalID) VALUES (?, ?, ?, ?)",
                           arguments: [id, meeting, info.name, info.externalID])
            return id
        }

        func insertLineOverride(ordinals: [Int], person: LocalRunSpeakerEdits.PersonInfo,
                                editedAt: Int64?, writer: String?) throws {
            guard let first = ordinals.first, let last = ordinals.last else { return }
            let personID = try ensurePerson(person)
            let selected = try JSONEncoder().encode(ordinals)
            try db.execute(sql: """
                INSERT INTO assignments(id, run, turn, lastWord, person, transferred, selectedWords, editedAt, writer)
                VALUES (\(MeetingStore.nextAssignment), ?, ?, ?, ?, 1, ?, ?, ?)
                """, arguments: [run, "remote-\(first)", last, personID, selected, editedAt, writer])
            if person.externalID != nil {
                try db.execute(sql: "UPDATE people SET linkedAtAssignment=? WHERE id=? AND linkedAtAssignment IS NULL",
                               arguments: [db.lastInsertedRowID, personID])
            }
            appliedAny = true
        }

        // Transfer group assignments and voice rejections via AssignmentTransfer, stopping at the
        // first continuation join boundary so longer continuations still match prior voices (AC1).
        // Never allow a modified utterance to inherit a local group name: only transfer a blanket
        // group assignment when every pre-limit utterance of that voice kept identical words & timing;
        // otherwise transfer the local name only onto the unchanged utterances as line overrides.
        let groupMap = edits.groupAssignments.mapValues(\.person.id)
        let transfer = AssignmentTransfer(from: edits.turns, to: targetTurns, groups: groupMap, before: limit)
        var fallbackGroupLineEdits: [LocalRunSpeakerEdits.LineEdit] = []
        for (oldVoice, entry) in edits.groupAssignments.sorted(by: { $0.key < $1.key }) {
            let info = entry.person
            let oldGroupUtterances = edits.utterances.filter { utt in
                utt.turn.span.startUS < limit && utt.turn.speaker == .remote(oldVoice)
            }
            if let newVoice = transfer.voiceMap[oldVoice], !oldGroupUtterances.isEmpty {
                let newGroupUtterances = targetUtterances.filter { utt in
                    utt.turn.span.startUS < limit && utt.turn.speaker == .remote(newVoice)
                }
                let allUtterancesUnchanged = oldGroupUtterances.count == newGroupUtterances.count
                    && zip(oldGroupUtterances, newGroupUtterances).allSatisfy(utterancesMatch)
                if allUtterancesUnchanged {
                    if mergePolicy == .lastWriteWins,
                       let existing = existingTargetGroupByVoice[newVoice],
                       existing.digest == info.digest || existing.stamp > entry.stamp {
                        continue
                    }
                    let personID = try ensurePerson(info)
                    try db.execute(sql: """
                        INSERT INTO assignments(id, run, voice, turn, person, transferred, editedAt, writer)
                        VALUES (\(MeetingStore.nextAssignment), ?, ?, NULL, ?, 1, ?, ?)
                        """, arguments: [run, newVoice, personID, entry.editedAt, entry.writer])
                    if info.externalID != nil {
                        try db.execute(sql: "UPDATE people SET linkedAtAssignment=? WHERE id=? AND linkedAtAssignment IS NULL",
                                       arguments: [db.lastInsertedRowID, personID])
                    }
                    appliedAny = true
                    continue
                }
            }
            // Some utterances of this group changed words/time (or voice mapping did not hold):
            // carry the local name strictly onto individual utterances whose words & timing did not change.
            for utt in oldGroupUtterances {
                fallbackGroupLineEdits.append(LocalRunSpeakerEdits.LineEdit(
                    words: utt.words,
                    utteranceSpan: utt.turn.span,
                    isWholeTurn: true,
                    person: info,
                    editedAt: entry.editedAt,
                    writer: entry.writer
                ))
            }
        }
        for rejection in edits.voiceRejections {
            guard let newVoice = transfer.voiceMap[rejection.voice] else { continue }
            try db.execute(sql: """
                INSERT OR IGNORE INTO voiceRejections(id, run, voice, externalID, transferred, editedAt, writer)
                VALUES (\(MeetingStore.nextAssignment), ?, ?, ?, 1, ?, ?)
                """, arguments: [run, newVoice, rejection.externalID, rejection.editedAt, rejection.writer])
            if db.changesCount > 0 { appliedAny = true }
        }

        // Capture incoming manual line overrides on the new run so fallback group names never
        // overwrite a manual per-line assignment from the incoming run (line > group invariant).
        let incomingCorrections = try MeetingStore.corrections(db, run: run, turns: targetTurns, lastRemote: targetWords.last?.number)
        var incomingEditsState = TranscriptLines.RemoteEdits(turns: targetTurns, remote: targetWords)
        for (_, correction) in incomingCorrections {
            _ = incomingEditsState.apply(correction)
        }
        var incomingOverriddenOrdinals = Set<Int>()
        for (entry, author) in zip(targetWords, incomingEditsState.authors) {
            if case .person = author { incomingOverriddenOrdinals.insert(entry.number) }
        }

        // Transfer line overrides (fallback group utterances first, explicit line overrides second so
        // line edits always take precedence over group names) ONLY when words & timing did not change (AC1).
        let allLineEdits: [(edit: LocalRunSpeakerEdits.LineEdit, isGroupFallback: Bool)] =
            fallbackGroupLineEdits.map { ($0, true) } + edits.lineEdits.map { ($0, false) }
        guard !allLineEdits.isEmpty, !targetWords.isEmpty else { return appliedAny }
        for (lineEdit, isGroupFallback) in allLineEdits {
            let count = lineEdit.words.count
            guard count > 0, targetWords.count >= count else { continue }
            var matched: [Int]?
            for startIdx in 0...(targetWords.count - count) {
                let firstOrdinal = targetWords[startIdx].number
                var exactMatch = true
                for offset in 0..<count {
                    let candidate = targetWords[startIdx + offset]
                    let expected = lineEdit.words[offset]
                    if candidate.number != firstOrdinal + offset
                        || candidate.word.span != expected.span
                        || candidate.word.text != expected.text {
                        exactMatch = false
                        break
                    }
                }
                guard exactMatch else { continue }
                let matchedOrdinals = (0..<count).map { targetWords[startIdx + $0].number }
                let matchedSet = Set(matchedOrdinals)
                if isGroupFallback && !matchedSet.isDisjoint(with: incomingOverriddenOrdinals) {
                    continue
                }
                // Ensure no extra remote word overlaps the utterance time span.
                let hasExtraOverlap = targetWords.contains { entry in
                    !matchedSet.contains(entry.number)
                        && entry.word.span.startUS < lineEdit.utteranceSpan.endUS
                        && entry.word.span.endUS > lineEdit.utteranceSpan.startUS
                }
                guard !hasExtraOverlap else { continue }
                // For whole-utterance assignments, ensure the boundary-split target utterance itself
                // kept identical time and words (Finding 3: respects recordingJoins boundaries!).
                if lineEdit.isWholeTurn {
                    guard let containing = targetUtterances.first(where: { $0.ordinals.contains(firstOrdinal) }),
                          containing.turn.span == lineEdit.utteranceSpan,
                          containing.ordinals == matchedOrdinals else {
                        continue
                    }
                }
                matched = matchedOrdinals
                break
            }
            if let matched {
                try insertLineOverride(
                    ordinals: matched,
                    person: lineEdit.person,
                    editedAt: lineEdit.editedAt,
                    writer: lineEdit.writer
                )
            }
        }
        return appliedAny
    }

    static func mergeRetiredSplitChildSpeakers(
        _ childSnapshot: SyncRecordingSnapshot,
        into parentRecordingID: UUID,
        personIDRemap: [String: String] = [:],
        childLastAccepted: SyncRecordingFingerprints? = nil,
        localWriter: String? = nil,
        in db: Database
    ) throws -> Bool {
        let parentKey = parentRecordingID.uuidString
        guard try !hasConflictingJournal(db, meetings: [parentKey]) else {
            throw MeetingAudioError.busy
        }
        guard let parentOutcome = try String.fetchOne(db, sql: "SELECT outcome FROM meetings WHERE id=?", arguments: [parentKey]),
              parentOutcome != "recording" else {
            return false
        }
        guard let childMeetingRow = childSnapshot.tables["meetings"]?.first,
              let childKey = childMeetingRow["id"]?.stringValue,
              let childRunRow = childSnapshot.tables["runs"]?.first,
              let childRunKey = childRunRow["id"]?.stringValue else {
            return false
        }
        let childOutcome = childMeetingRow["outcome"]?.stringValue ?? "saved"
        guard let parentSnapshot = try? exportSyncRecording(parentRecordingID, unreadableParts: [], writer: localWriter, in: db),
              let parentRunKey = parentSnapshot.tables["runs"]?.first?["id"]?.stringValue else {
            return false
        }
        let preparedChild = try prepareIncomingSnapshot(
            childSnapshot,
            recordingKey: childKey,
            runKey: childRunKey,
            outcome: childOutcome,
            personIDRemap: personIDRemap,
            in: db
        )
        let (merged, differsFromWinning) = try mergeLocalSpeakersLWW(
            local: parentSnapshot,
            onto: preparedChild,
            winningIsLocal: true,
            lastAccepted: childLastAccepted,
            localWriter: localWriter,
            recordingKey: parentKey,
            runKey: parentRunKey,
            in: db
        )
        guard differsFromWinning else { return false }
        try applyInPlaceSpeakerTables(
            people: merged.tables["people"] ?? [],
            assignments: merged.tables["assignments"] ?? [],
            rejections: merged.tables["voiceRejections"] ?? [],
            recordingKey: parentKey,
            runKey: parentRunKey,
            in: db
        )
        return true
    }

    private static func prepareIncomingSnapshot(_ snapshot: SyncRecordingSnapshot,
                                                recordingKey: String,
                                                runKey: String,
                                                outcome: String,
                                                personIDRemap: [String: String],
                                                in db: Database) throws -> SyncRecordingSnapshot {
        var tables: [String: [SyncRow]] = [:]
        tables["meetings"] = [["id": .string(recordingKey), "outcome": .string(outcome)]]

        var run = snapshot.tables["runs"]![0]
        run["id"] = .string(runKey)
        run["meeting"] = .string(recordingKey)
        run["baseRun"] = .null
        run["status"] = .string("complete")
        run["nextStep"] = .int(Int64(ProcessingStep.allCases.count))
        let publication = max(1, run["publication"]?.int64Value ?? 1)
        run["publication"] = .int(publication)
        tables["runs"] = [try filterColumns(run, for: "runs", in: db)]

        var peopleRows: [SyncRow] = []
        for var row in snapshot.tables["people"] ?? [] {
            if let meeting = row["meeting"]?.stringValue, meeting != recordingKey {
                throw MeetingAudioError.invalidBuffer
            }
            row["meeting"] = .string(recordingKey)
            if let external = row["externalID"]?.stringValue, let mapped = personIDRemap[external] {
                row["externalID"] = .string(mapped)
            }
            peopleRows.append(try filterColumns(row, for: "people", in: db))
        }
        tables["people"] = peopleRows.sorted { ($0["id"]?.stringValue ?? "") < ($1["id"]?.stringValue ?? "") }

        for table in syncTables + ["recordingJoins", "voiceFingerprints"] {
            let incoming = snapshot.tables[table] ?? []
            var cleaned: [SyncRow] = []
            for var row in incoming {
                if meetingKeyedSyncTables.contains(table) {
                    if let meeting = row["meeting"]?.stringValue, meeting != recordingKey {
                        throw MeetingAudioError.invalidBuffer
                    }
                    row["meeting"] = .string(recordingKey)
                    if table == "recordingRanges" {
                        let piece = row["piece"]?.stringValue ?? ""
                        guard piece.isEmpty else { continue }
                        row["piece"] = .string("")
                    }
                } else {
                    if let run = row["run"]?.stringValue, run != runKey {
                        throw MeetingAudioError.invalidBuffer
                    }
                    row["run"] = .string(runKey)
                    if (table == "voiceNames" || table == "voiceRejections"),
                       let external = row["externalID"]?.stringValue, let mapped = personIDRemap[external] {
                        row["externalID"] = .string(mapped)
                    }
                }
                cleaned.append(try filterColumns(row, for: table, in: db))
            }
            tables[table] = cleaned
        }
        return SyncRecordingSnapshot(tables: tables)
    }

    private static func filterColumns(_ row: SyncRow, for table: String, in db: Database) throws -> SyncRow {
        let validColumns = Set(try db.columns(in: table).map(\.name))
        var filtered: SyncRow = [:]
        for (column, value) in row where validColumns.contains(column) {
            filtered[column] = value
        }
        return filtered
    }

    private static func insertFilteredRows(_ rows: [SyncRow], into table: String, in db: Database) throws {
        let validColumns = try db.columns(in: table).map(\.name)
        let validSet = Set(validColumns)
        for row in rows {
            let columns = validColumns.filter { row[$0] != nil && validSet.contains($0) }
            guard !columns.isEmpty else { continue }
            let columnList = columns.joined(separator: ", ")
            let placeholders = Array(repeating: "?", count: columns.count).joined(separator: ", ")
            let arguments = StatementArguments(columns.map { row[$0]!.databaseValue })
            try db.execute(sql: "INSERT INTO \(table)(\(columnList)) VALUES (\(placeholders))", arguments: arguments)
        }
    }

    private struct SyncPartSignature: Equatable {
        let number: Int64
        let startUS: Int64
        let samples: Int64
        let sha256: String
    }

    private static func partSignaturesByChannel(recordingKey: String, in db: Database) throws -> [String: [SyncPartSignature]] {
        var result: [String: [SyncPartSignature]] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT channel, number, startUS, samples, sha256
            FROM parts WHERE meeting=? ORDER BY channel, number
            """, arguments: [recordingKey]) {
            let channel: String = row["channel"]
            result[channel, default: []].append(SyncPartSignature(
                number: row["number"],
                startUS: row["startUS"],
                samples: row["samples"],
                sha256: row["sha256"]
            ))
        }
        return result
    }

    private static func partSignaturesByChannel(from rows: [SyncRow]) -> [String: [SyncPartSignature]] {
        var result: [String: [SyncPartSignature]] = [:]
        for row in rows {
            guard let channel = row["channel"]?.stringValue,
                  let number = row["number"]?.int64Value,
                  let startUS = row["startUS"]?.int64Value,
                  let samples = row["samples"]?.int64Value,
                  let sha256 = row["sha256"]?.stringValue else { continue }
            result[channel, default: []].append(SyncPartSignature(
                number: number,
                startUS: startUS,
                samples: samples,
                sha256: sha256
            ))
        }
        for channel in result.keys {
            result[channel]?.sort { $0.number < $1.number }
        }
        return result
    }

    private static func eraseImportedChildren(recordingKey: String, in db: Database) throws {
        let key: StatementArguments = [recordingKey]
        for table in ["assignments", "voiceRejections", "voiceNames", "voiceGroups", "clippedWords",
                      "turns", "echoParts", "activity", "words", "voiceFingerprints", "reviewEvents",
                      "attempts", "recordingJoins"]
            where try db.tableExists(table) {
            try db.execute(sql: "DELETE FROM \(table) WHERE run IN (SELECT id FROM runs WHERE meeting=?)", arguments: key)
        }
        try db.execute(sql: "DELETE FROM people WHERE meeting=?", arguments: key)
        try db.execute(sql: "DELETE FROM runs WHERE meeting=?", arguments: key)
        for table in ["packedAudio", "meetingTimeline", "gaps", "parts", "tracks", "meetingDevices"]
            where try db.tableExists(table) {
            try db.execute(sql: "DELETE FROM \(table) WHERE meeting=?", arguments: key)
        }
        try db.execute(sql: "DELETE FROM recordingRanges WHERE meeting=? AND piece=''", arguments: key)
    }

    private static func remapAssignedIDs(people: [SyncRow],
                                         assignments: [SyncRow],
                                         rejections: [SyncRow],
                                         in db: Database) throws -> ([SyncRow], [SyncRow], [SyncRow]) {
        // Avoid cross-meeting primary-key collisions on `people.id` (e.g. when speaker rows from a
        // split child are merged onto or imported into the parent while the child still exists in SQLite).
        var collidedPersonIDs: [String: String] = [:]
        var safePeople = people
        var safeAssignments = assignments
        for idx in safePeople.indices {
            guard let pid = safePeople[idx]["id"]?.stringValue,
                  let meeting = safePeople[idx]["meeting"]?.stringValue else { continue }
            let existsInOtherMeeting = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM people WHERE id = ? AND meeting != ? LIMIT 1",
                arguments: [pid, meeting]
            ) != nil
            if existsInOtherMeeting {
                let fresh = collidedPersonIDs[pid] ?? UUID().uuidString
                collidedPersonIDs[pid] = fresh
                safePeople[idx]["id"] = .string(fresh)
            }
        }
        if !collidedPersonIDs.isEmpty {
            for idx in safeAssignments.indices {
                if let pid = safeAssignments[idx]["person"]?.stringValue, let mapped = collidedPersonIDs[pid] {
                    safeAssignments[idx]["person"] = .string(mapped)
                }
            }
        }
        guard !safeAssignments.isEmpty || !rejections.isEmpty else {
            let clearedPeople = safePeople.map { row -> SyncRow in
                var copy = row
                if copy["linkedAtAssignment"] != nil { copy["linkedAtAssignment"] = .null }
                return copy
            }
            return (clearedPeople, [], [])
        }
        let nextBase = try Int64.fetchOne(db, sql: "SELECT \(MeetingStore.nextAssignment)") ?? 1
        return assignIDs(people: safePeople, assignments: safeAssignments, rejections: rejections, startingAt: nextBase)
    }

    private static func assignIDs(people: [SyncRow],
                                  assignments: [SyncRow],
                                  rejections: [SyncRow],
                                  startingAt base: Int64) -> ([SyncRow], [SyncRow], [SyncRow]) {
        let sorted = combinedAssignedEntries(assignments: assignments, rejections: rejections)
        var oldToNew: [Int64: Int64] = [:]
        var assignmentNewIDs: [Int: Int64] = [:]
        var rejectionNewIDs: [Int: Int64] = [:]
        var personAssignmentIDs: [String: [(old: Int64, new: Int64)]] = [:]
        for (offset, entry) in sorted.enumerated() {
            let assigned = base + Int64(offset)
            if oldToNew[entry.oldID] == nil {
                oldToNew[entry.oldID] = assigned
            }
            if entry.isRejection {
                rejectionNewIDs[entry.rowIndex] = assigned
            } else {
                assignmentNewIDs[entry.rowIndex] = assigned
                if let person = entry.person {
                    personAssignmentIDs[person, default: []].append((entry.oldID, assigned))
                }
            }
        }
        let remappedAssignments = assignments.enumerated()
            .sorted { (assignmentNewIDs[$0.offset] ?? 0) < (assignmentNewIDs[$1.offset] ?? 0) }
            .map { index, row -> SyncRow in
                var copy = row
                if let mapped = assignmentNewIDs[index] {
                    copy["id"] = .int(mapped)
                }
                return copy
            }
        let remappedRejections = rejections.enumerated()
            .sorted { (rejectionNewIDs[$0.offset] ?? 0) < (rejectionNewIDs[$1.offset] ?? 0) }
            .map { index, row -> SyncRow in
                var copy = row
                if let mapped = rejectionNewIDs[index] {
                    copy["id"] = .int(mapped)
                }
                return copy
            }
        let remappedPeople = people.map { row -> SyncRow in
            var copy = row
            if let oldLink = row["linkedAtAssignment"]?.int64Value {
                if let exact = oldToNew[oldLink] {
                    copy["linkedAtAssignment"] = .int(exact)
                } else if let personID = row["id"]?.stringValue,
                          let pairs = personAssignmentIDs[personID],
                          let fallback = pairs.first(where: { $0.old >= oldLink })?.new ?? pairs.last?.new {
                    copy["linkedAtAssignment"] = .int(fallback)
                } else {
                    copy["linkedAtAssignment"] = .null
                }
            }
            return copy
        }
        return (remappedPeople, remappedAssignments, remappedRejections)
    }

    private struct AssignedEntry {
        let rowIndex: Int
        let oldID: Int64
        let isRejection: Bool
        let person: String?
    }

    private static func combinedAssignedEntries(assignments: [SyncRow], rejections: [SyncRow]) -> [AssignedEntry] {
        var entries: [AssignedEntry] = []
        var fallbackID: Int64 = 1
        for row in assignments {
            if let id = row["id"]?.int64Value { fallbackID = max(fallbackID, id + 1) }
        }
        for row in rejections {
            if let id = row["id"]?.int64Value { fallbackID = max(fallbackID, id + 1) }
        }
        for (index, row) in assignments.enumerated() {
            let id = row["id"]?.int64Value ?? { defer { fallbackID += 1 }; return fallbackID }()
            entries.append(AssignedEntry(rowIndex: index, oldID: id, isRejection: false, person: row["person"]?.stringValue))
        }
        for (index, row) in rejections.enumerated() {
            let id = row["id"]?.int64Value ?? { defer { fallbackID += 1 }; return fallbackID }()
            entries.append(AssignedEntry(rowIndex: index, oldID: id, isRejection: true, person: nil))
        }
        return entries.sorted { lhs, rhs in
            if lhs.oldID != rhs.oldID { return lhs.oldID < rhs.oldID }
            if lhs.isRejection != rhs.isRejection { return !lhs.isRejection && rhs.isRejection }
            return lhs.rowIndex < rhs.rowIndex
        }
    }

    private static let legacyV24ExcludedColumns: [String: Set<String>] = [
        "assignments": ["editedAt", "writer"],
        "voiceRejections": ["editedAt", "writer"]
    ]

    private static func canonicalTables(_ snapshot: SyncRecordingSnapshot,
                                        tables tableNames: [String],
                                        excludingColumns: [String: Set<String>] = [:],
                                        in db: Database) throws -> [String: [SyncRow]] {
        let normalized = normalizeRelativeIDs(snapshot)
        var canonical: [String: [SyncRow]] = [:]
        for table in tableNames {
            let excluded = excludingColumns[table] ?? []
            let columns = try db.columns(in: table).filter { !excluded.contains($0.name) }
            let defaults: [String: SyncValue] = Dictionary(uniqueKeysWithValues: columns.map { col in
                (col.name, defaultSyncValue(for: col))
            })
            let colNames = columns.map(\.name)
            let filled = (normalized.tables[table] ?? []).map { row -> SyncRow in
                var out: SyncRow = [:]
                for col in colNames {
                    let value = row[col] ?? defaults[col] ?? .null
                    if case .double(let d) = value, let exact = Int64(exactly: d) {
                        out[col] = .int(exact)
                    } else {
                        out[col] = value
                    }
                }
                return out
            }
            canonical[table] = sortRowsCanonically(filled, columns: colNames, defaults: defaults)
        }
        return canonical
    }

    private static func sha256Hex(_ tables: [String: [SyncRow]]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(tables)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func speakerDigestsContained(_ incoming: SyncRecordingFingerprints,
                                                in local: SyncRecordingFingerprints) -> Bool {
        let incomingGroups = incoming.groupAssignmentDigests ?? [:]
        let localGroups = local.groupAssignmentDigests ?? [:]
        for (voice, digest) in incomingGroups {
            guard localGroups[voice] == digest else { return false }
        }
        let incomingLines = Set(incoming.lineEditDigests ?? [])
        let localLines = Set(local.lineEditDigests ?? [])
        guard incomingLines.isSubset(of: localLines) else { return false }
        let incomingRejections = Set(incoming.voiceRejectionDigests ?? [])
        let localRejections = Set(local.voiceRejectionDigests ?? [])
        return incomingRejections.isSubset(of: localRejections)
    }

    private static func legacyV24AssignmentTables(from all: [String: [SyncRow]]) -> [String: [SyncRow]] {
        let assignExcluded = legacyV24ExcludedColumns["assignments"] ?? []
        let rejectExcluded = legacyV24ExcludedColumns["voiceRejections"] ?? []
        return [
            "people": all["people"] ?? [],
            "assignments": (all["assignments"] ?? []).map { row in
                row.filter { !assignExcluded.contains($0.key) }
            },
            "voiceRejections": (all["voiceRejections"] ?? []).map { row in
                row.filter { !rejectExcluded.contains($0.key) }
            }
        ]
    }

    static func fingerprints(for snapshot: SyncRecordingSnapshot, in db: Database) throws -> SyncRecordingFingerprints {
        let all = try canonicalTables(snapshot, tables: allExportedRecordingTables, in: db)
        let assignmentTables: [String: [SyncRow]] = [
            "people": all["people"] ?? [],
            "assignments": all["assignments"] ?? [],
            "voiceRejections": all["voiceRejections"] ?? []
        ]
        let legacyAssignmentTables = legacyV24AssignmentTables(from: all)
        let timelineTables: [String: [SyncRow]] = [
            "meetingTimeline": all["meetingTimeline"] ?? [],
            "parts": all["parts"] ?? [],
            "recordingRanges": all["recordingRanges"] ?? []
        ]
        let (groupDigests, lineDigests, sourceLineDigests, rejectionDigests) = extractAssignmentDigests(from: snapshot)
        return SyncRecordingFingerprints(
            contentSHA256: try sha256Hex(all),
            assignmentsSHA256: try sha256Hex(assignmentTables),
            legacyAssignmentsSHA256: try sha256Hex(legacyAssignmentTables),
            timelineSHA256: try sha256Hex(timelineTables),
            groupAssignmentDigests: groupDigests,
            lineEditDigests: lineDigests,
            sourceLineEditDigests: sourceLineDigests,
            voiceRejectionDigests: rejectionDigests
        )
    }

    static func matchesLegacyV24Fingerprints(
        _ snapshot: SyncRecordingSnapshot,
        personIDRemap: [String: String],
        contentSHA256: String?,
        assignmentsSHA256: String?,
        in db: Database
    ) throws -> Bool {
        guard let contentSHA256, let assignmentsSHA256,
              let meetingRow = snapshot.tables["meetings"]?.first,
              let recordingKey = meetingRow["id"]?.stringValue,
              let outcome = meetingRow["outcome"]?.stringValue,
              let runRows = snapshot.tables["runs"], runRows.count == 1,
              let runKey = runRows[0]["id"]?.stringValue else {
            return false
        }
        let prepared = try prepareIncomingSnapshot(
            snapshot,
            recordingKey: recordingKey,
            runKey: runKey,
            outcome: outcome,
            personIDRemap: personIDRemap,
            in: db
        )
        let (legacyContent, legacyAssignments) = try legacyV24Fingerprints(for: prepared, in: db)
        return legacyContent == contentSHA256 && legacyAssignments == assignmentsSHA256
    }

    /// Computes canonical SHA-256 content and speaker assignment digests matching schema v24
    /// (without `meetingTimeline`, `voiceFingerprints`, or `editedAt`/`writer` stamp columns).
    static func legacyV24Fingerprints(
        for snapshot: SyncRecordingSnapshot,
        in db: Database
    ) throws -> (contentSHA256: String, assignmentsSHA256: String) {
        let legacyTables = allExportedRecordingTables.filter {
            $0 != "meetingTimeline" && $0 != "voiceFingerprints"
        }
        let all = try canonicalTables(
            snapshot,
            tables: legacyTables,
            excludingColumns: legacyV24ExcludedColumns,
            in: db
        )
        let assignmentTables: [String: [SyncRow]] = [
            "people": all["people"] ?? [],
            "assignments": all["assignments"] ?? [],
            "voiceRejections": all["voiceRejections"] ?? []
        ]
        return (try sha256Hex(all), try sha256Hex(assignmentTables))
    }

    private struct VoiceExternalKey: Hashable {
        let voice: Int64
        let externalID: String
    }

    private struct SnapshotRemoteContext {
        let remoteWords: [TranscriptLines.NumberedWord]
        let wordsByNumber: [Int: TimedWord]
        let turns: [Turn]
        let legacyEnds: [Int: Int]
        let utteranceByOrdinal: [Int: Int]
        let voiceByOrdinal: [Int: Int64]
    }

    private static func snapshotRemoteContext(from snapshot: SyncRecordingSnapshot) -> SnapshotRemoteContext {
        let remoteWords: [TranscriptLines.NumberedWord] = (snapshot.tables["words"] ?? [])
            .compactMap { row -> TranscriptLines.NumberedWord? in
                guard row["channel"]?.stringValue == "remote",
                      let ordinal = row["ordinal"]?.int64Value,
                      let text = row["text"]?.stringValue,
                      let startUS = row["startUS"]?.int64Value,
                      let endUS = row["endUS"]?.int64Value,
                      let span = Span(startUS, endUS) else { return nil }
                return TranscriptLines.NumberedWord(number: Int(ordinal), word: TimedWord(text: text, span: span))
            }
            .sorted { $0.number < $1.number }
        let wordsByNumber = Dictionary(uniqueKeysWithValues: remoteWords.map { ($0.number, $0.word) })

        let turns: [Turn] = (snapshot.tables["turns"] ?? []).compactMap { row -> Turn? in
            guard let id = row["id"]?.stringValue,
                  let chRaw = row["channel"]?.stringValue,
                  let channel = Channel(rawValue: chRaw),
                  let startUS = row["startUS"]?.int64Value,
                  let endUS = row["endUS"]?.int64Value,
                  let span = Span(startUS, endUS),
                  let text = row["text"]?.stringValue else { return nil }
            let speakerNum = Int(row["speaker"]?.int64Value ?? 0)
            let speaker: Speaker = channel == .mic ? .me : (speakerNum > 0 ? .remote(speakerNum) : .unknown)
            return Turn(id: id, span: span, speaker: speaker, text: text,
                        overlap: (row["overlap"]?.int64Value ?? 0) != 0, channel: channel)
        }
        let remoteStarts = turns.filter { $0.channel == .remote }.compactMap { turn -> Int? in
            turn.id.hasPrefix("remote-") ? Int(turn.id.dropFirst("remote-".count)) : nil
        }.sorted()
        var legacyEnds: [Int: Int] = [:]
        for (first, next) in zip(remoteStarts, remoteStarts.dropFirst()) { legacyEnds[first] = next - 1 }
        if let lastStart = remoteStarts.last, let lastRemote = remoteWords.last?.number { legacyEnds[lastStart] = lastRemote }

        let micChannel = (snapshot.tables["runs"]?.first?["echo"]?.stringValue?.isEmpty == false) ? "micClean" : "mic"
        let micWords: [TranscriptLines.NumberedWord] = (snapshot.tables["words"] ?? [])
            .compactMap { row -> TranscriptLines.NumberedWord? in
                guard row["channel"]?.stringValue == micChannel,
                      let ordinal = row["ordinal"]?.int64Value,
                      let text = row["text"]?.stringValue,
                      let startUS = row["startUS"]?.int64Value,
                      let endUS = row["endUS"]?.int64Value,
                      let span = Span(startUS, endUS) else { return nil }
                return TranscriptLines.NumberedWord(number: Int(ordinal), word: TimedWord(text: text, span: span))
            }
            .sorted { $0.number < $1.number }
        let joinBoundaries = (snapshot.tables["recordingJoins"] ?? []).compactMap { $0["offsetUS"]?.int64Value }.sorted()
        let rendered = TranscriptLines.build(turns: turns, microphone: micWords, remote: remoteWords,
                                             corrections: [], boundaries: joinBoundaries)
        var utteranceByOrdinal: [Int: Int] = [:]
        var voiceByOrdinal: [Int: Int64] = [:]
        for (idx, line) in rendered.lines.filter({ $0.channel == .remote }).enumerated() {
            let voice: Int64?
            if case .remote(let v) = line.speaker { voice = Int64(v) } else { voice = nil }
            for ord in line.words {
                utteranceByOrdinal[ord] = idx
                if let voice { voiceByOrdinal[ord] = voice }
            }
        }
        return SnapshotRemoteContext(
            remoteWords: remoteWords,
            wordsByNumber: wordsByNumber,
            turns: turns,
            legacyEnds: legacyEnds,
            utteranceByOrdinal: utteranceByOrdinal,
            voiceByOrdinal: voiceByOrdinal
        )
    }

    private static func effectiveLineSubRuns(sortedAssignments: [SyncRow],
                                             context: SnapshotRemoteContext) -> [(ordinals: [Int], personID: String, lastID: Int64)] {
        var editsState = TranscriptLines.RemoteEdits(turns: context.turns, remote: context.remoteWords)
        var lastIDByOrdinal: [Int: Int64] = [:]
        for row in sortedAssignments {
            guard let turnID = row["turn"]?.stringValue,
                  turnID.hasPrefix("remote-"),
                  let first = Int(turnID.dropFirst("remote-".count)),
                  let personID = row["person"]?.stringValue else { continue }
            let last = row["lastWord"]?.int64Value.map(Int.init) ?? context.legacyEnds[first] ?? first
            guard last >= first else { continue }
            let selectedWords: [Int]? = row["selectedWords"]?.blobValue.flatMap {
                try? JSONDecoder().decode([Int].self, from: $0)
            }
            let correction = TranscriptLines.Correction(words: first...last, person: personID, selectedWords: selectedWords)
            let applied = editsState.apply(correction)
            if let id = row["id"]?.int64Value {
                for ord in applied { lastIDByOrdinal[ord] = id }
            }
        }
        var result: [(ordinals: [Int], personID: String, lastID: Int64)] = []
        for rawRun in effectiveLineOverrideRuns(remoteWords: context.remoteWords, authors: editsState.authors) {
            var current: [Int] = []
            var currentUtt: Int?
            func flush() {
                guard !current.isEmpty else { return }
                let maxID = current.compactMap { lastIDByOrdinal[$0] }.max() ?? 0
                result.append((current, rawRun.personID, maxID))
                current = []
            }
            for ord in rawRun.ordinals {
                let uttIdx = context.utteranceByOrdinal[ord]
                if !current.isEmpty && uttIdx != currentUtt { flush() }
                current.append(ord)
                currentUtt = uttIdx
            }
            flush()
        }
        return result
    }

    private enum PendingSpeakerOp {
        case group(oldID: Int64, voice: Int64, row: SyncRow, person: SyncRow)
        case line(oldID: Int64, ordinals: [Int], person: SyncRow)
        case rawLine(oldID: Int64, row: SyncRow, person: SyncRow)
        case rejection(oldID: Int64, voice: Int64, externalID: String, row: SyncRow)

        var oldID: Int64 {
            switch self {
            case .group(let id, _, _, _),
                 .line(let id, _, _),
                 .rawLine(let id, _, _),
                 .rejection(let id, _, _, _):
                return id
            }
        }
    }

    private static func lineAssignmentOrdinals(_ row: SyncRow, context: SnapshotRemoteContext) -> Set<Int> {
        guard row["voice"] == nil || row["voice"] == .null,
              let turnID = row["turn"]?.stringValue,
              turnID.hasPrefix("remote-"),
              let first = Int(turnID.dropFirst("remote-".count)) else {
            return []
        }
        let last = row["lastWord"]?.int64Value.map(Int.init) ?? context.legacyEnds[first] ?? first
        guard last >= first else { return [] }
        if let selectedData = row["selectedWords"]?.blobValue,
           let selected = try? JSONDecoder().decode([Int].self, from: selectedData),
           !selected.isEmpty {
            return Set(selected.filter { context.wordsByNumber[$0] != nil })
        }
        return Set((first...last).filter { context.wordsByNumber[$0] != nil })
    }

    private static func appendPendingSpeakerOps(_ ops: [PendingSpeakerOp],
                                                recordingKey: String,
                                                runKey: String,
                                                people: inout [SyncRow],
                                                assignments: inout [SyncRow],
                                                rejections: inout [SyncRow],
                                                in db: Database) throws {
        var usedPersonIDs = Set<String>()
        var personIDByExternal: [String: String] = [:]
        for row in people {
            guard let id = row["id"]?.stringValue else { continue }
            usedPersonIDs.insert(id)
            if let ext = row["externalID"]?.stringValue, personIDByExternal[ext] == nil {
                personIDByExternal[ext] = id
            }
        }
        var nextID: Int64 = 1
        for row in assignments {
            if let id = row["id"]?.int64Value { nextID = max(nextID, id + 1) }
        }
        for row in rejections {
            if let id = row["id"]?.int64Value { nextID = max(nextID, id + 1) }
        }

        var reusedLocalPersonIDs: [String: String] = [:]
        func ensurePerson(_ localPerson: SyncRow, linkedAt assignmentID: Int64) throws -> String {
            if let localID = localPerson["id"]?.stringValue, let mapped = reusedLocalPersonIDs[localID] {
                return mapped
            }
            if let ext = localPerson["externalID"]?.stringValue, let existing = personIDByExternal[ext] {
                if let localID = localPerson["id"]?.stringValue { reusedLocalPersonIDs[localID] = existing }
                return existing
            }
            let personID: String
            if let localID = localPerson["id"]?.stringValue, !localID.isEmpty, !usedPersonIDs.contains(localID) {
                personID = localID
            } else {
                personID = UUID().uuidString
            }
            var row: SyncRow = [
                "id": .string(personID),
                "meeting": .string(recordingKey),
                "name": .string(localPerson["name"]?.stringValue ?? ""),
                "externalID": localPerson["externalID"] ?? .null,
                "linkedAtAssignment": localPerson["externalID"]?.stringValue != nil ? .int(assignmentID) : .null
            ]
            row = try filterColumns(row, for: "people", in: db)
            people.append(row)
            usedPersonIDs.insert(personID)
            if let localID = localPerson["id"]?.stringValue { reusedLocalPersonIDs[localID] = personID }
            if let ext = localPerson["externalID"]?.stringValue {
                personIDByExternal[ext] = personID
            }
            return personID
        }

        for op in ops.sorted(by: { $0.oldID < $1.oldID }) {
            let assignedID = nextID
            nextID += 1
            switch op {
            case .group(_, let voice, let localRow, let localPerson):
                let personID = try ensurePerson(localPerson, linkedAt: assignedID)
                let newRow = try filterColumns([
                    "id": .int(assignedID),
                    "run": .string(runKey),
                    "voice": .int(voice),
                    "turn": .null,
                    "person": .string(personID),
                    "transferred": localRow["transferred"] ?? .int(0),
                    "editedAt": localRow["editedAt"] ?? .null,
                    "writer": localRow["writer"] ?? .null
                ], for: "assignments", in: db)
                assignments.append(newRow)
            case .line(_, let ordinals, let localPerson):
                guard let first = ordinals.first, let last = ordinals.last else { continue }
                let personID = try ensurePerson(localPerson, linkedAt: assignedID)
                let selected = try JSONEncoder().encode(ordinals)
                let newRow = try filterColumns([
                    "id": .int(assignedID),
                    "run": .string(runKey),
                    "voice": .null,
                    "turn": .string("remote-\(first)"),
                    "lastWord": .int(Int64(last)),
                    "person": .string(personID),
                    "transferred": .int(0),
                    "selectedWords": .blob(selected)
                ], for: "assignments", in: db)
                assignments.append(newRow)
            case .rawLine(_, let localRow, let localPerson):
                let personID = try ensurePerson(localPerson, linkedAt: assignedID)
                var copied = localRow
                copied["id"] = .int(assignedID)
                copied["run"] = .string(runKey)
                copied["voice"] = .null
                copied["person"] = .string(personID)
                let newRow = try filterColumns(copied, for: "assignments", in: db)
                assignments.append(newRow)
            case .rejection(_, let voice, let ext, let localRow):
                let newRow = try filterColumns([
                    "id": .int(assignedID),
                    "run": .string(runKey),
                    "voice": .int(voice),
                    "externalID": .string(ext),
                    "transferred": localRow["transferred"] ?? .int(0),
                    "editedAt": localRow["editedAt"] ?? .null,
                    "writer": localRow["writer"] ?? .null
                ], for: "voiceRejections", in: db)
                rejections.append(newRow)
            }
        }
    }

    /// Merges post-export local speaker assignments onto an incoming snapshot of the SAME published run
    /// when local edits target different voices / utterances than incoming ones.
    /// Incoming wins on any voice touched by incoming group or line edits; names present in
    /// `exportedBaseline` (deleted on the peer) and explicitly rejected or forgotten people are never resurrected.
    private static func mergeDisjointLocalSpeakers(local: SyncRecordingSnapshot,
                                                   onto incoming: SyncRecordingSnapshot,
                                                   recordingKey: String,
                                                   runKey: String,
                                                   forgottenExternalIDs: Set<String>,
                                                   exportedBaseline: SyncRecordingFingerprints?,
                                                   in db: Database) throws -> SyncRecordingSnapshot? {
        var mergedPeople = incoming.tables["people"] ?? []
        var mergedAssignments = incoming.tables["assignments"] ?? []
        var mergedRejections = incoming.tables["voiceRejections"] ?? []

        let incomingPersonIDs = Set(mergedPeople.compactMap { $0["id"]?.stringValue })
        let sortedIncomingAssignments = mergedAssignments.sorted {
            ($0["id"]?.int64Value ?? 0) < ($1["id"]?.int64Value ?? 0)
        }
        var incomingTouchedVoices = Set<Int64>()
        for row in sortedIncomingAssignments {
            if let voice = row["voice"]?.int64Value,
               let personID = row["person"]?.stringValue,
               incomingPersonIDs.contains(personID) {
                incomingTouchedVoices.insert(voice)
            }
        }

        var incomingRejectionKeys = Set<VoiceExternalKey>()
        for row in mergedRejections {
            if let voice = row["voice"]?.int64Value, let ext = row["externalID"]?.stringValue {
                incomingRejectionKeys.insert(VoiceExternalKey(voice: voice, externalID: ext))
            }
        }
        let incomingVoiceNames = Set((incoming.tables["voiceNames"] ?? []).compactMap { row -> VoiceExternalKey? in
            guard let voice = row["voice"]?.int64Value, let ext = row["externalID"]?.stringValue else { return nil }
            return VoiceExternalKey(voice: voice, externalID: ext)
        })
        let validVoices = Set((incoming.tables["voiceGroups"] ?? []).compactMap { $0["speaker"]?.int64Value })

        let context = snapshotRemoteContext(from: incoming)
        let incomingLineSubRuns = effectiveLineSubRuns(sortedAssignments: sortedIncomingAssignments, context: context)
        var incomingLineUtteranceIndices = Set<Int>()
        for run in incomingLineSubRuns {
            for ord in run.ordinals {
                if let uttIdx = context.utteranceByOrdinal[ord] {
                    incomingLineUtteranceIndices.insert(uttIdx)
                }
                if let voice = context.voiceByOrdinal[ord] {
                    incomingTouchedVoices.insert(voice)
                }
            }
        }

        var localPeopleByID: [String: SyncRow] = [:]
        var localPersonDigests: [String: String] = [:]
        for row in local.tables["people"] ?? [] {
            guard let id = row["id"]?.stringValue else { continue }
            localPeopleByID[id] = row
            localPersonDigests[id] = personEditDigest(
                name: row["name"]?.stringValue ?? "",
                externalID: row["externalID"]?.stringValue
            )
        }

        let baselineGroups = exportedBaseline?.groupAssignmentDigests ?? [:]
        let baselineLines = Set(exportedBaseline?.lineEditDigests ?? [])
        let baselineRejections = Set(exportedBaseline?.voiceRejectionDigests ?? [])
        let sortedLocalAssignments = (local.tables["assignments"] ?? []).sorted {
            ($0["id"]?.int64Value ?? 0) < ($1["id"]?.int64Value ?? 0)
        }

        // 1. Select eligible disjoint local group voices and preserve their post-export history order.
        var localGroupRowsByVoice: [Int64: [SyncRow]] = [:]
        for row in sortedLocalAssignments {
            if let voice = row["voice"]?.int64Value {
                localGroupRowsByVoice[voice, default: []].append(row)
            }
        }
        var pendingOps: [PendingSpeakerOp] = []
        var mergedGroupExternalByVoice: [Int64: String] = [:]
        for (voice, rows) in localGroupRowsByVoice {
            guard validVoices.isEmpty || validVoices.contains(voice),
                  !incomingTouchedVoices.contains(voice),
                  let latestRow = rows.last,
                  let latestPersonID = latestRow["person"]?.stringValue,
                  let latestPerson = localPeopleByID[latestPersonID],
                  let latestDigest = localPersonDigests[latestPersonID] else { continue }
            if let ext = latestPerson["externalID"]?.stringValue {
                guard !forgottenExternalIDs.contains(ext),
                      !incomingRejectionKeys.contains(VoiceExternalKey(voice: voice, externalID: ext)) else { continue }
            }
            let baselineDigest = baselineGroups[String(voice)]
            guard baselineDigest != latestDigest else { continue }
            // Keep prior group history rows only after the last exported assignment so undo never resurrects a deleted name.
            let startIndex: Int
            if let baselineDigest,
               let matchIdx = rows.lastIndex(where: { row in
                   row["person"]?.stringValue.flatMap { localPersonDigests[$0] } == baselineDigest
               }) {
                startIndex = matchIdx + 1
            } else {
                startIndex = 0
            }
            for row in rows[startIndex...] {
                guard let personID = row["person"]?.stringValue,
                      let person = localPeopleByID[personID] else { continue }
                if let ext = person["externalID"]?.stringValue,
                   forgottenExternalIDs.contains(ext) || incomingRejectionKeys.contains(VoiceExternalKey(voice: voice, externalID: ext)) {
                    continue
                }
                pendingOps.append(.group(oldID: row["id"]?.int64Value ?? 0, voice: voice, row: row, person: person))
            }
            if let ext = latestPerson["externalID"]?.stringValue {
                mergedGroupExternalByVoice[voice] = ext
            }
        }

        // 2. Disjoint post-export local line overrides (only for utterances and voices untouched by incoming).
        for subRun in effectiveLineSubRuns(sortedAssignments: sortedLocalAssignments, context: context) {
            guard let localPerson = localPeopleByID[subRun.personID],
                  let personDigest = localPersonDigests[subRun.personID] else { continue }
            if let ext = localPerson["externalID"]?.stringValue {
                guard !forgottenExternalIDs.contains(ext) else { continue }
            }
            let matchedWords = subRun.ordinals.compactMap { num -> (span: Span, text: String)? in
                guard let w = context.wordsByNumber[num] else { return nil }
                return (w.span, w.text)
            }
            guard !matchedWords.isEmpty,
                  !baselineLines.contains(lineEditDigest(words: matchedWords, personDigest: personDigest)) else { continue }
            let uttIndices = Set(subRun.ordinals.compactMap { context.utteranceByOrdinal[$0] })
            guard uttIndices.isDisjoint(with: incomingLineUtteranceIndices) else { continue }
            let voices = Set(subRun.ordinals.compactMap { context.voiceByOrdinal[$0] })
            guard voices.isDisjoint(with: incomingTouchedVoices) else { continue }
            if let ext = localPerson["externalID"]?.stringValue,
               voices.contains(where: { incomingRejectionKeys.contains(VoiceExternalKey(voice: $0, externalID: ext)) }) {
                continue
            }
            pendingOps.append(.line(oldID: subRun.lastID, ordinals: subRun.ordinals, person: localPerson))
        }

        // 3. Disjoint post-export local voice rejections.
        let sortedLocalRejections = (local.tables["voiceRejections"] ?? []).sorted {
            ($0["id"]?.int64Value ?? 0) < ($1["id"]?.int64Value ?? 0)
        }
        var seenRejectionKeys = incomingRejectionKeys
        for row in sortedLocalRejections {
            guard let voice = row["voice"]?.int64Value,
                  let ext = row["externalID"]?.stringValue else { continue }
            let key = VoiceExternalKey(voice: voice, externalID: ext)
            guard !forgottenExternalIDs.contains(ext),
                  !incomingTouchedVoices.contains(voice),
                  mergedGroupExternalByVoice[voice] != ext,
                  incomingVoiceNames.contains(key),
                  !seenRejectionKeys.contains(key),
                  !baselineRejections.contains(voiceRejectionDigest(voice: Int(voice), externalID: ext)) else { continue }
            seenRejectionKeys.insert(key)
            pendingOps.append(.rejection(oldID: row["id"]?.int64Value ?? 0, voice: voice, externalID: ext, row: row))
        }

        guard !pendingOps.isEmpty else { return nil }
        try appendPendingSpeakerOps(
            pendingOps,
            recordingKey: recordingKey,
            runKey: runKey,
            people: &mergedPeople,
            assignments: &mergedAssignments,
            rejections: &mergedRejections,
            in: db
        )

        var result = incoming
        result.tables["people"] = mergedPeople
        result.tables["assignments"] = mergedAssignments
        result.tables["voiceRejections"] = mergedRejections
        return result
    }

    /// 3-way merges local speaker edits on a receiving Mac with an incoming update of the SAME
    /// published run using `lastAccepted` as baseline (R5/U13):
    /// - Voices untouched locally receive incoming assignments (disjoint voices appear together).
    /// - Voices edited locally keep the full local assignment history (preserving Undo back to prior names)
    ///   even when incoming also edited that voice.
    /// - Local line edits (with full multi-step undo history) and voice rejections added after
    ///   `lastAccepted` survive alongside incoming edits.
    private static func mergeLocalSpeakersWithAccepted(local: SyncRecordingSnapshot,
                                                       onto incoming: SyncRecordingSnapshot,
                                                       lastAccepted: SyncRecordingFingerprints,
                                                       localFingerprints: SyncRecordingFingerprints,
                                                       recordingKey: String,
                                                       runKey: String,
                                                       in db: Database) throws -> SyncRecordingSnapshot {
        let acceptedGroups = lastAccepted.groupAssignmentDigests ?? [:]
        let localGroups = localFingerprints.groupAssignmentDigests ?? [:]
        let acceptedLines = Set(lastAccepted.lineEditDigests ?? [])
        let acceptedRejections = Set(lastAccepted.voiceRejectionDigests ?? [])
        let localRejections = Set(localFingerprints.voiceRejectionDigests ?? [])
        let locallyRemovedRejections = acceptedRejections.subtracting(localRejections)

        var locallyChangedVoices = Set<Int64>()
        for key in Set(localGroups.keys).union(acceptedGroups.keys) {
            if localGroups[key] != acceptedGroups[key], let voice = Int64(key) {
                locallyChangedVoices.insert(voice)
            }
        }

        let sortedLocalAssignments = (local.tables["assignments"] ?? []).sorted {
            ($0["id"]?.int64Value ?? 0) < ($1["id"]?.int64Value ?? 0)
        }
        var localPeopleByID: [String: SyncRow] = [:]
        var localPersonDigests: [String: String] = [:]
        for row in local.tables["people"] ?? [] {
            guard let id = row["id"]?.stringValue else { continue }
            localPeopleByID[id] = row
            localPersonDigests[id] = personEditDigest(
                name: row["name"]?.stringValue ?? "",
                externalID: row["externalID"]?.stringValue
            )
        }

        var localGroupRowsByVoice: [Int64: [SyncRow]] = [:]
        for row in sortedLocalAssignments {
            if let voice = row["voice"]?.int64Value {
                localGroupRowsByVoice[voice, default: []].append(row)
            }
        }

        var localAssignedExternalByVoice: [Int64: String] = [:]
        for voice in locallyChangedVoices {
            if let latestPersonID = localGroupRowsByVoice[voice]?.last?["person"]?.stringValue,
               let ext = localPeopleByID[latestPersonID]?["externalID"]?.stringValue {
                localAssignedExternalByVoice[voice] = ext
            }
        }

        let context = snapshotRemoteContext(from: incoming)
        var locallyEditedLineWords = Set<Int>()
        for subRun in effectiveLineSubRuns(sortedAssignments: sortedLocalAssignments, context: context) {
            guard let personDigest = localPersonDigests[subRun.personID] else { continue }
            let matchedWords = subRun.ordinals.compactMap { num -> (span: Span, text: String)? in
                guard let w = context.wordsByNumber[num] else { return nil }
                return (w.span, w.text)
            }
            guard !matchedWords.isEmpty,
                  !acceptedLines.contains(lineEditDigest(words: matchedWords, personDigest: personDigest)) else { continue }
            locallyEditedLineWords.formUnion(subRun.ordinals)
        }

        // Start from incoming assignments, dropping group assignments on locally edited voices
        // and incoming line assignments targeting locally edited words.
        var mergedAssignments: [SyncRow] = []
        var droppedIncomingPersonIDs = Set<String>()
        var keptIncomingPersonIDs = Set<String>()
        for row in incoming.tables["assignments"] ?? [] {
            let dropGroup = row["voice"]?.int64Value.map { locallyChangedVoices.contains($0) } ?? false
            let dropLine = !locallyEditedLineWords.isEmpty
                && !lineAssignmentOrdinals(row, context: context).isDisjoint(with: locallyEditedLineWords)
            if dropGroup || dropLine {
                if let personID = row["person"]?.stringValue {
                    droppedIncomingPersonIDs.insert(personID)
                }
                continue
            }
            mergedAssignments.append(row)
            if let personID = row["person"]?.stringValue {
                keptIncomingPersonIDs.insert(personID)
            }
        }

        let prunedIncomingPersonIDs = droppedIncomingPersonIDs.subtracting(keptIncomingPersonIDs)
        var mergedPeople = (incoming.tables["people"] ?? []).filter { row in
            guard let id = row["id"]?.stringValue else { return true }
            return !prunedIncomingPersonIDs.contains(id)
        }

        var mergedRejections = (incoming.tables["voiceRejections"] ?? []).filter { row in
            guard let voice = row["voice"]?.int64Value, let ext = row["externalID"]?.stringValue else { return true }
            if locallyRemovedRejections.contains(voiceRejectionDigest(voice: Int(voice), externalID: ext)) {
                return false
            }
            if localAssignedExternalByVoice[voice] == ext {
                return false
            }
            return true
        }

        let validVoices = Set((incoming.tables["voiceGroups"] ?? []).compactMap { $0["speaker"]?.int64Value })
        var pendingOps: [PendingSpeakerOp] = []

        // 1. Preserve the full local group history for each locally edited voice so Undo restores
        //    previous names (including names present in `lastAccepted`).
        for voice in locallyChangedVoices.sorted() {
            guard validVoices.isEmpty || validVoices.contains(voice),
                  let rows = localGroupRowsByVoice[voice], !rows.isEmpty else { continue }
            for row in rows {
                guard let personID = row["person"]?.stringValue,
                      let person = localPeopleByID[personID] else { continue }
                pendingOps.append(.group(oldID: row["id"]?.int64Value ?? 0, voice: voice, row: row, person: person))
            }
        }

        // 2. Preserve the full local line assignment history for locally edited words (higher IDs so
        //    local line edits beat both incoming groups and incoming line edits, and Undo steps cleanly).
        if !locallyEditedLineWords.isEmpty {
            for row in sortedLocalAssignments {
                let ordinals = lineAssignmentOrdinals(row, context: context)
                guard !ordinals.isEmpty,
                      !ordinals.isDisjoint(with: locallyEditedLineWords),
                      let personID = row["person"]?.stringValue,
                      let person = localPeopleByID[personID] else { continue }
                pendingOps.append(.rawLine(oldID: row["id"]?.int64Value ?? 0, row: row, person: person))
            }
        }

        // 3. Re-apply local voice rejections added after `lastAccepted`.
        var seenRejectionKeys = Set(mergedRejections.compactMap { row -> VoiceExternalKey? in
            guard let voice = row["voice"]?.int64Value, let ext = row["externalID"]?.stringValue else { return nil }
            return VoiceExternalKey(voice: voice, externalID: ext)
        })
        let sortedLocalRejections = (local.tables["voiceRejections"] ?? []).sorted {
            ($0["id"]?.int64Value ?? 0) < ($1["id"]?.int64Value ?? 0)
        }
        for row in sortedLocalRejections {
            guard let voice = row["voice"]?.int64Value,
                  let ext = row["externalID"]?.stringValue else { continue }
            let key = VoiceExternalKey(voice: voice, externalID: ext)
            guard !seenRejectionKeys.contains(key),
                  localAssignedExternalByVoice[voice] != ext,
                  !acceptedRejections.contains(voiceRejectionDigest(voice: Int(voice), externalID: ext)) else { continue }
            seenRejectionKeys.insert(key)
            pendingOps.append(.rejection(oldID: row["id"]?.int64Value ?? 0, voice: voice, externalID: ext, row: row))
        }

        try appendPendingSpeakerOps(
            pendingOps,
            recordingKey: recordingKey,
            runKey: runKey,
            people: &mergedPeople,
            assignments: &mergedAssignments,
            rejections: &mergedRejections,
            in: db
        )

        var result = incoming
        result.tables["people"] = mergedPeople
        result.tables["assignments"] = mergedAssignments
        result.tables["voiceRejections"] = mergedRejections
        return result
    }

    private static func snapshotSourceRanges(from snapshot: SyncRecordingSnapshot) -> [(startUS: Int64, endUS: Int64)] {
        (snapshot.tables["recordingRanges"] ?? [])
            .filter { ($0["piece"]?.stringValue ?? "").isEmpty }
            .compactMap { row -> (startUS: Int64, endUS: Int64)? in
                guard let s = row["startUS"]?.int64Value, let e = row["endUS"]?.int64Value, s < e else { return nil }
                return (s, e)
            }
            .sorted { $0.startUS < $1.startUS }
    }

    private static func sourceTimelineTime(_ localUS: Int64, in ranges: [(startUS: Int64, endUS: Int64)]) -> Int64 {
        guard !ranges.isEmpty else { return localUS }
        var elapsed: Int64 = 0
        for range in ranges {
            let duration = range.endUS - range.startUS
            if localUS < elapsed + duration {
                return range.startUS + (localUS - elapsed)
            }
            elapsed += duration
        }
        return ranges.last!.endUS
    }

    private struct SourceWordKey: Hashable {
        let sourceStartUS: Int64
        let text: String
    }

    /// Symmetric 3-way merge for K2 multi-Mac speaker editing on the same run (U9, U5, R2, AC2, AC4):
    /// - Group signatures merge per `voice`: independent edits on different voices both survive;
    ///   concurrent edits on the same voice resolve deterministically via `(editedAt, writer, digest)`.
    /// - Line overrides merge per effective word ordinals with the same LWW stamp rule on overlap;
    ///   when timelines differ (trim/split/restore/merge), overrides from the losing timeline project
    ///   onto the winning timeline's surviving words via source-timeline `(sourceStartUS, text)` (AC4).
    /// - Voice rejections merge per `(voice, externalID)`: additions on either Mac survive;
    ///   explicit removals relative to `lastAccepted` propagate.
    /// Returns the merged snapshot (on the winning timeline) and whether its speaker state differs from the winning snapshot.
    private static func mergeLocalSpeakersLWW(local: SyncRecordingSnapshot,
                                              onto incoming: SyncRecordingSnapshot,
                                              winningIsLocal: Bool = false,
                                              lastAccepted: SyncRecordingFingerprints?,
                                              localWriter: String?,
                                              recordingKey: String,
                                              runKey: String,
                                              in db: Database) throws -> (merged: SyncRecordingSnapshot, differsFromWinning: Bool) {
        let winningSnapshot = winningIsLocal ? local : incoming
        let normalizedLocalWriter = localWriter?.isEmpty == false ? localWriter! : ""
        let acceptedGroups = lastAccepted?.groupAssignmentDigests ?? [:]
        let acceptedLines = Set(lastAccepted?.lineEditDigests ?? [])
        let acceptedRejections = Set(lastAccepted?.voiceRejectionDigests ?? [])

        func indexPeople(_ snapshot: SyncRecordingSnapshot) -> (byID: [String: SyncRow], digests: [String: String]) {
            var byID: [String: SyncRow] = [:]
            var digests: [String: String] = [:]
            for row in snapshot.tables["people"] ?? [] {
                guard let id = row["id"]?.stringValue else { continue }
                byID[id] = row
                digests[id] = personEditDigest(
                    name: row["name"]?.stringValue ?? "",
                    externalID: row["externalID"]?.stringValue
                )
            }
            return (byID, digests)
        }

        func stamp(for row: SyncRow, fallbackWriter: String, tieBreaker: String) -> SpeakerEditStamp {
            let writer = row["writer"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackWriter
            return SpeakerEditStamp(editedAt: row["editedAt"]?.int64Value, writer: writer, tieBreaker: tieBreaker)
        }

        func normalizedRow(_ row: SyncRow, fallbackWriter: String) -> SyncRow {
            var copy = row
            if (copy["writer"] == nil || copy["writer"] == .null || copy["writer"]?.stringValue?.isEmpty == true),
               !fallbackWriter.isEmpty {
                copy["writer"] = .string(fallbackWriter)
            }
            return copy
        }

        let localPeople = indexPeople(local)
        let serverPeople = indexPeople(incoming)

        let sortedLocalAssignments = (local.tables["assignments"] ?? [])
            .map { normalizedRow($0, fallbackWriter: normalizedLocalWriter) }
            .sorted { ($0["id"]?.int64Value ?? 0) < ($1["id"]?.int64Value ?? 0) }
        let sortedServerAssignments = (incoming.tables["assignments"] ?? [])
            .sorted { ($0["id"]?.int64Value ?? 0) < ($1["id"]?.int64Value ?? 0) }

        struct GroupCandidate {
            let rows: [SyncRow]
            let peopleByID: [String: SyncRow]
            let digest: String
            let stamp: SpeakerEditStamp
        }

        func buildGroups(_ assignments: [SyncRow],
                         people: (byID: [String: SyncRow], digests: [String: String]),
                         fallbackWriter: String) -> [Int64: GroupCandidate] {
            var rowsByVoice: [Int64: [SyncRow]] = [:]
            for row in assignments {
                if let voice = row["voice"]?.int64Value {
                    rowsByVoice[voice, default: []].append(row)
                }
            }
            var result: [Int64: GroupCandidate] = [:]
            for (voice, rows) in rowsByVoice {
                guard let latest = rows.last,
                      let personID = latest["person"]?.stringValue,
                      let digest = people.digests[personID] else { continue }
                result[voice] = GroupCandidate(
                    rows: rows,
                    peopleByID: people.byID,
                    digest: digest,
                    stamp: stamp(for: latest, fallbackWriter: fallbackWriter, tieBreaker: digest)
                )
            }
            return result
        }

        let localGroups = buildGroups(sortedLocalAssignments, people: localPeople, fallbackWriter: normalizedLocalWriter)
        let serverGroups = buildGroups(sortedServerAssignments, people: serverPeople, fallbackWriter: "")
        let validVoices = Set((winningSnapshot.tables["voiceGroups"] ?? []).compactMap { $0["speaker"]?.int64Value })

        var allVoices = Set(localGroups.keys).union(serverGroups.keys)
        for key in acceptedGroups.keys {
            if let v = Int64(key) { allVoices.insert(v) }
        }

        struct OrderedPendingOp {
            let editedAt: Int64
            let originalID: Int64
            let tieBreaker: String
            let build: (Int64) -> PendingSpeakerOp
        }

        var mergedPeople: [SyncRow] = []
        var mergedAssignments: [SyncRow] = []
        var mergedRejections: [SyncRow] = []
        var orderedOps: [OrderedPendingOp] = []
        var chosenGroupStamps: [Int64: SpeakerEditStamp] = [:]

        func resolveGroupByStamp(_ l: GroupCandidate?, _ s: GroupCandidate?) -> GroupCandidate? {
            switch (l, s) {
            case (.none, .none): return nil
            case (.some(let lv), .none): return lv
            case (.none, .some(let sv)): return sv
            case (.some(let lv), .some(let sv)):
                return lv.stamp >= sv.stamp ? lv : sv
            }
        }

        // 1. Merge group assignments per voice (U9, U5, R2, AC4).
        for voice in allVoices.sorted() {
            guard validVoices.isEmpty || validVoices.contains(voice) else { continue }
            let l = localGroups[voice]
            let s = serverGroups[voice]
            let acceptedDigest = acceptedGroups[String(voice)]
            let localChanged = (l?.digest != acceptedDigest)
            let serverChanged = (s?.digest != acceptedDigest)

            let winner: GroupCandidate?
            if lastAccepted != nil {
                if !localChanged && !serverChanged {
                    winner = winningIsLocal ? l : s
                } else if localChanged && !serverChanged {
                    winner = l
                } else if !localChanged && serverChanged {
                    winner = s
                } else {
                    winner = resolveGroupByStamp(l, s)
                }
            } else {
                winner = resolveGroupByStamp(l, s)
            }

            if let winner {
                chosenGroupStamps[voice] = winner.stamp
                for row in winner.rows {
                    guard let personID = row["person"]?.stringValue,
                          let personRow = winner.peopleByID[personID] else { continue }
                    let editedAt = row["editedAt"]?.int64Value ?? 0
                    let origID = row["id"]?.int64Value ?? 0
                    orderedOps.append(OrderedPendingOp(
                        editedAt: editedAt,
                        originalID: origID,
                        tieBreaker: "g:\(voice):\(winner.digest)",
                        build: { seq in .group(oldID: seq, voice: voice, row: row, person: personRow) }
                    ))
                }
            }
        }

        // 2. Merge line overrides per effective word ordinals with LWW on overlapping words.
        //    When local and incoming have different timelines (trim/split/restore/merge), project
        //    the losing timeline's line edits onto the winning timeline via source-timeline coordinates.
        let localContext = snapshotRemoteContext(from: local)
        let serverContext = snapshotRemoteContext(from: incoming)
        let targetContext = winningIsLocal ? localContext : serverContext
        let localRanges = snapshotSourceRanges(from: local)
        let serverRanges = snapshotSourceRanges(from: incoming)
        let targetRanges = winningIsLocal ? localRanges : serverRanges
        let sameRemoteWords = localContext.remoteWords.count == serverContext.remoteWords.count
            && zip(localContext.remoteWords, serverContext.remoteWords).allSatisfy {
                $0.number == $1.number && $0.word.span == $1.word.span && $0.word.text == $1.word.text
            }

        var targetOrdinalsBySourceWord: [SourceWordKey: [Int]] = [:]
        if !sameRemoteWords {
            for entry in targetContext.remoteWords {
                let key = SourceWordKey(
                    sourceStartUS: sourceTimelineTime(entry.word.span.startUS, in: targetRanges),
                    text: entry.word.text
                )
                targetOrdinalsBySourceWord[key, default: []].append(entry.number)
            }
        }

        struct StampedLineRun {
            let ordinals: [Int]
            let personRow: SyncRow
            let personDigest: String
            let digest: String
            let sourceDigest: String
            let sourceWordDigests: Set<String>
            let sourceWordKeys: Set<SourceWordKey>
            let stamp: SpeakerEditStamp
            let rawRow: SyncRow?
            let originalID: Int64
        }

        let localSourceWordKeys = Set(localContext.remoteWords.map {
            SourceWordKey(sourceStartUS: sourceTimelineTime($0.word.span.startUS, in: localRanges), text: $0.word.text)
        })
        let serverSourceWordKeys = Set(serverContext.remoteWords.map {
            SourceWordKey(sourceStartUS: sourceTimelineTime($0.word.span.startUS, in: serverRanges), text: $0.word.text)
        })

        func buildLineRuns(_ assignments: [SyncRow],
                           people: (byID: [String: SyncRow], digests: [String: String]),
                           sourceContext: SnapshotRemoteContext,
                           sourceRanges: [(startUS: Int64, endUS: Int64)],
                           isTargetTimeline: Bool,
                           fallbackWriter: String) -> [StampedLineRun] {
            var rowByID: [Int64: SyncRow] = [:]
            for row in assignments {
                if let id = row["id"]?.int64Value { rowByID[id] = row }
            }
            var runs: [StampedLineRun] = []
            for subRun in effectiveLineSubRuns(sortedAssignments: assignments, context: sourceContext) {
                guard let personRow = people.byID[subRun.personID],
                      let pDigest = people.digests[subRun.personID] else { continue }
                let sourceWords = subRun.ordinals.compactMap { num -> (span: Span, text: String)? in
                    guard let w = sourceContext.wordsByNumber[num] else { return nil }
                    return (w.span, w.text)
                }
                guard !sourceWords.isEmpty else { continue }
                let srcDigest = lineEditDigest(words: sourceWords, personDigest: pDigest)
                let srcTimelineKeys = sourceWords.map {
                    SourceWordKey(sourceStartUS: sourceTimelineTime($0.span.startUS, in: sourceRanges), text: $0.text)
                }
                let srcWordDigests = Set(srcTimelineKeys.map { sourceTimelineWordDigest(key: $0, personDigest: pDigest) })

                let mappedOrdinals: [Int]
                if isTargetTimeline || sameRemoteWords {
                    mappedOrdinals = subRun.ordinals.filter { targetContext.wordsByNumber[$0] != nil }
                } else {
                    var mapped: [Int] = []
                    var used = Set<Int>()
                    for num in subRun.ordinals {
                        guard let w = sourceContext.wordsByNumber[num] else { continue }
                        let key = SourceWordKey(
                            sourceStartUS: sourceTimelineTime(w.span.startUS, in: sourceRanges),
                            text: w.text
                        )
                        if let candidate = targetOrdinalsBySourceWord[key]?.first(where: { !used.contains($0) }) {
                            used.insert(candidate)
                            mapped.append(candidate)
                        }
                    }
                    mappedOrdinals = mapped.sorted()
                }
                guard !mappedOrdinals.isEmpty else { continue }
                let matchedTargetWords = mappedOrdinals.compactMap { num -> (span: Span, text: String)? in
                    guard let w = targetContext.wordsByNumber[num] else { return nil }
                    return (w.span, w.text)
                }
                guard !matchedTargetWords.isEmpty else { continue }
                let targetDigest = lineEditDigest(words: matchedTargetWords, personDigest: pDigest)
                let sourceRow = rowByID[subRun.lastID]
                let editStamp = sourceRow.map { stamp(for: $0, fallbackWriter: fallbackWriter, tieBreaker: targetDigest) }
                    ?? SpeakerEditStamp(editedAt: nil, writer: fallbackWriter, tieBreaker: targetDigest)
                runs.append(StampedLineRun(
                    ordinals: mappedOrdinals,
                    personRow: personRow,
                    personDigest: pDigest,
                    digest: targetDigest,
                    sourceDigest: srcDigest,
                    sourceWordDigests: srcWordDigests,
                    sourceWordKeys: Set(srcTimelineKeys),
                    stamp: editStamp,
                    rawRow: sourceRow,
                    originalID: subRun.lastID
                ))
            }
            return runs
        }

        let localLineRuns = buildLineRuns(
            sortedLocalAssignments,
            people: localPeople,
            sourceContext: localContext,
            sourceRanges: localRanges,
            isTargetTimeline: winningIsLocal,
            fallbackWriter: normalizedLocalWriter
        )
        let serverLineRuns = buildLineRuns(
            sortedServerAssignments,
            people: serverPeople,
            sourceContext: serverContext,
            sourceRanges: serverRanges,
            isTargetTimeline: !winningIsLocal,
            fallbackWriter: ""
        )
        let localLineDigests = Set(localLineRuns.map(\.digest))
        let serverLineDigests = Set(serverLineRuns.map(\.digest))
        let localSourceWordDigests = localLineRuns.reduce(into: Set<String>()) { $0.formUnion($1.sourceWordDigests) }
        let serverSourceWordDigests = serverLineRuns.reduce(into: Set<String>()) { $0.formUnion($1.sourceWordDigests) }
        let acceptedSourceWords = lastAccepted?.sourceLineEditDigests.map(Set.init)

        // Drop unchanged accepted line runs that the peer explicitly removed (even across a concurrent trim
        // including mid-line cuts, when the peer still had those words on its timeline, P2 #8).
        let survivingLocalLines = localLineRuns.filter { run in
            guard lastAccepted != nil, !serverLineDigests.contains(run.digest) else { return true }
            if sameRemoteWords && acceptedLines.contains(run.sourceDigest) { return false }
            if let acceptedSourceWords,
               !run.sourceWordDigests.isEmpty,
               run.sourceWordDigests.isSubset(of: acceptedSourceWords),
               serverSourceWordKeys.isSuperset(of: run.sourceWordKeys),
               run.sourceWordDigests.isDisjoint(with: serverSourceWordDigests) {
                return false
            }
            return true
        }
        let survivingServerLines = serverLineRuns.filter { run in
            guard lastAccepted != nil, !localLineDigests.contains(run.digest) else { return true }
            if sameRemoteWords && acceptedLines.contains(run.sourceDigest) { return false }
            if let acceptedSourceWords,
               !run.sourceWordDigests.isEmpty,
               run.sourceWordDigests.isSubset(of: acceptedSourceWords),
               localSourceWordKeys.isSuperset(of: run.sourceWordKeys),
               run.sourceWordDigests.isDisjoint(with: localSourceWordDigests) {
                return false
            }
            return true
        }

        struct WinningOrdinal {
            let personRow: SyncRow
            let personDigest: String
            let stamp: SpeakerEditStamp
            let editedAt: Int64?
            let writer: String?
            let transferred: Int64
            let originalID: Int64
        }

        var winnerByOrdinal: [Int: WinningOrdinal] = [:]
        for run in survivingServerLines {
            let editedAt = run.rawRow?["editedAt"]?.int64Value
            let writer = run.rawRow?["writer"]?.stringValue
            let transferred = run.rawRow?["transferred"]?.int64Value ?? 0
            for ord in run.ordinals {
                winnerByOrdinal[ord] = WinningOrdinal(
                    personRow: run.personRow, personDigest: run.personDigest, stamp: run.stamp,
                    editedAt: editedAt, writer: writer, transferred: transferred, originalID: run.originalID
                )
            }
        }
        for run in survivingLocalLines {
            let editedAt = run.rawRow?["editedAt"]?.int64Value
            let writer = run.rawRow?["writer"]?.stringValue
            let transferred = run.rawRow?["transferred"]?.int64Value ?? 0
            for ord in run.ordinals {
                if let existing = winnerByOrdinal[ord] {
                    if run.stamp > existing.stamp {
                        winnerByOrdinal[ord] = WinningOrdinal(
                            personRow: run.personRow, personDigest: run.personDigest, stamp: run.stamp,
                            editedAt: editedAt, writer: writer, transferred: transferred, originalID: run.originalID
                        )
                    }
                } else {
                    winnerByOrdinal[ord] = WinningOrdinal(
                        personRow: run.personRow, personDigest: run.personDigest, stamp: run.stamp,
                        editedAt: editedAt, writer: writer, transferred: transferred, originalID: run.originalID
                    )
                }
            }
        }

        // Group winning per-ordinal overrides into contiguous per-utterance runs,
        // preserving `transferred` and chronological ordering for undo.
        let sortedOrdinals = winnerByOrdinal.keys.sorted()
        var currentLineOrds: [Int] = []
        var currentLineMeta: (personRow: SyncRow, personDigest: String, utt: Int?, editedAt: Int64?, writer: String?, transferred: Int64, originalID: Int64)?
        func flushMergedLine() throws {
            guard !currentLineOrds.isEmpty, let meta = currentLineMeta,
                  let first = currentLineOrds.first, let last = currentLineOrds.last else {
                currentLineOrds = []
                currentLineMeta = nil
                return
            }
            let selected = try JSONEncoder().encode(currentLineOrds)
            let row: SyncRow = [
                "turn": .string("remote-\(first)"),
                "lastWord": .int(Int64(last)),
                "transferred": .int(meta.transferred),
                "selectedWords": .blob(selected),
                "editedAt": meta.editedAt.map(SyncValue.int) ?? .null,
                "writer": meta.writer.map(SyncValue.string) ?? .null
            ]
            orderedOps.append(OrderedPendingOp(
                editedAt: meta.editedAt ?? 0,
                originalID: meta.originalID,
                tieBreaker: "l:\(first):\(meta.personDigest)",
                build: { seq in .rawLine(oldID: seq, row: row, person: meta.personRow) }
            ))
            currentLineOrds = []
            currentLineMeta = nil
        }
        for ord in sortedOrdinals {
            let entry = winnerByOrdinal[ord]!
            let utt = targetContext.utteranceByOrdinal[ord]
            if let meta = currentLineMeta,
               meta.personDigest == entry.personDigest,
               meta.utt == utt,
               meta.transferred == entry.transferred,
               meta.editedAt == entry.editedAt,
               meta.writer == entry.writer,
               let prev = currentLineOrds.last,
               ord == prev + 1 {
                currentLineOrds.append(ord)
            } else {
                try flushMergedLine()
                currentLineOrds = [ord]
                currentLineMeta = (entry.personRow, entry.personDigest, utt, entry.editedAt, entry.writer, entry.transferred, entry.originalID)
            }
        }
        try flushMergedLine()

        // 3. Merge voice rejections per `(voice, externalID)` (U9, AC2).
        var localRejMap: [VoiceExternalKey: (row: SyncRow, stamp: SpeakerEditStamp)] = [:]
        for raw in (local.tables["voiceRejections"] ?? []).sorted(by: { ($0["id"]?.int64Value ?? 0) < ($1["id"]?.int64Value ?? 0) }) {
            let row = normalizedRow(raw, fallbackWriter: normalizedLocalWriter)
            guard let voice = row["voice"]?.int64Value, let ext = row["externalID"]?.stringValue else { continue }
            let key = VoiceExternalKey(voice: voice, externalID: ext)
            let digest = voiceRejectionDigest(voice: Int(voice), externalID: ext)
            localRejMap[key] = (row, stamp(for: row, fallbackWriter: normalizedLocalWriter, tieBreaker: digest))
        }
        var serverRejMap: [VoiceExternalKey: (row: SyncRow, stamp: SpeakerEditStamp)] = [:]
        for row in (incoming.tables["voiceRejections"] ?? []).sorted(by: { ($0["id"]?.int64Value ?? 0) < ($1["id"]?.int64Value ?? 0) }) {
            guard let voice = row["voice"]?.int64Value, let ext = row["externalID"]?.stringValue else { continue }
            let key = VoiceExternalKey(voice: voice, externalID: ext)
            let digest = voiceRejectionDigest(voice: Int(voice), externalID: ext)
            serverRejMap[key] = (row, stamp(for: row, fallbackWriter: "", tieBreaker: digest))
        }

        let allRejKeys = Set(localRejMap.keys).union(serverRejMap.keys).sorted { lhs, rhs in
            lhs.voice == rhs.voice ? lhs.externalID < rhs.externalID : lhs.voice < rhs.voice
        }
        for key in allRejKeys {
            let digest = voiceRejectionDigest(voice: Int(key.voice), externalID: key.externalID)
            let chosenRow: SyncRow?
            switch (localRejMap[key], serverRejMap[key]) {
            case (.some(let l), .some(let s)):
                chosenRow = l.stamp >= s.stamp ? l.row : s.row
            case (.some(let l), .none):
                chosenRow = (lastAccepted != nil && acceptedRejections.contains(digest)) ? nil : l.row
            case (.none, .some(let s)):
                chosenRow = (lastAccepted != nil && acceptedRejections.contains(digest)) ? nil : s.row
            case (.none, .none):
                chosenRow = nil
            }
            if let chosenRow {
                let editedAt = chosenRow["editedAt"]?.int64Value ?? 0
                let origID = chosenRow["id"]?.int64Value ?? 0
                orderedOps.append(OrderedPendingOp(
                    editedAt: editedAt,
                    originalID: origID,
                    tieBreaker: "r:\(key.voice):\(key.externalID)",
                    build: { seq in .rejection(oldID: seq, voice: key.voice, externalID: key.externalID, row: chosenRow) }
                ))
            }
        }

        // Preserve chronological edit order so `undoAssignment` always reverses the true latest edit.
        let sortedOps = orderedOps.sorted { lhs, rhs in
            if lhs.editedAt != rhs.editedAt { return lhs.editedAt < rhs.editedAt }
            if lhs.originalID != rhs.originalID { return lhs.originalID < rhs.originalID }
            return lhs.tieBreaker < rhs.tieBreaker
        }
        let pendingOps: [PendingSpeakerOp] = sortedOps.enumerated().map { idx, op in
            op.build(Int64(idx + 1))
        }

        try appendPendingSpeakerOps(
            pendingOps,
            recordingKey: recordingKey,
            runKey: runKey,
            people: &mergedPeople,
            assignments: &mergedAssignments,
            rejections: &mergedRejections,
            in: db
        )

        var result = winningSnapshot
        result.tables["people"] = mergedPeople
        result.tables["assignments"] = mergedAssignments
        result.tables["voiceRejections"] = mergedRejections

        // Compare semantic speaker digests (plus winning group stamps) against the winning baseline so
        // identical converged states never trigger spurious re-uploads or writes.
        let baselineGroups = winningIsLocal ? localGroups : serverGroups
        let (mergedGroups, mergedLines, _, mergedRejs) = extractAssignmentDigests(from: result)
        let (winGroups, winLines, _, winRejs) = extractAssignmentDigests(from: winningSnapshot)
        var differsFromWinning = mergedGroups != winGroups || mergedLines != winLines || mergedRejs != winRejs
        if !differsFromWinning {
            for (voice, chosenStamp) in chosenGroupStamps {
                if baselineGroups[voice]?.stamp != chosenStamp {
                    differsFromWinning = true
                    break
                }
            }
        }
        return (result, differsFromWinning)
    }

    private static func sourceTimelineWordDigest(key: SourceWordKey, personDigest: String) -> String {
        let raw = "\(personDigest)|\(key.sourceStartUS):\(key.text)"
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func extractAssignmentDigests(from snapshot: SyncRecordingSnapshot) -> (groups: [String: String], lines: [String], sourceLines: [String], rejections: [String]) {
        var peopleDigests: [String: String] = [:]
        for row in snapshot.tables["people"] ?? [] {
            guard let id = row["id"]?.stringValue else { continue }
            let name = row["name"]?.stringValue ?? ""
            let externalID = row["externalID"]?.stringValue
            peopleDigests[id] = personEditDigest(name: name, externalID: externalID)
        }

        let sortedAssignments = (snapshot.tables["assignments"] ?? []).sorted {
            ($0["id"]?.int64Value ?? 0) < ($1["id"]?.int64Value ?? 0)
        }
        var groupDigests: [String: String] = [:]
        for row in sortedAssignments {
            if let voice = row["voice"]?.int64Value,
               let personID = row["person"]?.stringValue,
               let digest = peopleDigests[personID] {
                groupDigests[String(voice)] = digest
            }
        }

        let context = snapshotRemoteContext(from: snapshot)
        let ranges = snapshotSourceRanges(from: snapshot)
        var lineDigests: [String] = []
        var sourceWordDigests = Set<String>()
        for subRun in effectiveLineSubRuns(sortedAssignments: sortedAssignments, context: context) {
            guard let personDigest = peopleDigests[subRun.personID] else { continue }
            let matchedWords = subRun.ordinals.compactMap { num -> (span: Span, text: String)? in
                guard let w = context.wordsByNumber[num] else { return nil }
                return (w.span, w.text)
            }
            if !matchedWords.isEmpty {
                lineDigests.append(lineEditDigest(words: matchedWords, personDigest: personDigest))
                for word in matchedWords {
                    let key = SourceWordKey(sourceStartUS: sourceTimelineTime(word.span.startUS, in: ranges), text: word.text)
                    sourceWordDigests.insert(sourceTimelineWordDigest(key: key, personDigest: personDigest))
                }
            }
        }

        var rejectionDigests: [String] = []
        for row in snapshot.tables["voiceRejections"] ?? [] {
            if let voice = row["voice"]?.int64Value, let externalID = row["externalID"]?.stringValue {
                rejectionDigests.append(voiceRejectionDigest(voice: Int(voice), externalID: externalID))
            }
        }
        return (groupDigests, lineDigests.sorted(), sourceWordDigests.sorted(), rejectionDigests.sorted())
    }

    private static func snapshotsEquivalent(_ local: SyncRecordingSnapshot,
                                            _ incoming: SyncRecordingSnapshot,
                                            tables: [String] = allExportedRecordingTables,
                                            in db: Database) -> Bool {
        let normalizedLocal = normalizeRelativeIDs(local)
        let normalizedIncoming = normalizeRelativeIDs(incoming)
        for table in tables {
            let columns = (try? db.columns(in: table)) ?? []
            let defaults: [String: SyncValue] = Dictionary(uniqueKeysWithValues: columns.map { col in
                (col.name, defaultSyncValue(for: col))
            })
            let colNames = columns.map(\.name)
            let localRows = sortRowsCanonically(normalizedLocal.tables[table] ?? [], columns: colNames, defaults: defaults)
            let incomingRows = sortRowsCanonically(normalizedIncoming.tables[table] ?? [], columns: colNames, defaults: defaults)
            guard localRows.count == incomingRows.count else { return false }
            for (lRow, iRow) in zip(localRows, incomingRows) {
                for column in columns {
                    let lVal = lRow[column.name] ?? defaults[column.name] ?? .null
                    let iVal = iRow[column.name] ?? defaults[column.name] ?? .null
                    if !lVal.isEquivalent(to: iVal) { return false }
                }
            }
        }
        return true
    }

    private static func sortRowsCanonically(_ rows: [SyncRow], columns: [String], defaults: [String: SyncValue]) -> [SyncRow] {
        rows.sorted { lhs, rhs in
            for col in columns {
                let lVal = lhs[col] ?? defaults[col] ?? .null
                let rVal = rhs[col] ?? defaults[col] ?? .null
                if lVal.isEquivalent(to: rVal) { continue }
                return canonicalSortKey(lVal) < canonicalSortKey(rVal)
            }
            return false
        }
    }

    private static func canonicalSortKey(_ value: SyncValue) -> String {
        switch value {
        case .null: return "0:"
        case .int(let v): return "1:\(String(format: "%020lld", v))"
        case .double(let v):
            if let exact = Int64(exactly: v) { return "1:\(String(format: "%020lld", exact))" }
            return "1:\(v)"
        case .string(let s): return "2:\(s)"
        case .blob(let d): return "3:\(d.base64EncodedString())"
        }
    }

    private static func defaultSyncValue(for column: ColumnInfo) -> SyncValue {
        guard let raw = column.defaultValueSQL else { return .null }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.uppercased() == "NULL" { return .null }
        if trimmed.hasPrefix("'"), trimmed.hasSuffix("'"), trimmed.count >= 2 {
            let inner = String(trimmed.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
            return .string(inner)
        }
        if let intVal = Int64(trimmed) { return .int(intVal) }
        if let doubleVal = Double(trimmed) { return .double(doubleVal) }
        return .null
    }

    private static func normalizeRelativeIDs(_ snapshot: SyncRecordingSnapshot) -> SyncRecordingSnapshot {
        var tables = snapshot.tables
        let people = (tables["people"] ?? []).sorted { ($0["id"]?.stringValue ?? "") < ($1["id"]?.stringValue ?? "") }
        let (normPeople, normAssignments, normRejections) = assignIDs(
            people: people,
            assignments: tables["assignments"] ?? [],
            rejections: tables["voiceRejections"] ?? [],
            startingAt: 1
        )
        tables["people"] = normPeople
        tables["assignments"] = normAssignments
        tables["voiceRejections"] = normRejections
        return SyncRecordingSnapshot(tables: tables)
    }
}
