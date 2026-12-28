import XCTest
import SwiftUI
import AppKit
@testable import MeetKit

final class MeetingsSync295PlacementTests: XCTestCase {
    func testSyncIsWiredOnlyIntoMeetingsHeaderAndUsesTheExistingModelAction() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/MeetKit")
        let shell = try String(contentsOf: sources.appendingPathComponent("DesignSystem/Shells.swift"))
        let meetings = try XCTUnwrap(shell.components(separatedBy: "struct MeetMeetingsToolbar: View {").last)
        XCTAssertTrue(meetings.contains("MeetMeetingsSyncButton(model: model)"))
        XCTAssertFalse(shell.components(separatedBy: "struct MeetMeetingsToolbar: View {")[0].contains("MeetMeetingsSyncButton("))
        let root = try String(contentsOf: sources.appendingPathComponent("MeetView.swift"))
        XCTAssertTrue(root.contains("MeetMeetingsToolbar(model: model,"))
        let settings = try String(contentsOf: sources.appendingPathComponent("Screens/PlaudScreen.swift"))
        XCTAssertTrue(settings.contains("model.syncNow()"))
        let button = try String(contentsOf: sources.appendingPathComponent("DesignSystem/MeetMeetingsSyncButton.swift"))
        XCTAssertTrue(button.contains("Button(action: model.syncNow)"))
        XCTAssertTrue(button.contains(".disabled(model.busy)"))
        XCTAssertTrue(button.contains("if model.busy { MeetSpinner(icon: .refreshCw"))
        XCTAssertTrue(button.contains("else { MeetIconView(icon: .refreshCw"))
        XCTAssertTrue(button.contains(".accessibilityValue(accessibilityValue)"))
    }
}

@MainActor final class MeetingsSync295Tests: XCTestCase {
    private func model(_ source: any PlaudSource, now: Date = Date()) throws -> MeetModel {
        MeetModel(source: source, database: try MeetDatabase(url: nil),
            preferences: MemoryFeedPreferences(now.addingTimeInterval(-86400)), now: { now })
    }

    func testNeverSyncedButtonHasOnlySyncNowAndNoError() throws {
        let button = MeetMeetingsSyncButton(model: try model(ImportSource([[]])))
        XCTAssertEqual(button.tooltip, "Sync now")
        XCTAssertEqual(button.accessibilityLabel, "Sync now")
        XCTAssertEqual(button.accessibilityValue, "")
        XCTAssertFalse(button.hasError)
        XCTAssertEqual(MeetIcon.refreshCw.rawValue, "lucide-refresh-cw")
        XCTAssertNotNil(MeetIcon.bundle.image(forResource: NSImage.Name(MeetIcon.refreshCw.rawValue)))
    }

    func testSyncFitsHeaderWithMatchingGuttersInBothThemes() throws {
        let model = try model(ImportSource([[]]))
        for scheme in [ColorScheme.light, .dark] {
            var frames: [String: CGRect] = [:]
            let view = MeetMeetingsToolbar(model: model).frame(width: 600)
                .environment(\.colorScheme, scheme)
                .environment(\.meetMeasureToolbarGlyphs, true)
                .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { frames = anchors.mapValues { proxy[$0] } }()
                        Color.clear
                    }
                }
            _ = try XCTUnwrap(ImageRenderer(content: view).cgImage)
            let toolbar = try XCTUnwrap(frames["meetings-toolbar"])
            let title = try XCTUnwrap(frames["meetings-title"])
            let button = try XCTUnwrap(frames["meetings-sync"])
            // One bar for every section; content from 16, trailing controls 12 from the edge.
            XCTAssertEqual(title.minX - toolbar.minX, MeetSpace.s200)
            XCTAssertEqual(toolbar.maxX - button.maxX, MeetSpace.s150)
            XCTAssertEqual(button.height, MeetSize.controlXs)
            XCTAssertEqual(button.midY, toolbar.midY)
            XCTAssertTrue(toolbar.contains(button))
        }
    }

    func testSharedManualSyncPreventsQueuedAndBusyDuplicatesAndStopsBusyStateOnCompletion() async throws {
        let source = HeldSync295Source()
        let model = try model(source)
        let button = MeetMeetingsSyncButton(model: model)
        model.syncNow()
        model.syncNow() // The pending Task is guarded even before busy becomes true.
        await waitUntil { model.busy }
        XCTAssertEqual(button.accessibilityLabel, "Syncing")
        model.syncNow()
        await source.release()
        await waitUntil { !model.busy && model.lastSync != nil }
        let calls = await source.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(button.accessibilityLabel, "Sync now")
        XCTAssertFalse(button.hasError)
        XCTAssertTrue(button.tooltip.hasPrefix("Sync now\nLast synced "))
    }

    func testFailureOverridesPreviousSyncTooltipAndSuccessfulRetryRemovesDot() async throws {
        let source = ImportSource([[]])
        let date = Date().addingTimeInterval(-300)
        let model = try model(source, now: date)
        let button = MeetMeetingsSyncButton(model: model)
        await model.sync(manual: true)
        XCTAssertEqual(model.lastSync, date)
        XCTAssertEqual(button.tooltip, "Sync now\nLast synced 5m ago")
        await source.setFailure(.network)
        await model.sync(manual: true)
        XCTAssertTrue(button.hasError)
        XCTAssertEqual(button.tooltip, "Sync now\n\(PlaudError.network.localizedDescription)")
        XCTAssertEqual(button.accessibilityLabel, "Sync now", "Failure must preserve the specified action label")
        XCTAssertEqual(button.accessibilityValue, "Sync failed: \(PlaudError.network.localizedDescription)")
        XCTAssertEqual(MeetConnectionStatus.failed.color, .statusError)
        await source.setFailure(nil)
        await model.sync(manual: true)
        XCTAssertFalse(button.hasError)
        XCTAssertNil(model.syncError)
        XCTAssertEqual(button.accessibilityValue, "")
        XCTAssertEqual(button.tooltip, "Sync now\nLast synced 5m ago")
    }

    func testMountedHeaderButtonHasButtonRoleAndPressRunsSharedSync() async throws {
        let source = HeldSync295Source()
        let model = try model(source)
        let host = NSHostingView(rootView: MeetMeetingsToolbar(model: model).frame(width: 600))
        host.frame = CGRect(x: 0, y: 0, width: 600, height: 40)
        host.layoutSubtreeIfNeeded()
        guard let button = accessible(host, label: "Sync now") else {
            throw XCTSkip("SwiftUI accessibility tree is unavailable in headless test runs; verify Meetings sync and AX labels interactively")
        }
        XCTAssertEqual(button.accessibilityRole(), .button)
        XCTAssertTrue(button.accessibilityPerformPress())
        await waitUntil { model.busy }
        host.layoutSubtreeIfNeeded()
        XCTAssertNotNil(accessible(host, label: "Syncing"))
        _ = accessible(host, label: "Syncing")?.accessibilityPerformPress()
        await source.release()
        await waitUntil { !model.busy && model.lastSync != nil }
        let calls = await source.calls
        XCTAssertEqual(calls, 1)
    }

    private func accessible(_ object: Any, label: String) -> (any NSAccessibilityProtocol)? {
        guard let item = object as? any NSAccessibilityProtocol else { return nil }
        if item.accessibilityLabel() == label { return item }
        for child in item.accessibilityChildren() ?? [] {
            if let found = accessible(child, label: label) { return found }
        }
        return nil
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "Sync did not reach the expected state")
    }
}

private actor HeldSync295Source: PlaudSource {
    private var held = true
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var calls = 0
    func authentication() async throws -> PlaudAuthentication { .signedIn }
    func signIn() async throws {}
    func recordings(_ request: PlaudListRequest) async throws -> PlaudRecordingsPage {
        calls += 1
        if held { await withCheckedContinuation { continuation = $0 } }
        return PlaudRecordingsPage(data: [], page: request.page, pageSize: 100)
    }
    func transcript(recordingID: String, cursor: String?, limit: Int) async throws -> PlaudTranscriptPage { .processing }
    func release() { held = false; continuation?.resume(); continuation = nil }
}
