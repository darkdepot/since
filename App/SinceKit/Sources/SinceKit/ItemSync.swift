import Foundation

/// Namespace for item sync rules and the global rollout kill-switch (U15).
public enum ItemSync {
    /// Global compile-time kill-switch keeping `Item` sync disabled until T11 verifies
    /// real two-Mac iCloud sync on synthetic data (U15).
    /// Intentionally a constant with no user-facing setting or runtime override.
    public static let enabled = false
}

/// Pure typed scalar value stored inside a synced item field (U1, U5, U11).
/// Independent of SQLite/GRDB and CloudKit so merge rules stay deterministic and self-contained.
public enum ItemSyncValue: Equatable, Hashable, Sendable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case blob(Data)

    private enum TaggedKey: String, CodingKey {
        case blob = "$blob"
        case double = "$double"
    }

    /// Whether the value counts as filled during pre-K2 first-sync resolution (U11, R5).
    public var isFilled: Bool {
        switch self {
        case .null: return false
        case .string(let value): return !value.isEmpty
        case .blob(let data): return !data.isEmpty
        case .bool, .int, .double: return true
        }
    }

    public init(from decoder: Decoder) throws {
        if let container = try? decoder.container(keyedBy: TaggedKey.self),
           container.allKeys.count == 1 {
            if container.contains(.blob) {
                let encoded = try container.decode(String.self, forKey: .blob)
                guard let data = Data(base64Encoded: encoded) else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .blob,
                        in: container,
                        debugDescription: "Invalid base64 blob"
                    )
                }
                self = .blob(data)
                return
            }
            if container.contains(.double) {
                self = .double(try container.decode(Double.self, forKey: .double))
                return
            }
        }
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else {
            throw DecodingError.typeMismatch(
                ItemSyncValue.self,
                .init(codingPath: decoder.codingPath, debugDescription: "Unsupported ItemSyncValue JSON")
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .null:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        case .bool(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .int(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .double(let value):
            // Explicit tag keeps integral doubles (e.g. 1.0) distinct from Int64 across JSON round-trips.
            var container = encoder.container(keyedBy: TaggedKey.self)
            try container.encode(value, forKey: .double)
        case .string(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .blob(let data):
            var container = encoder.container(keyedBy: TaggedKey.self)
            try container.encode(data.base64EncodedString(), forKey: .blob)
        }
    }

    /// Deterministic byte representation used for U11's "larger by bytes" tie-breaker
    /// and strict total ordering across all value types.
    public var canonicalBytes: [UInt8] {
        switch self {
        case .null:
            return [0x00]
        case .bool(let value):
            return [0x01, value ? 1 : 0]
        case .int(let value):
            let sortable = UInt64(bitPattern: value) ^ (UInt64(1) << 63)
            return [0x02] + bigEndianBytes(sortable)
        case .double(let value):
            let normalized = value == 0 ? 0.0 : (value.isNaN ? Double.nan : value)
            let bits = normalized.bitPattern
            let sortable = (bits & (UInt64(1) << 63)) != 0 ? ~bits : (bits ^ (UInt64(1) << 63))
            return [0x03] + bigEndianBytes(sortable)
        case .string(let value):
            return [0x04] + Array(value.utf8)
        case .blob(let data):
            return [0x05] + Array(data)
        }
    }

    private func bigEndianBytes(_ value: UInt64) -> [UInt8] {
        (0..<8).map { UInt8((value >> ((7 - $0) * 8)) & 0xFF) }
    }
}

/// Server revision + writer pair identifying a synced record version and recognizing
/// a Mac's own upload after a lost response (U6).
public struct ItemSyncVersion: Codable, Equatable, Hashable, Sendable {
    public var revision: Int64
    public var writer: String

    public init(revision: Int64, writer: String) {
        self.revision = revision
        self.writer = writer
    }
}

/// Source priority for values that existed before K2 sync (U11).
public enum ItemFieldSource: Int, Codable, Equatable, Hashable, Comparable, Sendable {
    case automaticOrFactory = 0
    case owner = 1

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Provenance and timestamp metadata attached to a scalar field (U5, U11).
/// Timestamps are `Int64` microseconds since Unix epoch supplied by an external clock.
public enum ItemFieldStamp: Codable, Equatable, Hashable, Sendable {
    /// Field created before K2 sync; conflicts resolve by U11 priority
    /// (filled > owner-chosen > has updatedAt > later updatedAt > larger bytes).
    case preSync(source: ItemFieldSource, updatedAt: Int64?, writer: String = "")
    /// Field explicitly edited under K2 sync; conflicts resolve by U5 LWW
    /// (later updatedAt > larger writer > larger bytes).
    case edited(updatedAt: Int64, writer: String)
}

/// Scalar field with its value and merge stamp.
public struct ItemField: Codable, Equatable, Hashable, Sendable {
    public var value: ItemSyncValue
    public var stamp: ItemFieldStamp

    public init(value: ItemSyncValue, stamp: ItemFieldStamp) {
        self.value = value
        self.stamp = stamp
    }
}

/// Merge strategy for an owned child table inside a parent item (U2, U5).
public enum ItemChildStrategy: Codable, Equatable, Hashable, Sendable {
    /// Standard child rows keyed by `id`; concurrent edits beat deletions (U5, U8).
    case byID
    /// Keyed by `id` and deduplicated by a secondary field such as `urlKey` (U5).
    case byIDAndSecondaryKey(String)
    /// Append-only rows such as `promiseEvents` with random IDs; union-merged and never deleted (U5).
    case appendOnly
}

/// Single child row owned by an item (e.g., email, tag, link, comment, voice label, promise event).
public struct ItemChildRow: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var fields: [String: ItemField]
    public var texts: [String: String]

    public init(id: String, fields: [String: ItemField] = [:], texts: [String: String] = [:]) {
        self.id = id
        self.fields = fields
        self.texts = texts
    }
}

/// Owned collection of child rows keyed by row ID.
public struct ItemChildCollection: Codable, Equatable, Hashable, Sendable {
    public var strategy: ItemChildStrategy
    public var rows: [String: ItemChildRow]

    public init(strategy: ItemChildStrategy, rows: [String: ItemChildRow] = [:]) {
        self.strategy = strategy
        self.rows = rows
    }
}

/// Explicit deletion marker created only by owner or agent deletion (U8).
/// Tombstones are never pruned and carry no deleted user content.
public struct ItemTombstone: Codable, Equatable, Hashable, Sendable {
    public var deletedAt: Int64
    public var writer: String

    public init(deletedAt: Int64, writer: String) {
        self.deletedAt = deletedAt
        self.writer = writer
    }
}

/// Dynamic CodingKey for preserving unknown JSON sections losslessly across older app versions (U1).
private struct ItemSyncDynamicKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// Lossless JSON value tree for preserving unknown top-level and content sections across edits (U1).
public enum ItemSyncJSONValue: Codable, Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([ItemSyncJSONValue])
    case object([String: ItemSyncJSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([ItemSyncJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: ItemSyncJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.typeMismatch(
                ItemSyncJSONValue.self,
                .init(codingPath: decoder.codingPath, debugDescription: "Unsupported JSON value")
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

/// Content body of an item: scalar fields, long text bodies, owned child collections,
/// and any unknown future sections preserved verbatim across edits (U1).
public struct ItemContent: Codable, Equatable, Hashable, Sendable {
    public var fields: [String: ItemField]
    public var texts: [String: String]
    public var children: [String: ItemChildCollection]
    public var unknownSections: [String: ItemSyncJSONValue]

    public init(
        fields: [String: ItemField] = [:],
        texts: [String: String] = [:],
        children: [String: ItemChildCollection] = [:],
        unknownSections: [String: ItemSyncJSONValue] = [:]
    ) {
        self.fields = fields
        self.texts = texts
        self.children = children
        self.unknownSections = unknownSections
    }

    public static let empty = ItemContent()

    private static let knownKeys: Set<String> = ["fields", "texts", "children"]

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: ItemSyncDynamicKey.self)
        fields = try container.decodeIfPresent([String: ItemField].self, forKey: ItemSyncDynamicKey(stringValue: "fields")!) ?? [:]
        texts = try container.decodeIfPresent([String: String].self, forKey: ItemSyncDynamicKey(stringValue: "texts")!) ?? [:]
        children = try container.decodeIfPresent([String: ItemChildCollection].self, forKey: ItemSyncDynamicKey(stringValue: "children")!) ?? [:]
        var extras: [String: ItemSyncJSONValue] = [:]
        for key in container.allKeys where !Self.knownKeys.contains(key.stringValue) {
            extras[key.stringValue] = try container.decode(ItemSyncJSONValue.self, forKey: key)
        }
        unknownSections = extras
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: ItemSyncDynamicKey.self)
        try container.encode(fields, forKey: ItemSyncDynamicKey(stringValue: "fields")!)
        try container.encode(texts, forKey: ItemSyncDynamicKey(stringValue: "texts")!)
        try container.encode(children, forKey: ItemSyncDynamicKey(stringValue: "children")!)
        for (key, value) in unknownSections where !Self.knownKeys.contains(key) {
            if let codingKey = ItemSyncDynamicKey(stringValue: key) {
                try container.encode(value, forKey: codingKey)
            }
        }
    }
}

/// Complete syncable item snapshot (U1, U2, U5, U6, U8).
public struct ItemRecord: Codable, Equatable, Hashable, Sendable {
    public var kind: String
    public var id: String
    public var version: ItemSyncVersion?
    /// Highest server revision from each writer already incorporated into this snapshot.
    /// Allows recognizing a lost-response upload even after another Mac advances the server.
    public var incorporatedVersions: [String: Int64]
    public var content: ItemContent
    public var tombstone: ItemTombstone?
    /// Unknown top-level JSON sections preserved verbatim across older versions (U1).
    public var unknownSections: [String: ItemSyncJSONValue]

    public init(
        kind: String,
        id: String,
        version: ItemSyncVersion? = nil,
        incorporatedVersions: [String: Int64] = [:],
        content: ItemContent = .empty,
        tombstone: ItemTombstone? = nil,
        unknownSections: [String: ItemSyncJSONValue] = [:]
    ) {
        self.kind = kind
        self.id = id
        self.version = version
        self.incorporatedVersions = incorporatedVersions
        self.content = tombstone == nil ? content : .empty
        self.tombstone = tombstone
        self.unknownSections = unknownSections
    }

    private static let knownKeys: Set<String> = [
        "kind", "id", "version", "incorporatedVersions", "content", "tombstone"
    ]

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: ItemSyncDynamicKey.self)
        kind = try container.decode(String.self, forKey: ItemSyncDynamicKey(stringValue: "kind")!)
        id = try container.decode(String.self, forKey: ItemSyncDynamicKey(stringValue: "id")!)
        version = try container.decodeIfPresent(ItemSyncVersion.self, forKey: ItemSyncDynamicKey(stringValue: "version")!)
        incorporatedVersions = try container.decodeIfPresent([String: Int64].self, forKey: ItemSyncDynamicKey(stringValue: "incorporatedVersions")!) ?? [:]
        tombstone = try container.decodeIfPresent(ItemTombstone.self, forKey: ItemSyncDynamicKey(stringValue: "tombstone")!)
        let decodedContent = try container.decodeIfPresent(ItemContent.self, forKey: ItemSyncDynamicKey(stringValue: "content")!) ?? .empty
        content = tombstone == nil ? decodedContent : .empty
        var extras: [String: ItemSyncJSONValue] = [:]
        for key in container.allKeys where !Self.knownKeys.contains(key.stringValue) {
            extras[key.stringValue] = try container.decode(ItemSyncJSONValue.self, forKey: key)
        }
        unknownSections = extras
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: ItemSyncDynamicKey.self)
        try container.encode(kind, forKey: ItemSyncDynamicKey(stringValue: "kind")!)
        try container.encode(id, forKey: ItemSyncDynamicKey(stringValue: "id")!)
        try container.encodeIfPresent(version, forKey: ItemSyncDynamicKey(stringValue: "version")!)
        try container.encode(incorporatedVersions, forKey: ItemSyncDynamicKey(stringValue: "incorporatedVersions")!)
        try container.encode(content, forKey: ItemSyncDynamicKey(stringValue: "content")!)
        try container.encodeIfPresent(tombstone, forKey: ItemSyncDynamicKey(stringValue: "tombstone")!)
        for (key, value) in unknownSections where !Self.knownKeys.contains(key) {
            if let codingKey = ItemSyncDynamicKey(stringValue: key) {
                try container.encode(value, forKey: codingKey)
            }
        }
    }

    public var isDeleted: Bool { tombstone != nil }

    /// Returns `true` if `self` is the exact version `candidate` or has already incorporated it.
    public func recognizes(_ candidate: ItemSyncVersion) -> Bool {
        if version == candidate { return true }
        if let known = incorporatedVersions[candidate.writer], known >= candidate.revision {
            return true
        }
        return false
    }

    public mutating func setField(_ key: String, value: ItemSyncValue, at timestamp: Int64, writer: String) {
        tombstone = nil
        content.fields[key] = ItemField(value: value, stamp: .edited(updatedAt: timestamp, writer: writer))
    }

    public mutating func setPreSyncField(
        _ key: String,
        value: ItemSyncValue,
        source: ItemFieldSource,
        updatedAt: Int64?,
        writer: String = ""
    ) {
        tombstone = nil
        content.fields[key] = ItemField(
            value: value,
            stamp: .preSync(source: source, updatedAt: updatedAt, writer: writer)
        )
    }

    public mutating func setText(_ key: String, _ body: String) {
        tombstone = nil
        content.texts[key] = body
    }

    public mutating func upsertChild(_ collection: String, strategy: ItemChildStrategy = .byID, row: ItemChildRow) {
        tombstone = nil
        var group = content.children[collection] ?? ItemChildCollection(strategy: strategy)
        group.rows[row.id] = row
        content.children[collection] = group
    }

    public mutating func removeChild(_ collection: String, id: String) {
        guard var group = content.children[collection] else { return }
        group.rows.removeValue(forKey: id)
        if group.rows.isEmpty {
            content.children.removeValue(forKey: collection)
        } else {
            content.children[collection] = group
        }
    }

    public mutating func markDeleted(at timestamp: Int64, writer: String) {
        content = .empty
        unknownSections = [:]
        tombstone = ItemTombstone(deletedAt: timestamp, writer: writer)
    }
}

/// Metadata for an unconfirmed in-flight upload whose response may have been lost (U4, U6).
/// Always retains the uploaded snapshot so subsequent local edits (such as clearing a field/text)
/// stay distinguishable even if another Mac advances the server before recovery.
public struct ItemPendingUpload: Codable, Equatable, Hashable, Sendable {
    public var version: ItemSyncVersion
    public var snapshot: ItemRecord

    public init(version: ItemSyncVersion, snapshot: ItemRecord) {
        self.version = version
        self.snapshot = snapshot
    }
}

/// Per-item local sync baseline stored by a Mac (U4).
public struct ItemSyncBaseline: Codable, Equatable, Hashable, Sendable {
    /// Last accepted server snapshot, or `nil` while tracking an unconfirmed rev-1 upload.
    public var accepted: ItemRecord?
    /// Preserves last live accepted item content and surviving child-row ancestors across
    /// remote tombstones or child deletions so concurrent resurrections keep their true ancestor.
    public var lastLiveContent: ItemContent?
    public var pendingUpload: ItemPendingUpload?

    public init(
        accepted: ItemRecord?,
        lastLiveContent: ItemContent? = nil,
        pendingUpload: ItemPendingUpload? = nil
    ) {
        self.accepted = accepted
        self.lastLiveContent = lastLiveContent ?? (accepted.flatMap { $0.isDeleted ? nil : $0.content })
        self.pendingUpload = pendingUpload
    }
}

/// Result of a pure 3-way merge between a Mac's baseline/local state and a server snapshot.
public struct ItemMergeOutcome: Equatable, Hashable, Sendable {
    public var merged: ItemRecord
    public var baseline: ItemSyncBaseline?
    public var needsUpload: Bool
    public var recognizedPendingUpload: Bool

    public init(
        merged: ItemRecord,
        baseline: ItemSyncBaseline?,
        needsUpload: Bool,
        recognizedPendingUpload: Bool
    ) {
        self.merged = merged
        self.baseline = baseline
        self.needsUpload = needsUpload
        self.recognizedPendingUpload = recognizedPendingUpload
    }
}

/// Pure, deterministic 3-way merge rules for synced items (U5, U6, U8, U11, U14).
/// Has no CloudKit, database, or clock dependencies: identical inputs always yield identical outputs.
public enum ItemSyncMerge {
    /// Merges a Mac's local item state with a server snapshot using its stored baseline.
    public static func merge(
        baseline: ItemSyncBaseline?,
        local: ItemRecord?,
        server: ItemRecord?
    ) -> ItemMergeOutcome {
        switch (local, server) {
        case (.none, .none):
            preconditionFailure("ItemSyncMerge.merge requires at least one of local or server")

        case (.none, .some(let serverRecord)):
            // Absence without an explicit tombstone is never treated as deletion (U8).
            let normalized = normalizedRecord(serverRecord)
            return ItemMergeOutcome(
                merged: normalized,
                baseline: ItemSyncBaseline(accepted: normalized),
                needsUpload: false,
                recognizedPendingUpload: false
            )

        case (.some(let localRecord), .none):
            let effectiveLocal = preservingAcceptedAppendOnly(normalizedRecord(localRecord), accepted: baseline?.accepted)
            let hasDiff = baseline?.accepted.map { recordDiffers(effectiveLocal, normalizedRecord($0)) } ?? !effectiveLocal.isDeleted
            return ItemMergeOutcome(
                merged: effectiveLocal,
                baseline: baseline,
                needsUpload: baseline?.pendingUpload != nil || hasDiff,
                recognizedPendingUpload: false
            )

        case (.some(let localRecord), .some(let serverRecord)):
            return mergeBothPresent(
                baseline: baseline,
                local: normalizedRecord(localRecord),
                server: normalizedRecord(serverRecord)
            )
        }
    }

    /// Builds the next outgoing record for upload when `local` differs from `baseline`.
    /// While an upload attempt is unconfirmed, returns that exact stored attempt unchanged
    /// so one `(revision, writer)` pair never represents two different contents (U6, AC2).
    /// Returns `nil` when there is nothing to upload.
    public static func prepareUpload(
        baseline: ItemSyncBaseline?,
        local: ItemRecord,
        writer: String
    ) -> (outgoing: ItemRecord, pending: ItemPendingUpload)? {
        if let pending = baseline?.pendingUpload {
            return (pending.snapshot, pending)
        }
        let effectiveLocal = preservingAcceptedAppendOnly(normalizedRecord(local), accepted: baseline?.accepted)
        if let acceptedRecord = baseline?.accepted {
            guard recordDiffers(effectiveLocal, normalizedRecord(acceptedRecord)) else { return nil }
        } else if effectiveLocal.isDeleted {
            return nil
        }

        let previousRev = max(baseline?.accepted?.version?.revision ?? 0, effectiveLocal.version?.revision ?? 0)
        let nextVersion = ItemSyncVersion(revision: previousRev + 1, writer: writer)
        let outgoing = ItemRecord(
            kind: effectiveLocal.kind,
            id: effectiveLocal.id,
            version: nextVersion,
            incorporatedVersions: mergeIncorporatedVersions([baseline?.accepted, effectiveLocal], including: nextVersion),
            content: effectiveLocal.isDeleted ? .empty : effectiveLocal.content,
            tombstone: effectiveLocal.tombstone,
            unknownSections: effectiveLocal.unknownSections
        )
        return (outgoing, ItemPendingUpload(version: nextVersion, snapshot: outgoing))
    }

    /// Marks `uploaded` as accepted by the server and clears any pending upload.
    /// Callers must keep their current `local` record intact, as it may already contain newer
    /// edits made while `uploaded` was unconfirmed.
    public static func confirmUpload(baseline: ItemSyncBaseline?, uploaded: ItemRecord) -> ItemSyncBaseline {
        let normalized = normalizedRecord(uploaded)
        let liveContent = normalized.isDeleted ? baseline?.lastLiveContent : normalized.content
        return ItemSyncBaseline(accepted: normalized, lastLiveContent: liveContent, pendingUpload: nil)
    }

    // MARK: - Core 3-Way Record Merge

    private static func mergeBothPresent(
        baseline: ItemSyncBaseline?,
        local: ItemRecord,
        server: ItemRecord
    ) -> ItemMergeOutcome {
        // Step 0: Ignore strictly stale or exact-duplicate server deliveries without dropping
        // pendingUpload (U6, U14), while preserving accepted appendOnly rows.
        if let baseline,
           let acceptedRecord = baseline.accepted,
           let acceptedVersion = acceptedRecord.version,
           let serverVersion = server.version {
            let normalizedAccepted = normalizedRecord(acceptedRecord)
            let isStaleOrDuplicate = serverVersion.revision < acceptedVersion.revision
                || (serverVersion == acceptedVersion && !recordDiffers(server, normalizedAccepted))
            if isStaleOrDuplicate {
                let effectiveLocal = preservingAcceptedAppendOnly(local, accepted: normalizedAccepted)
                return ItemMergeOutcome(
                    merged: effectiveLocal,
                    baseline: baseline,
                    needsUpload: baseline.pendingUpload != nil || recordDiffers(effectiveLocal, normalizedAccepted),
                    recognizedPendingUpload: false
                )
            }
        }

        // Step 1: Recognize own upload after a lost response via (revision, writer) or incorporated versions (U6).
        let recognizedPending: Bool
        let effectiveAccepted: ItemRecord?
        let effectiveLiveContent: ItemContent?

        if let pending = baseline?.pendingUpload, server.recognizes(pending.version) {
            recognizedPending = true
            let sent = server.version == pending.version ? server : normalizedRecord(pending.snapshot)
            effectiveAccepted = sent
            effectiveLiveContent = sent.isDeleted ? baseline?.lastLiveContent : sent.content
        } else {
            recognizedPending = false
            effectiveAccepted = baseline?.accepted.map(normalizedRecord)
            effectiveLiveContent = baseline?.lastLiveContent
        }

        let combinedIncorporated = mergeIncorporatedVersions([effectiveAccepted, local, server], including: nil)
        let mergedUnknownSections = mergeUnknownSections(
            accepted: effectiveAccepted?.unknownSections,
            local: local.unknownSections,
            server: server.unknownSections
        )

        // Step 2: Deletion vs live-record rules (R4, AE2, U8).
        switch (local.tombstone, server.tombstone) {
        case (.some(let localTombstone), .some(let serverTombstone)):
            let winningTombstone = pickTombstone(localTombstone, serverTombstone)
            let needsUpload = winningTombstone != serverTombstone || mergedUnknownSections != server.unknownSections
            let merged = needsUpload
                ? ItemRecord(kind: server.kind, id: server.id, version: server.version, incorporatedVersions: combinedIncorporated, tombstone: winningTombstone, unknownSections: mergedUnknownSections)
                : server
            return ItemMergeOutcome(
                merged: merged,
                baseline: ItemSyncBaseline(accepted: server, lastLiveContent: effectiveLiveContent, pendingUpload: nil),
                needsUpload: needsUpload,
                recognizedPendingUpload: recognizedPending
            )

        case (.some(let localTombstone), .none):
            if let accepted = effectiveAccepted, !accepted.isDeleted,
               server.version == accepted.version && server.content == accepted.content {
                let merged = ItemRecord(kind: local.kind, id: local.id, version: server.version, incorporatedVersions: combinedIncorporated, tombstone: localTombstone, unknownSections: local.unknownSections)
                return ItemMergeOutcome(
                    merged: merged,
                    baseline: ItemSyncBaseline(accepted: server, lastLiveContent: server.content, pendingUpload: nil),
                    needsUpload: true,
                    recognizedPendingUpload: recognizedPending
                )
            }
            return ItemMergeOutcome(
                merged: server,
                baseline: ItemSyncBaseline(accepted: server, lastLiveContent: server.content, pendingUpload: nil),
                needsUpload: false,
                recognizedPendingUpload: recognizedPending
            )

        case (.none, .some):
            if let accepted = effectiveAccepted, !accepted.isDeleted && local.content == accepted.content {
                return ItemMergeOutcome(
                    merged: server,
                    baseline: ItemSyncBaseline(accepted: server, lastLiveContent: effectiveLiveContent, pendingUpload: nil),
                    needsUpload: false,
                    recognizedPendingUpload: recognizedPending
                )
            }
            let survivingLocal = preservingAcceptedAppendOnly(local, accepted: effectiveAccepted)
            let merged = ItemRecord(
                kind: survivingLocal.kind,
                id: survivingLocal.id,
                version: server.version,
                incorporatedVersions: combinedIncorporated,
                content: survivingLocal.content,
                unknownSections: survivingLocal.unknownSections
            )
            return ItemMergeOutcome(
                merged: merged,
                baseline: ItemSyncBaseline(accepted: server, lastLiveContent: effectiveLiveContent, pendingUpload: nil),
                needsUpload: true,
                recognizedPendingUpload: recognizedPending
            )

        case (.none, .none):
            let acceptedContent = effectiveAccepted.flatMap { $0.isDeleted ? effectiveLiveContent : $0.content }
            let childAncestors = effectiveLiveContent?.children ?? effectiveAccepted?.content.children ?? [:]
            let mergedContent = mergeContent(accepted: acceptedContent, childAncestors: childAncestors, local: local.content, server: server.content)
            let nextLiveContent = retainedLiveContent(server: server.content, merged: mergedContent, priorLive: effectiveLiveContent ?? acceptedContent)
            let needsUpload = mergedContent != server.content || mergedUnknownSections != server.unknownSections
            let merged = needsUpload
                ? ItemRecord(kind: server.kind, id: server.id, version: server.version, incorporatedVersions: combinedIncorporated, content: mergedContent, unknownSections: mergedUnknownSections)
                : server
            return ItemMergeOutcome(
                merged: merged,
                baseline: ItemSyncBaseline(accepted: server, lastLiveContent: nextLiveContent, pendingUpload: nil),
                needsUpload: needsUpload,
                recognizedPendingUpload: recognizedPending
            )
        }
    }

    // MARK: - Content Merge (Fields, Long Texts, Child Collections)

    static func mergeContent(
        accepted: ItemContent?,
        childAncestors: [String: ItemChildCollection] = [:],
        local: ItemContent,
        server: ItemContent
    ) -> ItemContent {
        ItemContent(
            fields: mergeDictionary(accepted: accepted?.fields, local: local.fields, server: server.fields) { _, a, l, s in
                mergeField(accepted: a, local: l, server: s)
            },
            texts: mergeDictionary(accepted: accepted?.texts, local: local.texts, server: server.texts) { _, a, l, s in
                mergeLongText(accepted: a, local: l, server: s)
            },
            children: mergeDictionary(accepted: accepted?.children, local: local.children, server: server.children) { key, a, l, s in
                mergeChildren(accepted: a, fallbackAncestors: childAncestors[key]?.rows, local: l, server: s)
            },
            unknownSections: mergeUnknownSections(
                accepted: accepted?.unknownSections,
                local: local.unknownSections,
                server: server.unknownSections
            )
        )
    }

    private static func mergeUnknownSections(
        accepted: [String: ItemSyncJSONValue]?,
        local: [String: ItemSyncJSONValue],
        server: [String: ItemSyncJSONValue]
    ) -> [String: ItemSyncJSONValue] {
        mergeDictionary(accepted: accepted, local: local, server: server) { _, a, l, s in
            if l == s { return s }
            if let a {
                if l == a { return s }
                if s == a { return l }
            }
            return s ?? l
        }
    }

    private static func mergeDictionary<Value>(
        accepted: [String: Value]?,
        local: [String: Value],
        server: [String: Value],
        mergeValue: (String, Value?, Value?, Value?) -> Value?
    ) -> [String: Value] {
        var keys = Set(local.keys)
        keys.formUnion(server.keys)
        if let accepted { keys.formUnion(accepted.keys) }
        var result: [String: Value] = [:]
        for key in keys {
            if let merged = mergeValue(key, accepted?[key], local[key], server[key]) {
                result[key] = merged
            }
        }
        return result
    }

    /// Pure 3-way merge of one scalar field (U5, U11).
    public static func mergeField(
        accepted: ItemField?,
        local: ItemField?,
        server: ItemField?
    ) -> ItemField? {
        if local == server { return server }
        if let accepted {
            let localChanged = local != accepted
            let serverChanged = server != accepted
            if !localChanged && !serverChanged { return accepted }
            if localChanged && !serverChanged { return local }
            if !localChanged && serverChanged { return server }
        }
        switch (local, server) {
        case (.none, .none): return nil
        case (.some(let l), .none): return l
        case (.none, .some(let s)): return s
        case (.some(let l), .some(let s)):
            return fieldPrecedes(l, s) ? s : l
        }
    }

    /// Strict total order over fields ensuring commutativity, associativity, and idempotence:
    /// - K2 `.edited` stamps (Tier 1) resolve by U5: later `updatedAt`, larger `writer`, larger canonical bytes.
    /// - Pre-K2 `.preSync` stamps (Tier 0) resolve by U11: filled > owner-chosen > has `updatedAt` > later `updatedAt` > larger bytes > larger `writer`.
    /// - Any K2 edit (Tier 1) beats an untouched pre-K2 value (Tier 0).
    private static func fieldPrecedes(_ lhs: ItemField, _ rhs: ItemField) -> Bool {
        switch (lhs.stamp, rhs.stamp) {
        case (.preSync, .edited):
            return true
        case (.edited, .preSync):
            return false

        case (.edited(let lTime, let lWriter), .edited(let rTime, let rWriter)):
            if lTime != rTime { return lTime < rTime }
            if lWriter != rWriter { return utf8Precedes(lWriter, rWriter) }
            return bytesPrecedes(lhs.value.canonicalBytes, rhs.value.canonicalBytes)

        case (.preSync(let lSource, let lTime, let lWriter), .preSync(let rSource, let rTime, let rWriter)):
            if lhs.value.isFilled != rhs.value.isFilled { return !lhs.value.isFilled && rhs.value.isFilled }
            if lSource != rSource { return lSource < rSource }
            switch (lTime, rTime) {
            case (.none, .some): return true
            case (.some, .none): return false
            case (.some(let lt), .some(let rt)) where lt != rt: return lt < rt
            default: break
            }
            let lBytes = lhs.value.canonicalBytes
            let rBytes = rhs.value.canonicalBytes
            if lBytes != rBytes { return bytesPrecedes(lBytes, rBytes) }
            return utf8Precedes(lWriter, rWriter)
        }
    }

    // MARK: - Long Text Merge (U6, R3, AE1)

    /// Pure 3-way merge of a long text field (`noteBodies.body`, `documents.body`) (U6).
    /// When both sides edit independently:
    /// - if one contains the other (or one is empty), the larger non-empty text wins;
    /// - leading/trailing blank-line-delimited blocks of `local` that already appear verbatim
    ///   as standalone blocks in `server` are not duplicated across cascaded multi-Mac merges (AC3);
    /// - otherwise both full versions remain: `server + "\n\n" + local`.
    public static func mergeLongText(
        accepted: String?,
        local: String?,
        server: String?
    ) -> String? {
        if local == server { return server }
        if let accepted {
            let localChanged = local != accepted
            let serverChanged = server != accepted
            if !localChanged && !serverChanged { return accepted }
            if localChanged && !serverChanged { return local }
            if !localChanged && serverChanged { return server }
        }
        switch (local, server) {
        case (.none, .none): return nil
        case (.some(let l), .none): return l
        case (.none, .some(let s)): return s
        case (.some(let l), .some(let s)):
            if l == s { return s }
            if s.isEmpty { return l }
            if l.isEmpty { return s }
            if s.contains(l) { return s }
            if l.contains(s) { return l }
            let serverBlocks = Set(s.components(separatedBy: "\n\n").filter { !$0.isEmpty })
            let localBlocks = l.components(separatedBy: "\n\n")
            var start = 0
            var end = localBlocks.count
            while start < end && !localBlocks[start].isEmpty && serverBlocks.contains(localBlocks[start]) {
                start += 1
            }
            while end > start && !localBlocks[end - 1].isEmpty && serverBlocks.contains(localBlocks[end - 1]) {
                end -= 1
            }
            if start == end { return s }
            let remainder = localBlocks[start..<end].joined(separator: "\n\n")
            return s + "\n\n" + remainder
        }
    }

    // MARK: - Child Collections Merge (U2, U5, U8)

    /// Pure 3-way merge of an owned child collection (U2, U5, U8).
    public static func mergeChildren(
        accepted: ItemChildCollection?,
        local: ItemChildCollection?,
        server: ItemChildCollection?
    ) -> ItemChildCollection? {
        mergeChildren(accepted: accepted, fallbackAncestors: nil, local: local, server: server)
    }

    private static func mergeChildren(
        accepted: ItemChildCollection?,
        fallbackAncestors: [String: ItemChildRow]?,
        local: ItemChildCollection?,
        server: ItemChildCollection?
    ) -> ItemChildCollection? {
        let strategy = resolvedStrategy(accepted: accepted?.strategy, local: local?.strategy, server: server?.strategy)
        var mergedRows = mergeRows(
            accepted: accepted?.rows ?? [:],
            fallbackAncestors: fallbackAncestors,
            local: local?.rows ?? [:],
            server: server?.rows ?? [:],
            appendOnly: strategy == .appendOnly
        )
        if case .byIDAndSecondaryKey(let secondaryField) = strategy {
            mergedRows = deduplicateBySecondaryKey(mergedRows, field: secondaryField)
        }
        guard !mergedRows.isEmpty else { return nil }
        return ItemChildCollection(strategy: strategy, rows: mergedRows)
    }

    private static func mergeRows(
        accepted: [String: ItemChildRow],
        fallbackAncestors: [String: ItemChildRow]?,
        local: [String: ItemChildRow],
        server: [String: ItemChildRow],
        appendOnly: Bool
    ) -> [String: ItemChildRow] {
        var allIDs = Set(local.keys)
        allIDs.formUnion(server.keys)
        allIDs.formUnion(accepted.keys)
        var result: [String: ItemChildRow] = [:]
        for id in allIDs {
            if let row = mergeChildRow(
                id: id,
                accepted: accepted[id],
                fallbackAncestor: fallbackAncestors?[id],
                local: local[id],
                server: server[id],
                appendOnly: appendOnly
            ) {
                result[id] = row
            }
        }
        return result
    }

    private static func mergeChildRow(
        id: String,
        accepted: ItemChildRow?,
        fallbackAncestor: ItemChildRow?,
        local: ItemChildRow?,
        server: ItemChildRow?,
        appendOnly: Bool
    ) -> ItemChildRow? {
        switch (local, server) {
        case (.none, .none):
            return appendOnly ? accepted : nil

        case (.some(let l), .none):
            if appendOnly { return l }
            guard let accepted else { return l }
            return l == accepted ? nil : l

        case (.none, .some(let s)):
            if appendOnly { return s }
            guard let accepted else { return s }
            return s == accepted ? nil : s

        case (.some(let l), .some(let s)):
            let ancestor = accepted ?? fallbackAncestor
            let fields = mergeDictionary(accepted: ancestor?.fields, local: l.fields, server: s.fields) { _, a, lv, sv in
                mergeField(accepted: a, local: lv, server: sv)
            }
            let texts = mergeDictionary(accepted: ancestor?.texts, local: l.texts, server: s.texts) { _, a, lv, sv in
                mergeLongText(accepted: a, local: lv, server: sv)
            }
            return ItemChildRow(id: id, fields: fields, texts: texts)
        }
    }

    /// Deduplicates surviving rows that share the same non-empty secondary key (such as `urlKey`),
    /// converging deterministically to the lexicographically smallest row ID while merging fields (U5, U11).
    private static func deduplicateBySecondaryKey(
        _ rows: [String: ItemChildRow],
        field: String
    ) -> [String: ItemChildRow] {
        var result: [String: ItemChildRow] = [:]
        var groups: [String: [ItemChildRow]] = [:]

        for id in rows.keys.sorted(by: utf8Precedes) {
            guard let row = rows[id] else { continue }
            if let keyField = row.fields[field],
               case .string(let key) = keyField.value,
               !key.isEmpty {
                groups[key, default: []].append(row)
            } else {
                result[id] = row
            }
        }

        for key in groups.keys.sorted(by: utf8Precedes) {
            guard let grouped = groups[key], var winner = grouped.first else { continue }
            for next in grouped.dropFirst() {
                let fields = mergeDictionary(accepted: nil, local: winner.fields, server: next.fields) { _, a, lv, sv in
                    mergeField(accepted: a, local: lv, server: sv)
                }
                let texts = mergeDictionary(accepted: nil, local: winner.texts, server: next.texts) { _, a, lv, sv in
                    mergeLongText(accepted: a, local: lv, server: sv)
                }
                winner = ItemChildRow(id: winner.id, fields: fields, texts: texts)
            }
            result[winner.id] = winner
        }
        return result
    }

    // MARK: - Helpers

    private static func recordDiffers(_ lhs: ItemRecord, _ rhs: ItemRecord) -> Bool {
        lhs.tombstone != rhs.tombstone
            || lhs.unknownSections != rhs.unknownSections
            || (!lhs.isDeleted && lhs.content != rhs.content)
    }

    /// Retains `server` content plus any prior ancestor child rows that are currently absent on
    /// `server` while still alive in `merged` (e.g. concurrent child resurrection across 3 Macs).
    private static func retainedLiveContent(
        server: ItemContent,
        merged: ItemContent,
        priorLive: ItemContent?
    ) -> ItemContent {
        guard let priorChildren = priorLive?.children, !priorChildren.isEmpty else {
            return server
        }
        var live = server
        for (name, mergedCol) in merged.children {
            guard let priorCol = priorChildren[name] else { continue }
            let serverRows = server.children[name]?.rows ?? [:]
            for rowID in mergedCol.rows.keys where serverRows[rowID] == nil {
                if let ancestorRow = priorCol.rows[rowID] {
                    var target = live.children[name] ?? ItemChildCollection(strategy: priorCol.strategy)
                    target.rows[rowID] = ancestorRow
                    live.children[name] = target
                }
            }
        }
        return live
    }

    /// Ensures direct uploads and duplicate-fetch paths never drop already-accepted `.appendOnly` child rows.
    private static func preservingAcceptedAppendOnly(
        _ record: ItemRecord,
        accepted: ItemRecord?
    ) -> ItemRecord {
        guard !record.isDeleted, let accepted, !accepted.isDeleted else { return record }
        var copy = record
        for (name, acceptedCol) in accepted.content.children where acceptedCol.strategy == .appendOnly {
            let localCol = copy.content.children[name]
            if let unioned = mergeChildren(accepted: acceptedCol, local: localCol, server: acceptedCol) {
                copy.content.children[name] = unioned
            }
        }
        return copy
    }

    private static func resolvedStrategy(
        accepted: ItemChildStrategy?,
        local: ItemChildStrategy?,
        server: ItemChildStrategy?
    ) -> ItemChildStrategy {
        [accepted, local, server].compactMap { $0 }.max(by: strategyPrecedes) ?? .byID
    }

    private static func strategyPrecedes(_ lhs: ItemChildStrategy, _ rhs: ItemChildStrategy) -> Bool {
        func rank(_ strategy: ItemChildStrategy) -> (Int, String) {
            switch strategy {
            case .byID: return (0, "")
            case .byIDAndSecondaryKey(let field): return (1, field)
            case .appendOnly: return (2, "")
            }
        }
        let l = rank(lhs), r = rank(rhs)
        return l.0 != r.0 ? l.0 < r.0 : utf8Precedes(l.1, r.1)
    }

    private static func pickTombstone(_ lhs: ItemTombstone, _ rhs: ItemTombstone) -> ItemTombstone {
        if lhs.deletedAt != rhs.deletedAt {
            return lhs.deletedAt > rhs.deletedAt ? lhs : rhs
        }
        return utf8Precedes(lhs.writer, rhs.writer) ? rhs : lhs
    }

    private static func normalizedRecord(_ record: ItemRecord) -> ItemRecord {
        var copy = record
        if copy.isDeleted {
            copy.content = .empty
        } else {
            copy.content.children = copy.content.children.filter { !$0.value.rows.isEmpty }
        }
        if let version = copy.version {
            copy.incorporatedVersions[version.writer] = max(
                copy.incorporatedVersions[version.writer] ?? 0,
                version.revision
            )
        }
        return copy
    }

    private static func mergeIncorporatedVersions(
        _ records: [ItemRecord?],
        including extra: ItemSyncVersion?
    ) -> [String: Int64] {
        var result: [String: Int64] = [:]
        for record in records.compactMap({ $0 }) {
            for (writer, revision) in record.incorporatedVersions {
                result[writer] = max(result[writer] ?? 0, revision)
            }
            if let version = record.version {
                result[version.writer] = max(result[version.writer] ?? 0, version.revision)
            }
        }
        if let extra {
            result[extra.writer] = max(result[extra.writer] ?? 0, extra.revision)
        }
        return result
    }

    private static func utf8Precedes(_ lhs: String, _ rhs: String) -> Bool {
        bytesPrecedes(Array(lhs.utf8), Array(rhs.utf8))
    }

    private static func bytesPrecedes(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        lhs.lexicographicallyPrecedes(rhs)
    }
}
