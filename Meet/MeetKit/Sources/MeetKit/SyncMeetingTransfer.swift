import CryptoKit
import Darwin
import Foundation
import GRDB
import WhisprCore
import WhisprMeetings
import zlib

public enum SyncMeetingFormat {
    public static let current = 1
}

/// Audio record reference stored in `Meeting` metadata (U3, U4, U7, U10).
public struct SyncAudioRef: Codable, Equatable, Hashable, Sendable {
    public var channel: String
    public var recordName: String
    public var sha256: String
    public var bytes: Int64
    public var frames: Int64

    public init(channel: String, recordName: String, sha256: String, bytes: Int64, frames: Int64) {
        self.channel = channel
        self.recordName = recordName
        self.sha256 = sha256
        self.bytes = bytes
        self.frames = frames
    }

    /// Deterministic privacy-safe CloudKit `Audio` record name (U3).
    public static func recordName(noteID: UUID, channel: String, sha256: String) -> String {
        "\(noteID.uuidString)-\(channel)-\(String(sha256.lowercased().prefix(16)))"
    }
}

/// Envelope fields mirroring CloudKit `Meeting` record encrypted values (U4, U6, U7).
public struct SyncMeetingMetadata: Codable, Equatable, Sendable {
    public var noteID: UUID
    public var format: Int
    public var minReader: Int
    public var revision: Int64
    public var writer: String
    public var baseRevision: Int64?
    public var baseWriter: String?
    public var deletedAt: String?
    public var contentSHA256: String
    public var audio: [SyncAudioRef]

    public init(noteID: UUID, format: Int = SyncMeetingFormat.current, minReader: Int = SyncMeetingFormat.current,
                revision: Int64 = 1, writer: String, baseRevision: Int64? = nil, baseWriter: String? = nil,
                deletedAt: String? = nil, contentSHA256: String, audio: [SyncAudioRef] = []) {
        self.noteID = noteID
        self.format = format
        self.minReader = minReader
        self.revision = revision
        self.writer = writer
        self.baseRevision = baseRevision
        self.baseWriter = baseWriter
        self.deletedAt = deletedAt
        self.contentSHA256 = contentSHA256
        self.audio = audio
    }
}

/// Format-1 JSON payload (compressed with RFC 1950 zlib for storage/transfer, U5).
public struct SyncMeetingContent: Codable, Equatable, Sendable {
    public var format: Int
    public var minReader: Int
    public var meet: [String: [SyncRow]]
    public var recording: [String: [SyncRow]]?

    public init(format: Int = SyncMeetingFormat.current, minReader: Int = SyncMeetingFormat.current,
                meet: [String: [SyncRow]], recording: [String: [SyncRow]]?) {
        self.format = format
        self.minReader = minReader
        self.meet = meet
        self.recording = recording
    }

    public func canonicalJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public func compressed() throws -> (data: Data, sha256: String) {
        let json = try canonicalJSON()
        let digest = SHA256.hash(data: json).map { String(format: "%02x", $0) }.joined()
        let compressed = try SyncZlib.compress(json)
        return (compressed, digest)
    }

    public static func decompress(_ data: Data, expectedSHA256: String? = nil) throws -> SyncMeetingContent {
        let json = try SyncZlib.decompress(data)
        if let expected = expectedSHA256, !expected.isEmpty {
            let actual = SHA256.hash(data: json).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else { throw SyncTransferError.checksumMismatch }
        }
        return try JSONDecoder().decode(SyncMeetingContent.self, from: json)
    }
}

/// Complete single-file transfer package for one meeting (U4, U5, U7, U8).
public struct SyncMeetingPackage: Equatable, Sendable {
    private static let magic: [UInt8] = [0x53, 0x4E, 0x43, 0x4D] // "SNCM"
    static let maxHeaderLength = 16 * 1024 * 1024
    /// Derived from the 8-byte envelope prefix, `maxHeaderLength`, and zlib's worst-case
    /// compressed size for `SyncZlib.maxDecompressedLength`.
    static let maxFileLength = 8 + maxHeaderLength + Int(compressBound(uLong(SyncZlib.maxDecompressedLength)))

    public var metadata: SyncMeetingMetadata
    /// Zlib-compressed canonical JSON of `SyncMeetingContent`; nil for deletion tombstones (U7).
    public var compressedContent: Data?

    public init(metadata: SyncMeetingMetadata, compressedContent: Data?) {
        self.metadata = metadata
        self.compressedContent = compressedContent
    }

    /// Creates a deletion tombstone without `content`, keeping the `audio` list (U7).
    public static func tombstone(noteID: UUID, revision: Int64, writer: String,
                                 baseRevision: Int64?, baseWriter: String?,
                                 deletedAt: Date = Date(), audio: [SyncAudioRef] = [],
                                 format: Int = SyncMeetingFormat.current,
                                 minReader: Int = SyncMeetingFormat.current) -> SyncMeetingPackage {
        let metadata = SyncMeetingMetadata(
            noteID: noteID,
            format: format,
            minReader: minReader,
            revision: revision,
            writer: writer,
            baseRevision: baseRevision,
            baseWriter: baseWriter,
            deletedAt: MeetDatabase.timestamp(deletedAt),
            contentSHA256: "",
            audio: audio
        )
        return SyncMeetingPackage(metadata: metadata, compressedContent: nil)
    }

    public func encodeFileData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let header = try encoder.encode(metadata)
        guard header.count <= Self.maxHeaderLength else {
            throw SyncTransferError.invalidPackage("Header exceeds size limit")
        }
        var output = Data()
        output.reserveCapacity(8 + header.count + (compressedContent?.count ?? 0))
        output.append(contentsOf: Self.magic)
        var length = UInt32(header.count).bigEndian
        withUnsafeBytes(of: &length) { output.append(contentsOf: $0) }
        output.append(header)
        if let compressedContent {
            output.append(compressedContent)
        }
        return output
    }

    public static func decodeFileData(_ data: Data) throws -> SyncMeetingPackage {
        guard data.count >= 8 else { throw SyncTransferError.invalidPackage("File too short") }
        guard data.count <= Self.maxFileLength else { throw SyncTransferError.invalidPackage("File exceeds size limit") }
        let prefix = Array(data.prefix(4))
        guard prefix == Self.magic else { throw SyncTransferError.invalidPackage("Invalid file header") }
        let headerLength = Int(
            (UInt32(data[data.startIndex + 4]) << 24)
            | (UInt32(data[data.startIndex + 5]) << 16)
            | (UInt32(data[data.startIndex + 6]) << 8)
            | UInt32(data[data.startIndex + 7])
        )
        guard headerLength > 0, headerLength <= Self.maxHeaderLength, 8 + headerLength <= data.count else {
            throw SyncTransferError.invalidPackage("Invalid header length")
        }
        let headerStart = data.index(data.startIndex, offsetBy: 8)
        let headerEnd = data.index(headerStart, offsetBy: headerLength)
        let metadata: SyncMeetingMetadata
        do {
            metadata = try JSONDecoder().decode(SyncMeetingMetadata.self, from: data[headerStart..<headerEnd])
        } catch {
            throw SyncTransferError.invalidPackage("Invalid metadata JSON")
        }
        let body = headerEnd < data.endIndex ? Data(data[headerEnd...]) : nil
        return SyncMeetingPackage(metadata: metadata, compressedContent: body)
    }

    /// Writes atomically via temporary file, F_FULLFSYNC, rename, and parent directory sync (U8, AC7).
    /// Also sweeps stale temporary files left in the destination folder by earlier crashed exports,
    /// without touching unrelated files, directories, symlinks, or active concurrent exports.
    public func writeAtomically(to url: URL) throws {
        let payload = try encodeFileData()
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pid = getpid()
        let temp = directory.appending(path: ".\(url.lastPathComponent).sncm-pid\(pid).\(UUID().uuidString).tmp")
        let tempPath = temp.path

        Self.cleanStaleTempFiles(in: directory, forTargetName: url.lastPathComponent, keeping: temp.lastPathComponent)
        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SyncTransferError.ioFailed }
        var closed = false
        var renamed = false
        defer {
            if !closed { close(fd) }
            if !renamed { try? FileManager.default.removeItem(at: temp) }
        }
        try payload.withUnsafeBytes { raw in
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw SyncTransferError.ioFailed
                }
                remaining -= written
                offset += written
            }
        }
        guard fcntl(fd, F_FULLFSYNC) == 0 else { throw SyncTransferError.ioFailed }
        guard close(fd) == 0 else { closed = true; throw SyncTransferError.ioFailed }
        closed = true
        guard rename(tempPath, url.path) == 0 else { throw SyncTransferError.ioFailed }
        renamed = true
        try Self.syncDirectory(directory)
    }

    private static func cleanStaleTempFiles(in directory: URL, forTargetName targetName: String, keeping currentTempName: String) {
        guard let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        let targetPrefix = ".\(targetName)."
        for entry in entries {
            let name = entry.lastPathComponent
            guard name != currentTempName, name.hasPrefix("."), name.hasSuffix(".tmp") else { continue }
            // Never remove directories, symlinks, or temp files owned by a live process.
            var st = stat()
            guard lstat(entry.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }

            if let ownerPID = Self.ownedTempFilePID(name) {
                if !Self.isProcessAlive(ownerPID) {
                    try? FileManager.default.removeItem(at: entry)
                }
            } else if name.hasPrefix(targetPrefix) {
                // Legacy format from earlier builds: `.<targetName>.<UUID>.tmp`.
                // Require an exact UUID suffix so unrelated files like `.<targetName>.backup.tmp` are never deleted.
                let middle = String(name.dropFirst(targetPrefix.count).dropLast(".tmp".count))
                if UUID(uuidString: middle) != nil {
                    try? FileManager.default.removeItem(at: entry)
                }
            }
        }
    }

    private static func ownedTempFilePID(_ name: String) -> pid_t? {
        guard let markerRange = name.range(of: ".sncm-pid") else { return nil }
        let rest = name[markerRange.upperBound...]
        guard let dot = rest.firstIndex(of: "."),
              let parsed = Int32(rest[..<dot]),
              parsed > 0 else { return nil }
        let afterDot = rest[rest.index(after: dot)...]
        guard afterDot.hasSuffix(".tmp") else { return nil }
        let uuidCandidate = String(afterDot.dropLast(".tmp".count))
        guard UUID(uuidString: uuidCandidate) != nil else { return nil }
        return pid_t(parsed)
    }

    private static func isProcessAlive(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }

    public static func read(from url: URL) throws -> SyncMeetingPackage {
        guard url.isFileURL else { throw SyncTransferError.ioFailed }
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw SyncTransferError.invalidPackage("Not a regular file")
        }
        guard st.st_size >= 0, st.st_size <= Int64(Self.maxFileLength) else {
            throw SyncTransferError.invalidPackage("File exceeds size limit")
        }

        // Read bounded chunks from the opened descriptor so a file growing after fstat
        // cannot force unbounded memory allocation.
        var data = Data()
        data.reserveCapacity(min(Int(st.st_size), 1024 * 1024))
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let remaining = Self.maxFileLength - data.count
            let toRead = min(buffer.count, remaining + 1)
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!, toRead)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if count == 0 { break }
            if count > remaining {
                throw SyncTransferError.invalidPackage("File exceeds size limit")
            }
            data.append(contentsOf: buffer[0..<count])
        }
        return try decodeFileData(data)
    }

    private static func syncDirectory(_ directory: URL) throws {
        let fd = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw SyncTransferError.ioFailed }
        defer { close(fd) }
        _ = fcntl(fd, F_FULLFSYNC)
    }
}

public enum SyncImportStep: Equatable, Sendable {
    case afterRecordingDB
    case afterAppDB
}

public enum SyncImportResult: Equatable, Sendable {
    case applied(noteID: UUID)
    case unchanged(noteID: UUID)
    case requiresUpdate(noteID: UUID, minReader: Int)
    case deletedNotShown(noteID: UUID)
    case tombstoneIgnored(noteID: UUID)
    case locallyDeleted(noteID: UUID)
    case recordingInProgress(noteID: UUID)
}

public enum SyncTransferError: Error, Equatable, Sendable {
    case notFound
    case notReady
    case recordingStoreRequired
    case changedDuringAssembly
    case invalidPackage(String)
    case checksumMismatch
    case compressionFailed
    case ioFailed
}

/// Packs a meeting from two local databases (`localcalls.sqlite` + `meet.sqlite`) into a single
/// compressed transfer file and imports it into another data folder (U3, U5, U6, U7, U8, U13).
public struct SyncMeetingTransfer: Sendable {
    public let database: MeetDatabase
    public let store: MeetingStore?

    public init(database: MeetDatabase, store: MeetingStore? = nil) {
        self.database = database
        self.store = store
    }

    /// Packs one closed, processed meeting into a `SyncMeetingPackage`.
    /// When `unreadableParts` is nil, automatically inspects WAV part files read-only without
    /// modifying `localcalls.sqlite` (U9). Re-assembles if the recording changes mid-read (U8).
    public func exportPackage(noteID: UUID,
                              writer: String,
                              revision: Int64 = 1,
                              baseRevision: Int64? = nil,
                              baseWriter: String? = nil,
                              audio: [SyncAudioRef] = [],
                              unreadableParts: Set<SyncUnreadablePart>? = nil,
                              recordSpeakerBaseline: Bool = true) async throws -> SyncMeetingPackage {
        let initial = try await database.writer.read { db -> (plaudID: String, status: TranscriptStatus, isReceived: Bool, hasLastAccepted: Bool)? in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT plaudID, transcriptStatus FROM notes
                WHERE id = ? AND plaudID <> '' AND plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                """, arguments: [noteID.uuidString]) else { return nil }
            let plaudID: String = row["plaudID"]
            let status = TranscriptStatus(rawValue: row["transcriptStatus"]) ?? .processing
            let sync = try MeetDatabase.syncMeeting(noteID, in: db)
            let isReceived = sync?.origin == .received
            return (plaudID, status, isReceived, sync?.lastAccepted != nil)
        }
        guard let initial else { throw SyncTransferError.notFound }

        if let recordingID = RecordingNote.recordingID(initial.plaudID) {
            guard initial.status == .ready else { throw SyncTransferError.notReady }
            guard let store else { throw SyncTransferError.recordingStoreRequired }
            for _ in 0..<5 {
                let badParts: Set<SyncUnreadablePart>
                if let supplied = unreadableParts {
                    badParts = supplied
                } else if initial.isReceived {
                    // Received cards never own local WAVs; any real damage from the origin Mac is
                    // already recorded in `gaps`, while absent local audio is simply not downloaded.
                    badParts = []
                } else {
                    badParts = try await store.unreadableParts(for: recordingID)
                }
                let firstRecording = try await store.exportSyncRecording(recordingID, unreadableParts: badParts)
                let meetTables = try await database.writer.read { db in
                    try Self.exportMeetTables(noteID: noteID, requireReady: true,
                                              extraPersonIDs: firstRecording.mentionedExternalPersonIDs, in: db)
                }
                let verifyRecording = try await store.exportSyncRecording(recordingID, unreadableParts: badParts)
                if firstRecording == verifyRecording {
                    let content = SyncMeetingContent(meet: meetTables, recording: firstRecording.tables)
                    let (compressed, sha256) = try content.compressed()
                    if recordSpeakerBaseline, !initial.isReceived && !initial.hasLastAccepted,
                       let runID = firstRecording.tables["runs"]?.first?["id"]?.stringValue {
                        let fp = try await store.recordingFingerprints(for: firstRecording)
                        try await Self.recordExportedSpeakerBaseline(
                            noteID: noteID, revision: revision, runID: runID, fingerprints: fp, in: database
                        )
                    }
                    let metadata = SyncMeetingMetadata(
                        noteID: noteID,
                        revision: revision,
                        writer: writer,
                        baseRevision: baseRevision,
                        baseWriter: baseWriter,
                        contentSHA256: sha256,
                        audio: audio
                    )
                    return SyncMeetingPackage(metadata: metadata, compressedContent: compressed)
                }
            }
            throw SyncTransferError.changedDuringAssembly
        } else {
            // PLAUD card without audio recording (U3, AC6).
            guard initial.status == .ready || initial.status == .none else { throw SyncTransferError.notReady }
            let meetTables = try await database.writer.read { db in
                try Self.exportMeetTables(noteID: noteID, requireReady: false, extraPersonIDs: [], in: db)
            }
            let content = SyncMeetingContent(meet: meetTables, recording: nil)
            let (compressed, sha256) = try content.compressed()
            let metadata = SyncMeetingMetadata(
                noteID: noteID,
                revision: revision,
                writer: writer,
                baseRevision: baseRevision,
                baseWriter: baseWriter,
                contentSHA256: sha256,
                audio: audio
            )
            return SyncMeetingPackage(metadata: metadata, compressedContent: compressed)
        }
    }

    public func exportToFile(noteID: UUID,
                             to url: URL,
                             writer: String,
                             revision: Int64 = 1,
                             baseRevision: Int64? = nil,
                             baseWriter: String? = nil,
                             audio: [SyncAudioRef] = [],
                             unreadableParts: Set<SyncUnreadablePart>? = nil) async throws -> SyncMeetingPackage {
        let package = try await exportPackage(noteID: noteID, writer: writer, revision: revision,
                                              baseRevision: baseRevision, baseWriter: baseWriter,
                                              audio: audio, unreadableParts: unreadableParts)
        try package.writeAtomically(to: url)
        return package
    }

    public func importFromFile(at url: URL,
                               accountHash: String = "",
                               localWriter: String? = nil,
                               maxSupportedFormat: Int = SyncMeetingFormat.current,
                               now: Date = Date(),
                               beforeStep: (@Sendable (SyncImportStep) throws -> Void)? = nil) async throws -> SyncImportResult {
        let package = try SyncMeetingPackage.read(from: url)
        return try await importPackage(package, accountHash: accountHash, localWriter: localWriter,
                                       maxSupportedFormat: maxSupportedFormat, now: now, beforeStep: beforeStep)
    }

    /// Imports one meeting package in strict U13 order:
    /// 1) Recording DB (`localcalls.sqlite`), 2) App DB (`meet.sqlite`), 3) `syncMeetings` version last.
    public func importPackage(_ package: SyncMeetingPackage,
                              accountHash: String = "",
                              localWriter: String? = nil,
                              maxSupportedFormat: Int = SyncMeetingFormat.current,
                              now: Date = Date(),
                              beforeStep: (@Sendable (SyncImportStep) throws -> Void)? = nil) async throws -> SyncImportResult {
        let meta = package.metadata
        let noteID = meta.noteID

        // U6 / AC5: refuse newer minReader before touching either database.
        guard meta.minReader <= maxSupportedFormat else {
            return .requiresUpdate(noteID: noteID, minReader: meta.minReader)
        }

        // U7 / AC5: local deletion tombstone prevents an individually deleted note from returning;
        // a marker created only by a full data reset (`syncResetTombstones`) allows re-import.
        let nonResetDeletedByID = try await database.writer.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(
                    SELECT 1 FROM deletedPlaudIDs d
                    WHERE d.id = ? AND d.plaudID NOT IN (SELECT plaudID FROM syncResetTombstones)
                )
                """, arguments: [noteID.uuidString]) == true
        }
        if nonResetDeletedByID {
            return .locallyDeleted(noteID: noteID)
        }

        let existingSync = try database.syncMeeting(noteID)

        // AC2 + version monotonicity: never roll back an already-accepted version or resurrect a tombstone.
        if let existingSync, Self.isStaleOrAlreadyApplied(meta: meta, existing: existingSync) {
            return .unchanged(noteID: noteID)
        }

        // U7: deletion tombstone (no content). K1 never shows an absent deleted meeting
        // and never deletes an already-present local meeting.
        if let deletedAt = meta.deletedAt, !deletedAt.isEmpty {
            return try handleTombstone(meta, existing: existingSync, accountHash: accountHash, now: now)
        }

        guard let compressed = package.compressedContent, !meta.contentSHA256.isEmpty else {
            throw SyncTransferError.invalidPackage("Missing compressed content or checksum")
        }
        let content = try SyncMeetingContent.decompress(compressed, expectedSHA256: meta.contentSHA256)
        guard content.minReader <= maxSupportedFormat else {
            return .requiresUpdate(noteID: noteID, minReader: content.minReader)
        }

        let parsed = try parseMeetTables(content.meet, expectedNoteID: noteID)

        // U7 / AC5: check local deletion tombstones by plaudID too.
        let (hasIndividualDeletion, isResetReimport) = try await database.writer.read { db -> (Bool, Bool) in
            let rows = try Row.fetchAll(db, sql: """
                SELECT d.plaudID,
                       CASE WHEN r.plaudID IS NOT NULL THEN 1 ELSE 0 END AS isReset
                FROM deletedPlaudIDs d
                LEFT JOIN syncResetTombstones r ON r.plaudID = d.plaudID
                WHERE d.id = ? OR d.plaudID = ?
                """, arguments: [noteID.uuidString, parsed.note.plaudID])
            if rows.isEmpty { return (false, false) }
            let individual = rows.contains { ($0["isReset"] as Int) == 0 }
            return (individual, !individual)
        }
        if hasIndividualDeletion {
            return .locallyDeleted(noteID: noteID)
        }

        let recordingID = RecordingNote.recordingID(parsed.note.plaudID)
        if let recordingID, !isResetReimport {
            let wasMergedAway = try await database.writer.read { db in
                try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM recordingEdits WHERE kind = 'merge' AND target = ?)
                    """, arguments: [recordingID.uuidString]) == true
            }
            if wasMergedAway {
                return .locallyDeleted(noteID: noteID)
            }
        }
        if let recordingTables = content.recording {
            guard let expectedRecordingID = recordingID else {
                throw SyncTransferError.invalidPackage("Recording payload present for non-recording note")
            }
            guard let store else { throw SyncTransferError.recordingStoreRequired }
            let snapshot = SyncRecordingSnapshot(tables: recordingTables)
            guard snapshot.recordingID == expectedRecordingID else {
                throw SyncTransferError.invalidPackage("Recording ID does not match note plaudID")
            }
            if !isResetReimport, try await store.isRecordingLocallyDeleted(expectedRecordingID) {
                return .locallyDeleted(noteID: noteID)
            }
        } else if let recordingID, let store, !isResetReimport, try await store.isRecordingLocallyDeleted(recordingID) {
            return .locallyDeleted(noteID: noteID)
        }

        // Detect whether this Mac already owns the local recording before Step 1 mutates anything,
        // so re-importing an own file never disables trim/split (U13, AC8).
        let noteExistedBeforeImport = try await database.writer.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM notes WHERE id = ?)",
                              arguments: [noteID.uuidString]) == true
        }
        let hasLocalAudioOnDisk: Bool
        if let recordingID, let store {
            let hasParts = try await store.hasLocalPartFiles(recordingID)
            let hasFolder = try await store.hasLocalMeetingFolder(recordingID)
            hasLocalAudioOnDisk = hasParts || hasFolder
        } else {
            hasLocalAudioOnDisk = false
        }
        let adoptingForeignUnpublishedPlaud = recordingID == nil
            && existingSync?.archive == true
            && existingSync?.revision == 0
            && localWriter != nil
            && meta.writer != localWriter
        let isOwnOrigin: Bool
        if let existingSync {
            isOwnOrigin = !adoptingForeignUnpublishedPlaud && existingSync.origin == .own
        } else if recordingID != nil {
            isOwnOrigin = noteExistedBeforeImport && hasLocalAudioOnDisk
        } else {
            isOwnOrigin = localWriter != nil && meta.writer == localWriter && noteExistedBeforeImport
        }
        let isOwnCopy: Bool
        if let localWriter {
            isOwnCopy = meta.writer == localWriter
        } else if let existingSync, !existingSync.writer.isEmpty {
            isOwnCopy = meta.writer == existingSync.writer
        } else {
            isOwnCopy = meta.baseRevision == nil && meta.revision == 1
        }
        let preserveOwnLocal = isOwnOrigin && existingSync?.lastAccepted == nil && isOwnCopy
        let preserveLocalSpeakerSuperset = isOwnOrigin && existingSync?.lastAccepted == nil && !isOwnCopy

        // Resolve canonical person IDs from emails before writing to either database (U13).
        let personIDRemap = try await database.writer.read { db in
            try Self.computePersonIDRemap(parsed.people, in: db)
        }

        // Capture pre-import recording-side speaker baseline for legacy v31 `lastAccepted` rows
        // that lack `peopleNames`, before Step 1 overwrites `localcalls.sqlite`.
        let preStep1SpeakerBaseline: (names: [String: String], voiceNameIDs: Set<String>)
        if let recordingID, let store,
           let accepted = existingSync?.lastAccepted, accepted.peopleNames == nil {
            preStep1SpeakerBaseline = (try? await store.recordingSpeakerBaseline(for: recordingID)) ?? ([:], [])
        } else {
            preStep1SpeakerBaseline = ([:], [])
        }

        // Step 1: Recording DB (`localcalls.sqlite`) first (U13).
        var recordingChanged = false
        var hadLocalSpeakerEdits = false
        var recordingFingerprints: SyncRecordingFingerprints?
        if let recordingTables = content.recording, let store {
            let lastRecFingerprints: SyncRecordingFingerprints?
            if let contentSHA = existingSync?.lastAccepted?.recordingContentSHA256,
               let assignSHA = existingSync?.lastAccepted?.recordingAssignmentsSHA256 {
                lastRecFingerprints = SyncRecordingFingerprints(
                    contentSHA256: contentSHA,
                    assignmentsSHA256: assignSHA,
                    groupAssignmentDigests: existingSync?.lastAccepted?.recordingGroupAssignmentDigests,
                    lineEditDigests: existingSync?.lastAccepted?.recordingLineEditDigests,
                    voiceRejectionDigests: existingSync?.lastAccepted?.recordingVoiceRejectionDigests
                )
            } else {
                lastRecFingerprints = nil
            }
            let exportedBaseline: SyncRecordingFingerprints?
            if preserveLocalSpeakerSuperset,
               let incomingRunID = recordingTables["runs"]?.first?["id"]?.stringValue {
                exportedBaseline = try await Self.loadExportedSpeakerBaseline(
                    noteID: noteID, baseRevision: meta.baseRevision, runID: incomingRunID, in: database
                )
            } else {
                exportedBaseline = nil
            }
            let result = try await store.importSyncRecording(
                SyncRecordingSnapshot(tables: recordingTables),
                personIDRemap: personIDRemap,
                lastAccepted: lastRecFingerprints,
                allowResetReimport: isResetReimport,
                preserveOwnLocal: preserveOwnLocal,
                preserveLocalSpeakerSuperset: preserveLocalSpeakerSuperset,
                exportedBaseline: exportedBaseline
            )
            switch result {
            case .applied(let fingerprints, let preservedEdits):
                recordingChanged = true
                hadLocalSpeakerEdits = preservedEdits
                recordingFingerprints = fingerprints
            case .unchanged(let fingerprints, let hasLocalEdits):
                recordingChanged = false
                hadLocalSpeakerEdits = hasLocalEdits
                recordingFingerprints = fingerprints
            case .locallyDeleted:
                return .locallyDeleted(noteID: noteID)
            case .recordingInProgress:
                return .recordingInProgress(noteID: noteID)
            }
        }
        try beforeStep?(.afterRecordingDB)

        // If Step 1 already wrote a different incoming recording in a previous crashed attempt,
        // `preStep1SpeakerBaseline` reflects the incoming revision rather than the v31 Rev-1 baseline.
        let step1AlreadyAppliedDifferentIncoming: Bool
        if let accepted = existingSync?.lastAccepted, accepted.peopleNames == nil,
           !recordingChanged, let fp = recordingFingerprints {
            step1AlreadyAppliedDifferentIncoming =
                fp.contentSHA256 != accepted.recordingContentSHA256
                || fp.assignmentsSHA256 != accepted.recordingAssignmentsSHA256
        } else {
            step1AlreadyAppliedDifferentIncoming = false
        }
        let legacySpeakerNames = step1AlreadyAppliedDifferentIncoming ? [:] : preStep1SpeakerBaseline.names
        let legacyVoiceNameIDs = step1AlreadyAppliedDifferentIncoming ? [] : preStep1SpeakerBaseline.voiceNameIDs

        // When a recording update arrives on a card whose transcript or mentioned person names
        // diverged locally (either because local speaker edits survived, a local person rename was
        // kept, or a prior local edit could not be transferred on a crash-retry after `afterRecordingDB`),
        // regenerate `notes.transcript` from localcalls.sqlite using the merged local + incoming names.
        var renderedLocalTranscript: String?
        let recordingPayloadUpdated = existingSync?.lastAccepted?.recordingContentSHA256 != recordingFingerprints?.contentSHA256
        if content.recording != nil, let recordingID, let store {
            let (localTranscriptDiverged, localPersonNameDiverged) = try await database.writer.read { db -> (Bool, Bool) in
                let transcriptDiverged: Bool
                if let acceptedHash = existingSync?.lastAccepted?.note.transcriptBodySHA256,
                   let current = try String.fetchOne(db, sql: "SELECT transcript FROM notes WHERE id = ?",
                                                       arguments: [noteID.uuidString]) {
                    transcriptDiverged = Self.textSHA256(current) != acceptedHash
                } else {
                    transcriptDiverged = false
                }
                var personDiverged = false
                for entry in parsed.people {
                    let targetID = personIDRemap[entry.incomingID] ?? MeetDatabase.personID(for: entry.email).uuidString
                    guard let existing = try Row.fetchOne(db, sql: "SELECT id, name, createdAt, updatedAt FROM people WHERE id = ? OR email = ? LIMIT 1",
                                                          arguments: [targetID, entry.email]) else { continue }
                    let existingName: String = existing["name"]
                    if existingName != entry.name,
                       !(try Self.evaluateIncomingPersonName(
                           entry: entry,
                           existingID: existing["id"],
                           targetID: targetID,
                           existingName: existingName,
                           existingCreatedAt: existing["createdAt"],
                           existingUpdatedAt: existing["updatedAt"],
                           existingSync: existingSync,
                           legacySpeakerNames: legacySpeakerNames,
                           legacyVoiceNameIDs: legacyVoiceNameIDs,
                           in: db
                       )) {
                        personDiverged = true
                        break
                    }
                }
                return (transcriptDiverged, personDiverged)
            }
            let shouldRenderLocalTranscript =
                localPersonNameDiverged
                || ((recordingChanged || recordingPayloadUpdated) && (
                    hadLocalSpeakerEdits
                    || localTranscriptDiverged
                    || (!preserveOwnLocal && recordingPayloadUpdated && noteExistedBeforeImport && existingSync?.lastAccepted == nil)
                ))
            if shouldRenderLocalTranscript {
                let run = try await store.analysisRun(for: recordingID)
                if run.status == .complete {
                    let review = try await store.review(run.key)
                    let mergedNames = try await database.writer.read { db -> [UUID: String] in
                        let recordingPeople = try MeetDatabase.recordingPeople(db)
                        var names = recordingPeople.names
                        for entry in parsed.people {
                            let targetID = personIDRemap[entry.incomingID] ?? MeetDatabase.personID(for: entry.email).uuidString
                            guard let uuid = UUID(uuidString: targetID), !recordingPeople.removed.contains(uuid) else { continue }
                            let existingRow = try Row.fetchOne(db, sql: "SELECT id, name, createdAt, updatedAt FROM people WHERE id = ? OR email = ? LIMIT 1",
                                                               arguments: [targetID, entry.email])
                            if let existingRow {
                                if try Self.evaluateIncomingPersonName(
                                    entry: entry,
                                    existingID: existingRow["id"],
                                    targetID: targetID,
                                    existingName: existingRow["name"],
                                    existingCreatedAt: existingRow["createdAt"],
                                    existingUpdatedAt: existingRow["updatedAt"],
                                    existingSync: existingSync,
                                    legacySpeakerNames: legacySpeakerNames,
                                    legacyVoiceNameIDs: legacyVoiceNameIDs,
                                    in: db
                                ) {
                                    let display = entry.name.isEmpty ? PersonEmail.visible(entry.email) : entry.name
                                    if let display, !display.isEmpty {
                                        names[uuid] = display
                                    } else {
                                        names[uuid] = nil
                                    }
                                }
                            } else {
                                let display = entry.name.isEmpty ? PersonEmail.visible(entry.email) : entry.name
                                if let display, !display.isEmpty { names[uuid] = display }
                            }
                        }
                        return names
                    }
                    let gaps = parsed.continuations.filter { $0.offsetUS > 0 }.compactMap { cont -> RecordingContinuation? in
                        guard let recUUID = UUID(uuidString: cont.recordingID) else { return nil }
                        return RecordingContinuation(id: recUUID, original: recordingID, offsetUS: cont.offsetUS, gapUS: cont.gapUS)
                    }
                    renderedLocalTranscript = try await RecordingTranscript(
                        review: review,
                        names: mergedNames,
                        gaps: gaps,
                        showVoiceNames: true
                    ).text()
                }
            }
        }

        // Step 2: App DB (`meet.sqlite`) second, without writing `syncMeetings` yet (U13).
        var updatedSeenRevisions = existingSync?.lastAccepted?.seenRevisions ?? [:]
        if let existingSync {
            updatedSeenRevisions[existingSync.writer] = max(updatedSeenRevisions[existingSync.writer] ?? -1, existingSync.revision)
            if let bw = existingSync.baseWriter, let br = existingSync.baseRevision {
                updatedSeenRevisions[bw] = max(updatedSeenRevisions[bw] ?? -1, br)
            }
        }
        updatedSeenRevisions[meta.writer] = max(updatedSeenRevisions[meta.writer] ?? -1, meta.revision)
        if let bw = meta.baseWriter, let br = meta.baseRevision {
            updatedSeenRevisions[bw] = max(updatedSeenRevisions[bw] ?? -1, br)
        }
        let seenRevisions = updatedSeenRevisions
        let localTranscriptOverride = renderedLocalTranscript
        let capturedRecordingFingerprints = recordingFingerprints
        let (appChanged, accepted) = try await database.writer.write { db in
            try Self.applyMeetTables(
                parsed,
                noteID: noteID,
                personIDRemap: personIDRemap,
                existingSync: existingSync,
                legacySpeakerNames: legacySpeakerNames,
                legacyVoiceNameIDs: legacyVoiceNameIDs,
                recordingFingerprints: capturedRecordingFingerprints,
                renderedLocalTranscript: localTranscriptOverride,
                clearResetTombstone: isResetReimport,
                seenRevisions: seenRevisions,
                profileColor: database.profileColor,
                now: now,
                in: db
            )
        }
        try beforeStep?(.afterAppDB)

        // Step 3: Write `syncMeetings` version LAST (U13).
        let syncChanged = try await database.writer.write { db -> Bool in
            let current = try MeetDatabase.syncMeeting(noteID, in: db)
            let adoptingForeignPlaud = recordingID == nil
                && current?.archive == true
                && current?.revision == 0
                && localWriter != nil
                && meta.writer != localWriter
            let origin: SyncMeetingOrigin = (!adoptingForeignPlaud && (current?.origin == .own || isOwnOrigin)) ? .own : .received
            let adoptedForeignArchive = (current == nil && isOwnOrigin && localWriter != nil && meta.writer != localWriter)
            let isArchive = adoptingForeignPlaud ? false : (current?.archive ?? adoptedForeignArchive)
            let isForeignArchive = isArchive && localWriter != nil && meta.writer != localWriter
            let preservedStage: SyncMeetingStage = (origin == .own && !isForeignArchive && current?.stage == .audioPending && current?.audioRefs == meta.audio)
                ? .audioPending
                : .synced
            let nextRecord = SyncMeetingRecord(
                noteID: noteID,
                accountHash: accountHash,
                origin: origin,
                revision: meta.revision,
                writer: meta.writer,
                baseRevision: meta.baseRevision,
                baseWriter: meta.baseWriter,
                contentSHA256: meta.contentSHA256,
                format: meta.format,
                minReader: meta.minReader,
                stage: preservedStage,
                deletedAt: nil,
                lastAccepted: accepted,
                sortTime: parsed.note.start,
                updatedAt: MeetDatabase.timestamp(now),
                audioRefs: meta.audio,
                archive: isArchive,
                dirtySeq: (origin == .own && !isForeignArchive) ? (current?.dirtySeq ?? 0) : 0,
                dirtyAt: (origin == .own && !isForeignArchive) ? current?.dirtyAt : nil
            )
            if let current,
               current.accountHash == nextRecord.accountHash,
               current.origin == nextRecord.origin,
               current.revision == nextRecord.revision,
               current.writer == nextRecord.writer,
               current.baseRevision == nextRecord.baseRevision,
               current.baseWriter == nextRecord.baseWriter,
               current.contentSHA256 == nextRecord.contentSHA256,
               current.format == nextRecord.format,
               current.minReader == nextRecord.minReader,
               current.stage == nextRecord.stage,
               current.deletedAt == nextRecord.deletedAt,
               current.lastAccepted == nextRecord.lastAccepted,
               current.sortTime == nextRecord.sortTime,
               current.audioRefs == nextRecord.audioRefs,
               current.archive == nextRecord.archive {
                return false
            }
            try MeetDatabase.saveSyncMeeting(nextRecord, in: db)
            try db.execute(sql: "DELETE FROM syncState WHERE key = ?",
                           arguments: [Self.exportedSpeakersKey(for: noteID)])
            return true
        }

        return (recordingChanged || appChanged || syncChanged) ? .applied(noteID: noteID) : .unchanged(noteID: noteID)
    }

    private struct ExportedSpeakerBaseline: Codable, Equatable {
        var revision: Int64
        var runID: String
        var contentSHA256: String
        var assignmentsSHA256: String
        var groupAssignmentDigests: [String: String]?
        var lineEditDigests: [String]?
        var voiceRejectionDigests: [String]?

        var fingerprints: SyncRecordingFingerprints {
            SyncRecordingFingerprints(
                contentSHA256: contentSHA256,
                assignmentsSHA256: assignmentsSHA256,
                groupAssignmentDigests: groupAssignmentDigests,
                lineEditDigests: lineEditDigests,
                voiceRejectionDigests: voiceRejectionDigests
            )
        }
    }

    private static func exportedSpeakersKey(for noteID: UUID) -> String {
        "exportedSpeakers:\(noteID.uuidString)"
    }

    private static func recordExportedSpeakerBaseline(noteID: UUID,
                                                      revision: Int64,
                                                      runID: String,
                                                      fingerprints: SyncRecordingFingerprints,
                                                      in database: MeetDatabase) async throws {
        let key = exportedSpeakersKey(for: noteID)
        let entry = ExportedSpeakerBaseline(
            revision: revision,
            runID: runID,
            contentSHA256: fingerprints.contentSHA256,
            assignmentsSHA256: fingerprints.assignmentsSHA256,
            groupAssignmentDigests: fingerprints.groupAssignmentDigests,
            lineEditDigests: fingerprints.lineEditDigests,
            voiceRejectionDigests: fingerprints.voiceRejectionDigests
        )
        try await database.writer.write { db in
            var entries: [ExportedSpeakerBaseline] = []
            if let existing = try Data.fetchOne(db, sql: "SELECT value FROM syncState WHERE key = ?", arguments: [key]),
               let decoded = try? JSONDecoder().decode([ExportedSpeakerBaseline].self, from: existing) {
                entries = decoded.filter { $0.revision != revision }
            }
            entries.append(entry)
            entries.sort { $0.revision < $1.revision }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(entries)
            try db.execute(sql: """
                INSERT INTO syncState(key, value) VALUES (?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value
                """, arguments: [key, data])
        }
    }

    private static func loadExportedSpeakerBaseline(noteID: UUID,
                                                    baseRevision: Int64?,
                                                    runID: String,
                                                    in database: MeetDatabase) async throws -> SyncRecordingFingerprints? {
        let key = exportedSpeakersKey(for: noteID)
        return try await database.writer.read { db in
            guard let data = try Data.fetchOne(db, sql: "SELECT value FROM syncState WHERE key = ?", arguments: [key]),
                  let entries = try? JSONDecoder().decode([ExportedSpeakerBaseline].self, from: data) else {
                return nil
            }
            let sameRun = entries.filter { $0.runID == runID }
            if let baseRevision, let exact = sameRun.first(where: { $0.revision == baseRevision }) {
                return exact.fingerprints
            }
            return sameRun.min(by: { $0.revision < $1.revision })?.fingerprints
        }
    }

    private static func isStaleOrAlreadyApplied(meta: SyncMeetingMetadata, existing: SyncMeetingRecord) -> Bool {
        guard existing.stage == .synced || existing.revision > 0 else { return false }

        // Exact same (revision, writer) already applied.
        if meta.writer == existing.writer && meta.revision == existing.revision {
            if existing.deletedAt != nil { return true }
            if meta.deletedAt == nil
                && existing.contentSHA256 == meta.contentSHA256
                && existing.audioRefs == meta.audio { return true }
        }

        // Strictly older revision from the same writer never rolls back or resurrects.
        if meta.writer == existing.writer && meta.revision < existing.revision {
            return true
        }

        // Any revision from existing's baseWriter at or below baseRevision is a known ancestor (e.g. A1 after B3(base=A2)).
        if let baseRev = existing.baseRevision, let baseWriter = existing.baseWriter,
           meta.writer == baseWriter && meta.revision <= baseRev {
            return true
        }

        // Any revision at or below a previously seen watermark for this writer is stale.
        if let seen = existing.lastAccepted?.seenRevisions[meta.writer], meta.revision <= seen {
            if !(meta.writer == existing.writer && meta.revision == existing.revision && existing.deletedAt == nil && meta.deletedAt != nil) {
                return true
            }
        }

        // Strictly lower revision from a different writer that does not supersede `existing`
        // cannot roll back a higher revision across writer handoffs (e.g. A1 after C4 -> B3 -> A2).
        let explicitlySupersedes = meta.baseRevision == existing.revision
            && meta.baseWriter == existing.writer
            && meta.revision > existing.revision
        if meta.revision < existing.revision && !explicitlySupersedes {
            return true
        }

        // Do not resurrect a tombstoned record with an unrelated/older non-tombstone payload.
        if existing.deletedAt != nil && (meta.deletedAt == nil || meta.deletedAt?.isEmpty == true) {
            if !explicitlySupersedes { return true }
        }

        return false
    }

    private func handleTombstone(_ meta: SyncMeetingMetadata, existing: SyncMeetingRecord?,
                                 accountHash: String, now: Date) throws -> SyncImportResult {
        try database.writer.write { db in
            let noteExists = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM notes WHERE id = ?)",
                                               arguments: [meta.noteID.uuidString]) == true
            if noteExists {
                return .tombstoneIgnored(noteID: meta.noteID)
            }
            if let existing,
               existing.deletedAt == meta.deletedAt,
               existing.revision == meta.revision,
               existing.writer == meta.writer {
                return .unchanged(noteID: meta.noteID)
            }
            let record = SyncMeetingRecord(
                noteID: meta.noteID,
                accountHash: accountHash,
                origin: existing?.origin == .own ? .own : .received,
                revision: meta.revision,
                writer: meta.writer,
                baseRevision: meta.baseRevision,
                baseWriter: meta.baseWriter,
                contentSHA256: "",
                format: meta.format,
                minReader: meta.minReader,
                stage: .synced,
                deletedAt: meta.deletedAt,
                lastAccepted: nil,
                sortTime: "",
                updatedAt: MeetDatabase.timestamp(now),
                audioRefs: meta.audio,
                archive: existing?.archive ?? false
            )
            try MeetDatabase.saveSyncMeeting(record, in: db)
            return .deletedNotShown(noteID: meta.noteID)
        }
    }

    // MARK: - App DB Export (U5)

    private static func exportMeetTables(noteID: UUID,
                                         requireReady: Bool,
                                         extraPersonIDs: Set<UUID>,
                                         in db: Database) throws -> [String: [SyncRow]] {
        let key = noteID.uuidString
        guard let noteRow = try Row.fetchOne(db, sql: """
            SELECT id, plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256, callApp
            FROM notes
            WHERE id = ? AND plaudID <> '' AND plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
            """, arguments: [key]) else {
            throw SyncTransferError.notFound
        }
        let status = TranscriptStatus(rawValue: noteRow["transcriptStatus"]) ?? .processing
        if requireReady {
            guard status == .ready else { throw SyncTransferError.notReady }
        } else {
            guard status == .ready || status == .none else { throw SyncTransferError.notReady }
        }

        var tables: [String: [SyncRow]] = [:]
        tables["notes"] = [syncRow(noteRow)]

        // Manual title without local `seq` (receiving Mac issues its own writeCounter sequence, U13).
        tables["noteTitles"] = try Row.fetchAll(db, sql: """
            SELECT id, title FROM noteTitles WHERE id = ?
            """, arguments: [key]).map(syncRow)

        tables["noteSummaries"] = try Row.fetchAll(db, sql: """
            SELECT id, body, writtenAt FROM noteSummaries WHERE id = ?
            """, arguments: [key]).map(syncRow)

        tables["recordingContinuations"] = try Row.fetchAll(db, sql: """
            SELECT recordingID, noteID, offsetUS, gapUS, completed
            FROM recordingContinuations
            WHERE noteID = ? AND completed = 1 AND piece IS NULL
            ORDER BY offsetUS, recordingID
            """, arguments: [key]).map(syncRow)

        let linkRows = try Row.fetchAll(db, sql: """
            SELECT noteID, meetingID, link FROM noteMeetings WHERE noteID = ?
            """, arguments: [key])
        tables["noteMeetings"] = linkRows.map(syncRow)

        var mentionedPeople = extraPersonIDs
        if let meetingID: String = linkRows.first?["meetingID"] {
            let meetingRows = try Row.fetchAll(db, sql: """
                SELECT id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees
                FROM meetings WHERE id = ?
                """, arguments: [meetingID])
            tables["meetings"] = meetingRows.map(syncRow)

            let participantRows = try Row.fetchAll(db, sql: """
                SELECT meetingID, personID, declined, organizer
                FROM meetingPeople WHERE meetingID = ? ORDER BY personID
                """, arguments: [meetingID])
            tables["meetingPeople"] = participantRows.map(syncRow)
            for row in participantRows {
                if let id = UUID(uuidString: row["personID"]) { mentionedPeople.insert(id) }
            }
        } else {
            tables["meetings"] = []
            tables["meetingPeople"] = []
        }

        // U5: mentioned people carry ONLY (id, email, name).
        if !mentionedPeople.isEmpty {
            let sortedIDs = mentionedPeople.map(\.uuidString).sorted()
            var peopleRows: [SyncRow] = []
            for start in stride(from: 0, to: sortedIDs.count, by: 500) {
                let batch = Array(sortedIDs[start..<min(start + 500, sortedIDs.count)])
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                peopleRows += try Row.fetchAll(db, sql: """
                    SELECT id, email, name FROM people WHERE id IN (\(placeholders)) ORDER BY id
                    """, arguments: StatementArguments(batch)).map(syncRow)
            }
            tables["people"] = peopleRows
        } else {
            tables["people"] = []
        }
        return tables
    }

    private static func syncRow(_ row: Row) -> SyncRow {
        var result: SyncRow = [:]
        result.reserveCapacity(row.count)
        for (column, value) in row {
            result[column] = SyncValue(value)
        }
        return result
    }

    private static func textSHA256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - App DB Parsing & Import (U5, U13)

    private struct ParsedMeetPayload {
        struct NoteData {
            let plaudID: String
            let title: String
            let start: String
            let durationSeconds: Int
            let transcriptStatus: String
            let transcript: String
            let transcriptSHA256: String
            let callApp: String?

            var accepted: SyncLastAccepted.Note {
                SyncLastAccepted.Note(
                    plaudID: plaudID,
                    title: title,
                    start: start,
                    durationSeconds: durationSeconds,
                    transcriptStatus: transcriptStatus,
                    transcriptBodySHA256: SyncMeetingTransfer.textSHA256(transcript),
                    transcriptSHA256: transcriptSHA256,
                    callApp: callApp
                )
            }
        }

        struct SummaryData {
            let body: String
            let writtenAt: String

            var accepted: SyncLastAccepted.Summary {
                SyncLastAccepted.Summary(
                    bodySHA256: SyncMeetingTransfer.textSHA256(body),
                    writtenAt: writtenAt
                )
            }
        }

        struct PersonEntry {
            let incomingID: String
            let email: String
            let name: String
        }

        let note: NoteData
        let manualTitle: String?
        let summary: SummaryData?
        let meeting: SyncLastAccepted.Meeting?
        let noteMeeting: SyncLastAccepted.NoteMeetingLink?
        let meetingPeople: [SyncLastAccepted.MeetingPerson]
        let continuations: [SyncLastAccepted.Continuation]
        let people: [PersonEntry]
    }

    private func parseMeetTables(_ tables: [String: [SyncRow]], expectedNoteID: UUID) throws -> ParsedMeetPayload {
        guard let noteRows = tables["notes"], noteRows.count == 1, let noteRow = noteRows.first else {
            throw SyncTransferError.invalidPackage("Missing note row")
        }
        guard let idRaw = noteRow["id"]?.stringValue,
              let parsedNoteID = UUID(uuidString: idRaw),
              parsedNoteID == expectedNoteID else {
            throw SyncTransferError.invalidPackage("Note ID mismatch")
        }
        let plaudID = noteRow["plaudID"]?.stringValue ?? ""
        guard !plaudID.isEmpty, MeetDatabase.noteID(for: plaudID) == expectedNoteID else {
            throw SyncTransferError.invalidPackage("Invalid note plaudID")
        }
        let statusRaw = noteRow["transcriptStatus"]?.stringValue ?? TranscriptStatus.ready.rawValue
        let validStatus = TranscriptStatus(rawValue: statusRaw)?.rawValue ?? TranscriptStatus.ready.rawValue
        let note = ParsedMeetPayload.NoteData(
            plaudID: plaudID,
            title: noteRow["title"]?.stringValue ?? "",
            start: noteRow["start"]?.stringValue ?? "1970-01-01T00:00:00Z",
            durationSeconds: Int(noteRow["durationSeconds"]?.int64Value ?? 0),
            transcriptStatus: validStatus,
            transcript: noteRow["transcript"]?.stringValue ?? "",
            transcriptSHA256: noteRow["transcriptSHA256"]?.stringValue ?? "",
            callApp: noteRow["callApp"]?.stringValue
        )

        var manualTitle: String?
        if let titleRows = tables["noteTitles"] {
            for row in titleRows {
                guard let id = row["id"]?.stringValue else { continue }
                guard id == expectedNoteID.uuidString else {
                    throw SyncTransferError.invalidPackage("noteTitles ID mismatch")
                }
                manualTitle = row["title"]?.stringValue ?? ""
            }
        }

        var summary: ParsedMeetPayload.SummaryData?
        if let summaryRows = tables["noteSummaries"] {
            for row in summaryRows {
                guard let id = row["id"]?.stringValue else { continue }
                guard id == expectedNoteID.uuidString else {
                    throw SyncTransferError.invalidPackage("noteSummaries ID mismatch")
                }
                summary = ParsedMeetPayload.SummaryData(
                    body: row["body"]?.stringValue ?? "",
                    writtenAt: row["writtenAt"]?.stringValue ?? ""
                )
            }
        }

        var noteMeeting: SyncLastAccepted.NoteMeetingLink?
        if let linkRows = tables["noteMeetings"] {
            for row in linkRows {
                guard let rowNoteID = row["noteID"]?.stringValue,
                      let rowMeetingID = row["meetingID"]?.stringValue,
                      UUID(uuidString: rowMeetingID) != nil else { continue }
                guard rowNoteID == expectedNoteID.uuidString else {
                    throw SyncTransferError.invalidPackage("noteMeetings noteID mismatch")
                }
                let linkRaw = row["link"]?.stringValue ?? MeetingLink.manual.rawValue
                let link = MeetingLink(rawValue: linkRaw)?.rawValue ?? MeetingLink.manual.rawValue
                noteMeeting = SyncLastAccepted.NoteMeetingLink(meetingID: rowMeetingID, link: link)
            }
        }

        var meeting: SyncLastAccepted.Meeting?
        if let meetingRows = tables["meetings"], let row = meetingRows.first {
            guard let id = row["id"]?.stringValue, UUID(uuidString: id) != nil else {
                throw SyncTransferError.invalidPackage("Invalid meeting ID")
            }
            if let noteMeeting, noteMeeting.meetingID != id {
                throw SyncTransferError.invalidPackage("Meeting ID does not match noteMeetings")
            }
            meeting = SyncLastAccepted.Meeting(
                id: id,
                calendarItemExternalID: row["calendarItemExternalID"]?.stringValue ?? "",
                occurrenceStart: row["occurrenceStart"]?.stringValue ?? "",
                calendarID: row["calendarID"]?.stringValue ?? "",
                calendarTitle: row["calendarTitle"]?.stringValue ?? "",
                title: row["title"]?.stringValue ?? "",
                start: row["start"]?.stringValue ?? "1970-01-01T00:00:00Z",
                end: row["end"]?.stringValue ?? "1970-01-01T00:00:00Z",
                attendees: row["attendees"]?.stringValue ?? ""
            )
        }

        var meetingPeople: [SyncLastAccepted.MeetingPerson] = []
        if let participantRows = tables["meetingPeople"], let meetingID = meeting?.id ?? noteMeeting?.meetingID {
            for row in participantRows {
                if let rowMeetingID = row["meetingID"]?.stringValue, rowMeetingID != meetingID {
                    throw SyncTransferError.invalidPackage("meetingPeople meetingID mismatch")
                }
                guard let personID = row["personID"]?.stringValue, UUID(uuidString: personID) != nil else { continue }
                meetingPeople.append(SyncLastAccepted.MeetingPerson(
                    personID: personID,
                    declined: (row["declined"]?.int64Value ?? 0) != 0,
                    organizer: (row["organizer"]?.int64Value ?? 0) != 0
                ))
            }
        }

        var continuations: [SyncLastAccepted.Continuation] = []
        if let contRows = tables["recordingContinuations"] {
            var seen = Set<String>()
            for row in contRows {
                if let rowNoteID = row["noteID"]?.stringValue, rowNoteID != expectedNoteID.uuidString {
                    throw SyncTransferError.invalidPackage("recordingContinuations noteID mismatch")
                }
                guard let recID = row["recordingID"]?.stringValue, UUID(uuidString: recID) != nil,
                      seen.insert(recID).inserted else { continue }
                let completed = (row["completed"]?.int64Value ?? 1) != 0
                guard completed, row["piece"]?.stringValue == nil else { continue }
                let offsetUS = max(0, row["offsetUS"]?.int64Value ?? 0)
                let gapUS = max(0, row["gapUS"]?.int64Value ?? 0)
                continuations.append(SyncLastAccepted.Continuation(recordingID: recID, offsetUS: offsetUS, gapUS: gapUS))
            }
            continuations.sort { $0.offsetUS == $1.offsetUS ? $0.recordingID < $1.recordingID : $0.offsetUS < $1.offsetUS }
        }

        var people: [ParsedMeetPayload.PersonEntry] = []
        for row in tables["people"] ?? [] {
            guard let incomingID = row["id"]?.stringValue, UUID(uuidString: incomingID) != nil,
                  let rawEmail = row["email"]?.stringValue else { continue }
            let email = PersonEmail.normalize(rawEmail)
            guard PersonEmail.isValid(email) else { continue }
            people.append(ParsedMeetPayload.PersonEntry(
                incomingID: incomingID,
                email: email,
                name: row["name"]?.stringValue ?? ""
            ))
        }

        return ParsedMeetPayload(
            note: note,
            manualTitle: manualTitle,
            summary: summary,
            meeting: meeting,
            noteMeeting: noteMeeting,
            meetingPeople: meetingPeople,
            continuations: continuations,
            people: people
        )
    }

    /// Maps each incoming person ID to the local person ID derived from normalized email (U13).
    private static func computePersonIDRemap(_ people: [ParsedMeetPayload.PersonEntry], in db: Database) throws -> [String: String] {
        var remap: [String: String] = [:]
        for entry in people {
            let canonical = MeetDatabase.personID(for: entry.email).uuidString
            if let existingID = try String.fetchOne(db, sql: """
                SELECT id FROM people WHERE id = ? OR email = ? LIMIT 1
                """, arguments: [canonical, entry.email]) {
                remap[entry.incomingID] = existingID
            } else {
                remap[entry.incomingID] = canonical
            }
        }
        return remap
    }

    private static func applyMeetTables(_ parsed: ParsedMeetPayload,
                                        noteID: UUID,
                                        personIDRemap: [String: String],
                                        existingSync: SyncMeetingRecord?,
                                        legacySpeakerNames: [String: String],
                                        legacyVoiceNameIDs: Set<String>,
                                        recordingFingerprints: SyncRecordingFingerprints?,
                                        renderedLocalTranscript: String?,
                                        clearResetTombstone: Bool,
                                        seenRevisions: [String: Int64],
                                        profileColor: @Sendable () -> NoteTileColor,
                                        now: Date,
                                        in db: Database) throws -> (changed: Bool, accepted: SyncLastAccepted) {
        let lastAccepted = existingSync?.lastAccepted
        let stamp = MeetDatabase.timestamp(now)
        var changed = false

        if clearResetTombstone {
            try db.execute(sql: """
                DELETE FROM deletedPlaudIDs
                WHERE (id = ? OR plaudID = ?) AND plaudID IN (SELECT plaudID FROM syncResetTombstones)
                """, arguments: [noteID.uuidString, parsed.note.plaudID])
            if db.changesCount > 0 { changed = true }
            try db.execute(sql: "DELETE FROM syncResetTombstones WHERE plaudID = ?", arguments: [parsed.note.plaudID])
            if db.changesCount > 0 { changed = true }
        }

        // 1. Mentioned people: match by email-derived ID; update only when empty (with no prior accepted
        // baseline) or when the local value still equals the last accepted value (U13).
        var acceptedPeopleNames: [String: String] = [:]
        for entry in parsed.people {
            let targetID = personIDRemap[entry.incomingID] ?? MeetDatabase.personID(for: entry.email).uuidString
            if let existing = try Row.fetchOne(db, sql: "SELECT id, name, createdAt, updatedAt FROM people WHERE id = ? OR email = ? LIMIT 1",
                                               arguments: [targetID, entry.email]) {
                let existingID: String = existing["id"]
                acceptedPeopleNames[existingID] = entry.name
                if try Self.evaluateIncomingPersonName(
                    entry: entry,
                    existingID: existingID,
                    targetID: targetID,
                    existingName: existing["name"],
                    existingCreatedAt: existing["createdAt"],
                    existingUpdatedAt: existing["updatedAt"],
                    existingSync: existingSync,
                    legacySpeakerNames: legacySpeakerNames,
                    legacyVoiceNameIDs: legacyVoiceNameIDs,
                    in: db
                ) {
                    try db.execute(sql: "UPDATE people SET name = ?, updatedAt = ? WHERE id = ?",
                                   arguments: [entry.name, stamp, existingID])
                    changed = true
                }
            } else {
                acceptedPeopleNames[targetID] = entry.name
                try db.execute(sql: """
                    INSERT INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?)
                    """, arguments: [targetID, entry.email, entry.name, stamp, stamp])
                changed = true
            }
        }

        // 2. Calendar meeting (if present).
        var meetingWasNew = false
        if let incomingMeeting = parsed.meeting {
            let meetingUUID = UUID(uuidString: incomingMeeting.id)!
            if let existing = try Row.fetchOne(db, sql: "SELECT * FROM meetings WHERE id = ?",
                                               arguments: [incomingMeeting.id]) {
                let acceptedMeeting = lastAccepted?.meeting?.id == incomingMeeting.id ? lastAccepted?.meeting : nil
                let pairs: [(String, String, String?)] = [
                    ("calendarItemExternalID", incomingMeeting.calendarItemExternalID, acceptedMeeting?.calendarItemExternalID),
                    ("occurrenceStart", incomingMeeting.occurrenceStart, acceptedMeeting?.occurrenceStart),
                    ("calendarID", incomingMeeting.calendarID, acceptedMeeting?.calendarID),
                    ("calendarTitle", incomingMeeting.calendarTitle, acceptedMeeting?.calendarTitle),
                    ("title", incomingMeeting.title, acceptedMeeting?.title),
                    ("start", incomingMeeting.start, acceptedMeeting?.start),
                    ("end", incomingMeeting.end, acceptedMeeting?.end),
                    ("attendees", incomingMeeting.attendees, acceptedMeeting?.attendees)
                ]
                var updates: [(String, DatabaseValue)] = []
                for (column, incomingVal, acceptedVal) in pairs {
                    let localVal: String = existing[column]
                    if localVal == incomingVal { continue }
                    if let acceptedVal, localVal == acceptedVal {
                        updates.append((column, incomingVal.databaseValue))
                    } else if acceptedMeeting == nil && localVal.isEmpty && !incomingVal.isEmpty {
                        updates.append((column, incomingVal.databaseValue))
                    }
                }
                if !updates.isEmpty {
                    try db.execute(
                        sql: "UPDATE meetings SET " + updates.map { "\($0.0) = ?" }.joined(separator: ", ") + " WHERE id = ?",
                        arguments: StatementArguments(updates.map(\.1) + [incomingMeeting.id.databaseValue])
                    )
                    changed = true
                }
            } else {
                meetingWasNew = true
                try db.execute(sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [
                        incomingMeeting.id, incomingMeeting.calendarItemExternalID, incomingMeeting.occurrenceStart,
                        incomingMeeting.calendarID, incomingMeeting.calendarTitle, incomingMeeting.title,
                        incomingMeeting.start, incomingMeeting.end, incomingMeeting.attendees
                    ])
                try MeetDatabase.ensureProfile(meetingUUID, color: profileColor(), in: db)
                changed = true
            }
        }

        // 3. Calendar meeting participants (`meetingPeople`), deduplicated after email ID remapping.
        var deduplicatedParticipants: [String: SyncLastAccepted.MeetingPerson] = [:]
        for person in parsed.meetingPeople {
            let mappedID = personIDRemap[person.personID] ?? person.personID
            if let existing = deduplicatedParticipants[mappedID] {
                deduplicatedParticipants[mappedID] = SyncLastAccepted.MeetingPerson(
                    personID: mappedID,
                    declined: existing.declined && person.declined,
                    organizer: existing.organizer || person.organizer
                )
            } else {
                deduplicatedParticipants[mappedID] = SyncLastAccepted.MeetingPerson(
                    personID: mappedID,
                    declined: person.declined,
                    organizer: person.organizer
                )
            }
        }
        let remappedParticipants = deduplicatedParticipants.values.sorted { $0.personID < $1.personID }

        if let meetingID = parsed.meeting?.id ?? parsed.noteMeeting?.meetingID, !remappedParticipants.isEmpty || lastAccepted != nil {
            let existingRows = try Row.fetchAll(db, sql: """
                SELECT personID, declined, organizer FROM meetingPeople WHERE meetingID = ? ORDER BY personID
                """, arguments: [meetingID])
            let currentSet = Set(existingRows.map { row in
                SyncLastAccepted.MeetingPerson(personID: row["personID"], declined: row["declined"], organizer: row["organizer"])
            })
            let desiredSet = Set(remappedParticipants)
            if currentSet != desiredSet {
                let acceptedSet = lastAccepted.map { Set($0.meetingPeople) }
                if meetingWasNew || (acceptedSet != nil && currentSet == acceptedSet) {
                    let desiredByID = Dictionary(uniqueKeysWithValues: remappedParticipants.map { ($0.personID, $0) })
                    for current in currentSet where desiredByID[current.personID] == nil {
                        try db.execute(sql: "DELETE FROM meetingPeople WHERE meetingID = ? AND personID = ?",
                                       arguments: [meetingID, current.personID])
                        changed = true
                    }
                    let currentByID = Dictionary(uniqueKeysWithValues: currentSet.map { ($0.personID, $0) })
                    for desired in remappedParticipants where currentByID[desired.personID] != desired {
                        try db.execute(sql: """
                            INSERT INTO meetingPeople(meetingID, personID, declined, organizer) VALUES (?, ?, ?, ?)
                            ON CONFLICT(meetingID, personID) DO UPDATE SET declined = excluded.declined, organizer = excluded.organizer
                            """, arguments: [meetingID, desired.personID, desired.declined, desired.organizer])
                        changed = true
                    }
                } else {
                    // Existing local calendar meeting: add missing synced participants without dropping local ones.
                    let currentIDs = Set(currentSet.map(\.personID))
                    for desired in remappedParticipants where !currentIDs.contains(desired.personID) {
                        try db.execute(sql: """
                            INSERT OR IGNORE INTO meetingPeople(meetingID, personID, declined, organizer) VALUES (?, ?, ?, ?)
                            """, arguments: [meetingID, desired.personID, desired.declined, desired.organizer])
                        if db.changesCount > 0 { changed = true }
                    }
                }
            }
        }

        // 4. Note row (`notes`).
        // Distinguish:
        // - Crash-recovery placeholder for a `whispr:` recording (`title == "Recording"` from
        //   `MeetingRecording.reconcile` between Step 1 and Step 2): restore true title, start, and callApp.
        // - Pre-existing local PLAUD card without `lastAccepted`: never overwrite an existing non-empty
        //   transcript or downgrade `ready` status to `none`/`processing`.
        let noteKey = noteID.uuidString
        let incomingNote = parsed.note
        if let existing = try Row.fetchOne(db, sql: "SELECT * FROM notes WHERE id = ?", arguments: [noteKey]) {
            let acceptedNote = lastAccepted?.note
            let localTitleRaw: String = existing["title"]
            let isRecoveredWhisprPlaceholder = acceptedNote == nil
                && incomingNote.plaudID.hasPrefix(RecordingNote.prefix)
                && (localTitleRaw == "Recording" || localTitleRaw.isEmpty)
            var updates: [(String, DatabaseValue)] = []

            func mergeString(_ column: String, incoming: String, accepted: String?, allowPlaceholderOverride: Bool = false) {
                let local: String = existing[column]
                if local == incoming { return }
                if let accepted, local == accepted {
                    updates.append((column, incoming.databaseValue))
                } else if acceptedNote == nil {
                    if (allowPlaceholderOverride && isRecoveredWhisprPlaceholder) || (local.isEmpty && !incoming.isEmpty) {
                        updates.append((column, incoming.databaseValue))
                    }
                }
            }

            mergeString("title", incoming: incomingNote.title, accepted: acceptedNote?.title, allowPlaceholderOverride: true)
            mergeString("start", incoming: incomingNote.start, accepted: acceptedNote?.start, allowPlaceholderOverride: true)

            let localTranscript: String = existing["transcript"]
            let localStatus: String = existing["transcriptStatus"]
            let isPlaudNote = !incomingNote.plaudID.hasPrefix(RecordingNote.prefix)
            let incomingHasTranscript = !incomingNote.transcript.isEmpty
            let localHasTranscript = !localTranscript.isEmpty
            let preventPlaudDowngrade = isPlaudNote && localHasTranscript && !incomingHasTranscript

            if let renderedLocalTranscript {
                let renderedHash = textSHA256(renderedLocalTranscript)
                if localTranscript != renderedLocalTranscript {
                    updates.append(("transcript", renderedLocalTranscript.databaseValue))
                }
                if (existing["transcriptSHA256"] as String) != renderedHash {
                    updates.append(("transcriptSHA256", renderedHash.databaseValue))
                }
            } else {
                if !preventPlaudDowngrade && localTranscript != incomingNote.transcript {
                    if let acceptedNote, textSHA256(localTranscript) == acceptedNote.transcriptBodySHA256 {
                        updates.append(("transcript", incomingNote.transcript.databaseValue))
                    } else if acceptedNote == nil && !localHasTranscript && incomingHasTranscript {
                        updates.append(("transcript", incomingNote.transcript.databaseValue))
                    }
                }

                if !preventPlaudDowngrade && (existing["transcriptSHA256"] as String) != incomingNote.transcriptSHA256 {
                    if let acceptedNote, (existing["transcriptSHA256"] as String) == acceptedNote.transcriptSHA256 {
                        updates.append(("transcriptSHA256", incomingNote.transcriptSHA256.databaseValue))
                    } else if acceptedNote == nil && !localHasTranscript && !incomingNote.transcriptSHA256.isEmpty {
                        updates.append(("transcriptSHA256", incomingNote.transcriptSHA256.databaseValue))
                    }
                }
            }

            if !preventPlaudDowngrade && localStatus != incomingNote.transcriptStatus {
                if let acceptedNote, localStatus == acceptedNote.transcriptStatus {
                    updates.append(("transcriptStatus", incomingNote.transcriptStatus.databaseValue))
                } else if acceptedNote == nil {
                    let preservesBetterLocal = localHasTranscript || localStatus == TranscriptStatus.ready.rawValue
                    if !preservesBetterLocal && (incomingHasTranscript || incomingNote.transcriptStatus == TranscriptStatus.ready.rawValue) {
                        updates.append(("transcriptStatus", incomingNote.transcriptStatus.databaseValue))
                    }
                }
            }

            let localDuration: Int = existing["durationSeconds"]
            if localDuration != incomingNote.durationSeconds {
                if let acceptedDuration = acceptedNote?.durationSeconds, localDuration == acceptedDuration {
                    updates.append(("durationSeconds", incomingNote.durationSeconds.databaseValue))
                } else if acceptedNote == nil && (isRecoveredWhisprPlaceholder || (localDuration == 0 && incomingNote.durationSeconds > 0)) {
                    updates.append(("durationSeconds", incomingNote.durationSeconds.databaseValue))
                }
            }

            let localCallApp: String? = existing["callApp"]
            if localCallApp != incomingNote.callApp {
                if let acceptedNote, localCallApp == acceptedNote.callApp {
                    updates.append(("callApp", incomingNote.callApp.databaseValue))
                } else if acceptedNote == nil && (isRecoveredWhisprPlaceholder || (localCallApp == nil && incomingNote.callApp != nil)) {
                    updates.append(("callApp", incomingNote.callApp.databaseValue))
                }
            }

            if !updates.isEmpty {
                try db.execute(
                    sql: "UPDATE notes SET " + updates.map { "\($0.0) = ?" }.joined(separator: ", ") + " WHERE id = ?",
                    arguments: StatementArguments(updates.map(\.1) + [noteKey.databaseValue])
                )
                changed = true
            }
        } else {
            let transcriptToInsert = renderedLocalTranscript ?? incomingNote.transcript
            let transcriptHashToInsert = renderedLocalTranscript.map(textSHA256) ?? incomingNote.transcriptSHA256
            try db.execute(sql: """
                INSERT INTO notes(id, plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256, callApp)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [
                    noteKey, incomingNote.plaudID, incomingNote.title, incomingNote.start,
                    incomingNote.durationSeconds, incomingNote.transcriptStatus,
                    transcriptToInsert, transcriptHashToInsert, incomingNote.callApp
                ])
            try MeetDatabase.ensureProfile(noteID, color: profileColor(), in: db)
            changed = true
        }

        // Before merging `noteTitles` / `noteSummaries`, if this recording is newly linking to a
        // standalone calendar meeting on Mac B (no other recording and no non-blank Notes page)
        // AND the link will actually be applied, carry that calendar card's local manual title and
        // summary onto `noteID` (combining summaries like `CardTextTable.summaries.move` when both
        // exist) so Mac B's local edits are never hidden (U13, AC3).
        let localLink: SyncLastAccepted.NoteMeetingLink? = try Row.fetchOne(
            db, sql: "SELECT meetingID, link FROM noteMeetings WHERE noteID = ?", arguments: [noteKey]
        ).map { SyncLastAccepted.NoteMeetingLink(meetingID: $0["meetingID"], link: $0["link"]) }

        let canApplyLink: Bool
        if let lastAccepted {
            canApplyLink = (localLink == lastAccepted.noteMeeting)
        } else {
            canApplyLink = (localLink == nil)
        }

        var carriedCalendarTitle = false
        var carriedCalendarSummary = false
        if canApplyLink, let incomingLink = parsed.noteMeeting, localLink?.meetingID != incomingLink.meetingID {
            let meetingKey = incomingLink.meetingID
            let otherLinked = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(
                    SELECT 1 FROM noteMeetings l JOIN notes n ON n.id = l.noteID
                    WHERE l.meetingID = ? AND l.noteID <> ?
                      AND n.plaudID <> '' AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                )
                """, arguments: [meetingKey, noteKey]) == true
            let calendarBody = try String.fetchOne(db, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [meetingKey]) ?? ""
            let hasCalendarNotes = !calendarBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if !otherLinked && !hasCalendarNotes {
                let currentNoteTitle = try String.fetchOne(db, sql: "SELECT title FROM noteTitles WHERE id = ?", arguments: [noteKey])
                let noteHasOwnTitleEdit = currentNoteTitle != nil && currentNoteTitle != lastAccepted?.manualTitle
                if !noteHasOwnTitleEdit,
                   let calTitle = try Row.fetchOne(db, sql: "SELECT title, seq FROM noteTitles WHERE id = ?", arguments: [meetingKey]),
                   !(calTitle["title"] as String).isEmpty {
                    try MeetDatabase.storeTitle(calTitle["title"], seq: MeetDatabase.nextWriteSequence(in: db), for: noteID, in: db)
                    try db.execute(sql: "DELETE FROM noteTitles WHERE id = ?", arguments: [meetingKey])
                    carriedCalendarTitle = true
                    changed = true
                }
                if let calSummary = try UUID(uuidString: meetingKey).flatMap({ try MeetDatabase.summary($0, in: db) }),
                   calSummary.hasContent {
                    var merged = NoteSummary(id: noteID, body: calSummary.body, writtenAt: calSummary.writtenAt)
                    if let existingNoteSummary = try MeetDatabase.summary(noteID, in: db), existingNoteSummary.hasContent {
                        let calNewer = (PlaudTime.parseUTC(calSummary.writtenAt) ?? .distantPast) > (PlaudTime.parseUTC(existingNoteSummary.writtenAt) ?? .distantPast)
                        let newer = calNewer ? calSummary : existingNoteSummary
                        let older = calNewer ? existingNoteSummary : calSummary
                        merged = NoteSummary(
                            id: noteID,
                            body: newer.body + "\n\n---\n\nEarlier summary (\(older.writtenAt))\n\n" + older.body,
                            writtenAt: newer.writtenAt
                        )
                    }
                    try MeetDatabase.store(merged, in: db)
                    try db.execute(sql: "DELETE FROM noteSummaries WHERE id = ?", arguments: [meetingKey])
                    carriedCalendarSummary = true
                    changed = true
                }
            }
        }

        // 5. Manual title (`noteTitles`): never overwrite a locally changed or carried calendar title (U13, AC3, AC4).
        let localTitle = try String.fetchOne(db, sql: "SELECT title FROM noteTitles WHERE id = ?", arguments: [noteKey])
        if !carriedCalendarTitle && localTitle != parsed.manualTitle {
            let canApply: Bool
            if let lastAccepted {
                canApply = (localTitle == lastAccepted.manualTitle)
            } else {
                canApply = (localTitle == nil) || (localTitle!.isEmpty && parsed.manualTitle?.isEmpty == false)
            }
            if canApply {
                if let incomingTitle = parsed.manualTitle {
                    try MeetDatabase.storeTitle(incomingTitle, seq: MeetDatabase.nextWriteSequence(in: db), for: noteID, in: db)
                    changed = true
                } else if localTitle != nil {
                    try db.execute(sql: "DELETE FROM noteTitles WHERE id = ?", arguments: [noteKey])
                    changed = true
                }
            }
        }

        // 6. Summary (`noteSummaries`): never overwrite a locally changed or carried calendar summary (U13, AC3).
        let localSummaryRow = try Row.fetchOne(
            db, sql: "SELECT body, writtenAt FROM noteSummaries WHERE id = ?", arguments: [noteKey]
        )
        let localSummaryAccepted: SyncLastAccepted.Summary? = localSummaryRow.map {
            SyncLastAccepted.Summary(bodySHA256: textSHA256($0["body"]), writtenAt: $0["writtenAt"])
        }
        let localSummaryHasContent = (localSummaryRow?["body"] as String?)
            .map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        let incomingSummaryHasContent = parsed.summary
            .map { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        let incomingSummaryAccepted = parsed.summary?.accepted
        if !carriedCalendarSummary && localSummaryAccepted != incomingSummaryAccepted {
            let canApply: Bool
            if let lastAccepted {
                canApply = (localSummaryAccepted == lastAccepted.summary)
            } else {
                canApply = (localSummaryAccepted == nil) || (!localSummaryHasContent && incomingSummaryHasContent)
            }
            if canApply {
                if let incomingSummary = parsed.summary {
                    try MeetDatabase.store(NoteSummary(id: noteID, body: incomingSummary.body, writtenAt: incomingSummary.writtenAt), in: db)
                    changed = true
                } else if localSummaryRow != nil {
                    try db.execute(sql: "DELETE FROM noteSummaries WHERE id = ?", arguments: [noteKey])
                    changed = true
                }
            }
        }

        // 7. Calendar link (`noteMeetings`): never overwrite a locally changed link (U13).
        if localLink != parsed.noteMeeting && canApplyLink {
            if let incomingLink = parsed.noteMeeting {
                try db.execute(sql: """
                    INSERT INTO noteMeetings(noteID, meetingID, link) VALUES (?, ?, ?)
                    ON CONFLICT(noteID) DO UPDATE SET meetingID = excluded.meetingID, link = excluded.link
                    """, arguments: [noteKey, incomingLink.meetingID, incomingLink.link])
                changed = true
            } else if localLink != nil {
                try db.execute(sql: "DELETE FROM noteMeetings WHERE noteID = ?", arguments: [noteKey])
                changed = true
            }
        }

        // 8. Completed continuation dividers (`recordingContinuations`, piece IS NULL).
        let existingConts = try Row.fetchAll(db, sql: """
            SELECT recordingID, offsetUS, gapUS FROM recordingContinuations
            WHERE noteID = ? AND completed = 1 AND piece IS NULL
            ORDER BY offsetUS, recordingID
            """, arguments: [noteKey]).map { row in
                SyncLastAccepted.Continuation(recordingID: row["recordingID"], offsetUS: row["offsetUS"], gapUS: row["gapUS"])
            }
        if existingConts != parsed.continuations {
            let canApply = lastAccepted == nil
                ? existingConts.isEmpty
                : (existingConts == lastAccepted?.continuations)
            if canApply {
                try db.execute(sql: "DELETE FROM recordingContinuations WHERE noteID = ? AND completed = 1 AND piece IS NULL",
                               arguments: [noteKey])
                for cont in parsed.continuations {
                    try db.execute(sql: """
                        INSERT OR REPLACE INTO recordingContinuations(recordingID, noteID, offsetUS, gapUS, completed)
                        VALUES (?, ?, ?, ?, 1)
                        """, arguments: [cont.recordingID, noteKey, cont.offsetUS, cont.gapUS])
                }
                changed = true
            }
        }

        let accepted = SyncLastAccepted(
            note: incomingNote.accepted,
            manualTitle: parsed.manualTitle,
            summary: incomingSummaryAccepted,
            meeting: parsed.meeting,
            noteMeeting: parsed.noteMeeting,
            meetingPeople: remappedParticipants,
            continuations: parsed.continuations,
            recordingContentSHA256: recordingFingerprints?.contentSHA256 ?? lastAccepted?.recordingContentSHA256,
            recordingAssignmentsSHA256: recordingFingerprints?.assignmentsSHA256 ?? lastAccepted?.recordingAssignmentsSHA256,
            recordingGroupAssignmentDigests: recordingFingerprints?.groupAssignmentDigests ?? lastAccepted?.recordingGroupAssignmentDigests,
            recordingLineEditDigests: recordingFingerprints?.lineEditDigests ?? lastAccepted?.recordingLineEditDigests,
            recordingVoiceRejectionDigests: recordingFingerprints?.voiceRejectionDigests ?? lastAccepted?.recordingVoiceRejectionDigests,
            peopleNames: acceptedPeopleNames,
            seenRevisions: seenRevisions
        )
        return (changed, accepted)
    }

    private enum AcceptedPersonBaseline: Equatable {
        case known(String)
        case locallyCleared
        case unknown
    }

    private static func evaluateIncomingPersonName(
        entry: ParsedMeetPayload.PersonEntry,
        existingID: String,
        targetID: String,
        existingName: String,
        existingCreatedAt: String,
        existingUpdatedAt: String,
        existingSync: SyncMeetingRecord?,
        legacySpeakerNames: [String: String],
        legacyVoiceNameIDs: Set<String>,
        in db: Database
    ) throws -> Bool {
        guard existingName != entry.name else { return false }
        let matchesReceivedSyncTimestamp: Bool
        if let existingSync, let lastAccepted = existingSync.lastAccepted, lastAccepted.peopleNames == nil {
            matchesReceivedSyncTimestamp = try Self.matchesReceivedSyncTimestamp(
                existingUpdatedAt,
                existingSync: existingSync,
                in: db
            )
        } else {
            matchesReceivedSyncTimestamp = false
        }
        let accepted = Self.resolveAcceptedPersonName(
            existingID: existingID,
            targetID: targetID,
            existingName: existingName,
            existingCreatedAt: existingCreatedAt,
            existingUpdatedAt: existingUpdatedAt,
            matchesReceivedSyncTimestamp: matchesReceivedSyncTimestamp,
            lastAccepted: existingSync?.lastAccepted,
            legacySpeakerNames: legacySpeakerNames,
            legacyVoiceNameIDs: legacyVoiceNameIDs
        )
        return Self.shouldApplyIncomingPersonName(
            existingName: existingName,
            incomingName: entry.name,
            email: entry.email,
            accepted: accepted
        )
    }

    private static func matchesReceivedSyncTimestamp(
        _ personUpdatedAt: String,
        existingSync: SyncMeetingRecord,
        in db: Database
    ) throws -> Bool {
        if existingSync.origin == .received && personUpdatedAt == existingSync.updatedAt {
            return true
        }
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS(
                SELECT 1 FROM syncMeetings
                WHERE origin = 'received'
                  AND accountHash = ?
                  AND updatedAt = ?
                  AND updatedAt <= ?
            )
            """, arguments: [existingSync.accountHash, personUpdatedAt, existingSync.updatedAt]) == true
    }

    private static func resolveAcceptedPersonName(
        existingID: String,
        targetID: String,
        existingName: String,
        existingCreatedAt: String,
        existingUpdatedAt: String,
        matchesReceivedSyncTimestamp: Bool,
        lastAccepted: SyncLastAccepted?,
        legacySpeakerNames: [String: String],
        legacyVoiceNameIDs: Set<String>
    ) -> AcceptedPersonBaseline {
        guard let lastAccepted else { return .unknown }
        if let recorded = lastAccepted.peopleNames {
            if let name = recorded[existingID] ?? recorded[targetID] {
                return .known(name)
            }
            return .unknown
        }

        // Legacy v31 `lastAccepted` lacked `peopleNames`.
        let speakerName = legacySpeakerNames[existingID] ?? legacySpeakerNames[targetID]
        let isLegacyParticipant = lastAccepted.meetingPeople.contains {
            $0.personID == existingID || $0.personID == targetID
        }
        let isLegacyPersonInRev1 = speakerName != nil
            || isLegacyParticipant
            || legacyVoiceNameIDs.contains(existingID)
            || legacyVoiceNameIDs.contains(targetID)

        if existingName.isEmpty {
            // A non-empty recording-side speaker name proves Rev 1 had a name, so an empty
            // local name was cleared by the user (even if timestamps happen to match).
            if let speakerName, !speakerName.isEmpty {
                return .known(speakerName)
            }
            if isLegacyPersonInRev1 {
                if matchesReceivedSyncTimestamp {
                    return .known("")
                }
                if existingUpdatedAt != existingCreatedAt {
                    return .locallyCleared
                }
            }
            return .unknown
        }

        // Non-empty local name on a legacy v31 row:
        // Only treat `existingName` as the unmodified accepted baseline if the row was written
        // by a received sync import and never edited locally since.
        if isLegacyPersonInRev1 && matchesReceivedSyncTimestamp {
            return .known(existingName)
        }
        if let speakerName, !speakerName.isEmpty,
           speakerName == existingName,
           existingCreatedAt == existingUpdatedAt {
            return .known(speakerName)
        }
        return .unknown
    }

    private static func shouldApplyIncomingPersonName(
        existingName: String,
        incomingName: String,
        email: String,
        accepted: AcceptedPersonBaseline
    ) -> Bool {
        guard existingName != incomingName else { return false }
        switch accepted {
        case .known(let acceptedName):
            guard existingName == acceptedName else { return false }
            return !incomingName.isEmpty || PersonEmail.visible(email) != nil
        case .locallyCleared:
            return false
        case .unknown:
            return existingName.isEmpty && !incomingName.isEmpty
        }
    }
}

/// RFC 1950 zlib stream compression/decompression with Adler-32 integrity check (U5).
enum SyncZlib {
    private static let chunkSize = 64 * 1024
    static let maxDecompressedLength = 256 * 1024 * 1024

    static func compress(_ input: Data) throws -> Data {
        var stream = z_stream()
        let initStatus = deflateInit_(&stream, Z_DEFAULT_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { throw SyncTransferError.compressionFailed }
        defer { deflateEnd(&stream) }

        var output = Data()
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        return try input.withUnsafeBytes { rawInput -> Data in
            if let base = rawInput.bindMemory(to: Bytef.self).baseAddress {
                stream.next_in = UnsafeMutablePointer<Bytef>(mutating: base)
            }
            stream.avail_in = uInt(rawInput.count)

            while true {
                let status: Int32 = buffer.withUnsafeMutableBufferPointer { rawOut in
                    stream.next_out = rawOut.baseAddress
                    stream.avail_out = uInt(rawOut.count)
                    return deflate(&stream, Z_FINISH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    output.append(contentsOf: buffer[0..<produced])
                }
                if status == Z_STREAM_END { break }
                guard status == Z_OK || status == Z_BUF_ERROR else {
                    throw SyncTransferError.compressionFailed
                }
                if produced == 0 && status == Z_BUF_ERROR {
                    throw SyncTransferError.compressionFailed
                }
            }
            return output
        }
    }

    static func decompress(_ input: Data, maxOutputBytes: Int = maxDecompressedLength) throws -> Data {
        guard !input.isEmpty else { throw SyncTransferError.compressionFailed }
        var stream = z_stream()
        let initStatus = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { throw SyncTransferError.compressionFailed }
        defer { inflateEnd(&stream) }

        var output = Data()
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        return try input.withUnsafeBytes { rawInput -> Data in
            guard let base = rawInput.bindMemory(to: Bytef.self).baseAddress else {
                throw SyncTransferError.compressionFailed
            }
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: base)
            stream.avail_in = uInt(rawInput.count)

            while true {
                let status: Int32 = buffer.withUnsafeMutableBufferPointer { rawOut in
                    stream.next_out = rawOut.baseAddress
                    stream.avail_out = uInt(rawOut.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    guard output.count + produced <= maxOutputBytes else {
                        throw SyncTransferError.compressionFailed
                    }
                    output.append(contentsOf: buffer[0..<produced])
                }
                if status == Z_STREAM_END {
                    guard stream.avail_in == 0 else { throw SyncTransferError.compressionFailed }
                    break
                }
                guard status == Z_OK else {
                    throw SyncTransferError.compressionFailed
                }
                if produced == 0 && stream.avail_in == 0 {
                    throw SyncTransferError.compressionFailed
                }
            }
            return output
        }
    }
}
