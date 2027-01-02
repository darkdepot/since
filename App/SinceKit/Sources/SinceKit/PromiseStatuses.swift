import Foundation
import GRDB

// Promise statuses (Settings › Promise statuses): Linear-style team
// workflow states. Every status belongs to one of six fixed stages; lists, pickers and
// groups show statuses by stage, then by their position inside the stage. The owner adds,
// renames, recolors, describes, reorders and deletes statuses; a stage always keeps one.

/// The six Linear workflow stages, in display order.
public enum PromiseStage: String, CaseIterable, Codable, Sendable, Comparable {
    case triage, backlog, unstarted, started, completed, canceled
    public var title: String {
        switch self {
        case .triage: "Triage"; case .backlog: "Backlog"; case .unstarted: "Unstarted"
        case .started: "Started"; case .completed: "Completed"; case .canceled: "Canceled"
        }
    }
    /// Completed and canceled close a promise.
    public var isClosed: Bool { self == .completed || self == .canceled }
    public var order: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    public static func < (a: Self, b: Self) -> Bool { a.order < b.order }
    public static let open: Set<PromiseStage> = [.triage, .backlog, .unstarted, .started]
    public static let closed: Set<PromiseStage> = [.completed, .canceled]
}

/// One status row of `promiseStatuses`. A promise stores the status id; the default
/// statuses keep the ids promises used before statuses became editable.
public struct PromiseStatus: Hashable, Sendable, Identifiable, Comparable {
    public let id: String
    public var name: String
    public var stage: PromiseStage
    /// `#rrggbb`, or "" for the stage colour.
    public var hex: String
    public var description: String
    /// Order inside the stage, from 0.
    public var position: Int
    /// The status new promises start in (one, never a closed stage).
    public var isDefault: Bool
    /// Deleted statuses stay for history lines only.
    public var isDeleted: Bool

    public init(id: String, name: String, stage: PromiseStage, hex: String = "", description: String = "", position: Int = 0,
                isDefault: Bool = false, isDeleted: Bool = false) {
        self.id = id; self.name = name; self.stage = stage; self.hex = hex; self.description = description
        self.position = position; self.isDefault = isDefault; self.isDeleted = isDeleted
    }
    public var isClosed: Bool { stage.isClosed }
    public var title: String { name }
    /// Stage, then position, then name: the order of every list and picker.
    public static func < (a: Self, b: Self) -> Bool {
        if a.stage != b.stage { return a.stage < b.stage }
        if a.position != b.position { return a.position < b.position }
        return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
    }

    public static let new = PromiseStatus(id: "new", name: "New", stage: .triage, description: "Agent found it in a meeting, not reviewed yet")
    public static let backlog = PromiseStatus(id: "backlog", name: "Backlog", stage: .backlog, description: "Not planned yet")
    public static let todo = PromiseStatus(id: "todo", name: "Todo", stage: .unstarted, isDefault: true)
    public static let inProgress = PromiseStatus(id: "in_progress", name: "In Progress", stage: .started)
    public static let done = PromiseStatus(id: "done", name: "Done", stage: .completed)
    public static let canceled = PromiseStatus(id: "canceled", name: "Canceled", stage: .canceled, description: "Not going to happen")
    /// The seeded statuses, one per stage, in order.
    public static let defaults: [PromiseStatus] = [.new, .backlog, .todo, .inProgress, .done, .canceled]
}

extension Array where Element == PromiseStatus {
    /// Live statuses in display order.
    public var ordered: [PromiseStatus] { filter { !$0.isDeleted }.sorted(by: <) }
    public var defaultStatus: PromiseStatus? { first { $0.isDefault && !$0.isDeleted } }
    /// The first live status of a stage.
    public func first(in stage: PromiseStage) -> PromiseStatus? { ordered.first { $0.stage == stage } }
    /// A live status by id or case-insensitive name.
    public func named(_ reference: String) -> PromiseStatus? {
        let text = reference.trimmingCharacters(in: .whitespaces)
        let live = ordered
        return live.first { $0.id == text } ?? live.first { $0.name.compare(text, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
    }
}

public enum PromiseStatusError: LocalizedError, Equatable {
    case notFound, nameTaken(String), emptyName, lastInStage(PromiseStage), deletingDefault, closedDefault, invalid(String)
    public var code: String {
        switch self { case .notFound: "status_not_found"; default: "invalid_request" }
    }
    public var errorDescription: String? {
        switch self {
        case .notFound: "This status no longer exists."
        case .nameTaken(let name): "A status named “\(name)” already exists."
        case .emptyName: "A status needs a name."
        case .lastInStage(let stage): "\(stage.title) needs at least one status."
        case .deletingDefault: "Make another status the default first."
        case .closedDefault: "New promises can’t start completed or canceled."
        case .invalid(let message): message
        }
    }
}

enum PromiseStatusLimit {
    static let name = 40
    static let description = 200
    /// Linear's status colours; "" keeps the stage colour.
    static let palette = ["#95a2b3", "#5e6ad2", "#4ea7fc", "#26b5ce", "#4cb782", "#f0bf00", "#fc7840", "#eb5757", "#bb87fc"]
}

extension AppDatabase {
    static func registerPromiseStatusesMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v17-promise-statuses") { db in
            // Forward only. The seeded rows keep the ids promises already store, so every
            // promise maps onto its status as it is; anything else becomes the default.
            try db.execute(sql: """
                CREATE TABLE promiseStatuses (
                    id TEXT PRIMARY KEY NOT NULL,
                    name TEXT NOT NULL,
                    stage TEXT NOT NULL CHECK (stage IN ('triage', 'backlog', 'unstarted', 'started', 'completed', 'canceled')),
                    color TEXT NOT NULL DEFAULT '',
                    description TEXT NOT NULL DEFAULT '',
                    position INTEGER NOT NULL DEFAULT 0,
                    isDefault INTEGER NOT NULL DEFAULT 0,
                    deletedAt TEXT
                ) STRICT;
                """)
            for status in PromiseStatus.defaults {
                try db.execute(sql: "INSERT INTO promiseStatuses(id, name, stage, description, position, isDefault) VALUES (?, ?, ?, ?, ?, ?)",
                               arguments: [status.id, status.name, status.stage.rawValue, status.description, status.position, status.isDefault])
            }
            try db.execute(sql: "UPDATE promises SET status = 'todo' WHERE status NOT IN (SELECT id FROM promiseStatuses)")
        }
    }

    // MARK: Reads

    /// Every status, deleted ones included (history), in display order.
    public func promiseStatuses() throws -> [PromiseStatus] {
        try writer.read { try Self.promiseStatuses(in: $0) }
    }
    static func promiseStatuses(in db: Database) throws -> [PromiseStatus] {
        try Row.fetchAll(db, sql: "SELECT * FROM promiseStatuses").compactMap(promiseStatus).sorted(by: <)
    }
    static func promiseStatus(_ row: Row) -> PromiseStatus? {
        guard let stage = PromiseStage(rawValue: row["stage"]) else { return nil }
        return PromiseStatus(id: row["id"], name: row["name"], stage: stage, hex: row["color"], description: row["description"],
                             position: row["position"], isDefault: row["isDefault"], isDeleted: (row["deletedAt"] as String?) != nil)
    }
    static func requireStatus(_ id: String, in db: Database) throws -> PromiseStatus {
        guard let status = try promiseStatuses(in: db).first(where: { $0.id == id && !$0.isDeleted }) else { throw PromiseStatusError.notFound }
        return status
    }
    /// The status new owner promises start in.
    static func defaultStatus(in db: Database) throws -> PromiseStatus {
        let all = try promiseStatuses(in: db)
        return all.defaultStatus ?? all.first(in: .unstarted) ?? all.ordered[0]
    }

    // MARK: Writes (owner, Settings › Promise statuses)

    /// Adds a status at the end of its stage; `name` is made unique («New status 2»).
    @discardableResult
    public func addPromiseStatus(stage: PromiseStage, name: String = "New status", at date: Date? = nil) throws -> PromiseStatus {
        let now = date ?? syncClock()
        return try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            let all = try Self.promiseStatuses(in: db).ordered
            let base = try Self.statusName(name)
            var unique = base, index = 2
            while all.contains(where: { $0.name.compare(unique, options: .caseInsensitive) == .orderedSame }) { unique = "\(base) \(index)"; index += 1 }
            let position = (all.filter { $0.stage == stage }.map(\.position).max() ?? -1) + 1
            let status = PromiseStatus(id: UUID().uuidString, name: unique, stage: stage, position: position)
            try db.execute(sql: "INSERT INTO promiseStatuses(id, name, stage, position) VALUES (?, ?, ?, ?)",
                           arguments: [status.id, status.name, stage.rawValue, position])
            if trackSync {
                try Self.recordSyncItemFieldStamps(
                    kind: ItemSyncKind.promiseStatus,
                    id: status.id,
                    fields: ["name", "stage", "position", "isDefault"],
                    at: now,
                    in: db
                )
            }
            return status
        }
    }
    /// nil leaves a field as it is; "" clears the colour (stage colour) or the description.
    @discardableResult
    public func updatePromiseStatus(_ id: String, name: String? = nil, color: String? = nil, description: String? = nil, at date: Date? = nil) throws -> PromiseStatus {
        let now = date ?? syncClock()
        return try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            var status = try Self.requireStatus(id, in: db)
            var stampedFields: [String] = []
            if let name {
                let value = try Self.statusName(name)
                if try Self.promiseStatuses(in: db).ordered.contains(where: { $0.id != id && $0.name.compare(value, options: .caseInsensitive) == .orderedSame }) {
                    throw PromiseStatusError.nameTaken(value)
                }
                if value != status.name {
                    status.name = value
                    stampedFields.append("name")
                }
            }
            if let color {
                let value = color.trimmingCharacters(in: .whitespaces).lowercased()
                guard value.isEmpty || value.range(of: "^#[0-9a-f]{6}$", options: .regularExpression) != nil else {
                    throw PromiseStatusError.invalid("A colour is #rrggbb.")
                }
                if value != status.hex {
                    status.hex = value
                    stampedFields.append("color")
                }
            }
            if let description {
                let value = description.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
                guard value.count <= PromiseStatusLimit.description else {
                    throw PromiseStatusError.invalid("A description is at most \(PromiseStatusLimit.description) characters.")
                }
                if value != status.description {
                    status.description = value
                    stampedFields.append("description")
                }
            }
            guard !stampedFields.isEmpty else { return status }
            try db.execute(sql: "UPDATE promiseStatuses SET name = ?, color = ?, description = ? WHERE id = ?",
                           arguments: [status.name, status.hex, status.description, id])
            if trackSync {
                try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.promiseStatus, id: id, fields: stampedFields, at: now, in: db)
            }
            return status
        }
    }
    /// The status new promises start in; a closed stage cannot be the default.
    public func setDefaultPromiseStatus(_ id: String, at date: Date? = nil) throws {
        let now = date ?? syncClock()
        try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            let status = try Self.requireStatus(id, in: db)
            guard !status.isClosed else { throw PromiseStatusError.closedDefault }
            let previousDefaults = try String.fetchAll(
                db,
                sql: "SELECT id FROM promiseStatuses WHERE isDefault <> 0 AND id <> ?",
                arguments: [id]
            )
            if !previousDefaults.isEmpty {
                try db.execute(sql: "UPDATE promiseStatuses SET isDefault = 0 WHERE isDefault <> 0 AND id <> ?", arguments: [id])
            }
            try db.execute(sql: "UPDATE promiseStatuses SET isDefault = 1 WHERE id = ? AND isDefault = 0", arguments: [id])
            let activated = db.changesCount > 0
            if trackSync {
                for prevID in previousDefaults {
                    try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.promiseStatus, id: prevID, fields: ["isDefault"], at: now, in: db)
                }
                if activated {
                    try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.promiseStatus, id: id, fields: ["isDefault"], at: now, in: db)
                }
            }
        }
    }
    /// Moves a status to `index` inside its own stage (clamped) and renumbers the stage.
    public func movePromiseStatus(_ id: String, to index: Int, at date: Date? = nil) throws {
        let now = date ?? syncClock()
        try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            let status = try Self.requireStatus(id, in: db)
            var stage = try Self.promiseStatuses(in: db).ordered.filter { $0.stage == status.stage && $0.id != id }
            stage.insert(status, at: min(max(index, 0), stage.count))
            for (position, item) in stage.enumerated() {
                try db.execute(sql: "UPDATE promiseStatuses SET position = ? WHERE id = ? AND position <> ?", arguments: [position, item.id, position])
                if trackSync && db.changesCount > 0 {
                    try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.promiseStatus, id: item.id, fields: ["position"], at: now, in: db)
                }
            }
        }
    }
    /// Deletes a status; its promises move to `replacement` with a status line in their
    /// history. The stage's last status and the default cannot be deleted.
    public func deletePromiseStatus(_ id: String, movingTo replacement: String, at date: Date = Date()) throws {
        try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            let status = try Self.requireStatus(id, in: db)
            let target = try Self.requireStatus(replacement, in: db)
            guard target.id != id else { throw PromiseStatusError.invalid("Choose another status for its promises.") }
            guard try Self.promiseStatuses(in: db).ordered.contains(where: { $0.stage == status.stage && $0.id != id }) else {
                throw PromiseStatusError.lastInStage(status.stage)
            }
            guard !status.isDefault else { throw PromiseStatusError.deletingDefault }
            let ids = try String.fetchAll(db, sql: "SELECT id FROM promises WHERE status = ?", arguments: [id]).compactMap(UUID.init(uuidString:))
            for promise in ids { try Self.writeStatus(try Self.requirePromise(promise, in: db), to: target, note: "", by: .owner, at: date, recordStamps: trackSync, in: db) }
            try db.execute(sql: "UPDATE promiseStatuses SET deletedAt = ?, isDefault = 0 WHERE id = ?", arguments: [Self.timestamp(date), id])
            if trackSync {
                try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.promiseStatus, id: id, fields: ["deletedAt", "isDefault"], at: date, in: db)
            }
            let rest = try Self.promiseStatuses(in: db).ordered.filter { $0.stage == status.stage }
            for (position, item) in rest.enumerated() {
                try db.execute(sql: "UPDATE promiseStatuses SET position = ? WHERE id = ? AND position <> ?", arguments: [position, item.id, position])
                if trackSync && db.changesCount > 0 {
                    try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.promiseStatus, id: item.id, fields: ["position"], at: date, in: db)
                }
            }
        }
    }
    /// Promises in each live status (the delete dialog).
    public func promiseStatusCounts() throws -> [String: Int] {
        try writer.read { db in
            var counts: [String: Int] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT status, count(*) AS n FROM promises GROUP BY status") { counts[row["status"]] = row["n"] }
            return counts
        }
    }
    private static func statusName(_ raw: String) throws -> String {
        let name = raw.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { throw PromiseStatusError.emptyName }
        guard name.count <= PromiseStatusLimit.name else { throw PromiseStatusError.invalid("A status name is at most \(PromiseStatusLimit.name) characters.") }
        return name
    }
}
