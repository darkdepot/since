import XCTest
import GRDB
import SwiftUI
import SinceMeetings
@testable import SinceKit

@MainActor final class SinceRenameTests: XCTestCase {
    private let home = FileManager.default.homeDirectoryForCurrentUser
    private static let oldApp = "me" + "et"
    private static let oldAppCap = "Me" + "et"
    private static let oldEngine = "whi" + "spr"
    private static let oldStore = "local" + "calls"

    private func appRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SinceKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // SinceKit
            .deletingLastPathComponent() // Since
    }

    private func defaultsSuite() -> (UserDefaults, String) {
        let name = "SincePermanentNames-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return (defaults, name)
    }

    private func hasOldProductName(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains(Self.oldEngine) || lower.contains(Self.oldStore) {
            return true
        }
        let stripped = lower
            .replacingOccurrences(of: "meetings", with: "")
            .replacingOccurrences(of: "meeting", with: "")
            .replacingOccurrences(of: "google " + Self.oldApp, with: "")
            .replacingOccurrences(of: "google" + Self.oldApp, with: "")
        return stripped.contains(Self.oldApp)
    }

    // MARK: 1. Frozen UUIDv5 namespaces and deterministic recording note IDs

    func testFrozenNamespacesAndLocalRecordingNoteIDMatchControlVectors() throws {
        XCTAssertEqual(AppDatabase.plaudNamespace.uuidString, "8C9276B7-72CB-5C03-9B2C-CC88DC1762A9")
        XCTAssertEqual(AppDatabase.personNamespace.uuidString, "D8B5AF61-8AAF-5044-99B8-139E265C6FB9")
        XCTAssertEqual(AppDatabase.labelNamespace.uuidString, "0A930C17-C918-531F-87AA-B8FB49FC0115")
        XCTAssertEqual(AppDatabase.spaceNamespace.uuidString, "637499AF-FFEA-5DDC-8923-95111CB851F3")

        let sampleRecording = try XCTUnwrap(UUID(uuidString: "11111111-2222-4333-8444-555555555555"))
        let expectedNoteID = try XCTUnwrap(UUID(uuidString: "18815897-E6C7-575B-B448-5A082DBACEF8"))

        XCTAssertEqual(RecordingNote.prefix, "local:")
        XCTAssertEqual(RecordingNote.uuidStartIndex, 7)
        XCTAssertEqual(RecordingNote.source(sampleRecording), "local:11111111-2222-4333-8444-555555555555")
        XCTAssertEqual(RecordingNote.recordingID(RecordingNote.source(sampleRecording)), sampleRecording)
        XCTAssertEqual(RecordingNote.id(sampleRecording), expectedNoteID)
        XCTAssertEqual(AppDatabase.noteID(for: "local:11111111-2222-4333-8444-555555555555"), expectedNoteID)

        // PLAUD IDs continue to hash directly under the frozen plaudNamespace.
        XCTAssertEqual(
            AppDatabase.noteID(for: "plaud-sample-id"),
            AppDatabase.uuidV5(namespace: AppDatabase.plaudNamespace, name: "plaud-sample-id")
        )
        // Derived person, label, and space IDs stay stable against the frozen namespaces.
        XCTAssertEqual(
            AppDatabase.personID(for: "nora@northstar-labs.example"),
            AppDatabase.uuidV5(namespace: AppDatabase.personNamespace, name: "nora@northstar-labs.example")
        )
        XCTAssertEqual(
            AppDatabase.personalSpaceID,
            AppDatabase.uuidV5(namespace: AppDatabase.spaceNamespace, name: "personal")
        )
    }

    func testArchiveCandidatesExcludeMergeTargetsUsingLocalPrefixLength() async throws {
        let db = try AppDatabase(url: nil)
        let kept = UUID()
        let merged = UUID()
        let now = calendarDate("2026-12-20T10:00:00Z")
        for rec in [kept, merged] {
            try await db.beginRecording(rec, for: nil, at: now, callApp: "Zoom")
            try await db.attachRecording(rec)
            try await db.updateRecording(rec, status: .ready, seconds: 60, text: "**Nora** · 0:00\nHello\n")
        }
        try await db.writer.write { conn in
            try conn.execute(
                sql: "INSERT INTO recordingEdits(operation, kind, source, target, cutUS, people) VALUES (?, 'merge', ?, ?, 0, ?)",
                arguments: [UUID().uuidString, kept.uuidString, merged.uuidString, Data()]
            )
        }
        let candidates = try await db.nextArchiveSyncCandidates(accountHash: "acct-test-hash")
        let candidateIDs = Set(candidates.map(\.noteID))
        XCTAssertTrue(candidateIDs.contains(RecordingNote.id(kept)))
        XCTAssertFalse(candidateIDs.contains(RecordingNote.id(merged)), "Merge target must be excluded via substr(plaudID, RecordingNote.uuidStartIndex)")
    }

    // MARK: 2. iCloud SyncMeetingContent uses the permanent `app` wire key

    func testSyncMeetingContentUsesAppWireKeyAndRejectsLegacyKey() throws {
        let content = SyncMeetingContent(
            format: SyncMeetingFormat.current,
            minReader: SyncMeetingFormat.legacy,
            app: ["notes": [["id": .string("n1")]]],
            recording: nil
        )
        let jsonData = try content.canonicalJSON()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        XCTAssertNotNil(object["app"], "SyncMeetingContent must encode the app wire key")
        XCTAssertNil(object[Self.oldApp], "SyncMeetingContent must not emit the old wire key")

        let (compressed, sha256) = try content.compressed()
        let decoded = try SyncMeetingContent.decompress(compressed, expectedSHA256: sha256)
        XCTAssertEqual(decoded, content)

        // Legacy payload using the old key instead of `app` must fail to decode.
        let legacyJSON = #"{"format":2,"minReader":1,"\#(Self.oldApp)":{"notes":[]}}"#
        XCTAssertThrowsError(try JSONDecoder().decode(SyncMeetingContent.self, from: Data(legacyJSON.utf8)))
    }

    // MARK: 3. Permanent Since identities, directories, preferences, and clean install

    func testReleaseAndDebugUsePermanentSinceDirectoriesAndBundleIdentifiers() throws {
        let releaseData = AppIdentity.dataDirectory(forBundleIdentifier: "io.darkdepot.since")
        let devData = AppIdentity.dataDirectory(forBundleIdentifier: "io.darkdepot.since.dev")
        XCTAssertEqual(releaseData.path, home.appendingPathComponent("Library/Application Support/Since").path)
        XCTAssertEqual(devData.path, home.appendingPathComponent("Library/Application Support/Since Dev").path)

        XCTAssertEqual(AppIdentity.displayName(forDataDirectory: releaseData), "Since")
        XCTAssertEqual(AppIdentity.displayName(forDataDirectory: devData), "Since Dev")

        XCTAssertTrue(AppIdentity.voiceNamingEnabled(forBundleIdentifier: "io.darkdepot.since"))
        XCTAssertTrue(AppIdentity.voiceNamingEnabled(forBundleIdentifier: "io.darkdepot.since.dev"))
        XCTAssertFalse(AppIdentity.voiceNamingEnabled(forBundleIdentifier: nil))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let releaseDir = root.appendingPathComponent("Since", isDirectory: true)
        let devDir = root.appendingPathComponent("Since Dev", isDirectory: true)
        try FileManager.default.createDirectory(at: releaseDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: devDir, withIntermediateDirectories: true)

        XCTAssertEqual(
            RecordingSettings.root(bundleID: "io.darkdepot.since", data: releaseDir)?.standardizedFileURL.path,
            releaseDir.appendingPathComponent("Recordings").standardizedFileURL.path
        )
        XCTAssertEqual(
            RecordingSettings.root(bundleID: "io.darkdepot.since.dev", data: devDir)?.standardizedFileURL.path,
            devDir.appendingPathComponent("Recordings").standardizedFileURL.path
        )
        XCTAssertNil(RecordingSettings.root(bundleID: "io.darkdepot.since", data: devDir))
        XCTAssertNil(RecordingSettings.root(bundleID: "io.darkdepot.since.dev", data: releaseDir))
    }

    func testSinceAppBundledHelpersResolvePermanentDataDirectories() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        for (appName, bundleID, expectedFolder, expectedDisplay) in [
            ("Since.app", "io.darkdepot.since", "Since", "Since"),
            ("Since Dev.app", "io.darkdepot.since.dev", "Since Dev", "Since Dev")
        ] {
            let app = root.appendingPathComponent(appName, isDirectory: true)
            let helper = app.appendingPathComponent("Contents/Helpers/since-mcp")
            try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: helper)
            let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": bundleID], format: .xml, options: 0)
            try plist.write(to: app.appendingPathComponent("Contents/Info.plist"))

            let resolved = AppIdentity.dataDirectory(forExecutable: helper)
            XCTAssertEqual(resolved.path, home.appendingPathComponent("Library/Application Support/\(expectedFolder)").path)
            XCTAssertEqual(AppIdentity.displayName(forDataDirectory: resolved), expectedDisplay)
        }
    }

    func testCleanInstallCreatesOnlySinceFoldersFilesKeysAndSchemas() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SinceCleanInstall-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let appDir = root.appendingPathComponent(AppIdentity.releaseDataDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)

        // 1. Initialize clean app database, agent lock, and engine store under Since/Recordings.
        let lease = try AgentInstanceLock(directory: appDir)
        let dbURL = appDir.appendingPathComponent(AppIdentity.databaseFileName)
        let db = try AppDatabase(url: dbURL, instanceLock: lease)
        let recordingRoot = try XCTUnwrap(RecordingSettings.root(bundleID: AppIdentity.releaseBundleIdentifier, data: appDir))
        let engineDir = try EngineDirectory(root: recordingRoot)
        let store = try await MeetingStore.open(in: engineDir)

        let recID = UUID()
        let now = calendarDate("2026-12-27T10:00:00Z")
        try await db.beginRecording(recID, for: nil, at: now, callApp: "Zoom")
        try await db.attachRecording(recID)

        // 2. Exercise clean UserDefaults writes across every preference model.
        let (defaults, suiteName) = defaultsSuite()
        let general = GeneralSettingsModel(defaults: defaults, login: FakeLoginController(), iCloudSyncAvailable: true)
        general.summaryPrompt = SummaryPresentation.defaultPrompt
        general.timeFormat = .twelveHour
        general.timeZoneIdentifier = "Etc/GMT-8"
        general.appearance = .dark
        general.iCloudSyncEnabled = true
        general.disableICloudSync(reason: "Sync paused")

        let calendarPrefs = CalendarPreferences(defaults: defaults)
        calendarPrefs.disabledIDs = ["cal-disabled"]
        calendarPrefs.lastReconcile = now
        calendarPrefs.reconcileFailure = SyncFailure(message: "Timeout", date: now)

        let feedPrefs = DefaultsFeedPreferences(defaults: defaults, now: now)
        feedPrefs.lastSync = now
        feedPrefs.lastFullScan = now
        feedPrefs.automaticSync = false
        feedPrefs.hasConnected = true
        feedPrefs.plaudEnabled = false
        feedPrefs.plaudFailure = SyncFailure(message: "Error", date: now)

        let recordingPrefs = RecordingPreferences(defaults: defaults)
        recordingPrefs.microphoneUID = "mic-1"
        recordingPrefs.outputUID = "out-1"
        recordingPrefs.meetingReminders = false
        recordingPrefs.callDetection = false
        recordingPrefs.stopAutomatically = false

        let recentIcons = RecentIcons(defaults: defaults, isEmojiRenderable: { _ in true })
        recentIcons.selectIcon("calendar")
        recentIcons.selectEmoji("📝")

        let spaces = SpacesModel.app(settings: defaults)
        spaces.inboxNewestFirst = false
        defaults.set(true, forKey: DSNoteSidebarMetrics.storageKey)

        let persistedKeys = Array((defaults.persistentDomain(forName: suiteName) ?? [:]).keys).sorted()
        XCTAssertFalse(persistedKeys.isEmpty)
        for key in persistedKeys {
            XCTAssertFalse(hasOldProductName(key), "Preference key contains old product name: \(key)")
        }

        // 3. Verify all created files and folders on disk contain no old names.
        let fm = FileManager.default
        let paths = try XCTUnwrap(fm.subpathsOfDirectory(atPath: root.path))
        XCTAssertTrue(paths.contains("Since/since.sqlite"))
        XCTAssertTrue(paths.contains("Since/agent.lock"))
        XCTAssertTrue(paths.contains("Since/Recordings/recordings.sqlite"))
        XCTAssertTrue(paths.contains("Since/Recordings/meetings.lock"))
        for path in paths {
            XCTAssertFalse(hasOldProductName(path), "Created path contains old product name: \(path)")
        }

        // 4. Verify all SQLite table names and schema DDL in both databases contain no old names.
        let appSchema = try await db.writer.read { conn in
            try Row.fetchAll(conn, sql: "SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL")
                .map { ($0["type"] as String, $0["name"] as String, $0["sql"] as String) }
        }
        XCTAssertFalse(appSchema.isEmpty)
        for (type, name, sql) in appSchema {
            XCTAssertFalse(hasOldProductName(name), "App DB \(type) name contains old product name: \(name)")
            XCTAssertFalse(hasOldProductName(sql), "App DB \(type) \(name) DDL contains old product name: \(sql)")
        }
        let storedPlaudID = try XCTUnwrap(db.note(RecordingNote.id(recID))?.plaudID)
        XCTAssertTrue(storedPlaudID.hasPrefix("local:"))
        XCTAssertFalse(hasOldProductName(storedPlaudID))

        try await store.close()
        let engineDB = try DatabaseQueue(path: recordingRoot.appendingPathComponent(EngineDirectory.databaseFileName).path)
        let engineSchema: [(String, String, String)] = try await engineDB.read { conn in
            try Row.fetchAll(conn, sql: "SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL")
                .map { ($0["type"] as String, $0["name"] as String, $0["sql"] as String) }
        }
        XCTAssertFalse(engineSchema.isEmpty)
        for (type, name, sql) in engineSchema {
            XCTAssertFalse(hasOldProductName(name), "Engine DB \(type) name contains old product name: \(name)")
            XCTAssertFalse(hasOldProductName(sql), "Engine DB \(type) \(name) DDL contains old product name: \(sql)")
        }
        let splitSQL = try XCTUnwrap(engineSchema.first(where: { $0.1 == "splitJournal" })?.2)
        XCTAssertTrue(splitSQL.contains("'pending-app'"), "splitJournal CHECK constraint must use pending-app: \(splitSQL)")

        try engineDB.close()
        try db.writer.close()
    }

    func testSummaryPromptUsesSinceDefaultWithoutLegacyFallback() {
        let (fresh, _) = defaultsSuite()
        let freshSettings = GeneralSettingsModel(defaults: fresh, login: FakeLoginController())
        XCTAssertTrue(freshSettings.summaryPrompt.contains("Since MCP"))
        XCTAssertFalse(freshSettings.summaryPrompt.contains(Self.oldAppCap + " MCP"))
        XCTAssertFalse(freshSettings.canResetSummaryPrompt)

        // Writing under the old prefixed key is ignored; only the unprefixed key is read.
        let (oldKeyDefaults, _) = defaultsSuite()
        oldKeyDefaults.set("Custom from old key", forKey: Self.oldApp + "SummaryPrompt")
        let fromOld = GeneralSettingsModel(defaults: oldKeyDefaults, login: FakeLoginController())
        XCTAssertEqual(fromOld.summaryPrompt, SummaryPresentation.defaultPrompt)

        // Owner-customized prompt under the current key is preserved verbatim.
        let (customDefaults, _) = defaultsSuite()
        let custom = "Summarize {title} in concise bullet points."
        customDefaults.set(custom, forKey: GeneralSettingsModel.summaryPromptKey)
        let customSettings = GeneralSettingsModel(defaults: customDefaults, login: FakeLoginController())
        XCTAssertEqual(customSettings.summaryPrompt, custom)
        XCTAssertTrue(customSettings.canResetSummaryPrompt)
    }

    func testNoNewDatabaseMigrationAndRoundTripPreservesMeetings() throws {
        XCTAssertEqual(AppDatabase.latestMigration, expectedLatestAppMigrationID)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(AppIdentity.databaseFileName)

        let existingID: UUID
        do {
            let db = try AppDatabase(url: url)
            let existing = try XCTUnwrap(db.save(recording: syntheticRecord("old-1", "2026-12-20T09:00:00"), transcript: "Existing recording"))
            existingID = existing.id
            try db.notesModel.setBody("Old notes", for: existingID)
        }

        let newID: UUID
        do {
            let db = try AppDatabase(url: url)
            XCTAssertFalse(db.wasCreated)
            XCTAssertEqual(try db.note(existingID)?.transcript, "Existing recording")
            let added = try XCTUnwrap(db.save(recording: syntheticRecord("new-2", "2026-12-27T10:00:00"), transcript: "Created in Since"))
            newID = added.id
        }

        let reopened = try AppDatabase(readOnlyAt: url)
        XCTAssertEqual(try reopened.note(existingID)?.transcript, "Existing recording")
        XCTAssertEqual(try reopened.note(newID)?.transcript, "Created in Since")
    }

    // MARK: 4. Agent configuration, project settings, Info.plist, and source audit

    func testAgentServerPluginAndProjectConfigurationUseSinceNameAndPaths() throws {
        let db = try AppDatabase(url: nil)
        let server = MCPServer(database: db)
        let wire = try XCTUnwrap(server.handle(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#))
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any])
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        let serverInfo = try XCTUnwrap(result["serverInfo"] as? [String: Any])
        XCTAssertEqual(serverInfo["name"] as? String, "since")

        let standaloneOld = try NSRegularExpression(pattern: "(?<![A-Za-z])" + Self.oldAppCap + "(?![A-Za-z])")
        func hasStandaloneOld(_ text: String) -> Bool {
            let ns = text as NSString
            return standaloneOld.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil
        }
        let instructions = try XCTUnwrap(result["instructions"] as? String)
        XCTAssertFalse(hasStandaloneOld(instructions), "MCP instructions must not contain old product name")
        for tool in MCPServer.tools {
            let name = try XCTUnwrap(tool["name"] as? String)
            let description = try XCTUnwrap(tool["description"] as? String)
            XCTAssertFalse(hasStandaloneOld(description), "MCP tool \(name) description must not contain old product name")
        }

        let root = appRoot()
        let plistData = try Data(contentsOf: root.appendingPathComponent("SinceApp/Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
        XCTAssertEqual(plist["CFBundleDisplayName"] as? String, "$(PRODUCT_NAME)")
        XCTAssertEqual(plist["CFBundleName"] as? String, "$(PRODUCT_NAME)")
        for key in ["NSMicrophoneUsageDescription", "NSAudioCaptureUsageDescription", "NSCalendarsFullAccessUsageDescription"] {
            let value = try XCTUnwrap(plist[key] as? String)
            XCTAssertTrue(value.contains("Since"), key)
            XCTAssertFalse(value.contains(Self.oldAppCap), key)
        }
        let utTypes = try XCTUnwrap(plist["UTExportedTypeDeclarations"] as? [[String: Any]])
        XCTAssertEqual(utTypes.first?["UTTypeIdentifier"] as? String, "io.darkdepot.since.reorder-row")
        XCTAssertEqual(utTypes.first?["UTTypeDescription"] as? String, "Since list row")

        let pbxproj = try String(contentsOf: root.appendingPathComponent("Since.xcodeproj/project.pbxproj"), encoding: .utf8)
        XCTAssertTrue(pbxproj.contains(#"PRODUCT_BUNDLE_IDENTIFIER = io.darkdepot.since.dev; PRODUCT_MODULE_NAME = SinceApp; PRODUCT_NAME = "Since Dev";"#))
        XCTAssertTrue(pbxproj.contains(#"PRODUCT_BUNDLE_IDENTIFIER = io.darkdepot.since; PRODUCT_MODULE_NAME = SinceApp; PRODUCT_NAME = Since;"#))
        XCTAssertTrue(pbxproj.contains(#"PRODUCT_BUNDLE_IDENTIFIER = io.darkdepot.since.tests;"#))
        XCTAssertTrue(pbxproj.contains(#"PRODUCT_BUNDLE_IDENTIFIER = io.darkdepot.since.uitests;"#))
        XCTAssertTrue(pbxproj.contains(#"TEST_HOST = "$(BUILT_PRODUCTS_DIR)/Since Dev.app/Contents/MacOS/Since Dev";"#))
        XCTAssertTrue(pbxproj.contains(#"TEST_HOST = "$(BUILT_PRODUCTS_DIR)/Since.app/Contents/MacOS/Since";"#))
        XCTAssertTrue(pbxproj.contains(#"name = "since-mcp";"#))
        XCTAssertTrue(pbxproj.contains(#"productName = "since-mcp";"#))
        XCTAssertTrue(pbxproj.contains(#"name = "Embed since-mcp";"#))
        XCTAssertFalse(pbxproj.contains(Self.oldApp + "-mcp"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("since-mcp/main.swift").path))

        let appSwift = try String(contentsOf: root.appendingPathComponent("SinceApp/SinceApp.swift"), encoding: .utf8)
        XCTAssertTrue(appSwift.contains(#"Window("Since", id: "main")"#))
        XCTAssertFalse(appSwift.contains("Window(\"" + Self.oldAppCap + "\", id: \"main\")"))
    }

    func testAgentPluginConfigurationUsesSinceNameAndPaths() throws {
        let root = appRoot()
        let agentRoot = root.appendingPathComponent("agent")
        XCTAssertTrue(FileManager.default.fileExists(atPath: agentRoot.path), "App/agent plugin files must exist")

        let mcpData = try Data(contentsOf: agentRoot.appendingPathComponent("claude-plugin/.mcp.json"))
        let mcpJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: mcpData) as? [String: Any])
        let servers = try XCTUnwrap(mcpJSON["mcpServers"] as? [String: Any])
        XCTAssertNil(servers[Self.oldApp])
        let sinceServer = try XCTUnwrap(servers["since"] as? [String: Any])
        XCTAssertEqual(sinceServer["command"] as? String, "/Applications/Since.app/Contents/Helpers/since-mcp")

        let pluginJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: agentRoot.appendingPathComponent("claude-plugin/.claude-plugin/plugin.json"))) as? [String: Any])
        XCTAssertEqual(pluginJSON["name"] as? String, "since")
        XCTAssertFalse((pluginJSON["description"] as? String ?? "").contains(Self.oldAppCap))

        let marketJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: agentRoot.appendingPathComponent(".claude-plugin/marketplace.json"))) as? [String: Any])
        XCTAssertEqual(marketJSON["name"] as? String, "since-local")
        XCTAssertEqual((marketJSON["owner"] as? [String: Any])?["name"] as? String, "Since")
    }

    func testNoOldProductNamesRemainInAppSources() throws {
        let root = appRoot()
        let wordOldApp = try NSRegularExpression(pattern: "(?<![A-Za-z])" + Self.oldAppCap + "(?![A-Za-z])")
        let strRegex = try NSRegularExpression(pattern: #""(?:\\.|[^"\\])*""#)
        var violations: [String] = []
        let fm = FileManager.default
        for subdir in ["SinceApp", "SinceKit/Sources", "since-mcp"] {
            let dir = root.appendingPathComponent(subdir)
            let enumerator = try XCTUnwrap(fm.enumerator(at: dir, includingPropertiesForKeys: nil), "Missing source directory \(subdir)")
            var scannedCount = 0
            for case let file as URL in enumerator where file.pathExtension == "swift" {
                scannedCount += 1
                let text = try String(contentsOf: file, encoding: .utf8)
                let filename = file.lastPathComponent
                for forbidden in [Self.oldApp + "-mcp", "open_" + Self.oldApp, Self.oldApp + "_starting", Self.oldEngine, Self.oldStore] {
                    XCTAssertFalse(text.lowercased().contains(forbidden), "Old token \(forbidden) found in \(filename)")
                }
                for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("//") || trimmed.hasPrefix("/*") || trimmed.hasPrefix("*") { continue }
                    let codePart = line.components(separatedBy: "//").first ?? line
                    guard codePart.contains("\"") else { continue }
                    let ns = codePart as NSString
                    for match in strRegex.matches(in: codePart, range: NSRange(location: 0, length: ns.length)) {
                        let literal = ns.substring(with: match.range)
                        let litNS = literal as NSString
                        if wordOldApp.firstMatch(in: literal, range: NSRange(location: 0, length: litNS.length)) != nil {
                            if literal.contains("Google " + Self.oldAppCap) { continue }
                            violations.append("\(filename):\(index + 1): \(literal)")
                        }
                    }
                }
            }
            XCTAssertGreaterThan(scannedCount, 0, "Expected Swift sources under \(subdir)")
        }
        XCTAssertTrue(violations.isEmpty, "Unexpected old product strings:\n" + violations.joined(separator: "\n"))
    }
}
