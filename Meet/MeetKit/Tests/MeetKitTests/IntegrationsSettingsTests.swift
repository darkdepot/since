import XCTest
import SwiftUI
import AppKit
import PDFKit
import WhisprCapture
import WhisprCore
@testable import WhisprMeetings
@testable import MeetKit

@MainActor final class IntegrationsSettingsTests: XCTestCase {
    private let now = calendarDate("2026-12-29T12:00:00Z")

    private func suite() -> UserDefaults {
        let name = "test-integrations-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func renderPDF<V: View>(_ view: V, scheme: ColorScheme = .light) throws -> PDFDocument {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view
            .environment(\.meetNativeControls, false)
            .environment(\.meetPreviewState, .normal)
            .environment(\.colorScheme, scheme)
        ).render { size, draw in
            var bounds = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
            context.beginPDFPage(nil); draw(context); context.endPDFPage(); context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data))
    }

    private func renderText<V: View>(_ view: V, scheme: ColorScheme = .light) throws -> String {
        try XCTUnwrap(renderPDF(view, scheme: scheme).string)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    private func measuredFrames<V: View>(_ view: V, width: CGFloat, scheme: ColorScheme = .light) throws -> [String: CGRect] {
        var frames: [String: CGRect] = [:]
        let measured = view
            .frame(width: width)
            .environment(\.meetNativeControls, false)
            .environment(\.meetPreviewState, .normal)
            .environment(\.colorScheme, scheme)
            .environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
        _ = try XCTUnwrap(ImageRenderer(content: measured).cgImage)
        return frames
    }

    private func waitUntil(_ condition: @escaping @MainActor () async -> Bool) async {
        for _ in 0..<400 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let met = await condition()
        XCTAssertTrue(met, "Condition not reached in time")
    }

    // MARK: AC1 & AC9 — Settings › Integrations layout, toggle, Granola Soon, light & dark

    func testIntegrationsSectionAndScreenLayoutInLightAndDarkForBothToggleStates() async throws {
        // Section renamed from Plaud to Integrations, in the Meetings group after Calendars, no Plaud section.
        let names = MeetSettingsSection.allCases.map(\.rawValue)
        XCTAssertEqual(names[4], "Integrations")
        XCTAssertEqual(MeetSettingsGroup.meetings.sections(showsRecording: true).map(\.rawValue),
                       ["Calendars", "Integrations", "Recording", "Summary"])
        XCTAssertFalse(names.contains("Plaud"))
        XCTAssertEqual(MeetSettingsSection.integrations.icon, .objectWaveform)
        XCTAssertNil(MeetSettingsSection.integrations.lucide)

        let db = try MeetDatabase(url: nil)
        let source = CountingPlaudSource(auth: .signedIn)
        let defaults = suite()
        let prefs = DefaultsFeedPreferences(defaults: defaults, now: now.addingTimeInterval(-86_400))
        let model = MeetModel(source: source, database: db, preferences: prefs, timeZone: .gmt, now: { self.now })
        XCTAssertFalse(model.plaudEnabled)

        for enabled in [false, true] {
            if model.plaudEnabled != enabled {
                model.plaudEnabled = enabled
                if enabled {
                    await waitUntil { await source.authCalls >= 1 && !model.busy }
                }
            }
            for scheme in [ColorScheme.light, .dark] {
                let text = try renderText(PlaudScreen(model: model).frame(width: 700), scheme: scheme)
                XCTAssertTrue(text.contains("Integrations"), "Missing title (enabled=\(enabled), \(scheme)): \(text)")
                XCTAssertTrue(text.contains("Plaud"), "Missing Plaud row (enabled=\(enabled), \(scheme)): \(text)")
                XCTAssertTrue(text.contains("Granola"), "Missing Granola row (enabled=\(enabled), \(scheme)): \(text)")
                XCTAssertTrue(text.contains("Soon"), "Missing Soon label (enabled=\(enabled), \(scheme)): \(text)")
                XCTAssertFalse(text.contains("Since only reads from Plaud"), "Page subtitle must be removed: \(text)")

                let frames = try measuredFrames(PlaudScreen(model: model), width: 700, scheme: scheme)
                XCTAssertNotNil(frames["plaud-toggle"], "Missing Plaud toggle (enabled=\(enabled), \(scheme))")

                if enabled {
                    XCTAssertTrue(text.contains("Sync new recordings automatically"), "Missing auto-sync row: \(text)")
                    XCTAssertTrue(text.contains("Import older recordings"), "Missing import card: \(text)")
                    XCTAssertNotNil(frames["plaud-sync"], "Missing sync button when connected & enabled")
                } else {
                    XCTAssertFalse(text.contains("Sync new recordings automatically"), "Auto-sync row must hide when Plaud is off: \(text)")
                    XCTAssertFalse(text.contains("Import older recordings"), "Import card must hide when Plaud is off: \(text)")
                    XCTAssertFalse(text.contains("Connect Plaud"), "Connect button must hide when Plaud is off: \(text)")
                    XCTAssertFalse(text.contains("Sync now"), "Sync now must hide when Plaud is off: \(text)")
                    XCTAssertNil(frames["plaud-sync"])
                    XCTAssertNil(frames["plaud-connect"])
                    XCTAssertNil(frames["plaud-check-again"])
                }

                // Verify ordering: Integrations -> Plaud -> (Plaud details if enabled) -> Granola / Soon.
                let pdf = try renderPDF(PlaudScreen(model: model).frame(width: 700), scheme: scheme)
                let page = try XCTUnwrap(pdf.page(at: 0))
                let titleBox = try XCTUnwrap(pdf.findString("Integrations", withOptions: []).first).bounds(for: page)
                let plaudBox = try XCTUnwrap(pdf.findString("Plaud", withOptions: []).first).bounds(for: page)
                let granolaBox = try XCTUnwrap(pdf.findString("Granola", withOptions: []).first).bounds(for: page)
                let soonBox = try XCTUnwrap(pdf.findString("Soon", withOptions: []).first).bounds(for: page)
                // PDF Y grows upward.
                XCTAssertGreaterThan(titleBox.minY, plaudBox.maxY, "Integrations title must sit above Plaud row")
                XCTAssertGreaterThan(plaudBox.minY, granolaBox.maxY, "Plaud row must sit above Granola row")
                XCTAssertEqual(granolaBox.midY, soonBox.midY, accuracy: 6, "Soon must sit on the Granola row")

                // Full window with Settings › Integrations shows Integrations (not Plaud) in the sidebar.
                let windowText = try renderText(MeetView(model: model, initialSettings: .integrations).frame(width: 1200, height: 800), scheme: scheme)
                XCTAssertTrue(windowText.contains("Integrations"), windowText)
                XCTAssertFalse(windowText.contains("Plaud"), "Settings sidebar must not list Plaud: \(windowText)")
            }
        }

        // Granola row is non-interactive: no button wrapping Granola or Soon.
        let screenSource = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MeetKit/Screens/PlaudScreen.swift"), encoding: .utf8)
        XCTAssertTrue(screenSource.contains(#"MeetSettingsRow(title: "Granola")"#))
        XCTAssertTrue(screenSource.contains(#"Text("Soon")"#))
    }

    // MARK: AC2 — Default value from prior connection (even before new DB clears sync dates) and persistence

    func testDefaultPlaudToggleOffForNewUserOnForPreviouslyConnectedIncludingNewDatabaseAndPersistsChoice() throws {
        let first = now.addingTimeInterval(-86_400)

        // 1) New user: defaults to false, immediately persisted, survives relaunch.
        do {
            let defaults = suite()
            XCTAssertNil(defaults.object(forKey: "meetPlaudEnabled"))
            let prefs = DefaultsFeedPreferences(defaults: defaults, now: first)
            let db = try MeetDatabase(url: nil)
            let model = MeetModel(source: CountingPlaudSource(), database: db, preferences: prefs, timeZone: .gmt, now: { self.now })
            XCTAssertFalse(model.plaudEnabled)
            XCTAssertEqual(defaults.object(forKey: "meetPlaudEnabled") as? Bool, false, "Initial choice must be saved immediately")

            // User enables Plaud without connecting yet -> survives relaunch.
            model.plaudEnabled = true
            XCTAssertEqual(defaults.object(forKey: "meetPlaudEnabled") as? Bool, true)
            let relaunched = MeetModel(source: CountingPlaudSource(), database: db,
                                       preferences: DefaultsFeedPreferences(defaults: defaults, now: first),
                                       timeZone: .gmt, now: { self.now })
            XCTAssertTrue(relaunched.plaudEnabled)
        }

        // 2) Previously connected via hasConnected -> defaults to true, saved, turning off survives relaunch without clearing hasConnected.
        do {
            let defaults = suite()
            defaults.set(true, forKey: "plaudHasConnected")
            let db = try MeetDatabase(url: nil)
            let model = MeetModel(source: CountingPlaudSource(), database: db,
                                  preferences: DefaultsFeedPreferences(defaults: defaults, now: first),
                                  timeZone: .gmt, now: { self.now })
            XCTAssertTrue(model.plaudEnabled)
            XCTAssertEqual(defaults.object(forKey: "meetPlaudEnabled") as? Bool, true)

            model.plaudEnabled = false
            XCTAssertEqual(defaults.object(forKey: "meetPlaudEnabled") as? Bool, false)
            XCTAssertTrue(defaults.bool(forKey: "plaudHasConnected"), "Disabling must not clear Plaud sign-in flag")

            let relaunched = MeetModel(source: CountingPlaudSource(), database: db,
                                       preferences: DefaultsFeedPreferences(defaults: defaults, now: first),
                                       timeZone: .gmt, now: { self.now })
            XCTAssertFalse(relaunched.plaudEnabled)
            XCTAssertTrue(relaunched.isPlaudConnected)
        }

        // 3) Previously connected via ONLY lastSync or ONLY lastFullScan, even when database.wasCreated clears both dates.
        for key in ["meetLastSync", "meetLastFullScan"] {
            let defaults = suite()
            defaults.set(first, forKey: key)
            XCTAssertFalse(defaults.bool(forKey: "plaudHasConnected"))

            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("test-integrations-newdb-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let newDB = try MeetDatabase(url: dir.appendingPathComponent("meet.sqlite"))
            XCTAssertTrue(newDB.wasCreated, "Test precondition: database must be newly created")

            let model = MeetModel(source: CountingPlaudSource(), database: newDB,
                                  preferences: DefaultsFeedPreferences(defaults: defaults, now: first),
                                  timeZone: .gmt, now: { self.now })
            XCTAssertTrue(model.plaudEnabled, "Must read prior connection from \(key) before new DB clears sync dates")
            XCTAssertEqual(defaults.object(forKey: "meetPlaudEnabled") as? Bool, true)
            XCTAssertNil(defaults.object(forKey: "meetLastSync"), "New DB still clears lastSync")
            XCTAssertNil(defaults.object(forKey: "meetLastFullScan"), "New DB still clears lastFullScan")

            // Next relaunch still remembers plaudEnabled == true even with cleared dates.
            let reopenedDB = try MeetDatabase(url: dir.appendingPathComponent("meet.sqlite"))
            let relaunched = MeetModel(source: CountingPlaudSource(), database: reopenedDB,
                                       preferences: DefaultsFeedPreferences(defaults: defaults, now: first),
                                       timeZone: .gmt, now: { self.now })
            XCTAssertTrue(relaunched.plaudEnabled)
        }
    }

    // MARK: AC3 — Zero Plaud source calls when disabled across startup, timer, and all manual commands

    func testDisabledPlaudMakesZeroSourceCallsOnStartTimerAndAllManualCommands() async throws {
        let source = CountingPlaudSource(auth: .signedIn)
        let db = try MeetDatabase(url: nil)
        let defaults = suite()
        let first = now.addingTimeInterval(-86_400)
        let prefs = DefaultsFeedPreferences(defaults: defaults, now: first)
        prefs.plaudEnabled = false
        let model = MeetModel(source: source, database: db, preferences: prefs, timeZone: .gmt, now: { self.now })
        XCTAssertFalse(model.plaudEnabled)

        await model.start()
        await model.timerFired()
        model.syncNow()
        await model.sync(manual: true)
        await model.sync(manual: false)
        model.signIn()
        await model.connect()
        model.checkConnection()
        await model.recheckConnection()
        model.importPeriod(from: first, through: now)
        await model.performImport(from: first, through: now)

        if let stray = model.operation { await stray.value }
        XCTAssertNil(model.operation)

        let counts = await source.counts()
        XCTAssertEqual(counts.auth, 0, "Disabled Plaud must never call authentication()")
        XCTAssertEqual(counts.signIn, 0, "Disabled Plaud must never call signIn()")
        XCTAssertEqual(counts.recordings, 0, "Disabled Plaud must never call recordings()")
        XCTAssertEqual(counts.transcript, 0, "Disabled Plaud must never call transcript()")
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.plaudFailure)
        XCTAssertNil(model.nextAttempt)
    }

    // MARK: AC4 — Turning Plaud off mid-import / mid-sync / mid-sign-in cancels and ignores late responses

    func testDisablingPlaudMidImportSavesAlreadyImportedStopsWorkAndIgnoresLateErrorOrSuccess() async throws {
        for lateOutcome in [LateResponsePlaudSource.LateOutcome.failure(.network), .successTranscript("Late transcript text")] {
            let db = try MeetDatabase(url: nil)
            let defaults = suite()
            let first = calendarDate("2026-12-20T00:00:00Z")
            let rec1 = try syntheticRecord("rec-cancel-1", "2026-12-28T09:00:00", title: "Alpha Standup")
            let rec2 = try syntheticRecord("rec-cancel-2", "2026-12-28T11:00:00", title: "Beta Planning")
            let rec3 = try syntheticRecord("rec-cancel-3", "2026-12-28T13:00:00", title: "Gamma Review")

            let source = LateResponsePlaudSource(records: [rec1, rec2, rec3], pauseOnTranscriptID: rec2.id)
            let prefs = DefaultsFeedPreferences(defaults: defaults, now: first)
            prefs.hasConnected = true
            let model = MeetModel(source: source, database: db, preferences: prefs, timeZone: .gmt, now: { self.now })
            XCTAssertTrue(model.plaudEnabled)

            model.importPeriod(from: first, through: now)
            await source.waitUntilPaused()
            let importTask = try XCTUnwrap(model.operation)

            // First recording is already imported and saved before we turn Plaud off.
            let savedBefore = try db.note(MeetDatabase.noteID(for: rec1.id))
            XCTAssertNotNil(savedBefore)
            XCTAssertEqual(savedBefore?.transcriptStatus, .ready)

            // Turn Plaud off mid-import.
            model.plaudEnabled = false
            XCTAssertFalse(model.busy)
            XCTAssertNil(model.progress)
            XCTAssertNil(model.operation)

            // Now deliver a late response from the source (ignoring task cancellation) and wait for the cancelled task to exit.
            await source.release(with: lateOutcome)
            await importTask.value

            // Already imported recording 1 remains intact.
            let savedAfter = try db.note(MeetDatabase.noteID(for: rec1.id))
            XCTAssertEqual(savedAfter?.title, "Alpha Standup")
            XCTAssertEqual(savedAfter?.transcriptStatus, .ready)

            // Recording 2's late transcript was NOT saved; recording 3 was never fetched.
            let rec2Saved = try db.note(MeetDatabase.noteID(for: rec2.id))
            XCTAssertNotEqual(rec2Saved?.transcriptStatus, .ready)
            XCTAssertNil(try db.note(MeetDatabase.noteID(for: rec3.id)))

            // No error persisted or shown anywhere.
            XCTAssertNil(model.plaudFailure)
            XCTAssertNil(prefs.plaudFailure)
            XCTAssertNil(model.syncError)
            XCTAssertNil(model.importMessage)
            XCTAssertEqual(model.plaudSyncState, .notConnected)
            XCTAssertNil(MeetSyncSources(model: model, calendars: CalendarModel.preview()).issue)
            XCTAssertFalse(model.busy)
            XCTAssertNil(model.progress)
        }
    }

    func testDisablingPlaudMidSyncAndMidSignInIgnoresLateErrors() async throws {
        let db = try MeetDatabase(url: nil)
        let first = calendarDate("2026-12-20T00:00:00Z")

        // 1) Mid-sync cancellation + late network error.
        do {
            let defaults = suite()
            let prefs = DefaultsFeedPreferences(defaults: defaults, now: first)
            prefs.hasConnected = true
            let source = LateResponsePlaudSource(records: [], pauseOnList: true)
            let model = MeetModel(source: source, database: db, preferences: prefs, timeZone: .gmt, now: { self.now })

            model.syncNow()
            await source.waitUntilPaused()
            let syncTask = try XCTUnwrap(model.operation)
            model.plaudEnabled = false
            await source.release(with: .failure(.network))
            await syncTask.value

            XCTAssertNil(model.plaudFailure)
            XCTAssertNil(prefs.plaudFailure)
            XCTAssertNil(model.syncError)
            XCTAssertNil(model.lastSync)
            XCTAssertFalse(model.busy)
        }

        // 2) Mid-sign-in cancellation + late authentication error.
        do {
            let defaults = suite()
            let prefs = DefaultsFeedPreferences(defaults: defaults, now: first)
            prefs.plaudEnabled = true
            let source = LateResponsePlaudSource(records: [], pauseOnSignIn: true)
            let model = MeetModel(source: source, database: db, preferences: prefs, timeZone: .gmt, now: { self.now })

            model.signIn()
            await source.waitUntilPaused()
            let signInTask = try XCTUnwrap(model.operation)
            model.plaudEnabled = false
            await source.release(with: .failure(.network))
            await signInTask.value

            XCTAssertNil(model.plaudFailure)
            XCTAssertNil(prefs.plaudFailure)
            XCTAssertNil(model.syncError)
            XCTAssertFalse(model.isPlaudConnected)
            XCTAssertFalse(model.busy)
        }
    }

    func testReenablingImmediatelyAfterMidImportDisableSyncsCleanly() async throws {
        let db = try MeetDatabase(url: nil)
        let defaults = suite()
        let first = calendarDate("2026-12-20T00:00:00Z")
        let rec = try syntheticRecord("rec-reopen-1", "2026-12-28T09:00:00", title: "Immediate Reenable Sync")
        let source = LateResponsePlaudSource(records: [rec], pauseOnList: true)
        let prefs = DefaultsFeedPreferences(defaults: defaults, now: first)
        prefs.hasConnected = true
        let model = MeetModel(source: source, database: db, preferences: prefs, timeZone: .gmt, now: { self.now })

        model.syncNow()
        await source.waitUntilPaused()
        let staleSyncTask = try XCTUnwrap(model.operation)

        // Turn off while the old recordings() call is still suspended, then turn right back on.
        model.plaudEnabled = false
        await source.disablePause()
        model.plaudEnabled = true
        await waitUntil { model.notes.count == 1 && !model.busy }

        // Release the old suspended call with a late error and wait for the stale task to finish.
        await source.release(with: .failure(.network))
        await staleSyncTask.value

        XCTAssertEqual(model.notes.map(\.plaudID), [rec.id])
        XCTAssertNil(model.plaudFailure)
        XCTAssertNil(model.syncError)
        XCTAssertEqual(model.plaudSyncState, .ready)
    }

    // MARK: AC5 & AC6 — Existing notes stay readable & searchable when off; re-enable catches up with no duplicates or resurrects

    func testDisableKeepsNotesSearchableAndSignInIntactAndReenableCatchesUpWithoutDuplicatesOrResurrectingDeleted() async throws {
        let db = try MeetDatabase(url: nil)
        let defaults = suite()
        let first = calendarDate("2026-12-20T00:00:00Z")
        let recA = try syntheticRecord("rec-keep-a", "2026-12-28T09:00:00", title: "Beacon Architecture Review")
        let recB = try syntheticRecord("rec-delete-b", "2026-12-28T10:00:00", title: "Cancelled Vendor Demo")
        let recC = try syntheticRecord("rec-pause-c", "2026-12-29T10:30:00", title: "Quarterly Roadmap Sync")

        let source = ImportSource([[recA, recB]])
        await source.setTranscript(recA.id, [syntheticTranscript("We finalized the Orion telemetry protocol.")])
        await source.setTranscript(recB.id, [syntheticTranscript("Vendor demo notes.")])
        await source.setTranscript(recC.id, [syntheticTranscript("Roadmap milestones for January.")])

        let prefs = DefaultsFeedPreferences(defaults: defaults, now: first)
        prefs.plaudEnabled = true
        let model = MeetModel(source: source, database: db, preferences: prefs, timeZone: .gmt, now: { self.now })

        // Initial sync imports A and B.
        await model.start()
        await model.waitForNotes { $0.count == 2 }
        XCTAssertTrue(prefs.hasConnected)

        // Delete B (writes tombstone).
        let noteB = try XCTUnwrap(db.note(MeetDatabase.noteID(for: recB.id)))
        try await db.delete(noteB)
        await model.waitForNotes { $0.count == 1 }

        // Turn Plaud off.
        model.plaudEnabled = false
        XCTAssertFalse(model.plaudEnabled)
        XCTAssertTrue(prefs.hasConnected, "Disabling must not reset Plaud sign-in")

        // Relaunch with Plaud disabled: imported meeting A opens and is found by search.
        let relaunched = MeetModel(source: source, database: db,
                                   preferences: DefaultsFeedPreferences(defaults: defaults, now: first),
                                   timeZone: .gmt, now: { self.now })
        XCTAssertFalse(relaunched.plaudEnabled)
        XCTAssertTrue(relaunched.isPlaudConnected)
        await relaunched.start()
        await relaunched.waitForNotes { $0.count == 1 }

        let noteAID = MeetDatabase.noteID(for: recA.id)
        relaunched.selectedID = noteAID
        await relaunched.waitForTranscript(.ready("**Speaker 1** · 00:42\nWe finalized the Orion telemetry protocol.\n"))

        let searchByTitle = try await db.appSearchResults("Beacon")
        XCTAssertEqual(searchByTitle.map(\.id), [noteAID])
        let searchByTranscript = try await db.appSearchResults("Orion")
        XCTAssertEqual(searchByTranscript.map(\.id), [noteAID])

        // While Plaud is off, recording C arrives on the server (A and B are still returned by the server too).
        await source.replacePages([[recC, recB, recA]])
        let requestsBeforeEnable = await source.requests.count

        // Re-enable Plaud: automatically checks auth and syncs immediately.
        relaunched.plaudEnabled = true
        await waitUntil { relaunched.notes.count == 2 && !relaunched.busy }
        let requestsAfterEnable = await source.requests.count
        XCTAssertGreaterThan(requestsAfterEnable, requestsBeforeEnable, "Enabling Plaud must sync immediately when signed in")

        // Verify no duplicates, deleted B did not return, and C from the pause appeared with its transcript.
        let plaudIDs = Set(relaunched.notes.map(\.plaudID))
        XCTAssertEqual(relaunched.notes.count, 2)
        XCTAssertEqual(plaudIDs, [recA.id, recC.id])
        XCTAssertFalse(plaudIDs.contains(recB.id), "Deleted recording must not reappear")
        let noteC = try XCTUnwrap(db.note(MeetDatabase.noteID(for: recC.id)))
        XCTAssertEqual(noteC.transcriptStatus, .ready)
        XCTAssertTrue(noteC.transcript.contains("Roadmap milestones"))
    }

    // MARK: AC7 — Disabled Plaud hides "Plaud error" in sidebar while Calendar & Agent errors stay visible

    func testDisabledPlaudSuppressesSidebarPlaudErrorWhileKeepingCalendarAndAgentErrors() async throws {
        let db = try MeetDatabase(url: nil)
        let defaults = suite()
        let first = now.addingTimeInterval(-86_400)
        let prefs = DefaultsFeedPreferences(defaults: defaults, now: first)
        prefs.hasConnected = true
        let source = ImportSource([[]])
        await source.setFailure(.network)
        let model = MeetModel(source: source, database: db, preferences: prefs, timeZone: .gmt, now: { self.now })

        let calSource = MeetingTestSource([])
        let calendars = CalendarModel(source: calSource, preferences: CalendarPreferences(defaults: suite()), clock: FakeCalendarClock(now))
        model.configureMeetings(calendars)

        // While enabled: Plaud failure appears in sidebar.
        await model.sync(manual: true)
        XCTAssertNotNil(model.plaudFailure)
        XCTAssertEqual(MeetSyncSources(model: model, calendars: calendars).issue, .plaud)

        // Disable Plaud: sidebar no longer shows "Plaud error", sync button has no error.
        model.plaudEnabled = false
        XCTAssertNil(MeetSyncSources(model: model, calendars: calendars).issue)
        XCTAssertEqual(model.plaudSyncState, .notConnected)
        XCTAssertFalse(MeetMeetingsSyncButton(model: model).hasError)
        for scheme in [ColorScheme.light, .dark] {
            let sidebar = try renderText(
                MeetAppSidebar(settings: .constant(false), section: .constant(.general),
                               syncIssue: MeetSyncSources(model: model, calendars: calendars).issue).frame(height: 700),
                scheme: scheme
            )
            XCTAssertFalse(sidebar.contains("Plaud error"), "Sidebar must not show Plaud error in \(scheme): \(sidebar)")
        }

        // Calendar error still shows in sidebar when Plaud is off.
        await calSource.setFailure(true)
        await model.reconcileMeetings()
        XCTAssertEqual(MeetSyncSources(model: model, calendars: calendars).issue, .calendar)
        let calSidebar = try renderText(
            MeetAppSidebar(settings: .constant(false), section: .constant(.general),
                           syncIssue: MeetSyncSources(model: model, calendars: calendars).issue).frame(height: 700)
        )
        XCTAssertTrue(calSidebar.contains("Calendar error"), calSidebar)

        // Agent offline error still shows in sidebar when Plaud is off.
        let agentDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ag-off-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: agentDir) }
        let lease = try AgentInstanceLock(directory: agentDir)
        try FileManager.default.createDirectory(at: agentDir.appendingPathComponent("agent.sock"), withIntermediateDirectories: false)
        let agent = AgentConnection(lease: lease)
        defer { agent.stop() }
        XCTAssertEqual(MeetSyncSources(model: model, calendars: calendars, agent: agent).issue, .agent)
        let agentSidebar = try renderText(
            MeetAppSidebar(settings: .constant(false), section: .constant(.general),
                           syncIssue: MeetSyncSources(model: model, calendars: calendars, agent: agent).issue).frame(height: 700)
        )
        XCTAssertTrue(agentSidebar.contains("Agent offline"), agentSidebar)
    }

    // MARK: AC8 — Calendar reconciliation works identically with Plaud enabled and disabled

    func testCalendarReconciliationRunsIdenticallyWithPlaudEnabledAndDisabled() async throws {
        let meetingTime = now.addingTimeInterval(-7200)
        let event = meetingEvent("Design Sync", meetingTime)

        for enabled in [true, false] {
            let db = try MeetDatabase(url: nil)
            let defaults = suite()
            let first = now.addingTimeInterval(-86_400)
            let prefs = DefaultsFeedPreferences(defaults: defaults, now: first)
            prefs.plaudEnabled = enabled
            let plaud = CountingPlaudSource(auth: .signedIn)
            let calSource = MeetingTestSource([event])
            let calendars = CalendarModel(source: calSource, preferences: CalendarPreferences(defaults: suite()), clock: FakeCalendarClock(now))
            let model = MeetModel(source: plaud, database: db, preferences: prefs, timeZone: .gmt, now: { self.now })
            model.configureMeetings(calendars)

            await model.start()
            await waitUntil { model.feedItems.contains { $0.meeting?.title == "Design Sync" } }

            XCTAssertNotNil(calendars.preferences.lastReconcile)
            XCTAssertNil(calendars.reconcileFailure)
            let plaudCounts = await plaud.counts()
            if enabled {
                XCTAssertEqual(plaudCounts.auth, 1)
                XCTAssertEqual(plaudCounts.recordings, 1)
            } else {
                XCTAssertEqual(plaudCounts.auth, 0)
                XCTAssertEqual(plaudCounts.recordings, 0)
            }

            // Subsequent reconcile on calendar change works identically without Plaud too.
            let moved = CalendarEvent(
                calendarItemExternalID: event.calendarItemExternalID,
                calendarID: event.calendarID,
                calendarTitle: event.calendarTitle,
                title: "Design Sync Updated",
                start: meetingTime.addingTimeInterval(300),
                end: meetingTime.addingTimeInterval(3900),
                attendees: event.attendees
            )
            await calSource.update([moved])
            await model.reconcileMeetings()
            await waitUntil { model.feedItems.contains { $0.meeting?.title == "Design Sync Updated" } }
            if !enabled {
                let afterCounts = await plaud.counts()
                XCTAssertEqual(afterCounts.auth, 0)
                XCTAssertEqual(afterCounts.recordings, 0)
            }
        }
    }

    // MARK: Enabling Plaud during Storage reset checks connection once after reset finishes

    func testEnablingPlaudDuringStorageResetChecksConnectionOnceAfterResetFinishes() async throws {
        // Case 1: Enable Plaud while Storage reset is running (even toggling on -> off -> on) -> checks auth ONCE after reset ends.
        do {
            let root = FileManager.default.temporaryDirectory.appending(path: "test-plaud-reset-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let db = try MeetDatabase(url: nil)
            let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
            let settings = RecordingSettings(
                root: root,
                preferences: .init(defaults: suite()),
                models: SpeechModels(inspect: { [] }, prepare: { _ in })
            )
            let devices = RecordingDevices(
                microphones: [.init(id: 8, uid: "fixture", name: "Fixture")],
                outputs: [],
                microphoneAccess: .allowed,
                macAccess: 0
            )
            let controller = MeetingRecording(database: db, settings: settings, request: { devices }, capture: { _, store, id in
                let writer = try await store.createRecording(id: id)
                for channel in [Channel.mic, .remote] {
                    _ = try await writer.accept(Array(repeating: 41, count: 2400), channel: channel, startUS: 0)
                }
                return ResetFixtureCall(writer: writer)
            })
            let work = Task { await controller.run(store: store) }
            defer { work.cancel() }
            await waitUntil { controller.canStart }

            let source = CountingPlaudSource(auth: .signedIn)
            let prefs = DefaultsFeedPreferences(defaults: suite(), now: now.addingTimeInterval(-86_400))
            prefs.plaudEnabled = false
            let model = MeetModel(
                source: source,
                databaseResult: .success(db),
                preferences: prefs,
                timeZone: .gmt,
                now: { self.now },
                recordings: controller
            )
            XCTAssertFalse(model.plaudEnabled)

            let started = await controller.start(MeetMeeting(event: meetingEvent("Reset Sync", now)))
            XCTAssertNotNil(started)

            model.pendingRecordingDeletion = .reset
            let reset = Task { await model.confirmRecordingDeletion() }
            await waitUntil { controller.resetting && model.busy }

            // Toggle Plaud on (and off/on again) while Storage reset is active.
            model.plaudEnabled = true
            model.plaudEnabled = false
            model.plaudEnabled = true
            let duringReset = await source.counts()
            XCTAssertEqual(duringReset.auth, 0, "Plaud auth must wait until Storage reset completes")

            // Finish the active capture so Storage reset completes.
            await controller.stop()
            await reset.value

            // Wait for the post-reset Plaud auth check if it is still running (it may finish before reset.value resumes).
            if let deferredCheck = model.operation {
                await deferredCheck.value
            }
            let afterReset = await source.counts()
            XCTAssertEqual(afterReset.auth, 1, "Plaud must check authentication exactly once after reset finishes")
            XCTAssertEqual(model.authentication, .signedIn)
            XCTAssertTrue(model.plaudEnabled)
            XCTAssertFalse(model.busy)
            XCTAssertNil(model.operation)

            // A subsequent reset while Plaud is already enabled must not trigger an extra auth check.
            model.pendingRecordingDeletion = .reset
            await model.confirmRecordingDeletion()
            XCTAssertNil(model.operation)
            let afterSecondReset = await source.counts()
            XCTAssertEqual(afterSecondReset.auth, 1)

            work.cancel()
            await work.value
            try await store.close()
        }

        // Case 2: Enable Plaud during reset, then disable it before reset finishes -> zero auth calls after reset.
        do {
            let root = FileManager.default.temporaryDirectory.appending(path: "test-plaud-reset-cancel-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let db = try MeetDatabase(url: nil)
            let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
            let settings = RecordingSettings(
                root: root,
                preferences: .init(defaults: suite()),
                models: SpeechModels(inspect: { [] }, prepare: { _ in })
            )
            let devices = RecordingDevices(
                microphones: [.init(id: 8, uid: "fixture", name: "Fixture")],
                outputs: [],
                microphoneAccess: .allowed,
                macAccess: 0
            )
            let controller = MeetingRecording(database: db, settings: settings, request: { devices }, capture: { _, store, id in
                let writer = try await store.createRecording(id: id)
                for channel in [Channel.mic, .remote] {
                    _ = try await writer.accept(Array(repeating: 41, count: 2400), channel: channel, startUS: 0)
                }
                return ResetFixtureCall(writer: writer)
            })
            let work = Task { await controller.run(store: store) }
            defer { work.cancel() }
            await waitUntil { controller.canStart }

            let source = CountingPlaudSource(auth: .signedIn)
            let prefs = DefaultsFeedPreferences(defaults: suite(), now: now.addingTimeInterval(-86_400))
            prefs.plaudEnabled = false
            let model = MeetModel(
                source: source,
                databaseResult: .success(db),
                preferences: prefs,
                timeZone: .gmt,
                now: { self.now },
                recordings: controller
            )

            let started = await controller.start(MeetMeeting(event: meetingEvent("Reset Sync", now)))
            XCTAssertNotNil(started)

            model.pendingRecordingDeletion = .reset
            let reset = Task { await model.confirmRecordingDeletion() }
            await waitUntil { controller.resetting && model.busy }

            model.plaudEnabled = true
            model.plaudEnabled = false

            await controller.stop()
            await reset.value

            XCTAssertNil(model.operation)
            let afterReset = await source.counts()
            XCTAssertEqual(afterReset.auth, 0, "Disabled Plaud must not check authentication after reset")
            XCTAssertFalse(model.busy)

            work.cancel()
            await work.value
            try await store.close()
        }
    }

    // MARK: Legacy Settings › Plaud persisted error text recognition

    func testLegacySettingsPlaudErrorMessagesRemainRecognizedAndNormalizeToIntegrations() throws {
        let legacySince = "Since needs the Plaud tool on this Mac. Open Settings › Plaud."
        let legacyMeet = "Meet needs the Plaud tool on this Mac. Open Settings › Plaud."
        let expected = "Since needs the Plaud tool on this Mac. Open Settings › Integrations."

        XCTAssertEqual(PlaudError.toolSyncFailureMessage, expected)
        for legacy in [legacySince, legacyMeet] {
            XCTAssertTrue(PlaudError.isUnconnectedFailureMessage(legacy), legacy)
            XCTAssertEqual(MeetSyncSources.plaudFailureReason(legacy), expected, legacy)
            let rendered = MeetSyncSources.plaudFailureText(SyncFailure(message: legacy, date: now), now: now)
            XCTAssertTrue(rendered.contains(expected), rendered)
            XCTAssertFalse(rendered.contains("Settings › Plaud"), rendered)
        }
    }
}

private actor ResetFixtureCall: MeetingCapture {
    let writer: MeetingRecorder
    var paused = false
    var warning: String?
    init(writer: MeetingRecorder) { self.writer = writer }
    func pause() { paused = true }
    func resume() { paused = false }
    func setWarning(_ text: String?) { warning = text }
    func meter() -> RecordingMeter { .init(elapsedUS: 100_000, paused: paused, level: paused ? 0 : 0.42, warning: warning) }
    func stop() async throws -> StoredRecording { try await writer.close(endUS: 100_000) }
}

private actor CountingPlaudSource: PlaudSource {
    private let auth: PlaudAuthentication
    private(set) var authCalls = 0
    private(set) var signInCalls = 0
    private(set) var recordingsCalls = 0
    private(set) var transcriptCalls = 0

    init(auth: PlaudAuthentication = .signedIn) { self.auth = auth }

    func counts() -> (auth: Int, signIn: Int, recordings: Int, transcript: Int) {
        (authCalls, signInCalls, recordingsCalls, transcriptCalls)
    }

    func authentication() async throws -> PlaudAuthentication {
        authCalls += 1
        return auth
    }
    func signIn() async throws { signInCalls += 1 }
    func recordings(_ request: PlaudListRequest) async throws -> PlaudRecordingsPage {
        recordingsCalls += 1
        return PlaudRecordingsPage(data: [], page: request.page, pageSize: request.pageSize)
    }
    func transcript(recordingID: String, cursor: String?, limit: Int) async throws -> PlaudTranscriptPage {
        transcriptCalls += 1
        return .processing
    }
}

private actor LateResponsePlaudSource: PlaudSource {
    enum LateOutcome: Sendable {
        case failure(PlaudError)
        case successTranscript(String)
    }

    private let records: [PlaudRecording]
    private var pauseOnTranscriptID: String?
    private var pauseOnList: Bool
    private var pauseOnSignIn: Bool
    private var paused = false
    private var pauseWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<LateOutcome, Never>?

    init(records: [PlaudRecording], pauseOnTranscriptID: String? = nil, pauseOnList: Bool = false, pauseOnSignIn: Bool = false) {
        self.records = records
        self.pauseOnTranscriptID = pauseOnTranscriptID
        self.pauseOnList = pauseOnList
        self.pauseOnSignIn = pauseOnSignIn
    }

    func disablePause() {
        pauseOnTranscriptID = nil
        pauseOnList = false
        pauseOnSignIn = false
    }

    func waitUntilPaused() async {
        if paused { return }
        await withCheckedContinuation { pauseWaiter = $0 }
    }

    func release(with outcome: LateOutcome) {
        releaseWaiter?.resume(returning: outcome)
        releaseWaiter = nil
    }

    private func suspendIgnoringCancellation() async -> LateOutcome {
        paused = true
        pauseWaiter?.resume()
        pauseWaiter = nil
        return await withCheckedContinuation { releaseWaiter = $0 }
    }

    func authentication() async throws -> PlaudAuthentication { .signedIn }

    func signIn() async throws {
        if pauseOnSignIn {
            let outcome = await suspendIgnoringCancellation()
            if case .failure(let error) = outcome { throw error }
        }
    }

    func recordings(_ request: PlaudListRequest) async throws -> PlaudRecordingsPage {
        if pauseOnList {
            let outcome = await suspendIgnoringCancellation()
            if case .failure(let error) = outcome { throw error }
        }
        return PlaudRecordingsPage(data: records, page: request.page, pageSize: request.pageSize)
    }

    func transcript(recordingID: String, cursor: String?, limit: Int) async throws -> PlaudTranscriptPage {
        if recordingID == pauseOnTranscriptID {
            let outcome = await suspendIgnoringCancellation()
            switch outcome {
            case .failure(let error): throw error
            case .successTranscript(let text): return syntheticTranscript(text)
            }
        }
        return syntheticTranscript("Imported transcript for \(recordingID).")
    }
}
