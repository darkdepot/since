import AppKit
import Foundation
import PDFKit
import SwiftUI
import WhisprCore
import WhisprMeetings
import XCTest
@testable import MeetKit

@MainActor final class StorageContinuationNoSpeechTests: XCTestCase {
    private let suite = "StorageContinuationNoSpeechTests-" + UUID().uuidString
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testStorageScreenSizeSumsDatabaseAndRecordingsAndShowsUnavailableWhenUnreadable() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "storage-size-" + UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let dbURL = root.appending(path: "meet.sqlite")
        let db = try MeetDatabase(url: dbURL)
        let recordingRoot = root.appending(path: "Whispr")
        let settings = RecordingSettings(
            root: recordingRoot,
            preferences: RecordingPreferences(defaults: defaults),
            models: SpeechModels(root: recordingRoot)
        )
        let track = settings.directory.appending(path: "synthetic-call/mic")
        try fm.createDirectory(at: track, withIntermediateDirectories: true)
        try Data(count: 150_000).write(to: track.appending(path: "part1.pcm"))
        try Data(count: 250_000).write(to: track.appending(path: "part2.pcm"))

        // Models outside Meetings/ must not count toward Storage › Size.
        let modelsDir = recordingRoot.appending(path: "Models")
        try fm.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        try Data(count: 5_000_000).write(to: modelsDir.appending(path: "model.bin"))

        let dbBytes = StorageUsage.bytes(at: dbURL)
        XCTAssertGreaterThan(dbBytes, 0)
        let expectedTotal = dbBytes + 400_000
        let measuredTotal = try await StorageUsage.totalBytes(database: dbURL, recordings: settings.directory)
        XCTAssertEqual(measuredTotal, expectedTotal)
        let expectedText = StorageUsage.text(expectedTotal)
        let dbOnlyText = StorageUsage.text(dbBytes)
        XCTAssertNotEqual(expectedText, dbOnlyText)

        let model = MeetModel(
            source: ImportSource([[]]),
            databaseResult: .success(db),
            preferences: MemoryFeedPreferences(Date(timeIntervalSince1970: 1_763_476_200)),
            timeZone: .gmt,
            recordingSettings: settings,
            includeLiveRecordingSettings: false,
            defaults: defaults,
            disablesBackgroundWork: true
        )

        let text = try await renderedMountedText(StorageScreen(model: model)) { text in
            !text.contains("Measuring…")
        }
        XCTAssertTrue(text.contains(expectedText), "Expected Storage › Size to show \(expectedText), got: \(text)")
        XCTAssertFalse(text.contains(dbOnlyText), "Storage › Size must not show database-only size \(dbOnlyText): \(text)")

        // Inaccessible recordings folder (symlink at Meetings) must report "Unavailable", not a smaller number.
        try fm.removeItem(at: settings.directory)
        try fm.createSymbolicLink(at: settings.directory, withDestinationURL: recordingRoot)
        do {
            _ = try await StorageUsage.totalBytes(database: dbURL, recordings: settings.directory)
            XCTFail("Expected totalBytes to throw for unreadable recordings folder")
        } catch {}

        let unavailableText = try await renderedMountedText(StorageScreen(model: model)) { text in
            !text.contains("Measuring…")
        }
        XCTAssertTrue(unavailableText.contains("Unavailable"), "Expected Unavailable for unreadable folder, got: \(unavailableText)")
        XCTAssertFalse(unavailableText.contains(dbOnlyText), "Unreadable folder must not fall back to database size: \(unavailableText)")
    }

    func testContinuationGapLabelFormatsLongGapsWithMeetDurationAndClampsSubMinute() {
        func label(seconds: Int64) -> String {
            RecordingContinuation(id: UUID(), original: UUID(), offsetUS: 0, gapUS: seconds * 1_000_000).label
        }

        XCTAssertEqual(label(seconds: 0), "1 min not recorded")
        XCTAssertEqual(label(seconds: 20), "1 min not recorded")
        XCTAssertEqual(label(seconds: 59), "1 min not recorded")
        XCTAssertEqual(label(seconds: 59 * 60), "59 min not recorded")
        XCTAssertEqual(label(seconds: 60 * 60), "1 h not recorded")
        XCTAssertEqual(label(seconds: 1385 * 60), "23 h 5 min not recorded")
    }

    func testContinuedRecordingWithoutSpeechShowsNoSpeechAndWithSpeechShowsLinesAndGap() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "silent-cont-" + UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let db = try MeetDatabase(url: nil)
        let recordingID = UUID()
        let start = Date(timeIntervalSince1970: 1_763_476_200)
        try await db.beginRecording(recordingID, for: nil, at: start)
        try await db.attachRecording(recordingID)
        try await db.updateRecording(recordingID, status: .ready, seconds: 120, text: "")

        let settings = RecordingSettings(
            root: root,
            preferences: RecordingPreferences(defaults: defaults),
            models: SpeechModels(root: root)
        )
        let controller = MeetingRecording(database: db, settings: settings)
        let model = MeetModel(
            source: ImportSource([[]]),
            databaseResult: .success(db),
            preferences: MemoryFeedPreferences(start),
            timeZone: .gmt,
            recordings: controller,
            recordingSettings: settings,
            includeLiveRecordingSettings: false,
            defaults: defaults,
            disablesBackgroundWork: true
        )
        let noteID = RecordingNote.id(recordingID)
        await model.waitForNotes { $0.contains { $0.id == noteID } }
        model.selectedID = noteID
        model.selectedTab = .transcript
        let deadline = ContinuousClock.now + .seconds(5)
        while model.transcriptLoading || model.selectedTranscript != .unavailable {
            if ContinuousClock.now >= deadline { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let note = try XCTUnwrap(model.selectedNote)
        let gap = RecordingContinuation(id: UUID(), original: recordingID, offsetUS: 2_000_000, gapUS: 1385 * 60_000_000)

        let silentMeeting = try XCTUnwrap(Meeting(
            key: .init(meetingID: recordingID, runID: UUID()),
            title: "Quiet check-in",
            people: [],
            turns: []
        ))
        let silentReview = try await RecordingTranscript(
            review: MeetingReview(meeting: silentMeeting, groupNames: [:], authors: [:], finished: true, canUndo: false),
            names: [:],
            gaps: [gap]
        )
        XCTAssertTrue(silentReview.lines.isEmpty)
        XCTAssertFalse(silentReview.gapsBeforeLine.isEmpty)

        let silentText = try MeetUITestHelpers.renderedText(
            NoteScreen(model: model, note: note, review: silentReview).frame(width: 700, height: 500)
        )
        XCTAssertTrue(silentText.contains("No speech"), "Silent continued recording must show No speech, got: \(silentText)")
        XCTAssertTrue(silentText.contains("Nobody spoke in this recording."), silentText)
        XCTAssertFalse(silentText.contains("not recorded"), "Silent continued recording must not show an orphan gap divider: \(silentText)")

        let spokenMeeting = try XCTUnwrap(Meeting(
            key: .init(meetingID: recordingID, runID: UUID()),
            title: "Resumed standup",
            people: [],
            turns: [
                Turn(id: "t1", span: try XCTUnwrap(Span(0, 2_000_000)), speaker: .me, text: "Opening remark", channel: .mic),
                Turn(id: "t2", span: try XCTUnwrap(Span(3_000_000, 5_000_000)), speaker: .remote(1), text: "Follow-up after break", channel: .remote),
            ]
        ))
        let spokenReview = try await RecordingTranscript(
            review: MeetingReview(meeting: spokenMeeting, groupNames: [:], authors: [:], finished: true, canUndo: false),
            names: [:],
            gaps: [gap]
        )
        let spokenText = try MeetUITestHelpers.renderedText(
            NoteScreen(model: model, note: note, review: spokenReview).frame(width: 700, height: 500)
        )
        XCTAssertTrue(spokenText.contains("Opening remark"), spokenText)
        XCTAssertTrue(spokenText.contains("Follow-up after break"), spokenText)
        XCTAssertTrue(spokenText.contains("23 h 5 min not recorded"), spokenText)
        XCTAssertFalse(spokenText.contains("No speech"), spokenText)
    }

    private func renderedMountedText<V: View>(_ view: V, until ready: ([String]) -> Bool) async throws -> [String] {
        let app = NSApplication.shared
        let previous = app.value(forKey: "accessibilityEnhancedUserInterface")
        app.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        defer {
            if let previous { app.setValue(previous, forKey: "accessibilityEnhancedUserInterface") }
        }
        let (window, host) = MeetUITestHelpers.makeWindow(
            rootView: view.frame(width: 700, height: 500).environment(\.meetNativeControls, false),
            width: 700,
            height: 500
        )
        defer { MeetUITestHelpers.tearDownWindow(window) }
        let deadline = ContinuousClock.now + .seconds(5)
        var last: [String] = []
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            MeetUITestHelpers.drain(0.01)
            last = accessibilityStrings(from: host)
            if !last.isEmpty && ready(last) { return last }
            try await Task.sleep(for: .milliseconds(20))
        }
        return last
    }

    private func accessibilityStrings(from root: Any) -> [String] {
        var collected: [String] = []
        var visited = Set<ObjectIdentifier>()
        func axObject(_ node: NSObject, _ selector: Selector) -> Any? {
            guard node.responds(to: selector) else { return nil }
            return node.perform(selector)?.takeUnretainedValue()
        }
        func walk(_ node: Any) {
            guard let obj = node as? NSObject else { return }
            guard visited.insert(ObjectIdentifier(obj)).inserted else { return }
            for selector in [
                #selector(NSAccessibilityProtocol.accessibilityLabel),
                #selector(NSAccessibilityProtocol.accessibilityTitle),
                #selector(NSAccessibilityProtocol.accessibilityValue),
            ] {
                if let text = axObject(obj, selector) as? String, !text.isEmpty {
                    collected.append(text)
                }
            }
            for selector in [
                #selector(NSAccessibilityProtocol.accessibilityChildren),
                #selector(NSAccessibilityProtocol.accessibilityChildrenInNavigationOrder),
            ] {
                if let children = axObject(obj, selector) as? [Any] {
                    for child in children { walk(child) }
                }
            }
            if let view = obj as? NSView {
                for subview in view.subviews { walk(subview) }
            }
        }
        walk(root)
        return collected
    }
}
