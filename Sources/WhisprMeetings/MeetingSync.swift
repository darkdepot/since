import CryptoKit
import Foundation
import GRDB
import WhisprCore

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

    /// External Meet person UUIDs referenced by speaker assignments, voice names, or voice rejections.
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
    public let groupAssignmentDigests: [String: String]?
    public let lineEditDigests: [String]?
    public let voiceRejectionDigests: [String]?

    public init(contentSHA256: String,
                assignmentsSHA256: String,
                groupAssignmentDigests: [String: String]? = nil,
                lineEditDigests: [String]? = nil,
                voiceRejectionDigests: [String]? = nil) {
        self.contentSHA256 = contentSHA256
        self.assignmentsSHA256 = assignmentsSHA256
        self.groupAssignmentDigests = groupAssignmentDigests
        self.lineEditDigests = lineEditDigests
        self.voiceRejectionDigests = voiceRejectionDigests
    }
}

public enum SyncRecordingImportResult: Equatable, Sendable {
    case applied(SyncRecordingFingerprints, hadLocalSpeakerEdits: Bool = false)
    case unchanged(SyncRecordingFingerprints, hasLocalSpeakerEdits: Bool = false)
    case locallyDeleted
    case recordingInProgress
}

extension MeetingStore {
    /// Checks every registered part file's SHA-256 and sample count (falling back to an intact
    /// local `packedAudio` copy, or a `.remote` packed track that has not been downloaded yet)
    /// without calling `readPart` and without mutating `localcalls.sqlite` (U9, U11).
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

    /// True if at least one registered part file exists on disk in this store's folder for `meeting`.
    public func hasLocalPartFiles(_ meeting: UUID) async throws -> Bool {
        try await Self.io {
            guard let recording = try? disk.snapshot(meeting) else { return false }
            let fm = FileManager.default
            return recording.tracks.flatMap(\.parts).contains { fm.fileExists(atPath: $0.file.path) }
        }
    }

    /// True if at least one registered part file for `channel` exists on disk for `meeting`.
    public func hasLocalPartFiles(_ meeting: UUID, channel: Channel) async throws -> Bool {
        try await Self.io {
            guard let recording = try? disk.snapshot(meeting),
                  let track = recording.tracks.first(where: { $0.channel == channel }) else {
                return false
            }
            let fm = FileManager.default
            return track.parts.contains { fm.fileExists(atPath: $0.file.path) }
        }
    }

    /// Fast SQLite-only digest of `parts` rows per meeting (zero WAV disk reads) for detecting
    /// audio edits (trim, split, restore, continuation join) across hundreds of archived meetings (U6).
    public func partsSignatures(for ids: [UUID]) async throws -> [UUID: String] {
        guard !ids.isEmpty else { return [:] }
        return try await Self.io {
            try disk.db.read { db in
                let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                let rows = try Row.fetchAll(db, sql: """
                    SELECT meeting, channel, number, startUS, samples, sha256
                    FROM parts
                    WHERE meeting IN (\(placeholders))
                    ORDER BY meeting ASC, channel ASC, number ASC
                    """, arguments: StatementArguments(ids.map(\.uuidString)))
                var grouped: [UUID: [String]] = [:]
                for row in rows {
                    guard let rawID: String = row["meeting"], let uuid = UUID(uuidString: rawID) else { continue }
                    let ch: String = row["channel"]
                    let num: Int = row["number"]
                    let startUS: Int64 = row["startUS"]
                    let samples: Int = row["samples"]
                    let sha: String = row["sha256"]
                    grouped[uuid, default: []].append("\(ch)|\(num)|\(startUS)|\(samples)|\(sha)")
                }
                var result: [UUID: String] = [:]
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
                for row in try Row.fetchAll(db, sql: """
                    SELECT channel, number, startUS, samples, sha256 FROM parts
                    WHERE meeting=? ORDER BY channel ASC, number ASC
                    """, arguments: [key]) {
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
                    SELECT id, voice, turn, lastWord, person, transferred, selectedWords FROM assignments
                    WHERE run=? ORDER BY id ASC
                    """, arguments: [runID]) {
                    let voice: String = (row["voice"] as Int64?).map(String.init) ?? ""
                    let turn: String = row["turn"] ?? ""
                    let lastWord: String = (row["lastWord"] as Int64?).map(String.init) ?? ""
                    let selected: String = (row["selectedWords"] as Data?).map { $0.base64EncodedString() } ?? ""
                    feed("a|\(row["id"] as Int64)|\(voice)|\(turn)|\(lastWord)|\(row["person"] as String)|\(row["transferred"] as Int)|\(selected)")
                }
                for row in try Row.fetchAll(db, sql: """
                    SELECT voice, externalID FROM voiceNames
                    WHERE run=? ORDER BY voice ASC
                    """, arguments: [runID]) {
                    feed("vn|\(row["voice"] as Int64)|\(row["externalID"] as String)")
                }
                for row in try Row.fetchAll(db, sql: """
                    SELECT id, voice, externalID, transferred FROM voiceRejections
                    WHERE run=? ORDER BY id ASC
                    """, arguments: [runID]) {
                    feed("vr|\(row["id"] as Int64)|\(row["voice"] as Int64)|\(row["externalID"] as String)|\(row["transferred"] as Int)")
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
    /// speaker `people`, and continuation `recordingJoins`.
    /// Never modifies `localcalls.sqlite`, even when `unreadableParts` overlays unreadable gaps (U5, U8, U9).
    public func exportSyncRecording(_ meeting: UUID, unreadableParts: Set<SyncUnreadablePart> = []) async throws -> SyncRecordingSnapshot {
        try await Self.io {
            try disk.db.read { db in
                try MeetingDatabase.exportSyncRecording(meeting, unreadableParts: unreadableParts, in: db)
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

    /// Atomically imports one published recording snapshot into `localcalls.sqlite` (U5, U7, U13).
    /// Re-issues database-assigned IDs (`assignments.id`, `voiceRejections.id`, `people.linkedAtAssignment`),
    /// skips unknown columns, applies schema defaults for missing columns, preserves local speaker
    /// edits when `lastAccepted` is supplied (R5/U13), and writes zero rows when identical.
    public func importSyncRecording(_ snapshot: SyncRecordingSnapshot,
                                    personIDRemap: [String: String] = [:],
                                    lastAccepted: SyncRecordingFingerprints? = nil,
                                    allowResetReimport: Bool = false,
                                    preserveOwnLocal: Bool = false,
                                    preserveLocalSpeakerSuperset: Bool = false,
                                    exportedBaseline: SyncRecordingFingerprints? = nil) async throws -> SyncRecordingImportResult {
        try await Self.io {
            try disk.db.write { db in
                try MeetingDatabase.importSyncRecording(snapshot, personIDRemap: personIDRemap,
                                                        lastAccepted: lastAccepted,
                                                        allowResetReimport: allowResetReimport,
                                                        preserveOwnLocal: preserveOwnLocal,
                                                        preserveLocalSpeakerSuperset: preserveLocalSpeakerSuperset,
                                                        exportedBaseline: exportedBaseline,
                                                        in: db)
            }
        }
    }
}

extension MeetingDatabase {
    private static let meetingKeyedSyncTables: Set<String> = [
        "tracks", "parts", "gaps", "meetingDevices", "recordingRanges"
    ]

    private static let syncOrderBy: [String: String] = [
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
        "recordingJoins": "offsetUS, part"
    ]

    private static var allExportedRecordingTables: [String] {
        ["meetings", "runs", "people"] + syncTables + ["recordingJoins"]
    }

    static func syncRow(_ row: Row) -> SyncRow {
        var result: SyncRow = [:]
        result.reserveCapacity(row.count)
        for (column, value) in row {
            result[column] = SyncValue(value)
        }
        return result
    }

    static func exportSyncRecording(_ meeting: UUID, unreadableParts: Set<SyncUnreadablePart>, in db: Database) throws -> SyncRecordingSnapshot {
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
            } else {
                tables[table] = rows.map(syncRow)
            }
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
                                    in db: Database) throws -> SyncRecordingImportResult {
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
              UUID(uuidString: runKey) != nil else {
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
                return .locallyDeleted
            }
        }
        guard try !hasConflictingJournal(db, meetings: [recordingKey]) else {
            throw MeetingAudioError.busy
        }

        let existingOutcome = try String.fetchOne(db, sql: "SELECT outcome FROM meetings WHERE id=?", arguments: [recordingKey])
        if existingOutcome == "recording" {
            return .recordingInProgress
        }

        // Validate scope isolation and apply person ID remapping before comparing or writing.
        let prepared = try prepareIncomingSnapshot(snapshot, recordingKey: recordingKey, runKey: runKey,
                                                   outcome: outcome, personIDRemap: personIDRemap, in: db)
        let incomingFingerprints = try fingerprints(for: prepared, in: db)

        // R5/U13: if the recording payload did not change since the last accepted version,
        // keep the local recording untouched (including any local speaker assignments on Mac B).
        if existingOutcome != nil,
           let lastAccepted,
           lastAccepted.contentSHA256 == incomingFingerprints.contentSHA256 {
            return .unchanged(incomingFingerprints, hasLocalSpeakerEdits: false)
        }

        // AC2/AC3: skip all writes when local recording already matches the incoming published state.
        let existingLocal = existingOutcome != nil ? (try? exportSyncRecording(recordingID, unreadableParts: [], in: db)) : nil
        if let existingLocal, snapshotsEquivalent(existingLocal, prepared, in: db) {
            return .unchanged(incomingFingerprints, hasLocalSpeakerEdits: false)
        }

        // AC8: first import of an own exported file on the same Mac must never overwrite
        // newer local edits made after export.
        if existingOutcome != nil, lastAccepted == nil, preserveOwnLocal {
            return .unchanged(incomingFingerprints, hasLocalSpeakerEdits: false)
        }

        // R5/U13/AC1: if the user edited speaker assignments locally, preserve them across updates:
        // - Same published run: retain local people/assignments/voiceRejections directly.
        // - New published run (e.g., continuation or reprocessing): capture local edits before
        //   replacing the run and transfer them onto the new run's matching voices and unchanged utterances.
        var effective = prepared
        var localEditsToTransfer: LocalRunSpeakerEdits?
        var hadLocalSpeakerEdits = false
        var continuationLimit: Int64 = .max
        if let existingLocal, lastAccepted == nil, preserveLocalSpeakerSuperset,
           existingLocal.tables["runs"]?.first?["id"]?.stringValue == runKey {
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
                    if snapshotsEquivalent(existingLocal, effective, in: db) {
                        return .unchanged(incomingFingerprints, hasLocalSpeakerEdits: true)
                    }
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
                    if snapshotsEquivalent(existingLocal, effective, in: db) {
                        return .unchanged(incomingFingerprints, hasLocalSpeakerEdits: true)
                    }
                }
            }
        }
        if let existingLocal, let lastAccepted {
            let localFingerprints = try fingerprints(for: existingLocal, in: db)
            let localDiffersFromAccepted = localFingerprints.assignmentsSHA256 != lastAccepted.assignmentsSHA256
            let localDiffersFromIncoming = localFingerprints.assignmentsSHA256 != incomingFingerprints.assignmentsSHA256
            if localDiffersFromAccepted || localDiffersFromIncoming {
                hadLocalSpeakerEdits = localDiffersFromIncoming || localDiffersFromAccepted
                let existingRunID = existingLocal.tables["runs"]?.first?["id"]?.stringValue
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
                        if snapshotsEquivalent(existingLocal, effective, in: db) {
                            return .unchanged(incomingFingerprints, hasLocalSpeakerEdits: localDiffersFromIncoming)
                        }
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
                        in: db
                    )
                }
            }
        }

        // Preserve local `packedAudio` rows across updates when the channel's `parts` are unchanged,
        // and remove them before deleting `tracks` to satisfy the foreign key constraint.
        let preservedPackedAudio: [SyncRow]
        if existingOutcome != nil, try db.tableExists("packedAudio") {
            let existingPacked = try Row.fetchAll(db, sql: "SELECT * FROM packedAudio WHERE meeting=?",
                                                  arguments: [recordingKey]).map(syncRow)
            if existingPacked.isEmpty {
                preservedPackedAudio = []
            } else {
                let oldParts = try partSignaturesByChannel(recordingKey: recordingKey, in: db)
                let newParts = partSignaturesByChannel(from: effective.tables["parts"] ?? [])
                let newChannels = Set((effective.tables["tracks"] ?? []).compactMap { $0["channel"]?.stringValue })
                preservedPackedAudio = existingPacked.filter { row in
                    guard let channel = row["channel"]?.stringValue, newChannels.contains(channel) else { return false }
                    return oldParts[channel] == newParts[channel]
                }
            }
        } else {
            preservedPackedAudio = []
        }

        if existingOutcome != nil {
            if existingOutcome != outcome {
                try db.execute(sql: "UPDATE meetings SET outcome=? WHERE id=?", arguments: [outcome, recordingKey])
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

        var tablesToInsert = effective.tables
        tablesToInsert["people"] = remappedPeople
        tablesToInsert["assignments"] = remappedAssignments
        tablesToInsert["voiceRejections"] = remappedRejections

        // Insert in parent-before-child order so foreign keys always hold.
        let insertOrder = [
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
        if let edits = localEditsToTransfer, let newRunUUID = UUID(uuidString: runKey) {
            try replayLocalSpeakerEdits(
                edits,
                onto: ReviewKey(meetingID: recordingID, runID: newRunUUID),
                before: continuationLimit,
                in: db
            )
        }
        return .applied(incomingFingerprints, hadLocalSpeakerEdits: hadLocalSpeakerEdits)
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
        }
        let turns: [Turn]
        let utterances: [Utterance]
        let peopleByID: [String: PersonInfo]
        let groupAssignments: [Int: PersonInfo]
        let lineEdits: [LineEdit]
        let voiceRejections: [(voice: Int, externalID: String)]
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
                                                 lastAccepted: SyncRecordingFingerprints,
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

        let acceptedGroups = lastAccepted.groupAssignmentDigests
        var groupAssignments: [Int: LocalRunSpeakerEdits.PersonInfo] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT voice, person FROM assignments WHERE run=? AND voice IS NOT NULL ORDER BY id", arguments: [run]) {
            if let voice: Int = row["voice"], let person = peopleByID[row["person"] as String] {
                groupAssignments[voice] = person
            }
        }
        if let acceptedGroups {
            groupAssignments = groupAssignments.filter { voice, person in
                acceptedGroups[String(voice)] != person.digest
            }
        }

        let acceptedLines = lastAccepted.lineEditDigests.map(Set.init)
        let corrections = try MeetingStore.corrections(db, run: run, turns: turns, lastRemote: words.last?.number)
        var editsState = TranscriptLines.RemoteEdits(turns: turns, remote: words)
        for (_, correction) in corrections {
            _ = editsState.apply(correction)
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
                lineEdits.append(LocalRunSpeakerEdits.LineEdit(
                    words: matchedWords,
                    utteranceSpan: span,
                    isWholeTurn: wholeUtterance != nil,
                    person: person
                ))
            }
        }

        let acceptedRejections = lastAccepted.voiceRejectionDigests.map(Set.init)
        let rejections = try Row.fetchAll(db, sql: """
            SELECT vr.voice, vr.externalID FROM voiceRejections vr
            WHERE vr.run=? AND \(MeetingStore.activeVoiceRejectionSQL)
            ORDER BY vr.id
            """, arguments: [run]).compactMap { row -> (voice: Int, externalID: String)? in
                let voice: Int = row["voice"]
                let externalID: String = row["externalID"]
                if let acceptedRejections, acceptedRejections.contains(voiceRejectionDigest(voice: voice, externalID: externalID)) {
                    return nil
                }
                return (voice: voice, externalID: externalID)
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

    private static func utterancesMatch(_ lhs: LocalRunSpeakerEdits.Utterance, _ rhs: LocalRunSpeakerEdits.Utterance) -> Bool {
        guard lhs.turn.span == rhs.turn.span, lhs.words.count == rhs.words.count else { return false }
        for (l, r) in zip(lhs.words, rhs.words) {
            if l.span != r.span || l.text != r.text { return false }
        }
        return true
    }

    private static func replayLocalSpeakerEdits(_ edits: LocalRunSpeakerEdits,
                                                onto newKey: ReviewKey,
                                                before limit: Int64,
                                                in db: Database) throws {
        let meeting = newKey.meetingID.uuidString
        let run = newKey.runID.uuidString
        let targetTurns = try MeetingStore.sourceTurns(newKey, db)
        let targetWords = try MeetingStore.numberedWords(db, run: run, channel: "remote")
        let targetUtterances = try uneditedRemoteUtterances(key: newKey, sourceTurns: targetTurns, remoteWords: targetWords, in: db)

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

        func insertLineOverride(ordinals: [Int], person: LocalRunSpeakerEdits.PersonInfo) throws {
            guard let first = ordinals.first, let last = ordinals.last else { return }
            let personID = try ensurePerson(person)
            let selected = try JSONEncoder().encode(ordinals)
            try db.execute(sql: """
                INSERT INTO assignments(id, run, turn, lastWord, person, transferred, selectedWords)
                VALUES (\(MeetingStore.nextAssignment), ?, ?, ?, ?, 1, ?)
                """, arguments: [run, "remote-\(first)", last, personID, selected])
            if person.externalID != nil {
                try db.execute(sql: "UPDATE people SET linkedAtAssignment=? WHERE id=? AND linkedAtAssignment IS NULL",
                               arguments: [db.lastInsertedRowID, personID])
            }
        }

        // Transfer group assignments and voice rejections via AssignmentTransfer, stopping at the
        // first continuation join boundary so longer continuations still match prior voices (AC1).
        // Never allow a modified utterance to inherit a local group name: only transfer a blanket
        // group assignment when every pre-limit utterance of that voice kept identical words & timing;
        // otherwise transfer the local name only onto the unchanged utterances as line overrides.
        let groupMap = edits.groupAssignments.mapValues(\.id)
        let transfer = AssignmentTransfer(from: edits.turns, to: targetTurns, groups: groupMap, before: limit)
        var fallbackGroupLineEdits: [LocalRunSpeakerEdits.LineEdit] = []
        for (oldVoice, info) in edits.groupAssignments.sorted(by: { $0.key < $1.key }) {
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
                    let personID = try ensurePerson(info)
                    try db.execute(sql: """
                        INSERT INTO assignments(id, run, voice, turn, person, transferred)
                        VALUES (\(MeetingStore.nextAssignment), ?, ?, NULL, ?, 1)
                        """, arguments: [run, newVoice, personID])
                    if info.externalID != nil {
                        try db.execute(sql: "UPDATE people SET linkedAtAssignment=? WHERE id=? AND linkedAtAssignment IS NULL",
                                       arguments: [db.lastInsertedRowID, personID])
                    }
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
                    person: info
                ))
            }
        }
        for rejection in edits.voiceRejections {
            guard let newVoice = transfer.voiceMap[rejection.voice] else { continue }
            try db.execute(sql: """
                INSERT OR IGNORE INTO voiceRejections(id, run, voice, externalID, transferred)
                VALUES (\(MeetingStore.nextAssignment), ?, ?, ?, 1)
                """, arguments: [run, newVoice, rejection.externalID])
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
        guard !allLineEdits.isEmpty, !targetWords.isEmpty else { return }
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
                try insertLineOverride(ordinals: matched, person: lineEdit.person)
            }
        }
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

        for table in syncTables + ["recordingJoins"] {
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
        for table in ["packedAudio", "gaps", "parts", "tracks", "meetingDevices"]
            where try db.tableExists(table) {
            try db.execute(sql: "DELETE FROM \(table) WHERE meeting=?", arguments: key)
        }
        try db.execute(sql: "DELETE FROM recordingRanges WHERE meeting=? AND piece=''", arguments: key)
    }

    private static func remapAssignedIDs(people: [SyncRow],
                                         assignments: [SyncRow],
                                         rejections: [SyncRow],
                                         in db: Database) throws -> ([SyncRow], [SyncRow], [SyncRow]) {
        guard !assignments.isEmpty || !rejections.isEmpty else {
            let clearedPeople = people.map { row -> SyncRow in
                var copy = row
                if copy["linkedAtAssignment"] != nil { copy["linkedAtAssignment"] = .null }
                return copy
            }
            return (clearedPeople, [], [])
        }
        let nextBase = try Int64.fetchOne(db, sql: "SELECT \(MeetingStore.nextAssignment)") ?? 1
        return assignIDs(people: people, assignments: assignments, rejections: rejections, startingAt: nextBase)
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

    private static func canonicalTables(_ snapshot: SyncRecordingSnapshot,
                                        tables tableNames: [String],
                                        in db: Database) throws -> [String: [SyncRow]] {
        let normalized = normalizeRelativeIDs(snapshot)
        var canonical: [String: [SyncRow]] = [:]
        for table in tableNames {
            let columns = try db.columns(in: table)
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

    static func fingerprints(for snapshot: SyncRecordingSnapshot, in db: Database) throws -> SyncRecordingFingerprints {
        let all = try canonicalTables(snapshot, tables: allExportedRecordingTables, in: db)
        let assignmentTables: [String: [SyncRow]] = [
            "people": all["people"] ?? [],
            "assignments": all["assignments"] ?? [],
            "voiceRejections": all["voiceRejections"] ?? []
        ]
        let (groupDigests, lineDigests, rejectionDigests) = extractAssignmentDigests(from: snapshot)
        return SyncRecordingFingerprints(
            contentSHA256: try sha256Hex(all),
            assignmentsSHA256: try sha256Hex(assignmentTables),
            groupAssignmentDigests: groupDigests,
            lineEditDigests: lineDigests,
            voiceRejectionDigests: rejectionDigests
        )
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
                    "transferred": localRow["transferred"] ?? .int(0)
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
                    "transferred": localRow["transferred"] ?? .int(0)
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

    private static func extractAssignmentDigests(from snapshot: SyncRecordingSnapshot) -> (groups: [String: String], lines: [String], rejections: [String]) {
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
        var lineDigests: [String] = []
        for subRun in effectiveLineSubRuns(sortedAssignments: sortedAssignments, context: context) {
            guard let personDigest = peopleDigests[subRun.personID] else { continue }
            let matchedWords = subRun.ordinals.compactMap { num -> (span: Span, text: String)? in
                guard let w = context.wordsByNumber[num] else { return nil }
                return (w.span, w.text)
            }
            if !matchedWords.isEmpty {
                lineDigests.append(lineEditDigest(words: matchedWords, personDigest: personDigest))
            }
        }

        var rejectionDigests: [String] = []
        for row in snapshot.tables["voiceRejections"] ?? [] {
            if let voice = row["voice"]?.int64Value, let externalID = row["externalID"]?.stringValue {
                rejectionDigests.append(voiceRejectionDigest(voice: Int(voice), externalID: externalID))
            }
        }
        return (groupDigests, lineDigests.sorted(), rejectionDigests.sorted())
    }

    private static func snapshotsEquivalent(_ local: SyncRecordingSnapshot,
                                            _ incoming: SyncRecordingSnapshot,
                                            in db: Database) -> Bool {
        let normalizedLocal = normalizeRelativeIDs(local)
        let normalizedIncoming = normalizeRelativeIDs(incoming)
        for table in allExportedRecordingTables {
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
