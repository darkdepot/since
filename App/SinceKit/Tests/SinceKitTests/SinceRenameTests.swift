import XCTest
import SwiftUI
@testable import MeetKit

@MainActor final class SinceRenameTests: XCTestCase {
    private let home = FileManager.default.homeDirectoryForCurrentUser

    private func meetRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MeetKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // MeetKit
            .deletingLastPathComponent() // Meet
    }

    private func defaultsSuite() -> UserDefaults {
        let name = "SinceRename-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    // MARK: 1. Release and Debug keep existing storage folders, bundle IDs, and UserDefaults keys

    func testReleaseAndDebugKeepExistingDataDirectoriesAndDisplaySinceNames() throws {
        let releaseData = MeetApplication.dataDirectory(forBundleIdentifier: "io.darkdepot.meet")
        let devData = MeetApplication.dataDirectory(forBundleIdentifier: "io.darkdepot.meet.dev")
        XCTAssertEqual(releaseData.path, home.appendingPathComponent("Library/Application Support/Meet").path)
        XCTAssertEqual(devData.path, home.appendingPathComponent("Library/Application Support/Meet Dev").path)

        XCTAssertEqual(MeetApplication.displayName(forDataDirectory: releaseData), "Since")
        XCTAssertEqual(MeetApplication.displayName(forDataDirectory: devData), "Since Dev")

        XCTAssertTrue(MeetApplication.voiceNamingEnabled(forBundleIdentifier: "io.darkdepot.meet"))
        XCTAssertTrue(MeetApplication.voiceNamingEnabled(forBundleIdentifier: "io.darkdepot.meet.dev"))
        XCTAssertFalse(MeetApplication.voiceNamingEnabled(forBundleIdentifier: nil))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let releaseDir = root.appendingPathComponent("Meet", isDirectory: true)
        let devDir = root.appendingPathComponent("Meet Dev", isDirectory: true)
        try FileManager.default.createDirectory(at: releaseDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: devDir, withIntermediateDirectories: true)

        XCTAssertEqual(
            RecordingSettings.root(bundleID: "io.darkdepot.meet", data: releaseDir)?.standardizedFileURL.path,
            root.appendingPathComponent("LocalCalls").standardizedFileURL.path
        )
        XCTAssertEqual(
            RecordingSettings.root(bundleID: "io.darkdepot.meet.dev", data: devDir)?.standardizedFileURL.path,
            devDir.appendingPathComponent("Whispr").standardizedFileURL.path
        )
        XCTAssertNil(RecordingSettings.root(bundleID: "io.darkdepot.meet", data: devDir))
        XCTAssertNil(RecordingSettings.root(bundleID: "io.darkdepot.meet.dev", data: releaseDir))
    }

    func testSinceAppBundledHelpersResolveExistingDataDirectories() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        for (appName, bundleID, expectedFolder, expectedDisplay) in [
            ("Since.app", "io.darkdepot.meet", "Meet", "Since"),
            ("Since Dev.app", "io.darkdepot.meet.dev", "Meet Dev", "Since Dev")
        ] {
            let app = root.appendingPathComponent(appName, isDirectory: true)
            let helper = app.appendingPathComponent("Contents/Helpers/since-mcp")
            try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: helper)
            let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": bundleID], format: .xml, options: 0)
            try plist.write(to: app.appendingPathComponent("Contents/Info.plist"))

            let resolved = MeetApplication.dataDirectory(forExecutable: helper)
            XCTAssertEqual(resolved.path, home.appendingPathComponent("Library/Application Support/\(expectedFolder)").path)
            XCTAssertEqual(MeetApplication.displayName(forDataDirectory: resolved), expectedDisplay)
        }
    }

    func testExistingMeetUserDefaultsKeysArePreservedAndRead() throws {
        let defaults = defaultsSuite()
        let firstLaunch = calendarDate("2026-10-01T08:00:00Z")
        let lastSync = calendarDate("2026-10-02T09:00:00Z")
        let lastFullScan = calendarDate("2026-10-02T07:00:00Z")
        let lastReconcile = calendarDate("2026-10-02T09:30:00Z")

        defaults.set("Custom owner prompt for {title}", forKey: "meetSummaryPrompt")
        defaults.set(MeetTimeFormat.twelveHour.rawValue, forKey: "meetTimeFormat")
        defaults.set("Etc/GMT-8", forKey: "meetTimeZone")
        defaults.set(MeetAppearance.dark.rawValue, forKey: "meetAppearance")
        defaults.set(["cal-disabled"], forKey: "meetDisabledCalendarIDs")
        defaults.set(lastReconcile, forKey: "meetLastReconcile")
        defaults.set(firstLaunch, forKey: "meetFirstLaunch")
        defaults.set(lastSync, forKey: "meetLastSync")
        defaults.set(lastFullScan, forKey: "meetLastFullScan")
        defaults.set(false, forKey: "meetAutomaticSync")
        defaults.set("mic-uid-1", forKey: "meetRecordingMicrophoneUID")
        defaults.set("out-uid-2", forKey: "meetPlaybackOutputUID")
        defaults.set(false, forKey: "meetCallDetection")
        defaults.set(false, forKey: "meetStopAutomatically")
        defaults.set(["calendar"], forKey: "meetRecentLucideIcons")
        defaults.set(["📝"], forKey: "meetRecentEmojis")

        let general = GeneralSettingsModel(defaults: defaults, login: FakeLoginController())
        XCTAssertEqual(general.summaryPrompt, "Custom owner prompt for {title}")
        XCTAssertEqual(general.timeFormat, .twelveHour)
        XCTAssertEqual(general.timeZoneIdentifier, "Etc/GMT-8")
        XCTAssertEqual(general.appearance, .dark)

        let calendarPrefs = CalendarPreferences(defaults: defaults)
        XCTAssertEqual(calendarPrefs.disabledIDs, ["cal-disabled"])
        XCTAssertEqual(calendarPrefs.lastReconcile, lastReconcile)

        let feedPrefs = DefaultsFeedPreferences(defaults: defaults, now: calendarDate("2026-12-01T00:00:00Z"))
        XCTAssertEqual(feedPrefs.firstLaunch, firstLaunch)
        XCTAssertEqual(feedPrefs.lastSync, lastSync)
        XCTAssertEqual(feedPrefs.lastFullScan, lastFullScan)
        XCTAssertFalse(feedPrefs.automaticSync)

        let recordingPrefs = RecordingPreferences(defaults: defaults)
        XCTAssertEqual(recordingPrefs.microphoneUID, "mic-uid-1")
        XCTAssertEqual(recordingPrefs.outputUID, "out-uid-2")
        XCTAssertFalse(recordingPrefs.callDetection)
        XCTAssertFalse(recordingPrefs.stopAutomatically)

        let recentIcons = RecentIcons(defaults: defaults, isEmojiRenderable: { _ in true })
        XCTAssertEqual(recentIcons.icons, ["calendar"])
        XCTAssertEqual(recentIcons.emojis, ["📝"])
    }

    func testSummaryPromptUsesSinceDefaultWithoutOverwritingOwnerEdits() {
        // 1. Fresh defaults get the Since default prompt.
        let fresh = defaultsSuite()
        let freshSettings = GeneralSettingsModel(defaults: fresh, login: FakeLoginController())
        XCTAssertTrue(freshSettings.summaryPrompt.contains("Since MCP"))
        XCTAssertFalse(freshSettings.summaryPrompt.contains("Meet MCP"))
        XCTAssertFalse(freshSettings.canResetSummaryPrompt)

        // 2. Previously saved legacy Meet default upgrades in display without modifying defaults.
        let legacyDefaults = defaultsSuite()
        legacyDefaults.set(SummaryPresentation.legacyDefaultPrompt, forKey: "meetSummaryPrompt")
        let upgraded = GeneralSettingsModel(defaults: legacyDefaults, login: FakeLoginController())
        XCTAssertEqual(upgraded.summaryPrompt, SummaryPresentation.defaultPrompt)
        XCTAssertFalse(upgraded.canResetSummaryPrompt)
        XCTAssertEqual(legacyDefaults.string(forKey: "meetSummaryPrompt"), SummaryPresentation.legacyDefaultPrompt)

        // 3. Owner-customized prompt (even one mentioning Meet) is never overwritten.
        let customDefaults = defaultsSuite()
        let custom = "Summarize {title} from Meet MCP in bullet points."
        customDefaults.set(custom, forKey: "meetSummaryPrompt")
        let customSettings = GeneralSettingsModel(defaults: customDefaults, login: FakeLoginController())
        XCTAssertEqual(customSettings.summaryPrompt, custom)
        XCTAssertTrue(customSettings.canResetSummaryPrompt)
    }

    func testNoNewDatabaseMigrationAndRoundTripPreservesMeetings() throws {
        XCTAssertEqual(MeetDatabase.latestMigration, expectedLatestMeetMigrationID)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("meet.sqlite")

        let existingID: UUID
        do {
            let db = try MeetDatabase(url: url)
            let existing = try XCTUnwrap(db.save(recording: syntheticRecord("old-1", "2026-12-20T09:00:00"), transcript: "Existing recording"))
            existingID = existing.id
            try db.notesModel.setBody("Old notes", for: existingID)
        }

        let newID: UUID
        do {
            let db = try MeetDatabase(url: url)
            XCTAssertFalse(db.wasCreated)
            XCTAssertEqual(try db.note(existingID)?.transcript, "Existing recording")
            let added = try XCTUnwrap(db.save(recording: syntheticRecord("new-2", "2026-12-27T10:00:00"), transcript: "Created in Since"))
            newID = added.id
        }

        let reopened = try MeetDatabase(readOnlyAt: url)
        XCTAssertEqual(try reopened.note(existingID)?.transcript, "Existing recording")
        XCTAssertEqual(try reopened.note(newID)?.transcript, "Created in Since")
    }

    // MARK: 2. Saved legacy Plaud error messages from Meet are still recognized

    func testSavedLegacyMeetPlaudErrorsAreRecognizedAndClearedOnUnconnectedStartup() async throws {
        let legacyMessages = [
            "Since needs the Plaud tool on this Mac. Open Settings › Plaud.",
            "Meet needs the Plaud tool on this Mac. Open Settings › Plaud.",
            "Meet needs the Plaud tool on this Mac. Install it, then check again.",
            "Node.js was not found. Install Node.js 20 or later, then reopen Meet.",
            "The Plaud MCP tool was not found. Install @plaud-ai/mcp@\(PlaudRuntime.mcpVersion) globally, then reopen Meet.",
            "Meet requires @plaud-ai/mcp@\(PlaudRuntime.mcpVersion). Ask the owner to install that version globally.",
            "Meet requires @plaud-ai/mcp@9.9.9. Ask the owner to install that version globally."
        ]

        let now = calendarDate("2026-12-27T12:00:00Z")
        for message in legacyMessages {
            XCTAssertTrue(PlaudError.isUnconnectedFailureMessage(message), "Must recognize legacy message: \(message)")
            XCTAssertEqual(MeetSyncSources.plaudFailureReason(message), PlaudError.toolSyncFailureMessage, "Must normalize legacy message: \(message)")

            let defaults = defaultsSuite()
            let prefs = DefaultsFeedPreferences(defaults: defaults, now: now.addingTimeInterval(-86_400))
            prefs.plaudFailure = SyncFailure(message: message, date: now.addingTimeInterval(-3600))
            let source = ImportSource([[]])
            await source.setAuth(.notSignedIn)
            let db = try MeetDatabase(url: nil)
            let model = MeetModel(source: source, database: db, preferences: prefs, timeZone: .gmt, now: { now })
            await model.start()

            XCTAssertEqual(model.plaudSyncState, .notConnected, "Stale legacy failure must clear when unconnected: \(message)")
            XCTAssertNil(model.plaudFailure, "Stale legacy failure must clear: \(message)")
            XCTAssertNil(prefs.plaudFailure, "Stale legacy failure must clear in UserDefaults: \(message)")
        }

        XCTAssertFalse(PlaudError.isUnconnectedFailureMessage(PlaudError.network.localizedDescription))
    }

    func testSavedLegacyMeetRateLimitedPlaudErrorDisplaysWithSinceName() throws {
        let now = calendarDate("2026-12-27T12:00:00Z")
        let failure = SyncFailure(message: PlaudError.legacyRateLimitedMessage, date: now.addingTimeInterval(-600))
        XCTAssertEqual(MeetSyncSources.plaudFailureReason(failure.message), PlaudError.rateLimited.localizedDescription)
        let rendered = MeetSyncSources.plaudFailureText(failure, now: now)
        XCTAssertTrue(rendered.contains("Since"), rendered)
        XCTAssertFalse(rendered.contains("Meet"), rendered)

        let defaults = defaultsSuite()
        let prefs = DefaultsFeedPreferences(defaults: defaults, now: now.addingTimeInterval(-86_400))
        prefs.hasConnected = true
        prefs.plaudFailure = failure
        let db = try MeetDatabase(url: nil)
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: prefs, timeZone: .gmt, now: { now })
        XCTAssertEqual(model.syncError, PlaudError.rateLimited.localizedDescription)

        let syncButton = MeetMeetingsSyncButton(model: model)
        XCTAssertTrue(syncButton.tooltip.contains(PlaudError.rateLimited.localizedDescription), syncButton.tooltip)
        XCTAssertFalse(syncButton.tooltip.contains("Meet"), syncButton.tooltip)
        XCTAssertTrue(syncButton.accessibilityValue.contains(PlaudError.rateLimited.localizedDescription), syncButton.accessibilityValue)
        XCTAssertFalse(syncButton.accessibilityValue.contains("Meet"), syncButton.accessibilityValue)
    }

    // MARK: 3. Agent configuration, project settings, Info.plist, and visible string audit

    func testAgentServerPluginAndProjectConfigurationUseSinceNameAndPaths() throws {
        let db = try MeetDatabase(url: nil)
        let server = MeetMCPServer(database: db)
        let wire = try XCTUnwrap(server.handle(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#))
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any])
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        let serverInfo = try XCTUnwrap(result["serverInfo"] as? [String: Any])
        XCTAssertEqual(serverInfo["name"] as? String, "since")

        let standaloneMeet = try NSRegularExpression(pattern: #"(?<![A-Za-z])Meet(?![A-Za-z])"#)
        func hasStandaloneMeet(_ text: String) -> Bool {
            let ns = text as NSString
            return standaloneMeet.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil
        }
        let instructions = try XCTUnwrap(result["instructions"] as? String)
        XCTAssertFalse(hasStandaloneMeet(instructions), "MCP instructions must not contain standalone Meet")
        for tool in MeetMCPServer.tools {
            let name = try XCTUnwrap(tool["name"] as? String)
            let description = try XCTUnwrap(tool["description"] as? String)
            XCTAssertFalse(hasStandaloneMeet(description), "MCP tool \(name) description must not contain standalone Meet")
        }

        let root = meetRoot()
        let plistData = try Data(contentsOf: root.appendingPathComponent("Meet/Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
        XCTAssertEqual(plist["CFBundleDisplayName"] as? String, "$(PRODUCT_NAME)")
        XCTAssertEqual(plist["CFBundleName"] as? String, "$(PRODUCT_NAME)")
        for key in ["NSMicrophoneUsageDescription", "NSAudioCaptureUsageDescription", "NSCalendarsFullAccessUsageDescription"] {
            let value = try XCTUnwrap(plist[key] as? String)
            XCTAssertTrue(value.contains("Since"), key)
            XCTAssertFalse(value.contains("Meet"), key)
        }
        let utTypes = try XCTUnwrap(plist["UTExportedTypeDeclarations"] as? [[String: Any]])
        XCTAssertEqual(utTypes.first?["UTTypeIdentifier"] as? String, "io.darkdepot.meet.reorder-row")
        XCTAssertEqual(utTypes.first?["UTTypeDescription"] as? String, "Since list row")

        let pbxproj = try String(contentsOf: root.appendingPathComponent("Meet.xcodeproj/project.pbxproj"), encoding: .utf8)
        XCTAssertTrue(pbxproj.contains(#"PRODUCT_BUNDLE_IDENTIFIER = io.darkdepot.meet.dev; PRODUCT_MODULE_NAME = Meet; PRODUCT_NAME = "Since Dev";"#))
        XCTAssertTrue(pbxproj.contains(#"PRODUCT_BUNDLE_IDENTIFIER = io.darkdepot.meet; PRODUCT_MODULE_NAME = Meet; PRODUCT_NAME = Since;"#))
        XCTAssertTrue(pbxproj.contains(#"TEST_HOST = "$(BUILT_PRODUCTS_DIR)/Since Dev.app/Contents/MacOS/Since Dev";"#))
        XCTAssertTrue(pbxproj.contains(#"TEST_HOST = "$(BUILT_PRODUCTS_DIR)/Since.app/Contents/MacOS/Since";"#))
        XCTAssertTrue(pbxproj.contains(#"name = "since-mcp";"#))
        XCTAssertTrue(pbxproj.contains(#"productName = "since-mcp";"#))
        XCTAssertTrue(pbxproj.contains(#"name = "Embed since-mcp";"#))
        XCTAssertFalse(pbxproj.contains("meet-mcp"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("since-mcp/main.swift").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("meet-mcp").path))

        let appSwift = try String(contentsOf: root.appendingPathComponent("Meet/MeetApp.swift"), encoding: .utf8)
        XCTAssertTrue(appSwift.contains(#"Window("Since", id: "main")"#))
        XCTAssertFalse(appSwift.contains(#"Window("Meet", id: "main")"#))
    }

    func testInternalAgentPluginConfigurationUsesSinceNameAndPaths() throws {
        let root = meetRoot()
        let agentRoot = root.appendingPathComponent("agent")
        try XCTSkipIf(
            !FileManager.default.fileExists(atPath: agentRoot.path),
            "Internal Meet/agent plugin files are excluded from the exported Since tree"
        )

        let mcpData = try Data(contentsOf: agentRoot.appendingPathComponent("claude-plugin/.mcp.json"))
        let mcpJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: mcpData) as? [String: Any])
        let servers = try XCTUnwrap(mcpJSON["mcpServers"] as? [String: Any])
        XCTAssertNil(servers["meet"])
        let sinceServer = try XCTUnwrap(servers["since"] as? [String: Any])
        XCTAssertEqual(sinceServer["command"] as? String, "/Applications/Since.app/Contents/Helpers/since-mcp")

        let pluginJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: agentRoot.appendingPathComponent("claude-plugin/.claude-plugin/plugin.json"))) as? [String: Any])
        XCTAssertEqual(pluginJSON["name"] as? String, "since")
        XCTAssertFalse((pluginJSON["description"] as? String ?? "").contains("Meet"))

        let marketJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: agentRoot.appendingPathComponent(".claude-plugin/marketplace.json"))) as? [String: Any])
        XCTAssertEqual(marketJSON["name"] as? String, "since-local")
        XCTAssertEqual((marketJSON["owner"] as? [String: Any])?["name"] as? String, "Since")
    }

    func testNoUserVisibleMeetStringsRemainInAppSources() throws {
        let root = meetRoot()
        let allowedFilesAndSubstrings: [String: [String]] = [
            "MeetApplication.swift": ["\"Meet\"", "\"Meet Dev\""],
            "MeetRecordingProbe.swift": ["\"Meet Dev\""],
            "RecordingSettings.swift": ["\"Meet\"", "\"Meet Dev\""],
            "PlaudSource.swift": ["legacyToolSetupMessage", "legacyToolSyncFailureMessage", "legacyRateLimitedMessage"],
            "SummaryPresentation.swift": ["legacyDefaultPrompt"],
            "SyncHealth.swift": [
                "then reopen Meet.",
                "Meet requires @plaud-ai/mcp@"
            ],
            "MeetDatabase.swift": ["\"MeetKit\""],
            "MeetModel.swift": ["\"MeetKit\""],
            "MeetingRecording.swift": ["\"MeetKit\""],
            "AgentConnection.swift": ["\"MeetKit\""],
            "MeetView.swift": ["\"MeetView\""],
            "IdentityRows.swift": ["\"MeetNoteHeader\""],
            "MeetNotePage.swift": ["\"MeetNotePage\""],
            "MeetNoteSidebar.swift": ["\"MeetNoteSidebar\""],
            "MeetWindowProbe.swift": ["\"MeetWindowProbe.route\""],
            "SearchTextLine.swift": ["\"MeetSearchMatch\""],
            "Shells.swift": ["\"MeetAppSidebar\""],
            "NotesFormat.swift": ["\"Meet.Notes.Format."],
            "AgentSocket.swift": ["\"Meet.agent.accept\""]
        ]
        let wordMeet = try NSRegularExpression(pattern: #"(?<![A-Za-z])Meet(?![A-Za-z])"#)
        var violations: [String] = []
        let fm = FileManager.default
        for subdir in ["Meet", "MeetKit/Sources", "since-mcp"] {
            let dir = root.appendingPathComponent(subdir)
            guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in enumerator where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                let filename = file.lastPathComponent
                for forbidden in ["meet-mcp", "open_meet", "meet_starting"] {
                    XCTAssertFalse(text.contains(forbidden), "Old MCP name/code \(forbidden) found in \(filename)")
                }
                let allow = allowedFilesAndSubstrings[filename] ?? []
                for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("//") || trimmed.hasPrefix("/*") || trimmed.hasPrefix("*") { continue }
                    // Strip inline comments
                    let codePart = line.components(separatedBy: "//").first ?? line
                    guard codePart.contains("\"") else { continue }
                    // Extract string literals on this line
                    let ns = codePart as NSString
                    let strRegex = try NSRegularExpression(pattern: #""(?:\\.|[^"\\])*""#)
                    for match in strRegex.matches(in: codePart, range: NSRange(location: 0, length: ns.length)) {
                        let literal = ns.substring(with: match.range)
                        let litNS = literal as NSString
                        if wordMeet.firstMatch(in: literal, range: NSRange(location: 0, length: litNS.length)) != nil {
                            if literal.contains("Google Meet") { continue }
                            if allow.contains(where: { line.contains($0) }) { continue }
                            violations.append("\(filename):\(index + 1): \(literal)")
                        }
                    }
                }
            }
        }
        XCTAssertTrue(violations.isEmpty, "Unexpected user-visible Meet strings:\n" + violations.joined(separator: "\n"))
    }
}
