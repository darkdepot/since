import Foundation
import XCTest
@testable import SinceKit

@MainActor final class RecordingSettingsTests: XCTestCase {
    private let suite = "RecordingSettingsTests-" + UUID().uuidString
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    private let onboard = RecordingDevices.Device(id: 1, uid: "internal", name: "Built-in")
    private let usb = RecordingDevices.Device(id: 4, uid: "usb", name: "USB")
    private let headphones = RecordingDevices.Device(id: 9, uid: "phones", name: "Headphones")

    func testNextStartUsesPersistedMicrophoneEvenAfterRenumberingAndAnOutputChange() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = RecordingPreferences(defaults: defaults)
        settings.microphoneUID = usb.uid
        settings.outputUID = headphones.uid
        let devices = RecordingDevices(microphones: [onboard, .init(id: 7, uid: usb.uid, name: usb.name)],
                                       outputs: [headphones], microphoneAccess: .allowed, macAccess: 0)
        let reopened = RecordingPreferences(defaults: defaults)
        let started = try await reopened.start(using: devices) { $0 }
        XCTAssertEqual(started, 7)
        XCTAssertEqual(try reopened.outputDeviceID(in: devices), 9)
        reopened.outputUID = nil
        XCTAssertNil(try reopened.outputDeviceID(in: devices))
        let again = try await reopened.start(using: devices) { $0 }
        XCTAssertEqual(again, 7)
    }

    func testNotificationsStartOnAndEachChoiceSurvivesRelaunch() {
        defer { defaults.removePersistentDomain(forName: suite) }
        let fresh = RecordingPreferences(defaults: defaults)
        XCTAssertEqual([fresh.meetingReminders, fresh.callDetection, fresh.stopAutomatically], [true, true, true])
        for (index, flip) in [{ (p: RecordingPreferences) in p.meetingReminders = false },
                              { p in p.callDetection = false },
                              { p in p.stopAutomatically = false }].enumerated() {
            flip(RecordingPreferences(defaults: defaults))
            let reopened = RecordingPreferences(defaults: defaults)
            let expected = (0..<3).map { $0 > index }
            XCTAssertEqual([reopened.meetingReminders, reopened.callDetection, reopened.stopAutomatically], expected)
        }
        let restored = RecordingPreferences(defaults: defaults)
        restored.callDetection = true
        XCTAssertTrue(RecordingPreferences(defaults: defaults).callDetection)
    }

    func testUnpluggedSelectionsAndDeniedAccessDoNotSilentlyUseAnotherDevice() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = RecordingPreferences(defaults: defaults)
        let devices = RecordingDevices(microphones: [onboard], outputs: [onboard],
                                       microphoneAccess: .undetermined, macAccess: 2)
        let first = try await prefs.start(using: devices) { $0 }
        XCTAssertEqual(first, onboard.id)
        prefs.microphoneUID = usb.uid
        prefs.outputUID = headphones.uid
        XCTAssertThrowsError(try prefs.outputDeviceID(in: devices))
        var denied = devices
        denied.microphoneAccess = .denied
        denied.microphones = [usb]
        var macDenied = devices
        macDenied.microphones = [usb]
        macDenied.macAccess = 1
        for (snapshot, failure) in [(devices, RecordingPreferences.Failure.microphoneUnavailable),
                                    (denied, .microphoneDenied), (macDenied, .macAudioDenied)] {
            do {
                try await prefs.start(using: snapshot) { _ in XCTFail("Started despite \(failure)") }
                XCTFail("Missing failure")
            } catch { XCTAssertEqual(error as? RecordingPreferences.Failure, failure) }
        }
    }

    func testReleaseUsesStandardEngineLibraryOnlyWithReleaseIdentity() throws {
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let data = support.appending(path: "Since")
        let root = try XCTUnwrap(RecordingSettings.root(bundleID: "io.darkdepot.since", data: data))
        XCTAssertEqual(root.path, data.appending(path: "Recordings").path)
        XCTAssertEqual(RecordingSettings.live(bundleID: "io.darkdepot.since", data: data)?.voiceNamingEnabled, true)
        XCTAssertNil(RecordingSettings.root(bundleID: "io.darkdepot.since.dev", data: data))
        XCTAssertNil(RecordingSettings.root(bundleID: nil, data: data))
    }

    func testOnlySinceDevCanUseItsOwnRecordingDirectory() throws {
        let dev = "io.darkdepot.since.dev"
        let data = AppIdentity.dataDirectory(forBundleIdentifier: dev)
        let root = try XCTUnwrap(RecordingSettings.root(bundleID: dev, data: data))
        XCTAssertEqual(root.path, data.appending(path: "Recordings").path)
        XCTAssertEqual(RecordingSettings.live(bundleID: dev, data: data)?.voiceNamingEnabled, true)
        XCTAssertNil(RecordingSettings.root(bundleID: "io.darkdepot.since", data: data))
        XCTAssertNil(RecordingSettings.root(bundleID: nil, data: data))
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let linked = temporary.appending(path: "Since Dev")
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linked.appending(path: "Recordings"), withDestinationURL: temporary)
        XCTAssertNil(RecordingSettings.root(bundleID: dev, data: linked))
        XCTAssertNil(RecordingSettings.root(bundleID: dev, data: data.deletingLastPathComponent().appending(path: "Since")))
    }
}

extension RecordingSettingsTests {
    func testOnlyMeetingFilesCountAndInaccessibleFolderIsNotReportedAsEmpty() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let settings = RecordingSettings(root: root, preferences: RecordingPreferences(defaults: defaults),
                                         models: SpeechModels(root: root))
        let meetings = root.appending(path: "Meetings")
        XCTAssertEqual(settings.directory.path, meetings.path)
        await settings.measure()
        XCTAssertEqual(settings.size, "0 KB")
        XCTAssertEqual(settings.size, StorageUsage.text(0))
        let track = meetings.appending(path: "synthetic/mic")
        try fm.createDirectory(at: track, withIntermediateDirectories: true)
        try Data(count: 123).write(to: track.appending(path: "part1"))
        try Data(count: 456).write(to: track.appending(path: "part2"))
        let outside = root.appending(path: "outside")
        try Data(count: 2048).write(to: outside)
        try fm.createSymbolicLink(at: track.appending(path: "alias"), withDestinationURL: outside)
        await settings.measure()
        XCTAssertEqual(settings.size, ByteCountFormatter.string(fromByteCount: 579, countStyle: .file))
        XCTAssertEqual(settings.size, StorageUsage.text(579))
        try fm.removeItem(at: meetings)
        try fm.createSymbolicLink(at: meetings, withDestinationURL: root)
        await settings.measure()
        XCTAssertEqual(settings.size, "Unavailable")
    }
}
