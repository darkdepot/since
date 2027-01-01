import XCTest

final class SinceUITests: XCTestCase {
    private enum Fixture {
        static let primaryMeetingRowID = "meeting-row-84F52901-2AB7-52C6-8625-0FE6F988FB29"
        static let secondMeetingRowID = "meeting-row-7F75F6D0-4122-5BDB-B7C4-D363E0C6DAD1"
        static let thirdMeetingRowID = "meeting-row-D6A0397F-DF8C-5806-BA38-C2BC6B54DB84"
        static let primaryNotesSnippet = "Confirm onboarding guide screenshots before Friday."

        static let primaryPromiseRowID = "promise-row-11111111-1111-4111-8111-111111111101"
        static let primaryPromiseStatusID = "promise-status-11111111-1111-4111-8111-111111111101"
    }

    private struct ReadinessRecord: Decodable {
        let app: String
        let bundleIdentifier: String
        let version: String
        let build: String
        let commit: String
        let pid: Int32
        let readyAt: String
    }

    private struct SetupError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private var app: XCUIApplication!
    private var qaDirectory: URL!
    private var expectedCommit: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false

        let env = ProcessInfo.processInfo.environment
        guard let qaRoot = env["SINCE_QA_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !qaRoot.isEmpty, qaRoot.hasPrefix("/") else {
            throw SetupError(message: "SINCE_QA_ROOT must be set to an absolute temporary root outside ~/Library (pass TEST_RUNNER_SINCE_QA_ROOT as an environment variable before xcodebuild).")
        }
        guard let commit = env["SINCE_QA_EXPECTED_COMMIT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !commit.isEmpty else {
            throw SetupError(message: "SINCE_QA_EXPECTED_COMMIT must be set to the built commit SHA (pass TEST_RUNNER_SINCE_QA_EXPECTED_COMMIT as an environment variable before xcodebuild).")
        }
        expectedCommit = commit

        // The sandboxed UI test runner can read outside its container but cannot create or delete
        // folders there. Pick a short subfolder name; Since Dev validates and creates it on launch.
        let shortID = String(UUID().uuidString.prefix(6)).lowercased()
        qaDirectory = URL(fileURLWithPath: qaRoot, isDirectory: true)
            .appendingPathComponent("s-\(shortID)", isDirectory: true)

        app = XCUIApplication()
        app.launchEnvironment["SINCE_QA_MODE"] = "1"
        app.launchEnvironment["SINCE_QA_DIR"] = qaDirectory.path
        app.launchArguments += ["-NSQuitAlwaysKeepsWindows", "NO"]
    }

    override func tearDownWithError() throws {
        if let app {
            app.terminate()
        }
        try super.tearDownWithError()
    }

    // MARK: - Scenarios

    func testFeedScenario() throws {
        let readiness = try launchAndVerifyReadiness()
        XCTAssertEqual(readiness.bundleIdentifier, "io.darkdepot.since.dev")

        let feed = app.descendants(matching: .any)["meetings-feed"].firstMatch
        XCTAssertTrue(feed.waitForExistence(timeout: 15), "Meetings feed should appear")

        XCTAssertTrue(app.buttons[Fixture.primaryMeetingRowID].waitForExistence(timeout: 10), "Primary synthetic meeting should appear in feed")
        XCTAssertTrue(app.buttons[Fixture.secondMeetingRowID].waitForExistence(timeout: 5), "Second synthetic meeting should appear in feed")
        XCTAssertTrue(app.buttons[Fixture.thirdMeetingRowID].waitForExistence(timeout: 5), "Third synthetic meeting should appear in feed")

        pauseForVideo()
    }

    func testMeetingScenario() throws {
        _ = try launchAndVerifyReadiness()

        let primaryRow = app.buttons[Fixture.primaryMeetingRowID].firstMatch
        XCTAssertTrue(primaryRow.waitForExistence(timeout: 15), "Primary meeting row should exist")
        primaryRow.click()

        let titleElement = app.descendants(matching: .any)["note-header-title"].firstMatch
        XCTAssertTrue(titleElement.waitForExistence(timeout: 10), "Meeting header title should appear")

        // Summary tab
        let summaryTab = app.buttons["note-tab-summary"].firstMatch
        XCTAssertTrue(summaryTab.waitForExistence(timeout: 10), "Summary tab should exist")
        summaryTab.click()
        let summaryContent = app.descendants(matching: .any)["meeting-summary-content"].firstMatch
        XCTAssertTrue(summaryContent.waitForExistence(timeout: 10), "Summary content should appear")
        pauseForVideo()

        // Transcript tab
        let transcriptTab = app.buttons["note-tab-transcript"].firstMatch
        XCTAssertTrue(transcriptTab.waitForExistence(timeout: 10), "Transcript tab should exist")
        transcriptTab.click()
        let transcriptContent = app.descendants(matching: .any)["meeting-transcript-content"].firstMatch
        XCTAssertTrue(transcriptContent.waitForExistence(timeout: 10), "Transcript content should appear")
        pauseForVideo()

        // Notes tab
        let notesTab = app.buttons["note-tab-notes"].firstMatch
        XCTAssertTrue(notesTab.waitForExistence(timeout: 10), "Notes tab should exist")
        notesTab.click()
        let notesEditor = app.textViews["meeting-notes-editor"].firstMatch
        XCTAssertTrue(notesEditor.waitForExistence(timeout: 10), "Notes editor should appear")
        let notesValue = notesEditor.value as? String ?? ""
        XCTAssertTrue(notesValue.contains(Fixture.primaryNotesSnippet), "Notes editor should display synthetic notes text")
        pauseForVideo()
    }

    func testPromisesScenario() throws {
        _ = try launchAndVerifyReadiness()

        let promisesSidebar = app.buttons["sidebar-promises"].firstMatch
        XCTAssertTrue(promisesSidebar.waitForExistence(timeout: 15), "Promises sidebar item should exist")
        promisesSidebar.click()

        let promisesList = app.descendants(matching: .any)["promises-list"].firstMatch
        XCTAssertTrue(promisesList.waitForExistence(timeout: 10), "Promises list should appear")

        let promiseRow = app.buttons[Fixture.primaryPromiseRowID].firstMatch
        XCTAssertTrue(promiseRow.waitForExistence(timeout: 10), "Primary synthetic promise should appear in Open list")
        pauseForVideo()

        let statusButton = app.buttons[Fixture.primaryPromiseStatusID].firstMatch
        XCTAssertTrue(statusButton.waitForExistence(timeout: 10), "Status button for primary promise should exist")
        statusButton.click()

        let doneOption = app.buttons["promise-status-option-done"].firstMatch
        XCTAssertTrue(doneOption.waitForExistence(timeout: 10), "Done status option should appear in status menu")
        doneOption.click()

        let leftOpen = waitUntilDisappeared(promiseRow, timeout: 10)
        XCTAssertTrue(leftOpen, "Completed promise should move out of Open list")

        let closedFilter = app.buttons["promises-filter-closed"].firstMatch
        XCTAssertTrue(closedFilter.waitForExistence(timeout: 10), "Closed filter tab should exist")
        closedFilter.click()

        let closedPromiseRow = app.buttons[Fixture.primaryPromiseRowID].firstMatch
        XCTAssertTrue(closedPromiseRow.waitForExistence(timeout: 10), "Completed promise should appear in Closed list")
        pauseForVideo()
    }

    // MARK: - Helpers

    private func launchAndVerifyReadiness() throws -> ReadinessRecord {
        app.launch()
        app.activate()

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15), "Main Since window should appear")

        let readinessURL = qaDirectory.appendingPathComponent("ready.json")
        let deadline = Date().addingTimeInterval(15)
        while !FileManager.default.fileExists(atPath: readinessURL.path) && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: readinessURL.path), "Readiness file should be written after window appears")

        let data = try Data(contentsOf: readinessURL)
        let record = try JSONDecoder().decode(ReadinessRecord.self, from: data)
        XCTAssertFalse(record.version.isEmpty, "Readiness version must not be empty")
        XCTAssertFalse(record.build.isEmpty, "Readiness build number must not be empty")
        XCTAssertEqual(record.bundleIdentifier, "io.darkdepot.since.dev")
        XCTAssertEqual(record.commit, expectedCommit, "Readiness commit must match the built commit")

        XCTAssertTrue(FileManager.default.fileExists(atPath: qaDirectory.appendingPathComponent("since.sqlite").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: qaDirectory.appendingPathComponent("preferences.plist").path))
        return record
    }

    private func waitUntilDisappeared(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private func pauseForVideo() {
        Thread.sleep(forTimeInterval: 3.0)
    }
}
