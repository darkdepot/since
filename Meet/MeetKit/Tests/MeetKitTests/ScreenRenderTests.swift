import XCTest
import SwiftUI
import AppKit
import Combine
import GRDB
import PDFKit
import WhisprCore
import WhisprMeetings
@testable import MeetKit

/// Synthetic fixtures only. Image files are emitted to TMPDIR, never to the repository.
@MainActor final class ScreenRenderTests: XCTestCase {
    func testLoadedFeedAndReadErrorRenderTogetherAndRetryClearsErrorInBothThemes() async throws {
        for scheme in [ColorScheme.light, .dark] {
            let database = try MeetDatabase(url: nil)
            let record = try syntheticRecord("cached-feed", "2026-11-03T08:00:00", title: "Retained planning note")
            let note = try XCTUnwrap(database.save(recording: record, transcript: "Cached transcript"))
            let model = MeetModel(source: ImportSource([[]]), database: database,
                preferences: MemoryFeedPreferences(record.start), timeZone: .gmt)
            XCTAssertEqual(model.notes.map(\.id), [note.id])
            let failed = observedExpectation("Feed observation error") { model.databaseError != nil }
            try await database.writer.write { db in
                try db.execute(sql: "ALTER TABLE notes RENAME TO unavailableNotes")
                try db.notifyChanges(in: DatabaseRegion.fullDatabase)
            }
            await fulfillment(of: [failed], timeout: 3)
            XCTAssertTrue(try XCTUnwrap(model.databaseError).contains("no such table"))
            XCTAssertTrue(model.canRetryDatabaseObservation)
            XCTAssertEqual(model.notes.map(\.id), [note.id])
            let view = HomeScreen(model: model).environment(\.colorScheme, scheme)
                .frame(width: 900, height: 600, alignment: .topLeading)
            let rendered = try renderedScreenText(view)
            XCTAssertTrue(rendered.contains(note.title), "Missing cached row: \(rendered)")
            XCTAssertTrue(rendered.contains("no such table"), "Missing read error: \(rendered)")
            XCTAssertTrue(rendered.contains("Try again"), "Missing retry action: \(rendered)")
            XCTAssertTrue(rendered.contains("Cannot open meetings"))
            try await database.writer.write { try $0.execute(sql: "ALTER TABLE unavailableNotes RENAME TO notes") }
            model.retryDatabaseObservation()
            XCTAssertNil(model.databaseError)
            XCTAssertFalse(model.canRetryDatabaseObservation)
            let recovered = try renderedScreenText(view)
            XCTAssertTrue(recovered.contains(note.title), "Missing recovered row: \(recovered)")
            XCTAssertFalse(recovered.contains("no such table") || recovered.contains("Try again"))
        }
    }
    func testCachedTranscriptOnlyReportsUnavailableAfterLibraryFailure() async throws {
        let db = try MeetDatabase(url: nil)
        let id = UUID()
        try await db.attachRecording(id, recoveredStart: Date())
        let cached = "**Azure** · 00:00\nLagoon\n"
        try await db.updateRecording(id, status: .ready, seconds: 1, text: cached)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = RecordingSettings(root: root, preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: SpeechModels(inspect: { [] }, prepare: { _ in }))
        let session = MeetingRecording(database: db, settings: settings)
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: session)
        model.selectedID = RecordingNote.id(id)
        let ready = observedExpectation("Cached text") { model.selectedTranscript == .ready(cached) }
        await fulfillment(of: [ready], timeout: 3)
        model.selectedTab = .transcript
        let item = try XCTUnwrap(model.selectedNote)
        func screen() throws -> String {
            try renderedScreenText(NoteScreen(model: model, note: item).environment(\.meetNativeControls, false)
                .frame(width: 700, height: 800))
        }
        let opening = try screen()
        XCTAssertTrue(opening.contains("Lagoon"))
        XCTAssertFalse(opening.contains("Recording unavailable"))
        let lock = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let work = Task { await session.run() }
        defer { work.cancel() }
        let failed = observedExpectation("Library busy") { session.problem != nil }
        await fulfillment(of: [failed], timeout: 3)
        let busy = try screen()
        XCTAssertTrue(busy.contains("Lagoon"))
        XCTAssertTrue(busy.contains("Recording unavailable"))
        try await lock.close()
    }

    func testUnreadableInterruptedRecordingIsNotShownAsLiveAndKeepsItsIntent() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = try LocalCallsDirectory(root: root)
        let carded: UUID, unattached: UUID
        do {
            // Both left `recording` without Stop, as after a power loss.
            let store = try await MeetingStore.open(in: library)
            carded = try await store.createRecording().id
            unattached = try await store.createRecording().id
        }
        let folders = [carded, unattached].map { root.appending(path: "Meetings").appending(path: $0.uuidString) }
        for folder in folders { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path) }
        defer {
            for folder in folders { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
            try? FileManager.default.removeItem(at: root)
        }
        let db = try MeetDatabase(url: nil)
        // A card already replaced its intent; the other recording still has only an intent.
        try await db.beginRecording(carded, for: nil, at: Date())
        try await db.attachRecording(carded)
        try await db.beginRecording(unattached, for: nil, at: Date())
        let settings = RecordingSettings(root: root, preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: SpeechModels(inspect: { [] }, prepare: { _ in }))
        let session = MeetingRecording(database: db, settings: settings)
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: session)
        let work = Task { await session.run() }
        defer { work.cancel() }
        let opened = observedExpectation("Library open") { session.store != nil }
        await fulfillment(of: [opened], timeout: 5)
        XCTAssertFalse(session.libraryUnavailable)
        XCTAssertEqual(session.skippedRecordings, [carded, unattached])
        let intents = try await db.writer.read { try String.fetchAll($0, sql: "SELECT recordingID FROM recordingIntents") }
        XCTAssertEqual(intents, [unattached.uuidString])
        model.selectedID = RecordingNote.id(carded)
        model.selectedTab = .transcript
        let item = try XCTUnwrap(model.selectedNote)
        let text = try renderedScreenText(NoteScreen(model: model, note: item).environment(\.meetNativeControls, false)
            .frame(width: 700, height: 800))
        XCTAssertTrue(text.contains("Recording unavailable"), text)
    }

    func testSpeakerPickerAndTalkTimeRenderWithoutInternalEmail() throws {
        let guest = Person(email: "reef@voice.invalid", name: "Azure")
        let turn = Turn(id: "voice", span: try XCTUnwrap(Span(0, 16_000_000)), speaker: .remote(2), text: "Lagoon")
        let line = RecordingTranscript.Line(turn: turn, speaker: .person(guest.id), name: guest.displayName, index: 0)
        let menu = SpeakerMenu(line: line, participants: [], people: [guest], canUndo: true) { _ in }
        let sidebar = MeetNoteSidebar(date: "Today", recordedHere: true, talks: [
            .init(id: line.speaker, name: line.name, durationUS: turn.span.durationUS),
            .init(id: .owner, name: "Me", durationUS: 180_000_000)
        ])
        for scheme in [ColorScheme.light, .dark] {
            let text = try renderedScreenText(VStack { menu; sidebar }
                .environment(\.meetNativeControls, false).environment(\.colorScheme, scheme)
                .frame(width: 440, height: 780))
            // Tabular numerals extract as private font glyphs. Check the units here and the values in RecordingTranscriptTests.
            for label in ["New person", "Only this line", "Undo last name change", "Talk time", "Azure", "Me", " sec", " min"] {
                XCTAssertTrue(text.contains(label), "Missing \(label) in \(text)")
            }
            XCTAssertFalse(text.contains(".invalid"))
        }
    }

    func testScopeScreensRenderInBothThemesWithSyntheticData() async throws {
        let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-04T10:00:00"))
        let source = ImportSource([[]])
        let preferences = MemoryFeedPreferences(now.addingTimeInterval(-86400 * 30))
        let store = try MeetDatabase(url: nil)
        let model = MeetModel(source: source, database: store, preferences: preferences, timeZone: .gmt, now: { now })
        await source.setAuth(.notSignedIn); await model.start()
        await model.connect()
        try capture(MeetView(model: model), name: "08-home-empty", height: 1060)
        try capture(MeetView(model: model), name: "09-home-empty-no-meetings", height: 1060)
        let names = ["Консультация партнёра", "Переезд офиса", "Ужин с Уиллоу", "Утренняя планёрка", "Встреча Quarry", "Card fees", "Кейт и Робин"]
        var stored: [MeetNote] = []
        for (index, title) in names.enumerated() {
            let record = try syntheticRecord("screen-\(index)", "2026-11-04T0\(9-index):00:00", title: title)
            let text = "**Speaker 1** · 00:00\nLet’s start with the export. This is synthetic preview content.\n\n**Speaker 2** · 00:42\nWe can check the next steps together.\n"
            stored.append(try XCTUnwrap(store.save(recording: record, transcript: text)))
        }
        await model.waitForNotes { $0.count == 7 }
        try capture(MeetView(model: model), name: "01-home", height: 1120)
        let long = try syntheticRecord("screen-long", "2026-11-04T09:30:00", title: "Quarterly marketing planning with the agency team and regional providers: reviewing pricing questions and next steps for the pilot")
        _ = try store.save(recording: long, transcript: "Synthetic preview.")
        await model.waitForNotes { $0.count == 8 }
        model.openSearch(); model.searchQuery = "export"
        for _ in 0..<100 where model.searchPending { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.searchPending)
        XCTAssertFalse(model.searchResults.isEmpty)
        try capture(MeetView(model: model), name: "search-results", height: 1094)
        model.closeSearch()
        try capture(MeetView(model: model), name: "10-long-titles", height: 1120)
        model.selectedID = stored[0].id
        try capture(MeetView(model: model), name: "11-note", height: 900)
        model.selectedID = stored[2].id
        try capture(MeetView(model: model), name: "13-note-no-meeting", height: 900)
        let processing = try syntheticRecord("screen-processing", "2026-11-04T09:31:00", title: "Recording in progress")
        let note = try XCTUnwrap(store.save(recording: processing, transcript: nil))
        await model.waitForNotes { $0.count == 9 }; model.selectedID = note.id
        try capture(MeetView(model: model), name: "note-processing", height: 900)
        model.selectedID = nil
        try capture(MeetView(model: model, initialSettings: .integrations), name: "18-settings-plaud", height: 900)
        try capture(MeetView(model: model, initialSettings: .storage), name: "storage-existing-behavior", height: 900)
        await source.setFailure(.timeout); await model.sync(manual: true)
        try capture(MeetView(model: model, initialSettings: .integrations), name: "24-plaud-sync-error", height: 900)
        // Native popovers are separate windows. Capture the actual picker content separately;
        // its anchoring/dismissal is deliberately left to the host preview/manual check.
        let sample = try XCTUnwrap(MeetComponentSamples.all.first { $0.family == "Date Range Picker" })
        try capture(sample.view.padding(24), name: "19-period-popover-content", width: 712, height: 356)
    }
    func testUpdatedScaleRendersAllPagesAtMinimumWindow() async throws {
        let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-04T10:00:00"))
        let database = try MeetDatabase(url: nil)
        let source = ImportSource([[]])
        await source.setAuth(.notSignedIn)
        let model = MeetModel(source: source, database: database, preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { now })
        await model.start()
        await model.connect()
        let record = try syntheticRecord("minimum-window-note", "2026-11-04T09:00:00", title: "Quarterly marketing planning with the agency team and regional providers")
        let transcript = "**Speaker 1** · 00:00\nLet’s start with the export. We review the longer description at the smallest supported window width.\n\n**Speaker 2** · 00:42\nThe next steps remain visible without text moving between pages."
        let note = try XCTUnwrap(database.save(recording: record, transcript: transcript))
        await model.waitForNotes { !$0.isEmpty }
        let navigation = SidebarCoordinator { false }
        try capture(MeetView(model: model, navigation: navigation), name: "minimum-home", width: 960, height: 640)
        navigation.toggleOnHome()
        try capture(MeetView(model: model, navigation: navigation), name: "minimum-home-hidden", width: 960, height: 640)
        try capture(MeetView(model: model, initialSettings: .integrations), name: "minimum-settings", width: 960, height: 640)
        model.selectedID = note.id
        try capture(MeetView(model: model), name: "minimum-note", width: 960, height: 640)
    }

    func testImportInProgressScreenUsesActualModelProgress() async throws {
        let reached = expectation(description: "23 recordings imported")
        let records = try (0..<58).map { try syntheticRecord(String(format: "%08d", $0) + "-capture-import", "2026-10-19T09:00:00") }
        let source = ScreenProgressSource(records: records, reached: reached)
        let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-04T10:00:00"))
        let model = MeetModel(source: source, database: try MeetDatabase(url: nil), preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { now })
        await model.start()
        model.importPeriod(from: try XCTUnwrap(PlaudTime.parseUTC("2026-09-01T00:00:00")), through: now)
        await fulfillment(of: [reached], timeout: 5)
        // Progress is delivered to MainActor in the importer callback before the next record.
        XCTAssertEqual(model.progress?.completed, 23)
        XCTAssertEqual(model.progress?.total, 58)
        try assertSyncButton(model, disabled: true)
        try capture(MeetView(model: model, initialSettings: .integrations), name: "25-import-in-progress", height: 900)
        model.cancelImport()
        for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.busy)
        try assertSyncButton(model, disabled: false)
    }
    func testTranscriptScrollDoesNotLeakThroughPinnedNoteBarInBothThemes() async throws {
        let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-04T10:00:00"))
        let store = try MeetDatabase(url: nil)
        let text = (0..<40).map { "**Speaker 1** · 00:\(String(format: "%02d", $0))\nSynthetic transcript line \($0). The transcript remains visible beneath the fixed window actions.\n" }.joined(separator: "\n")
        let model = MeetModel(source: ImportSource([[]]), database: store, preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { now })
        await model.start()
        let note = try XCTUnwrap(store.save(recording: syntheticRecord("scroll-note", "2026-11-04T09:00:00"), transcript: text))
        await model.waitForNotes { $0.count == 1 }; model.selectedID = note.id
        await model.waitForTranscript(.ready(text))
        try capture(MeetView(model: model), name: "note-scrolled-transcript", height: 640, scrolled: true)
    }
    func testFailedDatabaseOpenRendersClearErrorInBothThemes() async throws {
        let source = ImportSource([[]])
        await source.setAuth(.notSignedIn)
        let error = CocoaError(.fileReadCorruptFile)
        let model = MeetModel(source: source, databaseResult: .failure(error), preferences: MemoryFeedPreferences(Date()))
        await model.start()
        XCTAssertEqual(model.databaseError, error.localizedDescription)
        try capture(MeetView(model: model), name: "database-open-error", height: 900)
    }
    func testTranscriptHoverAndMoreTriggerRenderAtApprovedScreenSizes() throws {
        let rows: [TranscriptUtterance] = [
            .init(id: 0, speaker: "Speaker 1", timecode: "01:00", content: "First we open the export and check the accounts. This is synthetic transcript content."),
            .init(id: 1, speaker: "Speaker 2", timecode: "01:41", content: "Then we compare the currencies and confirm the next steps together."),
            .init(id: 2, speaker: "Speaker 1", timecode: "02:10", content: "We can start with the pilot and review the result next week.")
        ]
        for hovered in [false, true] {
            let view = MeetRoot {
                MeetMainPanel(insetLeading: true) {
                    MeetNotePage(back: {}, copyTranscript: TranscriptCopy(utterance: rows[0])) {
                        VStack(alignment: .leading, spacing: .zero) {
                            MeetNoteHeader(title: "Transcript review", date: "Nov 5 · 23:00 – 23:36")
                            VStack(alignment: .leading, spacing: MeetLayout.utteranceGap) {
                                ForEach(rows) { row in
                                    MeetTranscriptUtterance(speaker: row.speaker, initials: row.initials, timecode: row.timecode, text: row.content)
                                        .environment(\.meetPreviewState, hovered && row.id == 1 ? .hover : nil)
                                }
                            }.padding(.top, MeetSpace.s250)
                        }
                    }
                }
            }
            try capture(view, name: hovered ? "screen-08-utterance-hover" : "screen-09-more-trigger", height: hovered ? 930 : 900)
        }
        // The open native NSMenu is a separate tracking window. Its screenshot and
        // live key equivalent require a live GUI host; the real menu model
        // and dispatch are asserted in TranscriptCopyTests without a window.
    }

    func testRenameTitleAndMoreTriggerFramesForApproved07And09() async throws {
        let database = try MeetDatabase(url: nil)
        let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-04T10:00:00"))
        let note = try XCTUnwrap(database.save(recording: syntheticRecord("rename-screen", "2026-11-04T09:00:00", title: "Встреча Quarry"),
            transcript: "**Speaker 1** · 00:00\nSynthetic conversation."))
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { now })
        model.selectedID = note.id
        model.beginRenaming()
        try capture(MeetView(model: model), name: "screen-07-title-editing", height: 900)
        model.saveTitle()
        try capture(MeetView(model: model), name: "screen-09-more-trigger", height: 900)
        // The open native menu is a WindowServer tracking window. Its actual Rename/
        // Copy order, icons and dispatch are covered by NoteTitleEditingTests; the
        // capturing the open menu requires a live GUI host.
    }

    private func assertSyncButton(_ model: MeetModel, disabled: Bool) throws {
        var frames: [String: CGRect] = [:]
        let view = PlaudScreen(model: model).frame(width: 700)
            .environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }.environment(\.colorScheme, .dark)
        let actual = try XCTUnwrap(ImageRenderer(content: view).cgImage)
        let frame = try XCTUnwrap(frames["plaud-sync"])
        let expected = try XCTUnwrap(ImageRenderer(content:
            MeetButton(title: "Sync now", variant: .secondary) {}.disabled(disabled)
                .background(MeetColor.bgSurface.color).environment(\.colorScheme, .dark)).cgImage)
        let bitmap = NSBitmapImageRep(cgImage: actual)
        let button = NSBitmapImageRep(cgImage: expected)
        XCTAssertEqual(frame.width, CGFloat(button.pixelsWide), accuracy: 1)
        XCTAssertEqual(frame.height, 36)
        // Sample the solid fill beneath the top border, away from glyphs and rounded corners.
        for offset in 0..<10 {
            let x = Int(frame.midX) + offset
            let y = Int(frame.minY) + 3
            XCTAssertEqual(bitmap.colorAt(x: x, y: y), button.colorAt(x: button.pixelsWide / 2 + offset, y: 3),
                "Sync now rendered with the wrong enabled state while busy=\(model.busy)")
        }
    }

    private func capture<V: View>(_ view: V, name: String, width: CGFloat = 1440, height: CGFloat, scrolled: Bool = false) throws {
        MeetTextRendering.configure()
        for scheme in [ColorScheme.light, .dark] {
            let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
            // ImageRenderer omits AppKit-backed ScrollView content. Render the real SwiftUI
            // hierarchy through NSHostingView, including its native NSScrollView adapter.
            let host = NSHostingView(rootView: view.environment(\.meetNativeControls, false).environment(\.colorScheme, scheme).frame(width: width, height: height))
            host.appearance = appearance
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            host.layoutSubtreeIfNeeded()
            if scrolled {
                // The meeting sidebar scrolls on its own (Linear); the note scroll view is the wide one.
                let scrollViews = findScrollViews(host).filter { $0.frame.width > MeetNoteSidebarMetrics.width }
                XCTAssertEqual(scrollViews.count, 1, "The rendered note must have exactly one transcript scroll view")
                let scroll = try XCTUnwrap(scrollViews.first, "No actual scroll view in note page")
                XCTAssertNotNil(scroll.documentView)
                let before = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: before)
                let beforeData = before.tiffRepresentation
                scroll.contentView.scroll(to: NSPoint(x: 0, y: 300))
                scroll.reflectScrolledClipView(scroll.contentView)
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(scroll.contentView.bounds.origin.y, 300, accuracy: 1)
                let after = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: after)
                XCTAssertNotEqual(beforeData, after.tiffRepresentation, "Scrolling must change the rendered transcript")
            }
            let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds), "Screen rendering unavailable: \(name)")
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertEqual(bitmap.pixelsWide, Int(width), name); XCTAssertEqual(bitmap.pixelsHigh, Int(height), name)
            let background = MeetColor.nsColor(hex: scheme == .dark ? "#121213" : "#f9f9fa")
            var contentPixels = 0
            for y in stride(from: 40, to: bitmap.pixelsHigh - 40, by: 2) {
                for x in stride(from: 400, to: min(bitmap.pixelsWide - 40, 1200), by: 2) {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if abs(color.redComponent - background.redComponent) + abs(color.greenComponent - background.greenComponent) + abs(color.blueComponent - background.blueComponent) > 0.1 { contentPixels += 1 }
                }
            }
            XCTAssertGreaterThan(contentPixels, 50, "Blank main content: \(name)")
            if scrolled {
                // R12: scrolled transcript must stay behind the opaque bg/main bar.
                // The central region contains no actions, so every pixel is background.
                var underBarPixels = 0
                for y in 10..<Int(MeetSize.topBar) {
                    for x in 400..<1000 {
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        if abs(color.redComponent - background.redComponent) + abs(color.greenComponent - background.greenComponent) + abs(color.blueComponent - background.blueComponent) > 0.1 { underBarPixels += 1 }
                    }
                }
                XCTAssertEqual(underBarPixels, 0, "Scrolled text must not show through the pinned controls row")
            }
            if ProcessInfo.processInfo.environment["MEET_CAPTURE_SCREENSHOTS"] == "1" {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("screen-renders")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: directory.appendingPathComponent(name + (scheme == .dark ? "-dark.png" : "-light.png")))
            }
        }
    }
    private func findScrollViews(_ view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { self.findScrollViews($0) }
    }
}

private actor ScreenProgressSource: PlaudSource {
    let records: [PlaudRecording]
    let reached: XCTestExpectation
    var calls = 0
    init(records: [PlaudRecording], reached: XCTestExpectation) { self.records = records; self.reached = reached }
    func authentication() async throws -> PlaudAuthentication { .signedIn }
    func signIn() async throws {}
    func recordings(_ request: PlaudListRequest) async throws -> PlaudRecordingsPage {
        .init(data: request.dateFrom == nil ? [] : records, page: 1, pageSize: 100)
    }
    func transcript(recordingID: String, cursor: String?, limit: Int) async throws -> PlaudTranscriptPage {
        calls += 1
        if calls == 24 { reached.fulfill(); try await Task.sleep(for: .seconds(3600)) }
        return syntheticTranscript()
    }
}

@MainActor func renderedScreenText<V: View>(_ view: V) throws -> String {
    // Render actual SwiftUI glyphs into an in-memory PDF, then extract visible text.
    // This checks row/error/action presence without OCR or a WindowServer AX tree.
    let data = NSMutableData()
    let consumer = try XCTUnwrap(CGDataConsumer(data: data))
    var rendered = false
    ImageRenderer(content: view).render { size, render in
        var bounds = CGRect(origin: .zero, size: size)
        guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
        context.beginPDFPage(nil)
        render(context)
        context.endPDFPage()
        context.closePDF()
        rendered = true
    }
    XCTAssertTrue(rendered)
    let document = try XCTUnwrap(PDFDocument(data: data as Data))
    return try XCTUnwrap(document.string)
}

extension ScreenRenderTests {
    func testCallPropertiesShowAppOnlyWhenKnownAfterReopening() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "meet.sqlite")
        let db = try MeetDatabase(url: file)
        let date = calendarDate("2026-11-10T14:50:00Z")
        for app in ["Telegram", "  ", "Signal"] {
            let id = UUID()
            try await db.beginRecording(id, for: nil, at: date, callApp: app)
            try await db.attachRecording(id, recoveredStart: app == "Signal" ? date : nil)
        }
        try db.writer.close()
        let reopened = try MeetDatabase(url: file)
        let model = MeetModel(source: ImportSource([[]]), database: reopened,
                              preferences: MemoryFeedPreferences(.distantPast), timeZone: .gmt)
        await model.waitForNotes { $0.count == 3 }
        XCTAssertEqual(Set(model.notes.map(\.title)), ["Telegram call", "Call", "Signal call"])
        for note in model.notes {
            let card = NoteFeedItem(recording: note, meeting: nil)
            XCTAssertEqual(NoteDateLine.text(card, model: model), "Nov 10 · 14:50")
            for scheme in [ColorScheme.light, .dark] {
                let text = try renderedScreenText(NotePageScreen(model: model, note: card).sidebar.environment(\.colorScheme, scheme))
                XCTAssertTrue(text.contains("This Mac"))
                XCTAssertEqual(text.contains("App"), note.title != "Call")
                XCTAssertEqual(text.contains("No meeting"), note.title != "Telegram call")
                XCTAssertEqual(text.contains("Telegram"), note.title == "Telegram call")
            }
        }
    }
}
