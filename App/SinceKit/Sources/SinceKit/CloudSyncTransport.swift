import CloudKit
import CryptoKit
import Foundation
import Darwin

/// Privacy-safe account identifier helper (U8, U14, U15).
/// Hashes CloudKit's container-scoped user record name with SHA-256 and never logs raw or hashed values.
public enum CloudSyncAccountIdentity {
    public static func hash(recordName: String) -> String {
        let digest = SHA256.hash(data: Data(recordName.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

public enum CloudSyncAccountState: Equatable, Sendable {
    case available(accountHash: String)
    case signedOut
    case restricted
    case temporarilyUnavailable
}

public enum CloudSyncAccountEvent: Equatable, Sendable {
    case signIn(accountHash: String)
    case signOut(previousAccountHash: String?)
    case switchAccounts(previousAccountHash: String?, currentAccountHash: String)
}

/// Private CloudKit zone definitions (U2).
/// Single `CKSyncEngine` syncs `content` in manual mode and excludes `audio`.
public enum CloudSyncZones {
    public static let contentZoneName = "content"
    public static let audioZoneName = "audio"

    public static var contentZoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: contentZoneName, ownerName: CKCurrentUserDefaultName)
    }

    public static var audioZoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: audioZoneName, ownerName: CKCurrentUserDefaultName)
    }

    /// Always excludes the `audio` zone so audio assets are never auto-fetched by `CKSyncEngine` (U2).
    public static func contentFetchOptions() -> CKSyncEngine.FetchChangesOptions {
        CKSyncEngine.FetchChangesOptions(scope: .allExcluding([audioZoneID]))
    }
}

public struct CloudSyncAudioMetadata: Codable, Equatable, Sendable {
    public let format: Int
    public let sha256: String
    public let bytes: Int64
    public let frames: Int64

    public init(format: Int = SyncMeetingFormat.current, sha256: String, bytes: Int64, frames: Int64) {
        self.format = format
        self.sha256 = sha256
        self.bytes = bytes
        self.frames = frames
    }
}

public struct CloudSyncDownloadedAudio: Equatable, Sendable {
    public let metadata: CloudSyncAudioMetadata
    /// Temporary file owned by the caller, who must remove it after verification/installation.
    public let fileURL: URL

    public init(metadata: CloudSyncAudioMetadata, fileURL: URL) {
        self.metadata = metadata
        self.fileURL = fileURL
    }
}

/// Format version for `Item` CloudKit records (U1).
public enum SyncItemFormat {
    public static let current = 1
}

/// Encrypted scalar metadata for an `Item` record in the `content` zone (U1, U3).
public struct SyncItemMetadata: Codable, Equatable, Sendable {
    public let recordName: String
    public let format: Int
    public let minReader: Int
    public let revision: Int64
    public let writer: String
    public let baseRevision: Int64?
    public let baseWriter: String?
    public let deletedAt: String?
    public let kind: String
    public let contentSHA256: String?

    public init(
        recordName: String,
        format: Int = SyncItemFormat.current,
        minReader: Int = SyncItemFormat.current,
        revision: Int64,
        writer: String,
        baseRevision: Int64? = nil,
        baseWriter: String? = nil,
        deletedAt: String? = nil,
        kind: String,
        contentSHA256: String? = nil
    ) {
        self.recordName = recordName
        self.format = format
        self.minReader = minReader
        self.revision = revision
        self.writer = writer
        self.baseRevision = baseRevision
        self.baseWriter = baseWriter
        self.deletedAt = deletedAt
        self.kind = kind
        self.contentSHA256 = contentSHA256
    }
}

/// JSON payload stored inside the fixed-name `Item` record holding the per-account HMAC key (U3).
public struct SyncItemNamingKeyPayload: Codable, Equatable, Sendable {
    public let keyBase64: String

    public init(key: Data) {
        self.keyBase64 = key.base64EncodedString()
    }

    public var keyData: Data? {
        guard let data = Data(base64Encoded: keyBase64), data.count == 32 else { return nil }
        return data
    }
}

/// Encrypted CloudKit record schema for `Meeting`, `Audio`, and `Item` records (U1, U3, U4, U6).
public enum CloudSyncSchema {
    public static let meetingRecordType = "Meeting"
    public static let audioRecordType = "Audio"
    public static let itemRecordType = "Item"
    /// Constant record name for the per-account shared HMAC key stored as an `Item` (U3).
    public static let namingKeyRecordName = "item-key"
    /// Maximum JSON byte size stored inline in `Item.encryptedValues["payload"]`;
    /// larger payloads move to `Item["content"]` (`CKAsset`) with `contentSHA256` (U1).
    public static let itemInlinePayloadLimit = 200 * 1024

    public static func meetingRecordID(for noteID: UUID) -> CKRecord.ID {
        CKRecord.ID(recordName: noteID.uuidString, zoneID: CloudSyncZones.contentZoneID)
    }

    public static func audioRecordID(for recordName: String) -> CKRecord.ID {
        CKRecord.ID(recordName: recordName, zoneID: CloudSyncZones.audioZoneID)
    }

    public static func itemRecordID(for recordName: String) -> CKRecord.ID {
        CKRecord.ID(recordName: recordName, zoneID: CloudSyncZones.contentZoneID)
    }

    /// Generates a cryptographically random 256-bit shared key for `Item` record names (U3).
    public static func generateNamingKey() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    /// Computes lowercase hex SHA-256 of in-memory bytes.
    public static func sha256Hex(_ data: Data) -> String {
        let hex = Array("0123456789abcdef".utf8)
        let digest = SHA256.hash(data: data)
        return String(decoding: digest.flatMap { [hex[Int($0 >> 4)], hex[Int($0 & 15)]] }, as: UTF8.self)
    }

    /// Computes the opaque HMAC-SHA256 CloudKit record name for `(kind, id)` under `key` (U3).
    /// Prevents deriving person record names from email addresses or UUIDv5 identifiers without `key`.
    public static func itemRecordName(kind: String, id: String, key: Data) -> String {
        let message = Data("v1\0\(kind)\0\(id)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key))
        let hex = Array("0123456789abcdef".utf8)
        return String(decoding: mac.flatMap { [hex[Int($0 >> 4)], hex[Int($0 & 15)]] }, as: UTF8.self)
    }

    /// Creates an `Audio` record with all scalar fields in `encryptedValues` and `file` as `CKAsset` (U4).
    public static func makeAudioRecord(
        recordName: String,
        metadata: CloudSyncAudioMetadata,
        fileURL: URL
    ) -> CKRecord {
        let record = CKRecord(recordType: audioRecordType, recordID: audioRecordID(for: recordName))
        record.encryptedValues["format"] = Int64(metadata.format) as NSNumber
        record.encryptedValues["sha256"] = metadata.sha256.lowercased() as NSString
        record.encryptedValues["bytes"] = metadata.bytes as NSNumber
        record.encryptedValues["frames"] = metadata.frames as NSNumber
        record["file"] = CKAsset(fileURL: fileURL)
        return record
    }

    public static func decodeAudioMetadata(from record: CKRecord) -> CloudSyncAudioMetadata? {
        guard record.recordType == audioRecordType,
              let formatNumber = record.encryptedValues["format"] as? NSNumber,
              let sha256 = record.encryptedValues["sha256"] as? String,
              let bytesNumber = record.encryptedValues["bytes"] as? NSNumber,
              let framesNumber = record.encryptedValues["frames"] as? NSNumber else {
            return nil
        }
        let format = Int(formatNumber.int64Value)
        let bytes = bytesNumber.int64Value
        let frames = framesNumber.int64Value
        guard format >= 1, !sha256.isEmpty, bytes > 0, frames > 0 else { return nil }
        return CloudSyncAudioMetadata(format: format, sha256: sha256.lowercased(), bytes: bytes, frames: frames)
    }

    /// Streams a regular file to compute its lowercase hex SHA-256 digest and exact byte size without loading it into RAM.
    public static func fileDigestAndSize(at url: URL) throws -> (sha256: String, bytes: Int64) {
        guard url.isFileURL else { throw SyncTransferError.ioFailed }
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        }
        guard fd >= 0 else { throw SyncTransferError.ioFailed }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 0 else {
            throw SyncTransferError.ioFailed
        }
        var hasher = SHA256()
        var totalBytes: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!, raw.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw SyncTransferError.ioFailed
            }
            if count == 0 { break }
            buffer.withUnsafeBytes { raw in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: raw.baseAddress, count: count))
            }
            totalBytes += Int64(count)
        }
        let hex = Array("0123456789abcdef".utf8)
        let digest = String(decoding: hasher.finalize().flatMap { [hex[Int($0 >> 4)], hex[Int($0 & 15)]] }, as: UTF8.self)
        return (digest, totalBytes)
    }

    /// Copies an audio file into a private temporary file in `directory` (defaults to `$TMPDIR`) owned by the caller.
    /// Uses zero-copy APFS `clonefile` when available and sweeps stale temp files left by dead processes.
    public static func copyToTempAudioFile(
        from sourceURL: URL,
        in directory: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        guard sourceURL.isFileURL else { throw SyncTransferError.ioFailed }
        let tempName = ".since-sync-audio-pid\(getpid())-\(UUID().uuidString).tmp.m4a"
        cleanStaleTempFiles(in: directory, keeping: tempName)

        var srcStat = stat()
        guard lstat(sourceURL.path, &srcStat) == 0, (srcStat.st_mode & S_IFMT) == S_IFREG else {
            throw SyncTransferError.ioFailed
        }
        let tempURL = directory.appending(path: tempName)
        if clonefile(sourceURL.path, tempURL.path, UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY)) == 0 {
            _ = chmod(tempURL.path, 0o600)
            return tempURL
        }

        let srcFD = sourceURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        }
        guard srcFD >= 0 else { throw SyncTransferError.ioFailed }
        defer { close(srcFD) }
        var st = stat()
        guard fstat(srcFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw SyncTransferError.ioFailed
        }
        let dstFD = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard dstFD >= 0 else { throw SyncTransferError.ioFailed }
        var closedDst = false
        var succeeded = false
        defer {
            if !closedDst { close(dstFD) }
            if !succeeded { try? FileManager.default.removeItem(at: tempURL) }
        }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(srcFD, raw.baseAddress!, raw.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw SyncTransferError.ioFailed
            }
            if count == 0 { break }
            var offset = 0
            while offset < count {
                let written = buffer.withUnsafeBytes { raw in
                    Darwin.write(dstFD, raw.baseAddress!.advanced(by: offset), count - offset)
                }
                if written < 0 {
                    if errno == EINTR { continue }
                    throw SyncTransferError.ioFailed
                }
                offset += written
            }
        }
        guard close(dstFD) == 0 else {
            closedDst = true
            throw SyncTransferError.ioFailed
        }
        closedDst = true
        succeeded = true
        return tempURL
    }

    /// Writes a compressed meeting content payload into a private temporary file in `directory`
    /// (defaults to `$TMPDIR`) tagged with the current process ID, sweeping stale temp files left
    /// by dead processes before creating the new file.
    public static func writeTempAssetFile(
        _ data: Data,
        in directory: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        let tempName = ".since-sync-asset-pid\(getpid())-\(UUID().uuidString).zlib"
        cleanStaleTempFiles(in: directory, keeping: tempName)
        let url = directory.appending(path: tempName)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SyncTransferError.ioFailed }
        var closed = false
        var succeeded = false
        defer {
            if !closed { close(fd) }
            if !succeeded { try? FileManager.default.removeItem(at: url) }
        }
        try data.withUnsafeBytes { raw in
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
        guard close(fd) == 0 else {
            closed = true
            throw SyncTransferError.ioFailed
        }
        closed = true
        succeeded = true
        return url
    }

    /// Minimum age before a legacy PID-less `.since-sync-asset-<UUID>.zlib` file is considered
    /// abandoned, so an older build concurrently uploading a CKAsset is never unlinked.
    public static let legacyTempAssetGraceSeconds: TimeInterval = 3600

    /// Removes leftover sync upload/download temp regular files from crashed runs:
    /// - `.since-sync-audio-pid<deadPID>-<UUID>.tmp.m4a` (immediate when owner PID is dead)
    /// - `.since-sync-asset-pid<deadPID>-<UUID>.zlib` (immediate when owner PID is dead)
    /// - legacy `.since-sync-asset-<UUID>.zlib` (only when older than `legacyGraceSeconds`)
    /// Never removes files owned by a live process, symlinks, directories, or unrelated files.
    public static func cleanStaleTempFiles(
        in directory: URL = FileManager.default.temporaryDirectory,
        keeping currentName: String? = nil,
        now: Date = Date(),
        legacyGraceSeconds: TimeInterval = CloudSyncSchema.legacyTempAssetGraceSeconds
    ) {
        guard let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        let nowSeconds = now.timeIntervalSince1970
        for entry in entries {
            let name = entry.lastPathComponent
            if let currentName, name == currentName { continue }
            var st = stat()
            guard lstat(entry.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            guard shouldRemoveStaleTempFile(
                named: name,
                modifiedAt: Double(st.st_mtimespec.tv_sec),
                nowSeconds: nowSeconds,
                legacyGraceSeconds: legacyGraceSeconds
            ) else { continue }
            _ = unlink(entry.path)
        }
    }

    /// Removes leftover `.since-sync-audio-pid<deadPID>-<UUID>.tmp.m4a` regular files from crashed runs.
    static func cleanStaleTempAudioFiles(in directory: URL, keeping currentName: String) {
        cleanStaleTempFiles(in: directory, keeping: currentName)
    }

    private static func shouldRemoveStaleTempFile(
        named name: String,
        modifiedAt: Double,
        nowSeconds: Double,
        legacyGraceSeconds: TimeInterval
    ) -> Bool {
        if let pid = parsePIDTempFile(name, prefix: ".since-sync-audio-pid", suffix: ".tmp.m4a") {
            return isDeadProcess(pid)
        }
        if let pid = parsePIDTempFile(name, prefix: ".since-sync-asset-pid", suffix: ".zlib") {
            return isDeadProcess(pid)
        }
        let legacyAssetPrefix = ".since-sync-asset-"
        let legacyAssetSuffix = ".zlib"
        if name.hasPrefix(legacyAssetPrefix), name.hasSuffix(legacyAssetSuffix),
           name.count > legacyAssetPrefix.count + legacyAssetSuffix.count {
            let middle = String(name.dropFirst(legacyAssetPrefix.count).dropLast(legacyAssetSuffix.count))
            if UUID(uuidString: middle) != nil {
                return (nowSeconds - modifiedAt) >= max(0, legacyGraceSeconds)
            }
        }
        return false
    }

    private static func parsePIDTempFile(_ name: String, prefix: String, suffix: String) -> pid_t? {
        guard name.hasPrefix(prefix), name.hasSuffix(suffix),
              name.count > prefix.count + suffix.count else { return nil }
        let rest = name.dropFirst(prefix.count).dropLast(suffix.count)
        guard let dash = rest.firstIndex(of: "-"),
              let parsedPID = Int32(rest[..<dash]),
              parsedPID > 0 else { return nil }
        let uuidCandidate = String(rest[rest.index(after: dash)...])
        guard UUID(uuidString: uuidCandidate) != nil else { return nil }
        return pid_t(parsedPID)
    }

    private static func isDeadProcess(_ pid: pid_t) -> Bool {
        kill(pid, 0) != 0 && errno == ESRCH
    }

    /// Writes all scalar fields through `encryptedValues` and `content` as `CKAsset`,
    /// preserving any unknown fields already present on `record` (U4, U6).
    public static func apply(
        metadata: SyncMeetingMetadata,
        contentAssetURL: URL?,
        to record: CKRecord
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let audioData = try encoder.encode(metadata.audio)
        guard let audioJSON = String(data: audioData, encoding: .utf8) else {
            throw SyncTransferError.invalidPackage("Invalid audio metadata JSON")
        }
        record.encryptedValues["format"] = Int64(metadata.format) as NSNumber
        record.encryptedValues["minReader"] = Int64(metadata.minReader) as NSNumber
        record.encryptedValues["revision"] = metadata.revision as NSNumber
        record.encryptedValues["writer"] = metadata.writer as NSString
        record.encryptedValues["baseRevision"] = metadata.baseRevision.map { $0 as NSNumber }
        record.encryptedValues["baseWriter"] = metadata.baseWriter.map { $0 as NSString }
        record.encryptedValues["deletedAt"] = metadata.deletedAt.map { $0 as NSString }
        record.encryptedValues["contentSHA256"] = metadata.contentSHA256 as NSString
        record.encryptedValues["audio"] = audioJSON as NSString
        if let contentAssetURL {
            record["content"] = CKAsset(fileURL: contentAssetURL)
        } else {
            record["content"] = nil
        }
    }

    public enum DecodedMeeting: Equatable, Sendable {
        case metadata(SyncMeetingMetadata)
        case invalid
    }

    /// Decodes `Meeting` encrypted fields from a `CKRecord` without rejecting future `minReader`,
    /// so the caller can decide whether to apply or display "Update Since" (U4, U6).
    public static func decodeMeetingMetadata(from record: CKRecord) -> DecodedMeeting {
        guard record.recordType == meetingRecordType,
              let noteID = UUID(uuidString: record.recordID.recordName),
              let formatNumber = record.encryptedValues["format"] as? NSNumber,
              let minReaderNumber = record.encryptedValues["minReader"] as? NSNumber else {
            return .invalid
        }
        let format = Int(formatNumber.int64Value)
        let minReader = Int(minReaderNumber.int64Value)
        guard format >= 1, minReader >= 1 else { return .invalid }

        let revision = (record.encryptedValues["revision"] as? NSNumber)?.int64Value ?? 0
        let writer = (record.encryptedValues["writer"] as? String) ?? ""
        let rawBaseRevision = (record.encryptedValues["baseRevision"] as? NSNumber)?.int64Value
        let rawBaseWriter = record.encryptedValues["baseWriter"] as? String
        let baseRevision = (rawBaseRevision != nil && rawBaseRevision! > 0) ? rawBaseRevision : nil
        let baseWriter = (rawBaseWriter != nil && !rawBaseWriter!.isEmpty) ? rawBaseWriter : nil

        let deletedAt: String?
        if let text = record.encryptedValues["deletedAt"] as? String, !text.isEmpty {
            deletedAt = text
        } else if let date = record.encryptedValues["deletedAt"] as? Date {
            deletedAt = AppDatabase.timestamp(date)
        } else {
            deletedAt = nil
        }

        let contentSHA256 = (record.encryptedValues["contentSHA256"] as? String) ?? ""
        let audio: [SyncAudioRef]
        if let audioJSON = record.encryptedValues["audio"] as? String, !audioJSON.isEmpty {
            guard let audioData = audioJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([SyncAudioRef].self, from: audioData) else {
                return .invalid
            }
            audio = decoded
        } else {
            audio = []
        }

        // For unreadable future formats, still return `minReader` so the caller can show "Update Since".
        if minReader <= SyncMeetingFormat.current && (revision < 1 || writer.isEmpty) {
            return .invalid
        }

        return .metadata(SyncMeetingMetadata(
            noteID: noteID,
            format: format,
            minReader: minReader,
            revision: max(revision, 0),
            writer: writer,
            baseRevision: baseRevision,
            baseWriter: baseWriter,
            deletedAt: deletedAt,
            contentSHA256: contentSHA256,
            audio: audio
        ))
    }

    /// Writes all `Item` scalar fields through `encryptedValues` and places the JSON body either
    /// inline in `encryptedValues["payload"]` (<= 200 KB) or in `content` (`CKAsset`) with
    /// `encryptedValues["contentSHA256"]` (> 200 KB), always clearing the unused location and
    /// preserving any unknown fields already present on `record` (U1).
    public static func apply(
        item metadata: SyncItemMetadata,
        payloadData: Data,
        contentAssetURL: URL?,
        to record: CKRecord
    ) throws {
        record.encryptedValues["format"] = Int64(metadata.format) as NSNumber
        record.encryptedValues["minReader"] = Int64(metadata.minReader) as NSNumber
        record.encryptedValues["revision"] = metadata.revision as NSNumber
        record.encryptedValues["writer"] = metadata.writer as NSString
        record.encryptedValues["baseRevision"] = metadata.baseRevision.map { $0 as NSNumber }
        record.encryptedValues["baseWriter"] = metadata.baseWriter.map { $0 as NSString }
        record.encryptedValues["deletedAt"] = metadata.deletedAt.map { $0 as NSString }
        record.encryptedValues["kind"] = metadata.kind as NSString

        if payloadData.count <= itemInlinePayloadLimit {
            record.encryptedValues["payload"] = payloadData as NSData
            record.encryptedValues["contentSHA256"] = nil
            record["content"] = nil
        } else {
            guard let contentAssetURL else {
                throw SyncTransferError.ioFailed
            }
            record.encryptedValues["payload"] = nil
            record.encryptedValues["contentSHA256"] = sha256Hex(payloadData) as NSString
            record["content"] = CKAsset(fileURL: contentAssetURL)
        }
    }

    public enum DecodedItem: Equatable, Sendable {
        case metadata(SyncItemMetadata)
        case invalid
    }

    /// Decodes `Item` encrypted metadata without rejecting future `minReader`,
    /// so the caller can mark "Update Since" and leave unreadable records untouched (U1).
    public static func decodeItemMetadata(from record: CKRecord) -> DecodedItem {
        guard record.recordType == itemRecordType,
              !record.recordID.recordName.isEmpty,
              let formatNumber = record.encryptedValues["format"] as? NSNumber,
              let minReaderNumber = record.encryptedValues["minReader"] as? NSNumber else {
            return .invalid
        }
        let format = Int(formatNumber.int64Value)
        let minReader = Int(minReaderNumber.int64Value)
        guard format >= 1, minReader >= 1 else { return .invalid }

        let revision = (record.encryptedValues["revision"] as? NSNumber)?.int64Value ?? 0
        let writer = (record.encryptedValues["writer"] as? String) ?? ""
        let rawBaseRevision = (record.encryptedValues["baseRevision"] as? NSNumber)?.int64Value
        let rawBaseWriter = record.encryptedValues["baseWriter"] as? String
        let baseRevision = (rawBaseRevision != nil && rawBaseRevision! > 0) ? rawBaseRevision : nil
        let baseWriter = (rawBaseWriter != nil && !rawBaseWriter!.isEmpty) ? rawBaseWriter : nil

        let deletedAt: String?
        if let text = record.encryptedValues["deletedAt"] as? String, !text.isEmpty {
            deletedAt = text
        } else if let date = record.encryptedValues["deletedAt"] as? Date {
            deletedAt = AppDatabase.timestamp(date)
        } else {
            deletedAt = nil
        }

        let kind = (record.encryptedValues["kind"] as? String) ?? ""
        let rawSHA = record.encryptedValues["contentSHA256"] as? String
        let contentSHA256 = (rawSHA != nil && !rawSHA!.isEmpty) ? rawSHA!.lowercased() : nil

        if minReader <= SyncItemFormat.current && (revision < 1 || writer.isEmpty || kind.isEmpty) {
            return .invalid
        }

        return .metadata(SyncItemMetadata(
            recordName: record.recordID.recordName,
            format: format,
            minReader: minReader,
            revision: max(revision, 0),
            writer: writer,
            baseRevision: baseRevision,
            baseWriter: baseWriter,
            deletedAt: deletedAt,
            kind: kind,
            contentSHA256: contentSHA256
        ))
    }

    public enum ResolvedItemPayload: Equatable, Sendable {
        case payload(Data)
        case requiresUpdate(minReader: Int)
        case checksumMismatch
        case invalid
    }

    /// Validates mutual exclusivity of inline `payload` vs `content` `CKAsset` and verifies
    /// `contentSHA256` whenever the payload travels in `content` (U1).
    public static func resolveItemPayload(
        from incoming: CloudSyncIncomingItem,
        maxSupportedFormat: Int = SyncItemFormat.current
    ) -> ResolvedItemPayload {
        if incoming.metadata.minReader > maxSupportedFormat {
            return .requiresUpdate(minReader: incoming.metadata.minReader)
        }
        guard incoming.metadata.revision >= 1,
              !incoming.metadata.writer.isEmpty,
              !incoming.metadata.kind.isEmpty else {
            return .invalid
        }
        let hasInline = incoming.inlinePayload != nil
        let hasAsset = incoming.hasContentAsset || incoming.assetPayload != nil
        if hasInline && hasAsset {
            return .invalid
        }
        if let inline = incoming.inlinePayload {
            if let sha = incoming.metadata.contentSHA256, !sha.isEmpty {
                return .invalid
            }
            return .payload(inline)
        }
        if hasAsset {
            guard let expected = incoming.metadata.contentSHA256?.lowercased(), !expected.isEmpty else {
                return .checksumMismatch
            }
            guard let asset = incoming.assetPayload else {
                return .checksumMismatch
            }
            guard sha256Hex(asset) == expected else {
                return .checksumMismatch
            }
            return .payload(asset)
        }
        if let sha = incoming.metadata.contentSHA256, !sha.isEmpty {
            return .checksumMismatch
        }
        return .invalid
    }

    /// Archives a server `CKRecord` (system fields + known and unknown fields, without asset handles
    /// or redundant `Item` payload bytes) so subsequent updates write on top of the server record
    /// and preserve unknown future fields (U1, U6).
    public static func archiveServerRecord(_ record: CKRecord) -> Data? {
        guard let copy = record.copy() as? CKRecord else { return nil }
        copy["content"] = nil
        if copy.recordType == itemRecordType {
            copy.encryptedValues["payload"] = nil
        }
        return try? NSKeyedArchiver.archivedData(withRootObject: copy, requiringSecureCoding: true)
    }

    public static func unarchiveServerRecord(_ data: Data) -> CKRecord? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKRecord.self, from: data)
    }

    /// Reads a bounded `CKAsset` file into memory so oversized files are rejected safely.
    public static func readBoundedAssetData(from url: URL) -> Data? {
        guard url.isFileURL else { return nil }
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= Int64(SyncMeetingPackage.maxFileLength) else {
            return nil
        }

        var data = Data()
        data.reserveCapacity(min(Int(st.st_size), 1024 * 1024))
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let remaining = SyncMeetingPackage.maxFileLength - data.count
            let toRead = min(buffer.count, remaining + 1)
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!, toRead)
            }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            if count > remaining { return nil }
            data.append(contentsOf: buffer[0..<count])
        }
        return data
    }
}

/// Privacy-safe error classification (U15): numeric codes and fixed category tags only.
public enum CloudSyncErrorCategory: String, Codable, Equatable, Sendable {
    case networkTransient
    case rateLimited
    case serverRecordChanged
    case zoneNotFound
    case encryptedDataReset
    case userDeletedZone
    case quotaExceeded
    case notAuthenticated
    case accountTemporarilyUnavailable
    case missingEntitlement
    case unknownItem
    case other
}

public struct CloudSyncTransportError: Error, Equatable, Sendable {
    public let domain: String
    public let code: Int
    public let category: CloudSyncErrorCategory
    public let retryAfterSeconds: Double?

    public init(
        domain: String,
        code: Int,
        category: CloudSyncErrorCategory,
        retryAfterSeconds: Double? = nil
    ) {
        self.domain = domain
        self.code = code
        self.category = category
        self.retryAfterSeconds = retryAfterSeconds
    }

    public var isRetryable: Bool {
        category == .networkTransient
            || category == .rateLimited
            || category == .accountTemporarilyUnavailable
    }

    public static func classify(_ error: Error) -> CloudSyncTransportError {
        classify(error, depth: 0)
    }

    private static func classify(_ error: Error, depth: Int) -> CloudSyncTransportError {
        if let transport = error as? CloudSyncTransportError {
            return transport
        }
        let nsError = error as NSError
        if nsError.domain == CKErrorDomain {
            let ckCode = CKError.Code(rawValue: nsError.code)
            let retryAfter = (nsError.userInfo[CKErrorRetryAfterKey] as? NSNumber)?.doubleValue
            let resetKey = (nsError.userInfo[CKErrorUserDidResetEncryptedDataKey] as? NSNumber)?.boolValue ?? false

            // U14: Check CKErrorUserDidResetEncryptedDataKey BEFORE inspecting zoneNotFound/userDeletedZone
            // because CloudKit may surface key resets with either code.
            if resetKey {
                return CloudSyncTransportError(domain: "ck", code: nsError.code, category: .encryptedDataReset, retryAfterSeconds: retryAfter)
            }

            if ckCode == .partialFailure,
               depth < 4,
               let partial = nsError.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error],
               !partial.isEmpty {
                let classifiedChildren = partial.values.map { classify($0, depth: depth + 1) }
                let maxRetryAfter = classifiedChildren.compactMap(\.retryAfterSeconds).max() ?? retryAfter
                if let picked = classifiedChildren.min(by: { priority(of: $0.category) < priority(of: $1.category) }) {
                    return CloudSyncTransportError(
                        domain: picked.domain,
                        code: picked.code,
                        category: picked.category,
                        retryAfterSeconds: maxRetryAfter
                    )
                }
            }

            switch ckCode {
            case .networkUnavailable, .networkFailure, .serviceUnavailable, .zoneBusy, .serverResponseLost:
                return CloudSyncTransportError(domain: "ck", code: nsError.code, category: .networkTransient, retryAfterSeconds: retryAfter)
            case .requestRateLimited:
                return CloudSyncTransportError(domain: "ck", code: nsError.code, category: .rateLimited, retryAfterSeconds: retryAfter)
            case .serverRecordChanged:
                return CloudSyncTransportError(domain: "ck", code: nsError.code, category: .serverRecordChanged)
            case .zoneNotFound:
                return CloudSyncTransportError(domain: "ck", code: nsError.code, category: .zoneNotFound)
            case .userDeletedZone:
                return CloudSyncTransportError(domain: "ck", code: nsError.code, category: .userDeletedZone)
            case .quotaExceeded:
                return CloudSyncTransportError(domain: "ck", code: nsError.code, category: .quotaExceeded, retryAfterSeconds: retryAfter)
            case .notAuthenticated:
                return CloudSyncTransportError(domain: "ck", code: nsError.code, category: .notAuthenticated, retryAfterSeconds: retryAfter)
            case .accountTemporarilyUnavailable:
                return CloudSyncTransportError(domain: "ck", code: nsError.code, category: .accountTemporarilyUnavailable, retryAfterSeconds: retryAfter)
            case .missingEntitlement, .badContainer, .permissionFailure:
                return CloudSyncTransportError(domain: "ck", code: nsError.code, category: .missingEntitlement)
            case .unknownItem:
                return CloudSyncTransportError(domain: "ck", code: nsError.code, category: .unknownItem)
            default:
                return CloudSyncTransportError(domain: "ck", code: nsError.code, category: .other, retryAfterSeconds: retryAfter)
            }
        }
        if nsError.domain == NSURLErrorDomain {
            let retryableCodes: Set<Int> = [
                NSURLErrorNotConnectedToInternet,
                NSURLErrorNetworkConnectionLost,
                NSURLErrorTimedOut,
                NSURLErrorCannotFindHost,
                NSURLErrorCannotConnectToHost,
                NSURLErrorDNSLookupFailed
            ]
            let isRetryable = retryableCodes.contains(nsError.code)
            return CloudSyncTransportError(domain: "nsurl", code: nsError.code, category: isRetryable ? .networkTransient : .other)
        }
        let domainTag = nsError.domain == NSPOSIXErrorDomain ? "posix" : "other"
        return CloudSyncTransportError(domain: domainTag, code: nsError.code, category: .other)
    }

    private static func priority(of category: CloudSyncErrorCategory) -> Int {
        switch category {
        case .encryptedDataReset: 0
        case .userDeletedZone: 1
        case .quotaExceeded: 2
        case .notAuthenticated: 3
        case .accountTemporarilyUnavailable: 4
        case .rateLimited: 5
        case .networkTransient: 6
        case .zoneNotFound: 7
        case .serverRecordChanged: 8
        case .missingEntitlement: 9
        case .unknownItem: 10
        case .other: 11
        }
    }
}

public struct CloudSyncIncomingItem: Codable, Equatable, Sendable {
    public let metadata: SyncItemMetadata
    public let inlinePayload: Data?
    public let assetPayload: Data?
    public let hasContentAsset: Bool

    public init(
        metadata: SyncItemMetadata,
        inlinePayload: Data? = nil,
        assetPayload: Data? = nil,
        hasContentAsset: Bool = false
    ) {
        self.metadata = metadata
        self.inlinePayload = inlinePayload
        self.assetPayload = assetPayload
        self.hasContentAsset = hasContentAsset || assetPayload != nil
    }
}

public struct CloudSyncIncomingRecord: Equatable, Sendable {
    public let recordName: String
    public let recordType: String
    public let zoneName: String
    public let metadata: SyncMeetingMetadata?
    public let compressedContent: Data?
    public let item: CloudSyncIncomingItem?
    public let serverRecordArchive: Data?

    public init(
        recordName: String,
        recordType: String,
        zoneName: String = CloudSyncZones.contentZoneName,
        metadata: SyncMeetingMetadata? = nil,
        compressedContent: Data? = nil,
        item: CloudSyncIncomingItem? = nil,
        serverRecordArchive: Data? = nil
    ) {
        self.recordName = recordName
        self.recordType = recordType
        self.zoneName = zoneName
        self.metadata = metadata
        self.compressedContent = compressedContent
        self.item = item
        self.serverRecordArchive = serverRecordArchive
    }
}

public struct CloudSyncOutgoingMeeting: Equatable, Sendable {
    public let metadata: SyncMeetingMetadata
    public let compressedContent: Data?
    public let serverRecordArchive: Data?

    public init(
        metadata: SyncMeetingMetadata,
        compressedContent: Data?,
        serverRecordArchive: Data? = nil
    ) {
        self.metadata = metadata
        self.compressedContent = compressedContent
        self.serverRecordArchive = serverRecordArchive
    }
}

public struct CloudSyncOutgoingItem: Equatable, Sendable {
    public let metadata: SyncItemMetadata
    public let payloadData: Data
    public let serverRecordArchive: Data?

    public init(
        metadata: SyncItemMetadata,
        payloadData: Data,
        serverRecordArchive: Data? = nil
    ) {
        self.metadata = metadata
        self.payloadData = payloadData
        self.serverRecordArchive = serverRecordArchive
    }
}

public struct CloudSyncFetchBatch: Equatable, Sendable {
    public let records: [CloudSyncIncomingRecord]
    public let stateSerialization: Data?

    public init(records: [CloudSyncIncomingRecord], stateSerialization: Data? = nil) {
        self.records = records
        self.stateSerialization = stateSerialization
    }
}

public enum CloudSyncSaveResult: Equatable, Sendable {
    case saved(serverRecordArchive: Data?, stateSerialization: Data?)
    case conflict(serverRecord: CloudSyncIncomingRecord, stateSerialization: Data?)
}

/// Protocol boundary hiding CloudKit / `CKSyncEngine` + `CKDatabase` for deterministic offline testing (U1, U2, U4, U6, U10, U14).
public protocol CloudSyncTransport: Sendable {
    func currentAccount() async throws -> CloudSyncAccountState
    func setAccountEventHandler(_ handler: (@Sendable (CloudSyncAccountEvent) -> Void)?) async
    func ensureZones() async throws
    func fetchChanges(resetState: Bool) async throws -> CloudSyncFetchBatch
    /// Persists the fetch checkpoint only after every fetched record has been durably imported.
    func commitFetchState(_ stateSerialization: Data?) async
    /// Discards an uncommitted fetch checkpoint and restores the prior engine position so unimported records replay.
    func rollbackFetchState() async
    func saveMeeting(_ outgoing: CloudSyncOutgoingMeeting) async throws -> CloudSyncSaveResult
    func saveItem(_ outgoing: CloudSyncOutgoingItem) async throws -> CloudSyncSaveResult
    /// Fetches a single `Item` record directly by name for targeted re-download after checksum/decode failure (U1).
    func fetchItem(recordName: String) async throws -> CloudSyncIncomingRecord?
    /// Direct `CKDatabase` operations on the `audio` zone (excluded from `CKSyncEngine`, U2, U10).
    func saveAudio(recordName: String, metadata: CloudSyncAudioMetadata, fileURL: URL) async throws
    func fetchAudio(recordName: String) async throws -> CloudSyncDownloadedAudio
    func deleteAudio(recordName: String) async throws
    func resetState() async
}

/// Real private-database `CKSyncEngine` transport in manual mode (`automaticallySync = false`, U2).
/// Never instantiated when `ICLOUD_CONTAINER` is empty or while sync is turned off.
public actor CloudKitSyncTransport: CloudSyncTransport {
    private let containerIdentifier: String
    private let loadState: @Sendable () -> Data?
    private let persistState: @Sendable (Data?) -> Void

    private var container: CKContainer?
    private var syncEngine: CKSyncEngine?
    private var delegateBridge: CloudKitSyncDelegateBridge?
    private var accountEventHandler: (@Sendable (CloudSyncAccountEvent) -> Void)?
    private var committedStateData: Data?
    private var pendingFetchStateData: Data?
    private var hasUncommittedFetch = false
    private var isFetching = false
    private var zonesEnsured = false

    private var fetchedBuffer: [CloudSyncIncomingRecord] = []
    private var lastFetchError: CloudSyncTransportError?
    private var lastZoneSaveError: CloudSyncTransportError?

    private var activeSaveRecordID: CKRecord.ID?
    private var activeSaveRecord: CKRecord?
    private var lastSaveOutcome: CloudSyncSaveResult?
    private var lastSaveError: CloudSyncTransportError?

    public init(
        containerIdentifier: String,
        loadState: @escaping @Sendable () -> Data?,
        persistState: @escaping @Sendable (Data?) -> Void
    ) {
        self.containerIdentifier = containerIdentifier
        self.loadState = loadState
        self.persistState = persistState
    }

    public func setAccountEventHandler(_ handler: (@Sendable (CloudSyncAccountEvent) -> Void)?) async {
        accountEventHandler = handler
    }

    public func currentAccount() async throws -> CloudSyncAccountState {
        try Task.checkCancellation()
        let ckContainer = container ?? CKContainer(identifier: containerIdentifier)
        container = ckContainer
        do {
            let status = try await ckContainer.accountStatus()
            switch status {
            case .available:
                let recordID = try await ckContainer.userRecordID()
                return .available(accountHash: CloudSyncAccountIdentity.hash(recordName: recordID.recordName))
            case .noAccount:
                return .signedOut
            case .restricted:
                return .restricted
            case .couldNotDetermine, .temporarilyUnavailable:
                return .temporarilyUnavailable
            @unknown default:
                return .temporarilyUnavailable
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let classified = CloudSyncTransportError.classify(error)
            switch classified.category {
            case .notAuthenticated:
                return .signedOut
            case .accountTemporarilyUnavailable:
                return .temporarilyUnavailable
            default:
                throw classified
            }
        }
    }

    private func engine(reset: Bool = false) -> CKSyncEngine {
        if reset {
            syncEngine = nil
            delegateBridge = nil
            pendingFetchStateData = nil
        }
        if let existing = syncEngine {
            return existing
        }
        let ckContainer = container ?? CKContainer(identifier: containerIdentifier)
        container = ckContainer

        let savedData: Data?
        if reset {
            savedData = nil
        } else {
            let loaded = committedStateData ?? loadState()
            committedStateData = loaded
            savedData = loaded
        }
        let serialization = savedData.flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }

        let bridge = CloudKitSyncDelegateBridge(transport: self)
        delegateBridge = bridge

        var config = CKSyncEngine.Configuration(
            database: ckContainer.privateCloudDatabase,
            stateSerialization: serialization,
            delegate: bridge
        )
        // U2: Manual mode only; automatic mode missed new meetings on manual fetch in live probe.
        config.automaticallySync = false
        let created = CKSyncEngine(config)
        syncEngine = created
        return created
    }

    public func ensureZones() async throws {
        try Task.checkCancellation()
        let syncEngine = engine()
        lastZoneSaveError = nil
        let contentZone = CKRecordZone(zoneID: CloudSyncZones.contentZoneID)
        let audioZone = CKRecordZone(zoneID: CloudSyncZones.audioZoneID)
        syncEngine.state.add(pendingDatabaseChanges: [.saveZone(contentZone), .saveZone(audioZone)])
        do {
            try await syncEngine.sendChanges(CKSyncEngine.SendChangesOptions(scope: .all))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw CloudSyncTransportError.classify(error)
        }
        if let error = lastZoneSaveError {
            throw error
        }
        zonesEnsured = true
    }

    public func fetchChanges(resetState: Bool) async throws -> CloudSyncFetchBatch {
        try Task.checkCancellation()
        if hasUncommittedFetch {
            // Prior fetch was never committed; discard its advanced in-memory engine so
            // CKSyncEngine reloads from `committedStateData` and replays unimported records.
            await rollbackFetchState()
        }
        let syncEngine = engine(reset: resetState)
        fetchedBuffer = []
        lastFetchError = nil
        pendingFetchStateData = resetState ? nil : committedStateData
        hasUncommittedFetch = true
        isFetching = true
        defer { isFetching = false }
        do {
            try await syncEngine.fetchChanges(CloudSyncZones.contentFetchOptions())
        } catch is CancellationError {
            await rollbackFetchState()
            throw CancellationError()
        } catch {
            await rollbackFetchState()
            let classified = CloudSyncTransportError.classify(error)
            if classified.category == .zoneNotFound {
                return CloudSyncFetchBatch(records: [], stateSerialization: committedStateData)
            }
            throw classified
        }
        if let error = lastFetchError {
            await rollbackFetchState()
            if error.category == .zoneNotFound {
                return CloudSyncFetchBatch(records: [], stateSerialization: committedStateData)
            }
            throw error
        }
        let records = fetchedBuffer
        fetchedBuffer = []
        return CloudSyncFetchBatch(records: records, stateSerialization: pendingFetchStateData)
    }

    public func commitFetchState(_ stateSerialization: Data?) async {
        hasUncommittedFetch = false
        committedStateData = stateSerialization
        pendingFetchStateData = nil
        persistState(stateSerialization)
    }

    public func rollbackFetchState() async {
        // Drop the in-memory engine whose change token advanced during fetch; the next call
        // recreates CKSyncEngine from `committedStateData` so unimported records are re-delivered.
        hasUncommittedFetch = false
        syncEngine = nil
        delegateBridge = nil
        pendingFetchStateData = nil
        fetchedBuffer = []
    }

    public func saveMeeting(_ outgoing: CloudSyncOutgoingMeeting) async throws -> CloudSyncSaveResult {
        try Task.checkCancellation()
        if !zonesEnsured {
            try await ensureZones()
        }
        try Task.checkCancellation()
        let recordID = CloudSyncSchema.meetingRecordID(for: outgoing.metadata.noteID)

        let baseRecord: CKRecord
        if let archive = outgoing.serverRecordArchive,
           let unarchived = CloudSyncSchema.unarchiveServerRecord(archive),
           unarchived.recordID == recordID {
            baseRecord = unarchived
        } else {
            baseRecord = CKRecord(recordType: CloudSyncSchema.meetingRecordType, recordID: recordID)
        }

        let tempFileURL: URL?
        if let content = outgoing.compressedContent {
            let url = try CloudSyncSchema.writeTempAssetFile(content)
            tempFileURL = url
        } else {
            tempFileURL = nil
        }
        defer {
            if let tempFileURL {
                try? FileManager.default.removeItem(at: tempFileURL)
            }
        }

        try CloudSyncSchema.apply(metadata: outgoing.metadata, contentAssetURL: tempFileURL, to: baseRecord)
        return try await saveContentRecord(baseRecord)
    }

    public func saveItem(_ outgoing: CloudSyncOutgoingItem) async throws -> CloudSyncSaveResult {
        try Task.checkCancellation()
        if !zonesEnsured {
            try await ensureZones()
        }
        try Task.checkCancellation()
        let recordID = CloudSyncSchema.itemRecordID(for: outgoing.metadata.recordName)

        let baseRecord: CKRecord
        if let archive = outgoing.serverRecordArchive,
           let unarchived = CloudSyncSchema.unarchiveServerRecord(archive),
           unarchived.recordID == recordID {
            baseRecord = unarchived
        } else {
            baseRecord = CKRecord(recordType: CloudSyncSchema.itemRecordType, recordID: recordID)
        }

        let tempFileURL: URL?
        if outgoing.payloadData.count > CloudSyncSchema.itemInlinePayloadLimit {
            tempFileURL = try CloudSyncSchema.writeTempAssetFile(outgoing.payloadData)
        } else {
            tempFileURL = nil
        }
        defer {
            if let tempFileURL {
                try? FileManager.default.removeItem(at: tempFileURL)
            }
        }

        try CloudSyncSchema.apply(
            item: outgoing.metadata,
            payloadData: outgoing.payloadData,
            contentAssetURL: tempFileURL,
            to: baseRecord
        )
        return try await saveContentRecord(baseRecord)
    }

    public func fetchItem(recordName: String) async throws -> CloudSyncIncomingRecord? {
        try Task.checkCancellation()
        let recordID = CloudSyncSchema.itemRecordID(for: recordName)
        let db = privateDatabase()
        do {
            let record = try await db.record(for: recordID)
            return makeIncomingRecord(from: record)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let classified = CloudSyncTransportError.classify(error)
            if classified.category == .unknownItem {
                return nil
            }
            if classified.category == .zoneNotFound || classified.category == .encryptedDataReset {
                zonesEnsured = false
            }
            throw classified
        }
    }

    private func saveContentRecord(_ record: CKRecord) async throws -> CloudSyncSaveResult {
        try Task.checkCancellation()
        let syncEngine = engine()
        let recordID = record.recordID

        activeSaveRecordID = recordID
        activeSaveRecord = record
        lastSaveOutcome = nil
        lastSaveError = nil
        defer {
            activeSaveRecordID = nil
            activeSaveRecord = nil
        }

        syncEngine.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])
        do {
            try await syncEngine.sendChanges(CKSyncEngine.SendChangesOptions(scope: .zoneIDs([CloudSyncZones.contentZoneID])))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw CloudSyncTransportError.classify(error)
        }

        if let outcome = lastSaveOutcome {
            return outcome
        }
        if let error = lastSaveError {
            if error.category == .zoneNotFound || error.category == .encryptedDataReset {
                zonesEnsured = false
            }
            throw error
        }
        throw CloudSyncTransportError(
            domain: "ck",
            code: CKError.serviceUnavailable.rawValue,
            category: .networkTransient
        )
    }

    private func privateDatabase() -> CKDatabase {
        let ckContainer = container ?? CKContainer(identifier: containerIdentifier)
        container = ckContainer
        return ckContainer.privateCloudDatabase
    }

    public func saveAudio(recordName: String, metadata: CloudSyncAudioMetadata, fileURL: URL) async throws {
        try Task.checkCancellation()
        if !zonesEnsured {
            try await ensureZones()
        }
        try Task.checkCancellation()
        let record = CloudSyncSchema.makeAudioRecord(recordName: recordName, metadata: metadata, fileURL: fileURL)
        let db = privateDatabase()
        do {
            let (saveResults, _) = try await db.modifyRecords(
                saving: [record],
                deleting: [],
                savePolicy: .changedKeys,
                atomically: true
            )
            if let result = saveResults[record.recordID] {
                _ = try result.get()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let classified = CloudSyncTransportError.classify(error)
            if classified.category == .zoneNotFound || classified.category == .encryptedDataReset {
                zonesEnsured = false
            }
            throw classified
        }
    }

    public func fetchAudio(recordName: String) async throws -> CloudSyncDownloadedAudio {
        try Task.checkCancellation()
        let recordID = CloudSyncSchema.audioRecordID(for: recordName)
        let db = privateDatabase()
        let record: CKRecord
        do {
            record = try await db.record(for: recordID)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let classified = CloudSyncTransportError.classify(error)
            if classified.category == .zoneNotFound || classified.category == .encryptedDataReset {
                zonesEnsured = false
            }
            throw classified
        }
        try Task.checkCancellation()
        guard let metadata = CloudSyncSchema.decodeAudioMetadata(from: record),
              let asset = record["file"] as? CKAsset,
              let assetURL = asset.fileURL else {
            throw CloudSyncTransportError(domain: "audio", code: 1, category: .other)
        }
        let tempURL: URL
        do {
            tempURL = try CloudSyncSchema.copyToTempAudioFile(from: assetURL)
        } catch {
            throw CloudSyncTransportError.classify(error)
        }
        return CloudSyncDownloadedAudio(metadata: metadata, fileURL: tempURL)
    }

    public func deleteAudio(recordName: String) async throws {
        try Task.checkCancellation()
        let recordID = CloudSyncSchema.audioRecordID(for: recordName)
        let db = privateDatabase()
        do {
            let (_, deleteResults) = try await db.modifyRecords(
                saving: [],
                deleting: [recordID],
                savePolicy: .changedKeys,
                atomically: true
            )
            if let result = deleteResults[recordID] {
                _ = try result.get()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let classified = CloudSyncTransportError.classify(error)
            if classified.category == .unknownItem || classified.category == .zoneNotFound {
                return
            }
            throw classified
        }
    }

    public func resetState() async {
        hasUncommittedFetch = false
        syncEngine = nil
        delegateBridge = nil
        committedStateData = nil
        pendingFetchStateData = nil
        fetchedBuffer = []
        zonesEnsured = false
        persistState(nil)
    }

    // MARK: - CKSyncEngineDelegate callbacks

    fileprivate func nextFetchOptions(_ context: CKSyncEngine.FetchChangesContext) -> CKSyncEngine.FetchChangesOptions {
        CloudSyncZones.contentFetchOptions()
    }

    fileprivate func nextBatch(_ context: CKSyncEngine.SendChangesContext) -> CKSyncEngine.RecordZoneChangeBatch? {
        guard let syncEngine, let recordID = activeSaveRecordID, let record = activeSaveRecord else { return nil }
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        guard pending.contains(.saveRecord(recordID)) else { return nil }
        return CKSyncEngine.RecordZoneChangeBatch(recordsToSave: [record], recordIDsToDelete: [], atomicByZone: false)
    }

    fileprivate func handle(_ event: CKSyncEngine.Event) {
        switch event {
        case .stateUpdate(let update):
            if let encoded = try? JSONEncoder().encode(update.stateSerialization) {
                if isFetching {
                    // Defer persisting fetch position until CloudSyncService commits every imported record.
                    pendingFetchStateData = encoded
                } else {
                    committedStateData = encoded
                    persistState(encoded)
                }
            }

        case .fetchedRecordZoneChanges(let fetched):
            for modification in fetched.modifications {
                let record = modification.record
                guard record.recordID.zoneID != CloudSyncZones.audioZoneID else { continue }
                fetchedBuffer.append(makeIncomingRecord(from: record))
            }

        case .didFetchRecordZoneChanges(let done):
            if let error = done.error {
                let classified = CloudSyncTransportError.classify(error)
                if lastFetchError == nil
                    || classified.category == .encryptedDataReset
                    || (classified.category == .userDeletedZone && lastFetchError?.category != .encryptedDataReset) {
                    lastFetchError = classified
                }
            }

        case .fetchedDatabaseChanges(let fetched):
            for deletion in fetched.deletions {
                let isSyncZone = deletion.zoneID == CloudSyncZones.contentZoneID
                    || deletion.zoneID == CloudSyncZones.audioZoneID
                guard isSyncZone else { continue }
                zonesEnsured = false
                switch deletion.reason {
                case .encryptedDataReset:
                    lastFetchError = CloudSyncTransportError(
                        domain: "ck",
                        code: CKError.zoneNotFound.rawValue,
                        category: .encryptedDataReset
                    )
                case .purged:
                    if lastFetchError?.category != .encryptedDataReset {
                        lastFetchError = CloudSyncTransportError(
                            domain: "ck",
                            code: CKError.userDeletedZone.rawValue,
                            category: .userDeletedZone
                        )
                    }
                case .deleted:
                    break
                @unknown default:
                    break
                }
            }

        case .accountChange(let change):
            // U14: Custom account handler — never deletes local rows or files; forwards hashed identity only.
            let mapped: CloudSyncAccountEvent
            switch change.changeType {
            case .signIn(let currentUser):
                mapped = .signIn(accountHash: CloudSyncAccountIdentity.hash(recordName: currentUser.recordName))
            case .signOut(let previousUser):
                mapped = .signOut(previousAccountHash: CloudSyncAccountIdentity.hash(recordName: previousUser.recordName))
            case .switchAccounts(let previousUser, let currentUser):
                mapped = .switchAccounts(
                    previousAccountHash: CloudSyncAccountIdentity.hash(recordName: previousUser.recordName),
                    currentAccountHash: CloudSyncAccountIdentity.hash(recordName: currentUser.recordName)
                )
            @unknown default:
                return
            }
            accountEventHandler?(mapped)

        case .sentDatabaseChanges(let sentDB):
            if let failed = sentDB.failedZoneSaves.first {
                lastZoneSaveError = CloudSyncTransportError.classify(failed.error)
            }

        case .sentRecordZoneChanges(let sent):
            guard let targetID = activeSaveRecordID else { return }
            if let saved = sent.savedRecords.first(where: { $0.recordID == targetID }) {
                lastSaveOutcome = .saved(
                    serverRecordArchive: CloudSyncSchema.archiveServerRecord(saved),
                    stateSerialization: committedStateData
                )
            } else if let failed = sent.failedRecordSaves.first(where: { $0.record.recordID == targetID }) {
                if failed.error.code == .serverRecordChanged, let serverRecord = failed.error.serverRecord {
                    lastSaveOutcome = .conflict(
                        serverRecord: makeIncomingRecord(from: serverRecord),
                        stateSerialization: committedStateData
                    )
                } else {
                    lastSaveError = CloudSyncTransportError.classify(failed.error)
                }
            }

        case .willFetchChanges, .didFetchChanges,
             .willFetchRecordZoneChanges, .willSendChanges, .didSendChanges:
            break

        @unknown default:
            break
        }
    }

    private func makeIncomingRecord(from record: CKRecord) -> CloudSyncIncomingRecord {
        let zoneName = record.recordID.zoneID.zoneName
        if record.recordType == CloudSyncSchema.meetingRecordType {
            let decoded: SyncMeetingMetadata?
            switch CloudSyncSchema.decodeMeetingMetadata(from: record) {
            case .metadata(let meta): decoded = meta
            case .invalid: decoded = nil
            }
            let content: Data?
            if let asset = record["content"] as? CKAsset, let fileURL = asset.fileURL {
                content = CloudSyncSchema.readBoundedAssetData(from: fileURL)
            } else {
                content = nil
            }
            return CloudSyncIncomingRecord(
                recordName: record.recordID.recordName,
                recordType: record.recordType,
                zoneName: zoneName,
                metadata: decoded,
                compressedContent: content,
                serverRecordArchive: CloudSyncSchema.archiveServerRecord(record)
            )
        }
        if record.recordType == CloudSyncSchema.itemRecordType {
            let incomingItem: CloudSyncIncomingItem?
            switch CloudSyncSchema.decodeItemMetadata(from: record) {
            case .metadata(let meta):
                let inlinePayload = record.encryptedValues["payload"] as? Data
                let rawAsset = record["content"] as? CKAsset
                let hasContentAsset = rawAsset != nil
                let assetPayload: Data?
                if let fileURL = rawAsset?.fileURL {
                    assetPayload = CloudSyncSchema.readBoundedAssetData(from: fileURL)
                } else {
                    assetPayload = nil
                }
                incomingItem = CloudSyncIncomingItem(
                    metadata: meta,
                    inlinePayload: inlinePayload,
                    assetPayload: assetPayload,
                    hasContentAsset: hasContentAsset
                )
            case .invalid:
                incomingItem = nil
            }
            return CloudSyncIncomingRecord(
                recordName: record.recordID.recordName,
                recordType: record.recordType,
                zoneName: zoneName,
                item: incomingItem,
                serverRecordArchive: CloudSyncSchema.archiveServerRecord(record)
            )
        }
        return CloudSyncIncomingRecord(
            recordName: record.recordID.recordName,
            recordType: record.recordType,
            zoneName: zoneName
        )
    }
}

private final class CloudKitSyncDelegateBridge: NSObject, CKSyncEngineDelegate, Sendable {
    private let transport: CloudKitSyncTransport

    init(transport: CloudKitSyncTransport) {
        self.transport = transport
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        await transport.handle(event)
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        await transport.nextBatch(context)
    }

    func nextFetchChangesOptions(
        _ context: CKSyncEngine.FetchChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.FetchChangesOptions {
        await transport.nextFetchOptions(context)
    }
}
