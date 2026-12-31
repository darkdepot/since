import XCTest
import SinceKit

final class SinceAppTests: XCTestCase {
    func testHostedAppMetadataAndLocalPackageLink() throws {
        XCTAssertEqual(ProcessInfo.processInfo.environment[AppIdentity.unitTestingEnvironmentKey], "1")
        #if DEBUG
        let expectedIdentifier = AppIdentity.devBundleIdentifier
        let expectedName = "Since Dev"
        #else
        let expectedIdentifier = AppIdentity.releaseBundleIdentifier
        let expectedName = "Since"
        #endif
        XCTAssertEqual(Bundle.main.bundleIdentifier, expectedIdentifier)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, expectedName)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String, expectedName)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String, "27.0")
        let shortVersion = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        let buildNumber = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        XCTAssertFalse(shortVersion.isEmpty)
        XCTAssertFalse(buildNumber.isEmpty)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: AppUpdateConfiguration.enableAutomaticChecksKey) as? Bool, true)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: AppUpdateConfiguration.automaticallyUpdateKey) as? Bool, true)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: AppUpdateConfiguration.enableSystemProfilingKey) as? Bool, false)
        #if DEBUG
        XCTAssertNil(AppUpdateConfiguration.resolve(infoDictionary: Bundle.main.infoDictionary, isDebug: true, isUnitTesting: false))
        #else
        XCTAssertNil(AppUpdateConfiguration.resolve(infoDictionary: Bundle.main.infoDictionary, isDebug: false, isUnitTesting: true))
        #endif
        for key in ["NSMicrophoneUsageDescription", "NSAudioCaptureUsageDescription", "NSCalendarsFullAccessUsageDescription"] {
            let explanation = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: key) as? String)
            XCTAssertFalse(explanation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, key)
            XCTAssertTrue(explanation.contains("Since"), key)
            XCTAssertFalse(explanation.contains("Me" + "et"), key)
        }
        let date = try XCTUnwrap(PlaudTime.parseUTC("2026-11-03T12:32:00"))
        XCTAssertEqual(PlaudTime.display(date, timeZone: try XCTUnwrap(TimeZone(identifier: "Etc/GMT-8"))), "2026-11-03 20:32")
    }
}
