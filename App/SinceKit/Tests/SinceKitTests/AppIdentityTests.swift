import XCTest
@testable import SinceKit

final class AppIdentityTests: XCTestCase {
    private let home = FileManager.default.homeDirectoryForCurrentUser

    func testOnlyExactProductionIdentifierSelectsProductionData() {
        XCTAssertEqual(AppIdentity.dataDirectory(forBundleIdentifier: "io.darkdepot.meet").path,
                       home.appendingPathComponent("Library/Application Support/Meet").path)
        for identifier: String? in ["io.darkdepot.meet.dev", "com.other.app", "io.darkdepot.meet.extra", "", nil] {
            XCTAssertEqual(AppIdentity.dataDirectory(forBundleIdentifier: identifier).path,
                           home.appendingPathComponent("Library/Application Support/Meet Dev").path)
        }
    }

    func testVoiceNamingIsEnabledOnlyForSinceAndSinceDev() {
        for identifier in ["io.darkdepot.meet", "io.darkdepot.meet.dev"] {
            XCTAssertTrue(AppIdentity.voiceNamingEnabled(forBundleIdentifier: identifier))
        }
        for identifier: String? in ["com.other.app", "io.darkdepot.meet.extra", "", nil] {
            XCTAssertFalse(AppIdentity.voiceNamingEnabled(forBundleIdentifier: identifier))
        }
    }

    func testUnbundledDatabaseAndChannelDefaultsUseSameDevDirectory() {
        XCTAssertNotEqual(Bundle.main.bundleIdentifier, "io.darkdepot.meet")
        XCTAssertEqual(AppDatabase.defaultURL.path,
                       home.appendingPathComponent("Library/Application Support/Meet Dev/meet.sqlite").path)
        XCTAssertEqual(AgentChannel.directory, AppDatabase.defaultURL.deletingLastPathComponent())
    }

    func testBundledHelpersSelectAppIdentifierAfterResolvingSymlinks() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for (name, identifier, expected) in [
            ("Since.app", "io.darkdepot.meet", "Meet"),
            ("Since Dev.app", "io.darkdepot.meet.dev", "Meet Dev"),
            // The plist identity, not the app's filename, chooses the directory.
            ("Renamed.app", "io.darkdepot.meet", "Meet"),
            ("Unknown.app", "com.other.app", "Meet Dev")
        ] {
            let helper = try makeHelper(in: root.appendingPathComponent(name), identifier: identifier)
            let expectedDirectory = home.appendingPathComponent("Library/Application Support/" + expected, isDirectory: true)
            XCTAssertEqual(AppIdentity.dataDirectory(forExecutable: helper), expectedDirectory)
            let link = root.appendingPathComponent(name + "-link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: helper)
            XCTAssertEqual(AppIdentity.dataDirectory(forExecutable: link), expectedDirectory)
        }
    }

    func testNearestAppAndMissingOrInvalidIdentityDefaultToDev() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let production = root.appendingPathComponent("Since.app")
        _ = try makeHelper(in: production, identifier: "io.darkdepot.meet")
        let nested = production.appendingPathComponent("Contents/Helpers/Nested.app")
        let helper = try makeHelper(in: nested, identifier: nil)
        let dev = home.appendingPathComponent("Library/Application Support/Meet Dev", isDirectory: true)
        XCTAssertEqual(AppIdentity.dataDirectory(forExecutable: helper), dev)
        let plist = nested.appendingPathComponent("Contents/Info.plist")
        try Data("invalid plist".utf8).write(to: plist)
        XCTAssertEqual(AppIdentity.dataDirectory(forExecutable: helper), dev)
        try FileManager.default.removeItem(at: plist)
        XCTAssertEqual(AppIdentity.dataDirectory(forExecutable: helper), dev)
        let unbundled = root.appendingPathComponent("since-mcp")
        try Data().write(to: unbundled)
        XCTAssertEqual(AppIdentity.dataDirectory(forExecutable: unbundled), dev)
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeHelper(in app: URL, identifier: String?) throws -> URL {
        let helper = app.appendingPathComponent("Contents/Helpers/since-mcp")
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: helper)
        let info = identifier.map { ["CFBundleIdentifier": $0] } ?? [:]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: app.appendingPathComponent("Contents/Info.plist"))
        return helper
    }
}
