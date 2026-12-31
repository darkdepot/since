import AppKit
import Contacts
import Foundation
import GRDB
import SwiftUI

/// The owner's profile (Settings › Profile): one row in the owner's own database.
/// Nothing personal lives in the app: the first name comes at run time from the
/// Contacts «Me» card (only when access was already granted), else the owner's own
/// name on calendar events, else the Mac account name; the owner edits it after that.
public struct OwnerProfile: Equatable, Sendable {
    public var name: String
    public var photo: Data?
    /// The owner's calendar addresses (`ownerEmails`), sorted.
    public var emails: [String]
    public init(name: String = "", photo: Data? = nil, emails: [String] = []) {
        self.name = name; self.photo = photo; self.emails = emails
    }
}

/// Where the stored name came from. A weaker default is replaced by a stronger one;
/// the owner's own edit is never replaced.
public enum OwnerNameSource: String, Sendable, Comparable {
    case account, calendar, contacts, owner
    private var rank: Int { switch self { case .account: 0; case .calendar: 1; case .contacts: 2; case .owner: 3 } }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

public enum OwnerNameDefault {
    public static let nameLimit = PersonFieldLimit.text

    /// Contacts «Me» card, then the calendar name, then the Mac account name.
    public static func resolve(contacts: String?, calendar: String?, account: String) -> (name: String, source: OwnerNameSource) {
        if let name = clean(contacts) { return (name, .contacts) }
        if let name = clean(calendar) { return (name, .calendar) }
        return (clean(account) ?? "", .account)
    }

    /// The owner's name on calendar events (`isCurrentUser`), the most frequent one.
    /// EventKit repeats the address when a name is missing, so addresses never count.
    public static func calendarName(_ events: [CalendarEvent]) -> String? {
        var counts: [String: Int] = [:]
        for event in events { if let name = clean(event.ownerName) { counts[name, default: 0] += 1 } }
        return counts.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }?.key
    }

    /// The «Me» card only when Contacts access is already granted: Since never asks for it.
    public static func contactsMeName() -> String? {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { return nil }
        let keys = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName)]
        guard let me = try? CNContactStore().unifiedMeContactWithKeys(toFetch: keys) else { return nil }
        return CNContactFormatter.string(from: me, style: .fullName)
    }

    public static func accountName() -> String { accountName(full: NSFullUserName(), short: NSUserName()) }
    /// The Mac account's full name, unless it only repeats the short login name («Office» for
    /// `office`): that is an account label, not a name, so Profile stays empty and asks.
    public static func accountName(full: String, short: String) -> String {
        let name = full.trimmingCharacters(in: .whitespacesAndNewlines)
        let login = short.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.compare(login, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame ? "" : name
    }

    static func clean(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty, !value.contains("@") else { return nil }
        return String(value.prefix(nameLimit))
    }
}

// MARK: - Storage

extension AppDatabase {
    static func registerOwnerProfileMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v18-owner-profile") { db in
            // Forward only: one row, filled at first launch from run-time sources.
            try db.execute(sql: """
                CREATE TABLE ownerProfile (
                    id INTEGER PRIMARY KEY NOT NULL CHECK (id = 1),
                    name TEXT NOT NULL DEFAULT '',
                    nameSource TEXT NOT NULL DEFAULT '',
                    photo BLOB,
                    updatedAt TEXT NOT NULL
                ) STRICT;
                """)
        }
    }

    static func ownerProfile(in db: Database) throws -> OwnerProfile {
        let row = try Row.fetchOne(db, sql: "SELECT name, photo FROM ownerProfile WHERE id = 1")
        let emails = try String.fetchAll(db, sql: "SELECT email FROM ownerEmails ORDER BY email")
        return OwnerProfile(name: row?["name"] ?? "", photo: row?["photo"], emails: emails)
    }
    public func ownerProfile() throws -> OwnerProfile { try writer.read(Self.ownerProfile) }

    /// Stores a default name when there is none or the stored one came from a weaker source.
    @discardableResult func offerOwnerName(_ name: String, source: OwnerNameSource, at date: Date = Date()) throws -> Bool {
        guard let name = OwnerNameDefault.clean(name) ?? (source == .account ? "" : nil) else { return false }
        return try writer.write { db in
            let row = try Row.fetchOne(db, sql: "SELECT name, nameSource FROM ownerProfile WHERE id = 1")
            if let row {
                let storedName: String = row["name"]
                let stored = OwnerNameSource(rawValue: row["nameSource"]) ?? .account
                // A Mac account name that is no longer accepted is cleared so Profile asks instead.
                if source == .account, stored == .account, name.isEmpty, !storedName.isEmpty {
                    try db.execute(sql: "UPDATE ownerProfile SET name = '', updatedAt = ? WHERE id = 1", arguments: [Self.timestamp(date)])
                    return true
                }
                guard stored < source || storedName.isEmpty, storedName != name || stored != source, !name.isEmpty else { return false }
                try db.execute(sql: "UPDATE ownerProfile SET name = ?, nameSource = ?, updatedAt = ? WHERE id = 1",
                               arguments: [name, source.rawValue, Self.timestamp(date)])
            } else {
                try db.execute(sql: "INSERT INTO ownerProfile (id, name, nameSource, updatedAt) VALUES (1, ?, ?, ?)",
                               arguments: [name, source.rawValue, Self.timestamp(date)])
            }
            return true
        }
    }
    /// The owner's edit; empty keeps the current name.
    func setOwnerName(_ name: String, at date: Date = Date()) throws {
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(OwnerNameDefault.nameLimit))
        guard !name.isEmpty else { return }
        try writer.write { db in
            try db.execute(sql: """
                INSERT INTO ownerProfile (id, name, nameSource, updatedAt) VALUES (1, ?, 'owner', ?)
                ON CONFLICT(id) DO UPDATE SET name = excluded.name, nameSource = 'owner', updatedAt = excluded.updatedAt
                """, arguments: [name, Self.timestamp(date)])
        }
    }
    /// A prepared JPEG (`PersonPhoto.jpeg`) or nil to remove the photo.
    func setOwnerPhoto(_ jpeg: Data?, at date: Date = Date()) throws {
        try writer.write { db in
            try db.execute(sql: """
                INSERT INTO ownerProfile (id, photo, updatedAt) VALUES (1, ?, ?)
                ON CONFLICT(id) DO UPDATE SET photo = excluded.photo, updatedAt = excluded.updatedAt
                """, arguments: [jpeg, Self.timestamp(date)])
        }
    }
    @MainActor func observeOwnerProfile(onError: @escaping @MainActor @Sendable (Error) -> Void,
                                        onChange: @escaping @MainActor @Sendable (OwnerProfile) -> Void) -> AnyDatabaseCancellable {
        ValueObservation.tracking { db in try Self.ownerProfile(in: db) }.removeDuplicates()
            .start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
}

// MARK: - Model

/// The window's owner profile. `attachDatabase` reads the row and stores a run-time
/// default once; every screen that shows the owner reads `displayName` and `image`.
@MainActor @Observable public final class OwnerProfileModel {
    public private(set) var profile: OwnerProfile
    public private(set) var image: NSImage?
    public private(set) var editError: String?
    @ObservationIgnored private var database: AppDatabase?
    @ObservationIgnored private var observation: AnyDatabaseCancellable?
    @ObservationIgnored private var calendarName: String?
    @ObservationIgnored private let contactsName: (@Sendable () -> String?)?
    @ObservationIgnored private let accountName: () -> String
    /// The Contacts «Me» lookup runs off the main actor: contactsd can take seconds to answer.
    @ObservationIgnored private(set) var contactsLookup: Task<Void, Never>?

    /// The window passes the real sources; tests and previews pass none (no Contacts, no account name).
    public init(profile: OwnerProfile = OwnerProfile(), contactsName: (@Sendable () -> String?)? = nil,
                accountName: @escaping () -> String = { "" }) {
        self.profile = profile; self.contactsName = contactsName; self.accountName = accountName
        apply(profile)
    }

    /// The owner's name for screens and the agent; "You" until one is known.
    public var displayName: String {
        let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "You" : name
    }
    public var initials: String { NameInitials.of(displayName) }
    public var hasPhoto: Bool { profile.photo != nil }

    public func attachDatabase(_ database: AppDatabase?) {
        guard let database, self.database !== database else { return }
        self.database = database
        observation = database.observeOwnerProfile(onError: { [weak self] in self?.editError = $0.localizedDescription }) { [weak self] in
            self?.apply($0)
        }
        let initial = OwnerNameDefault.resolve(contacts: nil, calendar: calendarName, account: accountName())
        _ = try? database.offerOwnerName(initial.name, source: initial.source)
        reload()
        guard let contactsName else { return }
        contactsLookup = Task { [weak self] in
            guard let name = await Task.detached(priority: .utility, operation: contactsName).value else { return }
            _ = try? database.offerOwnerName(name, source: .contacts)
            self?.reload()
        }
    }
    /// The window's profile: Contacts «Me» card (only when access was granted) and the Mac account name.
    public static func app() -> OwnerProfileModel {
        OwnerProfileModel(contactsName: OwnerNameDefault.contactsMeName, accountName: OwnerNameDefault.accountName)
    }
    /// Calendar events carry the owner's own name; it replaces the Mac account name.
    public func offerCalendar(_ events: [CalendarEvent]) {
        guard let name = OwnerNameDefault.calendarName(events), name != calendarName else { return }
        calendarName = name
        _ = try? database?.offerOwnerName(name, source: .calendar)
        reload()
    }
    public func setName(_ name: String) {
        guard let database else { return }
        do { try database.setOwnerName(name); editError = nil } catch { editError = error.localizedDescription }
        reload()
    }
    /// Shrinks off the main thread like person photos, then stores the JPEG; nil removes it.
    public func setPhoto(_ data: Data?) {
        guard let database else { return }
        guard let data else {
            do { try database.setOwnerPhoto(nil); editError = nil } catch { editError = error.localizedDescription }
            reload()
            return
        }
        Task {
            let prepared = await Task.detached(priority: .userInitiated) { try? PersonPhoto.jpeg(data) }.value
            guard let prepared else { editError = "This file is not an image Since can read."; return }
            do { try database.setOwnerPhoto(prepared); editError = nil } catch { editError = error.localizedDescription }
            reload()
        }
    }
    /// The row right after a write: the observation delivers it later, the screen shows it now.
    private func reload() {
        if let next = try? database?.ownerProfile() { apply(next) }
    }
    private func apply(_ next: OwnerProfile) {
        if next.photo != profile.photo || (image == nil && next.photo != nil) { image = next.photo.flatMap(NSImage.init(data:)) }
        profile = next
        OwnerContext.setName(next.name)
    }
}

/// The owner's name for code without the model (speaker tones in feed and transcript rows).
enum OwnerContext {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var current = ""
    static var name: String { lock.withLock { current } }
    static func setName(_ name: String) { lock.withLock { current = name } }
}

private struct OwnerContextKey: EnvironmentKey { static let defaultValue: OwnerProfileModel? = nil }
extension EnvironmentValues {
    /// The window's owner profile: «You» avatars show its photo.
    var ownerContext: OwnerProfileModel? {
        get { self[OwnerContextKey.self] }
        set { self[OwnerContextKey.self] = newValue }
    }
}
