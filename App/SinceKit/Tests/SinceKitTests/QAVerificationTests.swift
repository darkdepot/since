import Foundation
import SwiftUI
import XCTest
@testable import SinceKit

@MainActor final class QAVerificationTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let shortID = String(UUID().uuidString.prefix(8)).lowercased()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("qvt-\(shortID)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    #if DEBUG
    func testValidationRejectsMissingAndRelativeDirectoryWithoutCreatingAnything() throws {
        let missing = QAVerificationConfiguration.validate(environment: ["SINCE_QA_MODE": "1"], homeDirectory: tempRoot)
        XCTAssertEqual(missing, .failure(.missingDirectory))

        let blank = QAVerificationConfiguration.validate(
            environment: ["SINCE_QA_MODE": "1", "SINCE_QA_DIR": "   "],
            homeDirectory: tempRoot
        )
        XCTAssertEqual(blank, .failure(.missingDirectory))

        let relative = QAVerificationConfiguration.validate(
            environment: ["SINCE_QA_MODE": "1", "SINCE_QA_DIR": "relative/qa-dir"],
            homeDirectory: tempRoot
        )
        XCTAssertEqual(relative, .failure(.relativeDirectory("relative/qa-dir")))
    }

    func testValidationRejectsPathsInsideLibraryAndSymlinksToLibrary() throws {
        let fakeHome = tempRoot.appendingPathComponent("home", isDirectory: true)
        let fakeLibrary = fakeHome.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeLibrary, withIntermediateDirectories: true)

        let directLibrary = QAVerificationConfiguration.validate(
            environment: ["SINCE_QA_MODE": "1", "SINCE_QA_DIR": fakeLibrary.path],
            homeDirectory: fakeHome
        )
        XCTAssertEqual(directLibrary, .failure(.forbiddenLocation(fakeLibrary.path)))

        let nestedApp = fakeLibrary.appendingPathComponent("Application Support/Since Dev/qa", isDirectory: true)
        let nestedResult = QAVerificationConfiguration.validate(
            environment: ["SINCE_QA_MODE": "1", "SINCE_QA_DIR": nestedApp.path],
            homeDirectory: fakeHome
        )
        XCTAssertEqual(nestedResult, .failure(.forbiddenLocation(nestedApp.path)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nestedApp.path))

        let symlinkToLibrary = tempRoot.appendingPathComponent("link-lib")
        try FileManager.default.createSymbolicLink(at: symlinkToLibrary, withDestinationURL: fakeLibrary)
        let directSymlinkResult = QAVerificationConfiguration.validate(
            environment: ["SINCE_QA_MODE": "1", "SINCE_QA_DIR": symlinkToLibrary.path],
            homeDirectory: fakeHome
        )
        XCTAssertEqual(directSymlinkResult, .failure(.symlinkDirectory(symlinkToLibrary.path)))

        let throughSymlink = symlinkToLibrary.appendingPathComponent("subdir")
        let throughSymlinkResult = QAVerificationConfiguration.validate(
            environment: ["SINCE_QA_MODE": "1", "SINCE_QA_DIR": throughSymlink.path],
            homeDirectory: fakeHome
        )
        XCTAssertEqual(throughSymlinkResult, .failure(.forbiddenLocation(throughSymlink.path)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fakeLibrary.appendingPathComponent("subdir").path))

        let homeResult = QAVerificationConfiguration.validate(
            environment: ["SINCE_QA_MODE": "1", "SINCE_QA_DIR": fakeHome.path],
            homeDirectory: fakeHome
        )
        XCTAssertEqual(homeResult, .failure(.forbiddenLocation(fakeHome.path)))
    }

    func testValidationRejectsForeignNonEmptyDirectoryAndLeavesItUntouched() throws {
        let foreignDir = tempRoot.appendingPathComponent("foreign", isDirectory: true)
        try FileManager.default.createDirectory(at: foreignDir, withIntermediateDirectories: true)
        let existingFile = foreignDir.appendingPathComponent("existing.txt")
        try Data("keep-me".utf8).write(to: existingFile)

        let result = QAVerificationConfiguration.validate(
            environment: ["SINCE_QA_MODE": "1", "SINCE_QA_DIR": foreignDir.path],
            homeDirectory: tempRoot.appendingPathComponent("other-home", isDirectory: true)
        )
        XCTAssertEqual(result, .failure(.nonEmptyDirectory(foreignDir.path)))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: foreignDir.path), ["existing.txt"])
        XCTAssertEqual(try String(contentsOf: existingFile, encoding: .utf8), "keep-me")

        let regularFile = tempRoot.appendingPathComponent("not-a-dir.txt")
        try Data("file".utf8).write(to: regularFile)
        let fileResult = QAVerificationConfiguration.validate(
            environment: ["SINCE_QA_MODE": "1", "SINCE_QA_DIR": regularFile.path],
            homeDirectory: tempRoot.appendingPathComponent("other-home", isDirectory: true)
        )
        XCTAssertEqual(fileResult, .failure(.notADirectory(regularFile.path)))
    }

    func testValidationAcceptsFreshAndEmptyDirectoriesAndRejectsReusedNonEmptyDirectory() async throws {
        let fakeHome = tempRoot.appendingPathComponent("home", isDirectory: true)
        let freshDir = tempRoot.appendingPathComponent("fresh-qa", isDirectory: true)

        let freshResult = QAVerificationConfiguration.validate(
            environment: ["SINCE_QA_MODE": "1", "SINCE_QA_DIR": freshDir.path],
            homeDirectory: fakeHome
        )
        let config = try freshResult.get()
        // Pure validation must not create the directory.
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.directory.path))

        // Existing empty directory is accepted.
        try config.prepareDirectory()
        let emptyResult = QAVerificationConfiguration.validate(
            environment: ["SINCE_QA_MODE": "1", "SINCE_QA_DIR": freshDir.path],
            homeDirectory: fakeHome
        )
        XCTAssertEqual(try emptyResult.get().directory, config.directory)

        // Once a session populates the directory, reusing it is rejected so stale state cannot carry over.
        let session = try await QAVerificationSession.open(configuration: config)
        session.agent.stop()

        let reuseResult = QAVerificationConfiguration.validate(
            environment: ["SINCE_QA_MODE": "1", "SINCE_QA_DIR": freshDir.path],
            homeDirectory: fakeHome
        )
        XCTAssertEqual(reuseResult, .failure(.nonEmptyDirectory(freshDir.path)))
    }

    func testSeedingTwiceProducesIdenticalDeterministicDataset() async throws {
        let dirA = tempRoot.appendingPathComponent("seed-a", isDirectory: true)
        let dirB = tempRoot.appendingPathComponent("seed-b", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        let dbA = try AppDatabase(url: dirA.appendingPathComponent("since.sqlite"), profileColor: { .blue })
        let dbB = try AppDatabase(url: dirB.appendingPathComponent("since.sqlite"), profileColor: { .blue })

        let referenceNow = QAVerificationConfiguration.defaultReferenceDate
        try await QAVerificationFixtures.seed(database: dbA, referenceNow: referenceNow)
        try await QAVerificationFixtures.seed(database: dbB, referenceNow: referenceNow)

        XCTAssertEqual(try dbA.ownerProfile(), try dbB.ownerProfile())
        XCTAssertEqual(try dbA.notes(), try dbB.notes())
        XCTAssertEqual(try dbA.meetingSnapshot(), try dbB.meetingSnapshot())
        XCTAssertEqual(try dbA.summaries(), try dbB.summaries())
        XCTAssertEqual(try dbA.people(now: referenceNow), try dbB.people(now: referenceNow))
        XCTAssertEqual(try dbA.promises(), try dbB.promises())

        for id in [QAVerificationFixtures.primaryMeetingID, QAVerificationFixtures.secondMeetingID, QAVerificationFixtures.thirdMeetingID] {
            XCTAssertEqual(try dbA.notesModel.body(for: id), try dbB.notesModel.body(for: id))
        }

        // Verify deterministic IDs match the UI test fixture identifiers.
        XCTAssertEqual(QAVerificationFixtures.primaryMeetingID.uuidString, "84F52901-2AB7-52C6-8625-0FE6F988FB29")
        XCTAssertEqual(QAVerificationFixtures.secondMeetingID.uuidString, "7F75F6D0-4122-5BDB-B7C4-D363E0C6DAD1")
        XCTAssertEqual(QAVerificationFixtures.thirdMeetingID.uuidString, "D6A0397F-DF8C-5806-BA38-C2BC6B54DB84")

        // Verify all seeded people use reserved .example domains.
        let seededPeople = try dbA.people(now: referenceNow)
        XCTAssertEqual(seededPeople.count, 3)
        XCTAssertTrue(seededPeople.allSatisfy { $0.person.email.hasSuffix(".example") })
    }

    func testQASessionCreatesNoLiveSystemServicesAndIsolatesFilesDefaultsAndFavicons() async throws {
        let qaDir = tempRoot.appendingPathComponent("s", isDirectory: true)
        let config = QAVerificationConfiguration(directory: qaDir)
        let session = try await QAVerificationSession.open(configuration: config)
        defer { session.agent.stop() }

        // Inspect actual wired dependencies directly on the session models.
        XCTAssertFalse(session.calendars.source is EventKitCalendarSource, "Calendar EventKit source must not be created in QA mode")
        XCTAssertFalse(session.general.login is AppLoginItemController, "SMAppService login controller must not be created in QA mode")
        XCTAssertFalse(session.model.source is MCPPlaudSource, "Live MCP Plaud source must not be created in QA mode")
        XCTAssertNil(session.model.recordingSettings, "Recording settings and speech models must not be created in QA mode")
        XCTAssertNil(session.model.recordings, "Audio recording controller must not be created in QA mode")
        XCTAssertTrue(session.defaults !== UserDefaults.standard, "Standard UserDefaults must not be used in QA mode")
        XCTAssertNil(session.profile.contactsLookup, "Contacts lookup must not be started in QA mode")
        XCTAssertNil(session.model.backgroundWork, "Background sync timers must not run in QA mode")
        XCTAssertTrue(session.model.runsInBackground, "AppView must skip starting timers when QA mode disables background work")

        // All runtime files stay inside qaDir.
        XCTAssertEqual(session.database.fileURL?.standardizedFileURL, config.databaseURL.standardizedFileURL)
        XCTAssertEqual(session.lease.directory.standardizedFileURL, config.directory.standardizedFileURL)
        XCTAssertEqual(session.defaults.fileURL.standardizedFileURL, config.preferencesURL.standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: config.databaseURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: config.preferencesURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: config.directory.appendingPathComponent("agent.lock").path))

        // QAIsolatedUserDefaults never touches UserDefaults.standard.
        let canaryKey = "qaIsolationCanary_\(UUID().uuidString)"
        session.defaults.set("isolated-value", forKey: canaryKey)
        XCTAssertNil(UserDefaults.standard.object(forKey: canaryKey))

        let reloadedDefaults = QAIsolatedUserDefaults(fileURL: config.preferencesURL)
        XCTAssertEqual(reloadedDefaults.string(forKey: canaryKey), "isolated-value")

        // Offline FaviconStore never fetches over network or writes to ~/Library/Caches.
        let icon = await session.model.faviconStore.icon(for: URL(string: "https://northstar-labs.example")!)
        XCTAssertNil(icon)
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.faviconsDirectory.path))
    }

    func testSplitViewContentColumnIsolatesAppStorageFromStandardDefaults() throws {
        let defaults = QAIsolatedUserDefaults(fileURL: tempRoot.appendingPathComponent("split-prefs.plist"))
        let key = "qaSplitAppStorageCanary_\(UUID().uuidString)"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }

        struct ProbeView: View {
            @AppStorage var flag: Bool
            init(key: String) {
                _flag = AppStorage(wrappedValue: true, key)
            }
            var body: some View {
                Color.clear.onAppear { flag = false }
            }
        }

        let controller = DSSplitViewController(
            sidebar: AnyView(EmptyView()),
            content: AnyView(ProbeView(key: key)),
            appStorage: defaults
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(defaults.object(forKey: key) as? Bool, false)
        XCTAssertNil(UserDefaults.standard.object(forKey: key))
    }

    func testReadinessRecordEncodesVersionBuildAndCommit() throws {
        let info: [String: Any] = [
            "CFBundleDisplayName": "Since Dev",
            "CFBundleShortVersionString": "1.2.3",
            "CFBundleVersion": "42",
            QAVerificationConfiguration.buildCommitInfoKey: "0123456789abcdef0123456789abcdef01234567",
        ]
        let record = QAReadinessRecord.make(
            infoDictionary: info,
            bundleIdentifier: "io.darkdepot.since.dev",
            pid: 9999,
            readyAt: QAVerificationConfiguration.defaultReferenceDate
        )
        let target = tempRoot.appendingPathComponent("ready.json")
        try record.write(to: target)

        let decoded = try JSONDecoder().decode(QAReadinessRecord.self, from: Data(contentsOf: target))
        XCTAssertEqual(decoded.app, "Since Dev")
        XCTAssertEqual(decoded.bundleIdentifier, "io.darkdepot.since.dev")
        XCTAssertEqual(decoded.version, "1.2.3")
        XCTAssertEqual(decoded.build, "42")
        XCTAssertEqual(decoded.commit, "0123456789abcdef0123456789abcdef01234567")
        XCTAssertEqual(decoded.pid, 9999)
    }
    #endif

    func testSchemesIsolateUITestsAndKeepVideos() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SinceKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // SinceKit
            .deletingLastPathComponent() // Since
        let schemesDir = packageRoot.appendingPathComponent("Since.xcodeproj/xcshareddata/xcschemes", isDirectory: true)

        let sinceScheme = try String(contentsOf: schemesDir.appendingPathComponent("Since.xcscheme"), encoding: .utf8)
        XCTAssertFalse(sinceScheme.contains("SinceUITests"), "Default Since scheme must not run UI tests")

        let uiScheme = try String(contentsOf: schemesDir.appendingPathComponent("SinceUITests.xcscheme"), encoding: .utf8)
        XCTAssertTrue(uiScheme.contains("SinceUITests.xctest"))
        XCTAssertTrue(uiScheme.contains(#"systemAttachmentLifetime="keepAlways""#))
    }
}
