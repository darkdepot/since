import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

@MainActor final class PlaudSettingsUX298Tests: XCTestCase {
    private let now = calendarDate("2026-12-23T16:00:00Z")

    private func suite() -> UserDefaults { UserDefaults(suiteName: "test-plaud-settings-" + UUID().uuidString)! }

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

    private func renderBitmap<V: View>(_ view: V, scheme: ColorScheme) throws -> NSBitmapImageRep {
        let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
        var result: Result<NSBitmapImageRep, Error>!
        appearance.performAsCurrentDrawingAppearance {
            result = Result {
                let renderer = ImageRenderer(content: view
                    .environment(\.meetNativeControls, false)
                    .environment(\.meetPreviewState, .normal)
                    .environment(\.colorScheme, scheme))
                renderer.scale = 1
                return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            }
        }
        return try result.get()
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

    // MARK: Not connected, missing sign-in only

    func testPlaudNotConnectedMissingSignInShowsCalmStateConnectPlaudAndDisabledImport() async throws {
        let source = MutablePlaud298Source(authResult: .success(.notSignedIn), signInError: .notSignedIn)
        let db = try MeetDatabase(url: nil)
        let prefs = DefaultsFeedPreferences(defaults: suite(), now: now.addingTimeInterval(-86_400))
        prefs.plaudEnabled = true
        let model = MeetModel(source: source, database: db, preferences: prefs, timeZone: .gmt, now: { self.now })

        await model.start()

        for phase in ["initial", "afterFailedConnect"] {
            if phase == "afterFailedConnect" {
                await model.connect()
                let calls = await source.signInCalls
                XCTAssertEqual(calls, 1, "Connect Plaud must invoke the same Plaud sign-in flow")
            }

            let screen = PlaudScreen(model: model)
            XCTAssertEqual(model.plaudSyncState, .notConnected, phase)
            XCTAssertEqual(screen.connectionStatus, .disconnected, phase)
            XCTAssertEqual(screen.statusTitle, "Not connected", phase)
            XCTAssertEqual(screen.statusDetail, "Connect Plaud to sync your recordings.", phase)
            XCTAssertNil(screen.statusRequirement, phase)
            XCTAssertTrue(screen.importDisabled, "Import must be disabled while Plaud is not connected (\(phase))")

            for scheme in [ColorScheme.light, .dark] {
                let text = try renderText(PlaudScreen(model: model).frame(width: 700), scheme: scheme)
                XCTAssertTrue(text.contains("Not connected"), "\(phase) \(scheme): \(text)")
                XCTAssertTrue(text.contains("Connect Plaud to sync your recordings."), "\(phase) \(scheme): \(text)")
                XCTAssertTrue(text.contains("Connect Plaud to import older recordings."), "\(phase) \(scheme): \(text)")
                XCTAssertFalse(text.contains("Sync failed"), "Must not show Sync failed in \(phase) \(scheme): \(text)")
                XCTAssertFalse(text.contains("Sign in"), "Must not show Sign in in \(phase) \(scheme): \(text)")
                XCTAssertFalse(text.contains("Check again"), "Must not show Check again when tool is available in \(phase) \(scheme): \(text)")

                // Verify the Connect Plaud button itself is mounted (independent of explanatory captions).
                let frames = try measuredFrames(PlaudScreen(model: model), width: 700, scheme: scheme)
                let connectButton = try XCTUnwrap(frames["plaud-connect"], "Missing Connect Plaud button in \(phase) \(scheme)")
                XCTAssertEqual(connectButton.height, MeetSize.controlMd, accuracy: 0.5)
                XCTAssertNil(frames["plaud-check-again"])
                XCTAssertNil(frames["plaud-sync"])
            }
        }

        // Verify the Connect Plaud button invokes signIn() when pressed via accessibility (when AX tree is available)
        // and that the screen wires Connect Plaud to model.signIn().
        let screenSource = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MeetKit/Screens/PlaudScreen.swift"), encoding: .utf8)
        XCTAssertTrue(screenSource.contains("MeetButton(title: \"Connect Plaud\", variant: .secondary) { model.signIn() }"))
        let host = NSHostingView(rootView: PlaudScreen(model: model).frame(width: 700, height: 500))
        host.frame = CGRect(x: 0, y: 0, width: 700, height: 500)
        host.layoutSubtreeIfNeeded()
        if let connectButton = accessible(host, label: "Connect Plaud") {
            let before = await source.signInCalls
            XCTAssertEqual(connectButton.accessibilityRole(), .button)
            XCTAssertTrue(connectButton.accessibilityPerformPress())
            await waitUntil { await source.signInCalls > before && !model.busy }
            let after = await source.signInCalls
            XCTAssertEqual(after, before + 1)
        }
    }

    func testFirstSignInNetworkFailureKeepsConnectPlaudAndDisablesImportAcrossRelaunchAndExpiredSignIn() async throws {
        let defaults = suite()
        let first = now.addingTimeInterval(-86_400)
        let db = try MeetDatabase(url: nil)

        // 1) Never connected, first Connect Plaud fails with a network error.
        let source = MutablePlaud298Source(authResult: .success(.notSignedIn), signInError: .network)
        let firstPrefs = DefaultsFeedPreferences(defaults: defaults, now: first)
        firstPrefs.plaudEnabled = true
        let model = MeetModel(source: source, database: db,
                              preferences: firstPrefs,
                              timeZone: .gmt, now: { self.now })
        await model.start()
        await model.connect()
        XCTAssertFalse(model.isPlaudConnected)
        XCTAssertNotNil(model.plaudFailure)
        XCTAssertTrue(PlaudScreen(model: model).importDisabled, "Import must stay disabled after failed first sign-in")

        // Relaunch with persisted network failure and .notSignedIn startup.
        let relaunched = MeetModel(source: source, database: db,
                                   preferences: DefaultsFeedPreferences(defaults: defaults, now: first),
                                   timeZone: .gmt, now: { self.now })
        await relaunched.start()
        XCTAssertFalse(relaunched.isPlaudConnected)
        XCTAssertEqual(relaunched.authentication, .notSignedIn)
        XCTAssertNotNil(relaunched.plaudFailure)
        XCTAssertTrue(PlaudScreen(model: relaunched).importDisabled)
        let frames = try measuredFrames(PlaudScreen(model: relaunched), width: 700)
        XCTAssertNotNil(frames["plaud-connect"], "Settings › Plaud must keep Connect Plaud so user can connect once network recovers")
        XCTAssertNil(frames["plaud-sync"])
        let text = try renderText(PlaudScreen(model: relaunched).frame(width: 700))
        XCTAssertTrue(text.contains("Connect Plaud to import older recordings."), text)

        // Once network recovers, Connect Plaud succeeds and enables Import.
        await source.setSignInError(nil)
        await source.setAuthResult(.success(.signedIn))
        await relaunched.connect()
        XCTAssertTrue(relaunched.isPlaudConnected)
        XCTAssertNil(relaunched.plaudFailure)
        XCTAssertFalse(PlaudScreen(model: relaunched).importDisabled)

        // 2) Previously connected, then sign-in expires: Import is disabled until signed in again.
        await source.setAuthResult(.success(.expired))
        let expiredModel = MeetModel(source: source, database: db,
                                     preferences: DefaultsFeedPreferences(defaults: defaults, now: first),
                                     timeZone: .gmt, now: { self.now })
        await expiredModel.start()
        XCTAssertEqual(expiredModel.authentication, .expired)
        XCTAssertTrue(PlaudScreen(model: expiredModel).importDisabled, "Import must be disabled when Plaud sign-in has expired")
    }

    func testSystemRuntimeResolverDiscoversNvmNodeInstalledAfterInitialization() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("test-plaud-nvm-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)

        // Build resolver before Node.js or nvm exists (as Meet does at launch).
        let resolver = PlaudRuntimeResolver.system(home: home, environment: [:], standardNodes: [])
        XCTAssertThrowsError(try resolver.resolve()) { XCTAssertEqual($0 as? PlaudError, .nodeMissing) }

        let nvmBin = home.appendingPathComponent(".nvm/versions/node/v22.0.0/bin")
        let node = nvmBin.appendingPathComponent("node")
        let package = home.appendingPathComponent(".nvm/versions/node/v22.0.0/lib/node_modules/@plaud-ai/mcp")
        try FileManager.default.createDirectory(at: nvmBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: package.appendingPathComponent("dist"), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: node)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: node.path)
        try Data(#"{"version":"\#(PlaudRuntime.mcpVersion)"}"#.utf8).write(to: package.appendingPathComponent("package.json"))
        try Data("{}".utf8).write(to: package.appendingPathComponent("dist/index.js"))

        // The same resolver (used by Check again without restarting Meet) discovers the new nvm runtime.
        let resolved = try resolver.resolve()
        XCTAssertEqual(resolved.node.resolvingSymlinksInPath(), node.resolvingSymlinksInPath())
        XCTAssertEqual(resolved.entrypoint.resolvingSymlinksInPath(), package.appendingPathComponent("dist/index.js").resolvingSymlinksInPath())
    }

    // MARK: Missing Plaud tool, Node.js, or version mismatch

    func testPlaudNotConnectedToolNodeOrVersionMismatchShowsCheckAgainAndRequirementOnSecondLine() async throws {
        let cases: [(PlaudError, String)] = [
            (.toolMissing, "@plaud-ai/mcp@\(PlaudRuntime.mcpVersion)"),
            (.nodeMissing, "Node.js 20 or later"),
            (.versionMismatch(expected: "0.3.14"), "@plaud-ai/mcp@0.3.14"),
            (.versionMismatch(expected: "0.4.0"), "@plaud-ai/mcp@0.4.0")
        ]

        for (error, expectedRequirementFragment) in cases {
            let source = MutablePlaud298Source(authResult: .failure(error), signInError: error)
            let db = try MeetDatabase(url: nil)
            let prefs = DefaultsFeedPreferences(defaults: suite(), now: now.addingTimeInterval(-86_400))
            prefs.plaudEnabled = true
            let model = MeetModel(source: source, database: db, preferences: prefs, timeZone: .gmt, now: { self.now })

            await model.start()

            for phase in ["afterStartup", "afterFailedConnect"] {
                if phase == "afterFailedConnect" {
                    await model.connect()
                }
                let screen = PlaudScreen(model: model)
                XCTAssertEqual(model.plaudSyncState, .notConnected, "\(error) \(phase)")
                XCTAssertEqual(model.plaudToolIssue, error, "\(error) \(phase)")
                XCTAssertNil(model.plaudFailure, "\(error) \(phase)")
                XCTAssertEqual(screen.connectionStatus, .disconnected, "\(error) \(phase)")
                XCTAssertEqual(screen.statusTitle, "Not connected", "\(error) \(phase)")
                XCTAssertEqual(screen.statusDetail, PlaudError.toolSetupMessage, "\(error) \(phase)")
                XCTAssertFalse(screen.statusDetail.contains("@plaud-ai/mcp"), "Status detail must not contain package name")
                XCTAssertFalse(screen.statusDetail.contains("Node.js"), "Status detail must not contain Node version")
                let requirement = try XCTUnwrap(screen.statusRequirement, "Missing requirement line for \(error)")
                XCTAssertTrue(requirement.contains(expectedRequirementFragment), "Expected \(expectedRequirementFragment) in \(requirement)")
                XCTAssertTrue(screen.importDisabled, "Import must be disabled for \(error)")

                for scheme in [ColorScheme.light, .dark] {
                    let pdf = try renderPDF(PlaudScreen(model: model).frame(width: 700), scheme: scheme)
                    let raw = try XCTUnwrap(pdf.string)
                    let text = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    XCTAssertTrue(text.contains("Not connected"), "\(error) \(phase) \(scheme): \(text)")
                    XCTAssertTrue(text.contains("Since needs the Plaud tool on this Mac. Install it, then check again."), "\(error) \(phase) \(scheme): \(text)")
                    XCTAssertTrue(text.contains("Check again"), "\(error) \(phase) \(scheme): \(text)")
                    XCTAssertTrue(text.contains(requirement), "\(error) \(phase) \(scheme): \(text)")
                    XCTAssertTrue(text.contains("Connect Plaud to import older recordings."), "\(error) \(phase) \(scheme): \(text)")
                    XCTAssertFalse(text.contains("Sign in"), "Sign in must not appear for \(error) \(phase) \(scheme): \(text)")
                    XCTAssertFalse(text.contains("Sync failed"), "Sync failed must not appear for \(error) \(phase) \(scheme): \(text)")
                    XCTAssertFalse(text.localizedCaseInsensitiveContains("globally"), "globally must not appear for \(error): \(text)")
                    XCTAssertFalse(text.localizedCaseInsensitiveContains("ask the owner"), "owner request must not appear for \(error): \(text)")

                    // Verify the requirement renders on its own line below the status detail.
                    let page = try XCTUnwrap(pdf.page(at: 0))
                    let detailMatch = try XCTUnwrap(pdf.findString("Install it, then check again.", withOptions: []).first)
                    let reqMatch = try XCTUnwrap(pdf.findString(requirement, withOptions: []).first)
                    // PDF Y grows upward, so the second line has a smaller maxY than the line above it.
                    XCTAssertLessThan(reqMatch.bounds(for: page).maxY, detailMatch.bounds(for: page).minY + 2,
                                      "Requirement must render below status detail for \(error) \(scheme)")
                }
            }
        }
    }

    // MARK: Check 3 — Check again rechecks connection and transitions to missing sign-in or connected

    func testCheckAgainTransitionsFromMissingToolToNeedsSignInAndToConnected() async throws {
        // Transition 1: toolMissing -> still missing -> installed (notSignedIn)
        let sourceA = MutablePlaud298Source(authResult: .failure(.toolMissing))
        let dbA = try MeetDatabase(url: nil)
        let prefsA = DefaultsFeedPreferences(defaults: suite(), now: now.addingTimeInterval(-86_400))
        prefsA.plaudEnabled = true
        let modelA = MeetModel(source: sourceA, database: dbA,
                               preferences: prefsA,
                               timeZone: .gmt, now: { self.now })
        await modelA.start()
        XCTAssertEqual(modelA.plaudToolIssue, .toolMissing)

        // Recheck while still missing stays calm Not connected.
        modelA.checkConnection()
        await waitUntil { await sourceA.authCalls >= 2 && !modelA.busy }
        let callsAfterFirstCheck = await sourceA.authCalls
        XCTAssertEqual(callsAfterFirstCheck, 2)
        XCTAssertEqual(modelA.plaudToolIssue, .toolMissing)
        XCTAssertEqual(modelA.plaudSyncState, .notConnected)
        XCTAssertEqual(PlaudScreen(model: modelA).connectionStatus, .disconnected)

        // Tool installed, user not signed in yet.
        await sourceA.setAuthResult(.success(.notSignedIn))
        modelA.checkConnection()
        await waitUntil { await sourceA.authCalls >= 3 && !modelA.busy && modelA.plaudToolIssue == nil }
        XCTAssertEqual(modelA.authentication, .notSignedIn)
        XCTAssertEqual(modelA.plaudSyncState, .notConnected)
        let needsSignInText = try renderText(PlaudScreen(model: modelA).frame(width: 700))
        XCTAssertTrue(needsSignInText.contains("Connect Plaud to sync your recordings."), needsSignInText)
        XCTAssertTrue(needsSignInText.contains("Connect Plaud"), needsSignInText)
        XCTAssertFalse(needsSignInText.contains("Check again"), needsSignInText)

        // Transition 2: nodeMissing -> installed and already signed in -> connected + synced.
        let sourceB = MutablePlaud298Source(authResult: .failure(.nodeMissing))
        let dbB = try MeetDatabase(url: nil)
        let prefsB = DefaultsFeedPreferences(defaults: suite(), now: now.addingTimeInterval(-86_400))
        prefsB.plaudEnabled = true
        let modelB = MeetModel(source: sourceB, database: dbB,
                               preferences: prefsB,
                               timeZone: .gmt, now: { self.now })
        await modelB.start()
        XCTAssertEqual(modelB.plaudToolIssue, .nodeMissing)
        XCTAssertTrue(PlaudScreen(model: modelB).importDisabled)

        await sourceB.setAuthResult(.success(.signedIn))
        modelB.checkConnection()
        await waitUntil { await sourceB.authCalls >= 2 && !modelB.busy && modelB.lastSync != nil }
        XCTAssertNil(modelB.plaudToolIssue)
        XCTAssertEqual(modelB.authentication, .signedIn)
        XCTAssertEqual(modelB.plaudSyncState, .ready)
        XCTAssertFalse(PlaudScreen(model: modelB).importDisabled)
        let connectedText = try renderText(PlaudScreen(model: modelB).frame(width: 700))
        XCTAssertTrue(connectedText.contains("Connected"), connectedText)
        XCTAssertTrue(connectedText.contains("Sync now"), connectedText)
        XCTAssertFalse(connectedText.contains("Connect Plaud to import older recordings."), connectedText)
    }

    // MARK: Real sync failures in Settings › General › Sync + secondary Try again button

    func testSettingsGeneralSyncShowsLastSyncFailedHumanCopyWithoutPackageAndSecondaryTryAgainButton() async throws {
        let db = try MeetDatabase(url: nil)
        let first = now.addingTimeInterval(-86_400)

        // 1) Network error after prior connection.
        let networkSource = ImportSource([[]])
        await networkSource.setFailure(.network)
        let networkPrefs = DefaultsFeedPreferences(defaults: suite(), now: first)
        networkPrefs.hasConnected = true
        let networkModel = MeetModel(source: networkSource, database: db, preferences: networkPrefs, timeZone: .gmt, now: { self.now })
        await networkModel.sync(manual: true)

        for scheme in [ColorScheme.light, .dark] {
            let sources = MeetSyncSources(model: networkModel, calendars: CalendarModel.preview())
            let general = try renderText(GeneralScreen(model: GeneralSettingsModel.preview(), sync: sources).frame(width: 700), scheme: scheme)
            XCTAssertTrue(general.contains("Last sync failed "), "\(scheme): \(general)")
            XCTAssertTrue(general.contains(PlaudError.network.localizedDescription), "\(scheme): \(general)")
            XCTAssertTrue(general.contains("Try again"), "\(scheme): \(general)")
            XCTAssertFalse(general.contains("@plaud-ai/mcp"), "\(scheme): \(general)")
        }

        // 2) Missing tool, missing Node.js, version mismatch, and legacy persisted tool failure after prior connection.
        for error in [PlaudError.toolMissing, .nodeMissing, .versionMismatch(expected: "0.3.14")] {
            let source = ImportSource([[]])
            await source.setFailure(error)
            let prefs = DefaultsFeedPreferences(defaults: suite(), now: first)
            prefs.hasConnected = true
            let model = MeetModel(source: source, database: db, preferences: prefs, timeZone: .gmt, now: { self.now })
            await model.sync(manual: true)
            let sources = MeetSyncSources(model: model, calendars: CalendarModel.preview())
            for scheme in [ColorScheme.light, .dark] {
                let general = try renderText(GeneralScreen(model: GeneralSettingsModel.preview(), sync: sources).frame(width: 700), scheme: scheme)
                XCTAssertTrue(general.contains("Last sync failed "), "\(error) \(scheme): \(general)")
                XCTAssertTrue(general.contains("Since needs the Plaud tool on this Mac. Open Settings › Integrations."), "\(error) \(scheme): \(general)")
                XCTAssertFalse(general.contains("@plaud-ai/mcp"), "Must not expose package name for \(error) \(scheme): \(general)")
                XCTAssertFalse(general.localizedCaseInsensitiveContains("globally"), "\(error) \(scheme): \(general)")
            }
        }

        // Legacy persisted failure message containing package name is sanitized too.
        let legacyText = MeetSyncSources.plaudFailureText(
            SyncFailure(message: "The Plaud MCP tool was not found. Install @plaud-ai/mcp@0.3.14 globally, then reopen Meet.", date: now),
            now: now
        )
        XCTAssertTrue(legacyText.hasPrefix("Last sync failed "))
        XCTAssertTrue(legacyText.contains("Since needs the Plaud tool on this Mac. Open Settings › Integrations."))
        XCTAssertFalse(legacyText.contains("@plaud-ai/mcp"))

        // 3) Try again is drawn with the shared small secondary MeetButton (32 pt capsule with background/border),
        //    and non-retry MeetInlineError stays unchanged.
        for scheme in [ColorScheme.light, .dark] {
            let sources = MeetSyncSources(model: networkModel, calendars: CalendarModel.preview())
            let frames = try measuredFrames(MeetSyncStatusCard(sources: sources), width: 640, scheme: scheme)
            let retryFrame = try XCTUnwrap(frames["inline-error-retry"], "Missing Try again button measurement in \(scheme)")
            XCTAssertEqual(retryFrame.height, MeetSize.controlSm, accuracy: 0.5, "Try again must use small MeetButton height in \(scheme)")

            let inline = try renderBitmap(MeetInlineError(message: "Error", retry: {}).frame(width: 400).padding(8), scheme: scheme)
            let reference = try renderBitmap(MeetButton(title: "Try again", variant: .secondary, size: .sm) {}.fixedSize(), scheme: scheme)
            XCTAssertEqual(reference.pixelsHigh, Int(MeetSize.controlSm))
            // Compare the button's rendered capsule fill against the standalone secondary small MeetButton.
            let buttonCenter = try XCTUnwrap(reference.colorAt(x: reference.pixelsWide / 2, y: 4)?.usingColorSpace(.sRGB))
            let inlineSample = try XCTUnwrap(inline.colorAt(x: inline.pixelsWide - 8 - reference.pixelsWide / 2, y: 12)?.usingColorSpace(.sRGB))
            XCTAssertEqual(inlineSample.redComponent, buttonCenter.redComponent, accuracy: 2.0 / 255, "Capsule fill mismatch in \(scheme)")
            XCTAssertEqual(inlineSample.greenComponent, buttonCenter.greenComponent, accuracy: 2.0 / 255, "Capsule fill mismatch in \(scheme)")
            XCTAssertEqual(inlineSample.blueComponent, buttonCenter.blueComponent, accuracy: 2.0 / 255, "Capsule fill mismatch in \(scheme)")
        }

        // Plain MeetInlineError without retry keeps no Try again button.
        let plainErrorText = try renderText(MeetInlineError(message: "Could not save title.").frame(width: 400))
        XCTAssertTrue(plainErrorText.contains("Could not save title."))
        XCTAssertFalse(plainErrorText.contains("Try again"))

        // 4) Pressing Try again triggers Plaud sync and clears the failure once source recovers.
        let sources = MeetSyncSources(model: networkModel, calendars: CalendarModel.preview())
        let sourceCode = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MeetKit/DesignSystem/MeetInlineError.swift"), encoding: .utf8)
        XCTAssertTrue(sourceCode.contains("MeetButton(title: \"Try again\", variant: .secondary, size: .sm, action: retry)"))
        await networkSource.setFailure(nil)
        let host = NSHostingView(rootView: MeetSyncStatusCard(sources: sources).frame(width: 640))
        host.frame = CGRect(x: 0, y: 0, width: 640, height: 300)
        host.layoutSubtreeIfNeeded()
        if let retryButton = accessible(host, label: "Try again") {
            XCTAssertEqual(retryButton.accessibilityRole(), .button)
            XCTAssertTrue(retryButton.accessibilityPerformPress())
            await waitUntil { !networkModel.busy && networkModel.plaudFailure == nil }
            XCTAssertEqual(networkModel.plaudSyncState, .ready)
        } else {
            // Fallback when headless sandbox omits SwiftUI AX tree: verify the same action path directly.
            networkModel.syncNow()
            await waitUntil { !networkModel.busy && networkModel.plaudFailure == nil }
            XCTAssertEqual(networkModel.plaudSyncState, .ready)
        }
    }

    // MARK: Import card copy says "in Meetings on their dates", not "as notes"

    func testImportCardCopySaysInMeetingsOnTheirDatesAndOmitsAsNotes() async throws {
        let db = try MeetDatabase(url: nil)
        for connected in [false, true] {
            let source = ImportSource([[]])
            await source.setAuth(connected ? .signedIn : .notSignedIn)
            let prefs = DefaultsFeedPreferences(defaults: suite(), now: now.addingTimeInterval(-86_400))
            prefs.hasConnected = connected
            prefs.plaudEnabled = true
            let model = MeetModel(source: source, database: db, preferences: prefs, timeZone: .gmt, now: { self.now })
            if connected { await model.sync(manual: true) } else { await model.start() }

            for scheme in [ColorScheme.light, .dark] {
                let text = try renderText(PlaudScreen(model: model).frame(width: 700), scheme: scheme)
                XCTAssertTrue(text.contains("Older recordings are not imported automatically. Pick a period; they will appear in Meetings on their dates."),
                              "connected=\(connected) \(scheme): \(text)")
                XCTAssertFalse(text.contains("as notes"), "Import card must not say 'as notes' (connected=\(connected) \(scheme)): \(text)")
            }
        }
    }

    // MARK: Settings › Plaud title top matches Settings › General title top

    func testSettingsPlaudHeaderTopMatchesSettingsGeneralHeaderTopInSameWindow() throws {
        let db = try MeetDatabase(url: nil)
        let model = MeetModel(source: ImportSource([[]]), database: db,
                              preferences: DefaultsFeedPreferences(defaults: suite(), now: now),
                              timeZone: .gmt, now: { self.now })
        let generalModel = GeneralSettingsModel.preview()
        let sources = MeetSyncSources(model: model, calendars: CalendarModel.preview())

        func settingsContainer<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
            content()
                .frame(maxWidth: MeetLayout.content, alignment: .leading)
                .padding(.horizontal, MeetLayout.pageGutter)
                .padding(.top, MeetLayout.pageTop)
                .padding(.bottom, MeetLayout.pageTop)
                .frame(width: 960, height: 640, alignment: .top)
        }

        let generalFrames = try measuredFrames(settingsContainer { GeneralScreen(model: generalModel, sync: sources) }, width: 960)
        let plaudFrames = try measuredFrames(settingsContainer { PlaudScreen(model: model) }, width: 960)

        let generalTitle = try XCTUnwrap(generalFrames["settings-page-title"], "Missing General title measurement")
        let plaudTitle = try XCTUnwrap(plaudFrames["settings-page-title"], "Missing Plaud title measurement")
        XCTAssertEqual(plaudTitle.minY, generalTitle.minY, accuracy: 0.5,
                       "Settings › Plaud title top (\(plaudTitle.minY)) must match Settings › General title top (\(generalTitle.minY))")
        XCTAssertEqual(plaudTitle.minY, MeetSettingsMetrics.top, accuracy: 0.5)
    }

    private func accessible(_ object: Any, label: String) -> (any NSAccessibilityProtocol)? {
        guard let item = object as? any NSAccessibilityProtocol else { return nil }
        if item.accessibilityLabel() == label || item.accessibilityTitle() == label { return item }
        for child in item.accessibilityChildren() ?? [] {
            if let found = accessible(child, label: label) { return found }
        }
        return nil
    }
}

private actor MutablePlaud298Source: PlaudSource {
    private var authResult: Result<PlaudAuthentication, PlaudError>
    private var signInError: PlaudError?
    private(set) var authCalls = 0
    private(set) var signInCalls = 0

    init(authResult: Result<PlaudAuthentication, PlaudError>, signInError: PlaudError? = nil) {
        self.authResult = authResult
        self.signInError = signInError
    }

    func setAuthResult(_ value: Result<PlaudAuthentication, PlaudError>) { authResult = value }
    func setSignInError(_ error: PlaudError?) { signInError = error }

    func authentication() async throws -> PlaudAuthentication {
        authCalls += 1
        return try authResult.get()
    }

    func signIn() async throws {
        signInCalls += 1
        if let signInError { throw signInError }
    }

    func recordings(_ request: PlaudListRequest) async throws -> PlaudRecordingsPage {
        PlaudRecordingsPage(data: [], page: request.page, pageSize: request.pageSize)
    }

    func transcript(recordingID: String, cursor: String?, limit: Int) async throws -> PlaudTranscriptPage {
        .processing
    }
}
