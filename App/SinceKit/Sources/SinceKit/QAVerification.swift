#if DEBUG
import AppKit
import Darwin
import Foundation
import Observation
import SwiftUI

/// Errors returned when QA verification mode is requested with an unsafe or missing directory.
public enum QAVerificationError: Error, LocalizedError, Equatable, Sendable {
    case missingDirectory
    case relativeDirectory(String)
    case forbiddenLocation(String)
    case symlinkDirectory(String)
    case notADirectory(String)
    case nonEmptyDirectory(String)

    public var errorDescription: String? {
        switch self {
        case .missingDirectory:
            "SINCE_QA_DIR must be set to an absolute path for a temporary verification directory."
        case .relativeDirectory(let path):
            "SINCE_QA_DIR must be an absolute path: \(path)"
        case .forbiddenLocation(let path):
            "SINCE_QA_DIR cannot point to root, the home directory, or anything inside ~/Library: \(path)"
        case .symlinkDirectory(let path):
            "SINCE_QA_DIR cannot be a symbolic link: \(path)"
        case .notADirectory(let path):
            "SINCE_QA_DIR must point to a directory, not a file: \(path)"
        case .nonEmptyDirectory(let path):
            "SINCE_QA_DIR must be an empty or non-existent directory: \(path)"
        }
    }
}

/// Validated, isolated configuration for Debug-only UI verification launches.
public struct QAVerificationConfiguration: Equatable, Sendable {
    public static let modeEnvironmentKey = "SINCE_QA_MODE"
    public static let directoryEnvironmentKey = "SINCE_QA_DIR"
    public static let nowEnvironmentKey = "SINCE_QA_NOW"
    public static let readinessFilename = "ready.json"
    public static let buildCommitInfoKey = "SinceBuildCommit"
    /// Fixed reference moment (2026-11-18T14:30:00Z) so dates and relative labels match every run.
    public static let defaultReferenceDate = PlaudTime.parseUTC("2026-11-18T14:30:00Z")!
    public static let referenceTimeZone = TimeZone(secondsFromGMT: 0)!

    public let directory: URL
    public let referenceNow: Date

    public var databaseURL: URL { directory.appendingPathComponent(AppIdentity.databaseFileName) }
    public var preferencesURL: URL { directory.appendingPathComponent("preferences.plist") }
    public var readinessURL: URL { directory.appendingPathComponent(Self.readinessFilename) }
    public var faviconsDirectory: URL { directory.appendingPathComponent("favicons", isDirectory: true) }
    public var recordingsDirectory: URL { directory.appendingPathComponent("recordings", isDirectory: true) }
    public var modelsDirectory: URL { directory.appendingPathComponent("models", isDirectory: true) }

    public init(directory: URL, referenceNow: Date = Self.defaultReferenceDate) {
        self.directory = directory
        self.referenceNow = referenceNow
    }

    public static func isRequested(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment[modeEnvironmentKey] == "1"
    }

    /// Pure validation: never creates directories or files on disk.
    public static func validate(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Result<QAVerificationConfiguration, QAVerificationError> {
        guard let raw = environment[directoryEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return .failure(.missingDirectory)
        }
        guard raw.hasPrefix("/") else {
            return .failure(.relativeDirectory(raw))
        }

        let standardizedRaw = URL(fileURLWithPath: raw).standardizedFileURL
        let rawHome = homeDirectory.standardizedFileURL
        let rawLibrary = rawHome.appendingPathComponent("Library").standardizedFileURL
        let resolvedHome = canonicalPath(for: rawHome)
        let resolvedLibrary = canonicalPath(for: rawLibrary)

        // Reject if the target path itself is a symbolic link.
        var targetStat = stat()
        if lstat(standardizedRaw.path, &targetStat) == 0 {
            if (targetStat.st_mode & S_IFMT) == S_IFLNK {
                return .failure(.symlinkDirectory(raw))
            }
            if (targetStat.st_mode & S_IFMT) != S_IFDIR {
                return .failure(.notADirectory(raw))
            }
        }

        let resolvedTarget = canonicalPath(for: standardizedRaw)
        if isForbidden(path: standardizedRaw.path, home: rawHome.path, library: rawLibrary.path) ||
            isForbidden(path: resolvedTarget.path, home: resolvedHome.path, library: resolvedLibrary.path) {
            return .failure(.forbiddenLocation(raw))
        }

        // Require an empty or non-existent directory on every launch so previous runs or
        // foreign directories can never bleed into the deterministic verification state.
        if FileManager.default.fileExists(atPath: resolvedTarget.path) {
            do {
                let entries = try FileManager.default.contentsOfDirectory(atPath: resolvedTarget.path)
                if !entries.isEmpty {
                    return .failure(.nonEmptyDirectory(raw))
                }
            } catch {
                return .failure(.nonEmptyDirectory(raw))
            }
        }

        let referenceNow = environment[nowEnvironmentKey]
            .flatMap { PlaudTime.parseUTC($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            ?? defaultReferenceDate
        return .success(QAVerificationConfiguration(directory: resolvedTarget, referenceNow: referenceNow))
    }

    /// Creates the validated directory. Call only after `validate` succeeds.
    public func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private static func isForbidden(path: String, home: String, library: String) -> Bool {
        if path == "/" || path == home || path == library { return true }
        return path.hasPrefix(library + "/")
    }

    /// Resolves symlinks on the deepest existing ancestor and re-appends non-existing trailing segments.
    private static func canonicalPath(for url: URL) -> URL {
        let standardized = url.standardizedFileURL
        var current = standardized
        var trailing: [String] = []
        let fm = FileManager.default
        while current.path != "/" && !fm.fileExists(atPath: current.path) {
            trailing.append(current.lastPathComponent)
            current.deleteLastPathComponent()
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in trailing.reversed() {
            resolved.appendPathComponent(component)
        }
        return URL(fileURLWithPath: resolved.standardizedFileURL.path, isDirectory: true)
    }
}

/// Process-local `UserDefaults` backed only by a plist inside the QA temp directory.
/// Never reads from or writes to `UserDefaults.standard` or `~/Library/Preferences`.
public final class QAIsolatedUserDefaults: UserDefaults {
    public let fileURL: URL
    private let lock = NSLock()
    private var storage: [String: Any]
    private var registered: [String: Any] = [:]

    public init(fileURL: URL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            self.storage = plist
        } else {
            self.storage = [:]
        }
        super.init(suiteName: nil)!
    }

    public override func object(forKey defaultName: String) -> Any? {
        lock.withLock { storage[defaultName] ?? registered[defaultName] }
    }

    public override func set(_ value: Any?, forKey defaultName: String) {
        let snapshot: [String: Any] = lock.withLock {
            if let value {
                storage[defaultName] = value
            } else {
                storage.removeValue(forKey: defaultName)
            }
            return storage
        }
        persist(snapshot)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    public override func set(_ value: Bool, forKey defaultName: String) { set(value as Any, forKey: defaultName) }
    public override func set(_ value: Int, forKey defaultName: String) { set(value as Any, forKey: defaultName) }
    public override func set(_ value: Float, forKey defaultName: String) { set(value as Any, forKey: defaultName) }
    public override func set(_ value: Double, forKey defaultName: String) { set(value as Any, forKey: defaultName) }
    public override func set(_ url: URL?, forKey defaultName: String) { set(url?.absoluteString, forKey: defaultName) }

    public override func removeObject(forKey defaultName: String) {
        set(nil as Any?, forKey: defaultName)
    }

    public override func register(defaults registrationDictionary: [String: Any]) {
        lock.withLock {
            for (key, value) in registrationDictionary {
                registered[key] = value
            }
        }
    }

    public override func string(forKey defaultName: String) -> String? {
        object(forKey: defaultName) as? String
    }

    public override func array(forKey defaultName: String) -> [Any]? {
        object(forKey: defaultName) as? [Any]
    }

    public override func dictionary(forKey defaultName: String) -> [String: Any]? {
        object(forKey: defaultName) as? [String: Any]
    }

    public override func data(forKey defaultName: String) -> Data? {
        object(forKey: defaultName) as? Data
    }

    public override func stringArray(forKey defaultName: String) -> [String]? {
        object(forKey: defaultName) as? [String]
    }

    public override func integer(forKey defaultName: String) -> Int {
        if let number = object(forKey: defaultName) as? NSNumber { return number.intValue }
        if let string = object(forKey: defaultName) as? String, let value = Int(string) { return value }
        return 0
    }

    public override func float(forKey defaultName: String) -> Float {
        if let number = object(forKey: defaultName) as? NSNumber { return number.floatValue }
        if let string = object(forKey: defaultName) as? String, let value = Float(string) { return value }
        return 0
    }

    public override func double(forKey defaultName: String) -> Double {
        if let number = object(forKey: defaultName) as? NSNumber { return number.doubleValue }
        if let string = object(forKey: defaultName) as? String, let value = Double(string) { return value }
        return 0
    }

    public override func bool(forKey defaultName: String) -> Bool {
        if let number = object(forKey: defaultName) as? NSNumber { return number.boolValue }
        if let string = object(forKey: defaultName) as? String {
            return (string as NSString).boolValue
        }
        return false
    }

    public override func url(forKey defaultName: String) -> URL? {
        if let url = object(forKey: defaultName) as? URL { return url }
        if let string = object(forKey: defaultName) as? String { return URL(string: string) }
        return nil
    }

    public override func dictionaryRepresentation() -> [String: Any] {
        lock.withLock {
            registered.merging(storage) { _, stored in stored }
        }
    }

    @discardableResult
    public override func synchronize() -> Bool {
        let snapshot = lock.withLock { storage }
        persist(snapshot)
        return true
    }

    private func persist(_ dictionary: [String: Any]) {
        guard PropertyListSerialization.propertyList(dictionary, isValidFor: .xml),
              let data = try? PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0) else {
            return
        }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}

// MARK: - Disabled System Services

private struct QADisabledCalendarSource: CalendarSource {
    func accessStatus() async -> CalendarAccess { .notDetermined }
    func requestAccess() async throws {}
    func calendars() async throws -> [SourceCalendar] { [] }
    func events(in interval: DateInterval, calendarIDs: Set<String>) async throws -> [CalendarEvent] { [] }
    func calendarItems(withExternalIdentifier identifier: String) async throws -> [CalendarEvent] { [] }
    func changes() async -> AsyncStream<Void> { AsyncStream { $0.finish() } }
}

@MainActor private final class QAFixedCalendarClock: CalendarClock {
    let now: Date
    let timeZone: TimeZone
    init(now: Date, timeZone: TimeZone) { self.now = now; self.timeZone = timeZone }
    func updates() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
}

@MainActor private struct QADisabledLoginItemController: LoginItemController {
    var status: LoginItemStatus { .disabled }
    func setEnabled(_ enabled: Bool) async throws {}
}

private struct QADisabledPlaudSource: PlaudSource {
    func authentication() async throws -> PlaudAuthentication { .notSignedIn }
    func signIn() async throws { throw PlaudError.cancelled }
    func recordings(_ request: PlaudListRequest) async throws -> PlaudRecordingsPage {
        PlaudRecordingsPage(data: [], page: request.page, pageSize: request.pageSize)
    }
    func transcript(recordingID: String, cursor: String?, limit: Int) async throws -> PlaudTranscriptPage {
        PlaudTranscriptPage(total: 0, offset: 0, limit: limit, nextCursor: nil, segments: [])
    }
}

private struct QADisabledFaviconTransport: FaviconTransport {
    func get(_ url: URL, body: FaviconBody, timeout: TimeInterval) async throws -> FaviconResponse {
        throw FaviconFailure.address
    }
}

// MARK: - Deterministic Synthetic Fixtures

/// Deterministic fictional dataset built through ordinary `AppDatabase` APIs.
public enum QAVerificationFixtures {
    public static let ownerName = "Nora Lin"
    public static let ownerEmail = "nora@northstar-labs.example"

    public static let primaryMeetingRecordingID = "qa-meeting-autumn-release"
    public static let secondMeetingRecordingID = "qa-meeting-onboarding-flow"
    public static let thirdMeetingRecordingID = "qa-meeting-harbor-sync"

    public static let primaryMeetingID = AppDatabase.noteID(for: primaryMeetingRecordingID)
    public static let secondMeetingID = AppDatabase.noteID(for: secondMeetingRecordingID)
    public static let thirdMeetingID = AppDatabase.noteID(for: thirdMeetingRecordingID)

    public static let primaryMeetingTitle = "Autumn Release Readiness"
    public static let secondMeetingTitle = "Onboarding Flow Walkthrough"
    public static let thirdMeetingTitle = "Harbor Works Quarterly Sync"

    public static let primaryPromiseID = UUID(uuidString: "11111111-1111-4111-8111-111111111101")!
    public static let secondPromiseID = UUID(uuidString: "11111111-1111-4111-8111-111111111102")!
    public static let thirdPromiseID = UUID(uuidString: "11111111-1111-4111-8111-111111111103")!

    public static let primaryPromiseTitle = "Send updated onboarding checklist"
    public static let secondPromiseTitle = "Share release notes draft"
    public static let thirdPromiseTitle = "Review support runbook"

    public static let northstarCompanyID = UUID(uuidString: "22222222-2222-4222-8222-222222222201")!
    public static let harborCompanyID = UUID(uuidString: "22222222-2222-4222-8222-222222222202")!

    public static let primaryNotesText = "Confirm onboarding guide screenshots before Friday.\nDouble-check release notes draft with Owen and Maya."

    @MainActor
    public static func seed(database: AppDatabase, referenceNow: Date = QAVerificationConfiguration.defaultReferenceDate) async throws {
        try database.setOwnerName(ownerName, at: referenceNow)

        let peopleTime = referenceNow.addingTimeInterval(-3 * 86_400)
        _ = try database.createCompany(
            name: "Northstar Labs",
            description: "Fictional product engineering team.",
            domains: ["northstar-labs.example"],
            at: peopleTime,
            id: northstarCompanyID
        )
        _ = try database.createCompany(
            name: "Harbor Works",
            description: "Fictional operations partner.",
            domains: ["harbor-works.example"],
            at: peopleTime,
            id: harborCompanyID
        )
        let owen = try database.savePerson(
            email: "owen.park@northstar-labs.example",
            PersonChanges(name: "Owen Park", role: "Design Lead", about: "Leads onboarding and desktop craft."),
            at: peopleTime
        ).person
        let maya = try database.savePerson(
            email: "maya.sato@northstar-labs.example",
            PersonChanges(name: "Maya Sato", role: "Staff Engineer", about: "Owns desktop reliability and release automation."),
            at: peopleTime
        ).person
        let liam = try database.savePerson(
            email: "liam.brooks@harbor-works.example",
            PersonChanges(name: "Liam Brooks", role: "Operations Partner", about: "Coordinates partner rollout timelines."),
            at: peopleTime
        ).person

        let primaryStart = referenceNow.addingTimeInterval(-2 * 3600)
        let primaryTranscript = """
        **Nora Lin** · 0:00
        Let's review the autumn release checklist before we lock the build.

        **Owen Park** · 0:22
        The updated onboarding guide is ready for review, and the empty-state copy matches the checklist.

        **Nora Lin** · 0:45
        I will send the updated onboarding checklist to you by Friday afternoon.

        **Maya Sato** · 1:10
        All build checks are green. I will share the release notes draft tomorrow morning.
        """
        let primaryRecording = try PlaudRecording(
            id: primaryMeetingRecordingID,
            name: primaryMeetingTitle,
            start: primaryStart,
            duration: 35 * 60
        )
        _ = try database.save(recording: primaryRecording, transcript: primaryTranscript)
        let primaryEvent = CalendarEvent(
            calendarItemExternalID: "qa-event-autumn-release",
            calendarID: "qa-calendar-team",
            calendarTitle: "Team",
            title: primaryMeetingTitle,
            start: primaryStart,
            end: primaryStart.addingTimeInterval(35 * 60),
            attendees: ["Owen Park", "Maya Sato"],
            participants: [
                CalendarParticipant(email: owen.email, name: owen.name, organizer: false),
                CalendarParticipant(email: maya.email, name: maya.name, organizer: false),
            ],
            ownerEmails: [ownerEmail],
            ownerName: ownerName
        )
        try await database.link(noteID: primaryMeetingID, to: primaryEvent, kind: .manual)
        try database.updateCard(
            primaryMeetingID,
            description: "Launch checklist, release timeline, and documentation handoff",
            icon: .lucide("rocket", color: .blue)
        )
        _ = try await database.setSummary(
            id: primaryMeetingID,
            markdown: """
            ## Key Decisions
            - Lock the autumn release candidate once onboarding documentation is verified.
            - Keep rollout staged across internal builds before general availability.

            ## Next Steps
            - Nora Lin to send the updated onboarding checklist to Owen Park.
            - Maya Sato to share the release notes draft for final review.
            """,
            at: referenceNow.addingTimeInterval(-90 * 60)
        )
        try database.notesModel.setBody(primaryNotesText, for: primaryMeetingID, at: referenceNow.addingTimeInterval(-80 * 60))

        let secondStart = referenceNow.addingTimeInterval(-4 * 3600)
        let secondTranscript = """
        **Nora Lin** · 0:00
        Walk me through the first-run welcome state after a clean launch.

        **Owen Park** · 0:18
        Each section has concise guidance and zero unexpected dialogs.
        """
        let secondRecording = try PlaudRecording(
            id: secondMeetingRecordingID,
            name: secondMeetingTitle,
            start: secondStart,
            duration: 25 * 60
        )
        _ = try database.save(recording: secondRecording, transcript: secondTranscript)
        let secondEvent = CalendarEvent(
            calendarItemExternalID: "qa-event-onboarding-flow",
            calendarID: "qa-calendar-team",
            calendarTitle: "Team",
            title: secondMeetingTitle,
            start: secondStart,
            end: secondStart.addingTimeInterval(25 * 60),
            attendees: ["Owen Park"],
            participants: [CalendarParticipant(email: owen.email, name: owen.name)],
            ownerEmails: [ownerEmail],
            ownerName: ownerName
        )
        try await database.link(noteID: secondMeetingID, to: secondEvent, kind: .manual)
        try database.updateCard(
            secondMeetingID,
            description: "First-run checklist and empty-state copy review",
            icon: .lucide("sparkles", color: .green)
        )
        _ = try await database.setSummary(
            id: secondMeetingID,
            markdown: """
            ## Summary
            - Reviewed onboarding flow from first launch through meeting navigation.
            - Confirmed clear empty states across Meetings and Promises.
            """,
            at: referenceNow.addingTimeInterval(-3 * 3600)
        )
        try database.notesModel.setBody("Check keyboard focus order in onboarding screens.", for: secondMeetingID, at: referenceNow.addingTimeInterval(-3 * 3600))

        let thirdStart = referenceNow.addingTimeInterval(-26 * 3600)
        let thirdTranscript = """
        **Liam Brooks** · 0:00
        Our support team is ready for the Q4 rollout window next month.

        **Nora Lin** · 0:30
        Great. I will review the support runbook and confirm escalation contacts.
        """
        let thirdRecording = try PlaudRecording(
            id: thirdMeetingRecordingID,
            name: thirdMeetingTitle,
            start: thirdStart,
            duration: 40 * 60
        )
        _ = try database.save(recording: thirdRecording, transcript: thirdTranscript)
        let thirdEvent = CalendarEvent(
            calendarItemExternalID: "qa-event-harbor-sync",
            calendarID: "qa-calendar-partners",
            calendarTitle: "Partners",
            title: thirdMeetingTitle,
            start: thirdStart,
            end: thirdStart.addingTimeInterval(40 * 60),
            attendees: ["Liam Brooks"],
            participants: [CalendarParticipant(email: liam.email, name: liam.name)],
            ownerEmails: [ownerEmail],
            ownerName: ownerName
        )
        try await database.link(noteID: thirdMeetingID, to: thirdEvent, kind: .manual)
        try database.updateCard(
            thirdMeetingID,
            description: "Q4 roadmap milestones and support handoff",
            icon: .lucide("calendar", color: .purple)
        )
        _ = try await database.setSummary(
            id: thirdMeetingID,
            markdown: """
            ## Summary
            - Aligned with Harbor Works on Q4 milestone dates and support readiness.
            """,
            at: referenceNow.addingTimeInterval(-25 * 3600)
        )
        try database.notesModel.setBody("Follow up on support runbook escalation table.", for: thirdMeetingID, at: referenceNow.addingTimeInterval(-25 * 3600))

        let promiseTime = referenceNow.addingTimeInterval(-75 * 60)
        _ = try database.createPromise(
            PromiseDraft(
                title: primaryPromiseTitle,
                description: "Include final screenshots and copy sign-off for the autumn release.",
                status: .todo,
                direction: .owe,
                personID: owen.id,
                personName: owen.name,
                dueDate: dayString(referenceNow.addingTimeInterval(2 * 86_400)),
                dueText: "by Friday",
                cardID: primaryMeetingID,
                quote: "I will send the updated onboarding checklist to you by Friday afternoon.",
                quoteAt: 45
            ),
            by: .owner,
            at: promiseTime,
            id: primaryPromiseID
        )
        _ = try database.createPromise(
            PromiseDraft(
                title: secondPromiseTitle,
                description: "Draft highlights covering reliability and workflow improvements.",
                status: .todo,
                direction: .owed,
                personID: maya.id,
                personName: maya.name,
                dueDate: dayString(referenceNow.addingTimeInterval(1 * 86_400)),
                dueText: "tomorrow morning",
                cardID: primaryMeetingID,
                quote: "All build checks are green. I will share the release notes draft tomorrow morning.",
                quoteAt: 70
            ),
            by: .owner,
            at: promiseTime.addingTimeInterval(60),
            id: secondPromiseID
        )
        _ = try database.createPromise(
            PromiseDraft(
                title: thirdPromiseTitle,
                description: "Confirm escalation contacts and response targets with Harbor Works.",
                status: .inProgress,
                direction: .owe,
                personID: liam.id,
                personName: liam.name,
                dueDate: dayString(referenceNow.addingTimeInterval(4 * 86_400)),
                dueText: "next week",
                cardID: thirdMeetingID
            ),
            by: .owner,
            at: referenceNow.addingTimeInterval(-24 * 3600),
            id: thirdPromiseID
        )
    }

    private static func dayString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = QAVerificationConfiguration.referenceTimeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

// MARK: - Readiness & Build Identity

public struct QAReadinessRecord: Codable, Equatable, Sendable {
    public let app: String
    public let bundleIdentifier: String
    public let version: String
    public let build: String
    public let commit: String
    public let pid: Int32
    public let readyAt: String

    public init(app: String, bundleIdentifier: String, version: String, build: String, commit: String, pid: Int32, readyAt: String) {
        self.app = app
        self.bundleIdentifier = bundleIdentifier
        self.version = version
        self.build = build
        self.commit = commit
        self.pid = pid
        self.readyAt = readyAt
    }

    public static func make(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        pid: Int32 = getpid(),
        readyAt: Date = Date()
    ) -> QAReadinessRecord {
        let appName = (infoDictionary?["CFBundleDisplayName"] as? String)
            ?? (infoDictionary?["CFBundleName"] as? String)
            ?? "Since Dev"
        let version = (infoDictionary?["CFBundleShortVersionString"] as? String) ?? ""
        let build = (infoDictionary?["CFBundleVersion"] as? String) ?? ""
        let commit = (infoDictionary?[QAVerificationConfiguration.buildCommitInfoKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return QAReadinessRecord(
            app: appName,
            bundleIdentifier: bundleIdentifier ?? "",
            version: version,
            build: build,
            commit: commit,
            pid: pid,
            readyAt: AppDatabase.timestamp(readyAt)
        )
    }

    public func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

// MARK: - Isolated QA Session Container

/// Owns the completely isolated QA state and verifies no system services are instantiated.
@MainActor @Observable public final class QAVerificationSession {
    public let configuration: QAVerificationConfiguration
    public let defaults: QAIsolatedUserDefaults
    public let database: AppDatabase
    public let lease: AgentInstanceLock
    public let agent: AgentConnection
    public let calendars: CalendarModel
    public let general: GeneralSettingsModel
    public let profile: OwnerProfileModel
    public let model: AppModel
    public let people: PeopleModel
    public let promises: PromisesModel
    public let companies: CompaniesModel

    public private(set) var isSeeded = false
    public private(set) var seedError: String?
    public private(set) var readinessWritten = false

    public init(configuration: QAVerificationConfiguration) throws {
        try configuration.prepareDirectory()
        self.configuration = configuration

        let defaults = QAIsolatedUserDefaults(fileURL: configuration.preferencesURL)
        defaults.set("UTC", forKey: GeneralSettingsModel.timeZoneKey)
        defaults.set(TimeFormat.twentyFourHour.rawValue, forKey: GeneralSettingsModel.timeFormatKey)
        defaults.set(AppAppearance.light.rawValue, forKey: GeneralSettingsModel.appearanceKey)
        self.defaults = defaults

        let lease = try AgentInstanceLock(directory: configuration.directory)
        self.lease = lease
        let agent = AgentConnection(lease: lease)
        self.agent = agent

        let database = try AppDatabase(
            url: configuration.databaseURL,
            instanceLock: lease,
            profileColor: { .blue }
        )
        self.database = database

        let clock = QAFixedCalendarClock(now: configuration.referenceNow, timeZone: QAVerificationConfiguration.referenceTimeZone)
        let calendars = CalendarModel(
            source: QADisabledCalendarSource(),
            preferences: CalendarPreferences(defaults: defaults),
            clock: clock,
            loaded: false
        )
        self.calendars = calendars

        let general = GeneralSettingsModel(defaults: defaults, login: QADisabledLoginItemController()) { name in
            NSApp?.appearance = name.flatMap(NSAppearance.init(named:))
        }
        self.general = general

        let profile = OwnerProfileModel(contactsName: nil, accountName: { "" })
        self.profile = profile

        let feedPreferences = DefaultsFeedPreferences(defaults: defaults, now: configuration.referenceNow)
        let fixedNow = configuration.referenceNow
        let fixedZone = QAVerificationConfiguration.referenceTimeZone
        let faviconStore = FaviconStore(
            transport: QADisabledFaviconTransport(),
            directory: configuration.faviconsDirectory,
            now: { fixedNow }
        )
        let model = AppModel(
            source: QADisabledPlaudSource(),
            databaseResult: .success(database),
            preferences: feedPreferences,
            timeZone: fixedZone,
            now: { fixedNow },
            databaseOpener: { database },
            recordings: nil,
            recordingSettings: nil,
            includeLiveRecordingSettings: false,
            defaults: defaults,
            faviconStore: faviconStore,
            disablesBackgroundWork: true
        )
        model.configureStaticSession(calendars: calendars, general: general)
        self.model = model

        let people = PeopleModel(store: InMemoryPeopleStore(), timeZone: fixedZone, now: { fixedNow }, followsDatabase: true)
        self.people = people
        let promises = PromisesModel(store: InMemoryPromisesStore(), people: people, ownerName: QAVerificationFixtures.ownerName,
                                     timeZone: fixedZone, now: { fixedNow }, followsDatabase: true)
        promises.profile = profile
        self.promises = promises
        self.companies = CompaniesModel(store: InMemoryCompaniesStore(), people: people, timeZone: fixedZone, now: { fixedNow }, followsDatabase: true)

        agent.serve { [weak model] request in
            guard let model else {
                throw AgentChannelError(code: "open_since", message: "\(AppIdentity.displayName) is closing.")
            }
            return try await model.respondToAgent(request, calendars: calendars)
        }
    }

    public func seedIfNeeded() async throws {
        guard !isSeeded else { return }
        try await QAVerificationFixtures.seed(database: database, referenceNow: configuration.referenceNow)
        isSeeded = true
    }

    public static func open(configuration: QAVerificationConfiguration) async throws -> QAVerificationSession {
        let session = try QAVerificationSession(configuration: configuration)
        try await session.seedIfNeeded()
        return session
    }

    public func recordReadinessIfNeeded(infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
                                        bundleIdentifier: String? = Bundle.main.bundleIdentifier) {
        guard !readinessWritten else { return }
        let record = QAReadinessRecord.make(infoDictionary: infoDictionary, bundleIdentifier: bundleIdentifier)
        do {
            try record.write(to: configuration.readinessURL)
            readinessWritten = true
        } catch {
            seedError = error.localizedDescription
        }
    }
}

/// SwiftUI background observer that writes `ready.json` only after the main `NSWindow`
/// is visible and the seeded meetings feed has loaded.
public struct QAReadinessObserver: View {
    let session: QAVerificationSession
    @State private var windowVisible = false

    public init(session: QAVerificationSession) {
        self.session = session
    }

    public var body: some View {
        QAWindowVisibilityProbe(isVisible: $windowVisible)
            .allowsHitTesting(false)
            .onChange(of: readinessReady, initial: true) { _, ready in
                guard ready else { return }
                session.recordReadinessIfNeeded()
            }
    }

    private var readinessReady: Bool {
        windowVisible && session.isSeeded && session.model.feedLoaded && !session.model.feedItems.isEmpty
    }
}

private struct QAWindowVisibilityProbe: NSViewRepresentable {
    @Binding var isVisible: Bool

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onVisibilityChange = { visible in
            if isVisible != visible { isVisible = visible }
        }
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.onVisibilityChange = { visible in
            if isVisible != visible { isVisible = visible }
        }
        view.evaluate()
    }

    static func dismantleNSView(_ view: ProbeView, coordinator: ()) {
        view.detach()
    }

    final class ProbeView: NSView {
        var onVisibilityChange: ((Bool) -> Void)?
        private weak var observedWindow: NSWindow?
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let window else { return }
            observedWindow = window
            let center = NotificationCenter.default
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification, NSWindow.didExposeNotification] {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    self?.evaluate()
                })
            }
            DispatchQueue.main.async { [weak self] in self?.evaluate() }
        }

        func evaluate() {
            guard let window = observedWindow ?? self.window else { return }
            if window.isVisible {
                onVisibilityChange?(true)
            }
        }

        func detach() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            observedWindow = nil
        }

        deinit { detach() }
    }
}
#endif
