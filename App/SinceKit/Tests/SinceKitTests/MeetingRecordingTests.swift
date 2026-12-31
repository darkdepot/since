import AppKit
import SwiftUI
import XCTest
import os
import GRDB
import WhisprCapture
import WhisprCore
@testable import WhisprMeetings
@testable import WhisprAnalysis
@testable import MeetKit

private actor FixtureCall: MeetingCapture {
    let writer: MeetingRecorder
    var paused = false
    var warning: String?
    private var rejectStop = false
    init(writer: MeetingRecorder) { self.writer = writer }
    func pause() { paused = true }
    func resume() { paused = false }
    func setWarning(_ text: String?) { warning = text }
    func meter() -> RecordingMeter {
        .init(elapsedUS: 100_000, paused: paused, level: paused ? 0 : 0.42, warning: warning)
    }
    func failNextStop() { rejectStop = true }
    func stop() async throws -> StoredRecording {
        if rejectStop { rejectStop = false; throw CocoaError(.fileWriteUnknown) }
        return try await writer.close(endUS: 100_000)
    }
}

@MainActor final class MeetingRecordingTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func settings(ready: Bool = true) -> RecordingSettings {
        RecordingSettings(root: root, preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                          models: SpeechModels(inspect: { ready ? [] : ["Missing speech model"] }, prepare: { _ in }))
    }

    private var allowed: RecordingDevices {
        RecordingDevices(microphones: [.init(id: 8, uid: "fixture", name: "Fixture")], outputs: [],
                         microphoneAccess: .allowed, macAccess: 0)
    }

    private func waitFor(_ check: () throws -> Bool) async throws {
        for _ in 0..<400 {
            if try check() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(try check())
    }

    func testDeniedOrIndeterminateAccessAndMissingModelsLeaveNoIntentOrCapture() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let event = MeetMeeting(event: meetingEvent("Blue", Date()))
        for (mic, mac, ready) in [(MicrophoneAccess.denied, 0 as Int?, true), (.allowed, 1, true),
                                  (.allowed, nil, true), (.allowed, 2, true), (.allowed, 0, false)] {
            var device = allowed
            device.microphoneAccess = mic
            device.macAccess = mac
            var queries = 0
            let controller = MeetingRecording(database: db, settings: settings(ready: ready), request: {
                queries += 1
                return device
            }, capture: { _, _, _ in XCTFail("Capture should not start"); throw CancellationError() })
            let task = Task { await controller.run(store: store) }
            try await waitFor { controller.canStart }
            XCTAssertEqual(queries, 0)
            let id = await controller.start(event)
            XCTAssertNil(id)
            XCTAssertEqual(queries, 1)
            XCTAssertNotNil(controller.problem)
            XCTAssertTrue(try db.notes().isEmpty)
            XCTAssertTrue(try db.meetingSnapshot().meetings.isEmpty)
            task.cancel()
            await task.value
        }
        try await store.close()
    }

    func testPauseAndStopWhilePreviousCallIsProcessingAndRetryWithAudioIntact() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let devices = allowed
        var ids: [UUID] = []
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices }, capture: { mic, store, id in
            XCTAssertEqual(mic, 8)
            let intents = try await db.writer.read { try String.fetchAll($0, sql: "SELECT recordingID FROM recordingIntents") }
            XCTAssertEqual(intents, [id.uuidString])
            ids.append(id)
            let writer = try await store.createRecording(id: id)
            for channel in [Channel.mic, .remote] {
                _ = try await writer.accept(Array(repeating: 90, count: 2400), channel: channel, startUS: 0)
            }
            return FixtureCall(writer: writer)
        })
        let gate = RecognitionGate()
        let queue = ProcessingQueue(store: store, transcribe: { track, _ in
            guard track.channel == .mic else { return ([], 0) }
            return try await gate.words()
        }, diarize: { _, _, _ in [] })
        let task = Task { await controller.run(store: store, queue: queue) }
        defer { task.cancel() }
        try await waitFor { controller.canStart }
        let a = MeetMeeting(event: meetingEvent("A", Date()))
        let b = MeetMeeting(event: meetingEvent("B", Date().addingTimeInterval(3600)))
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        model.record(a)
        try await waitFor { model.selectedNote?.recording?.transcriptStatus == .recording }
        let firstID = try XCTUnwrap(controller.activeID)
        XCTAssertEqual(model.selectedID, RecordingNote.id(firstID))
        XCTAssertEqual(model.selectedTab, .transcript)
        let refused = await controller.start(b)
        XCTAssertNil(refused)
        XCTAssertEqual(ids, [firstID])
        await controller.togglePause()
        XCTAssertTrue(controller.progress.paused)
        await controller.togglePause()
        XCTAssertFalse(controller.progress.paused)
        XCTAssertEqual(controller.progress.elapsedUS, 100_000)
        await controller.stop()
        try await waitFor { try db.note(RecordingNote.id(firstID))?.transcriptStatus == .processing }
        let deadline = ContinuousClock.now + .seconds(3)
        while await !gate.entered && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let recognizing = await gate.entered
        XCTAssertTrue(recognizing)
        let next = await controller.start(b)
        let secondID = try XCTUnwrap(next)
        XCTAssertNotEqual(firstID, secondID)
        await controller.stop()
        await gate.release()
        try await waitFor { try db.note(RecordingNote.id(firstID))?.transcriptStatus == .failed }
        try await waitFor { try db.note(RecordingNote.id(secondID))?.transcript.contains("Cobalt") == true }
        XCTAssertEqual(controller.reason(for: firstID), "The speech recognizer stopped")
        let samples = try await store.samples(firstID, channel: .mic, range: Span(0, 100_000)!)
        XCTAssertEqual(samples, Array(repeating: 90, count: 2400))
        await controller.retry(firstID)
        try await waitFor { try db.note(RecordingNote.id(firstID))?.transcript.contains("Cobalt") == true }
        XCTAssertEqual(try db.notes().map(\.transcriptStatus), [.ready, .ready])
        task.cancel()
        await task.value
        try await store.close()
    }
}

private actor RecognitionGate {
    var entered = false
    var fail = true
    var released = false
    func release() { released = true }
    func words() async throws -> ([TimedWord], Int64) {
        entered = true
        while !released { try await Task.sleep(for: .milliseconds(5)) }
        if fail { fail = false; throw RecognitionFailure.workerFailed }
        return ([TimedWord(text: "Cobalt", span: Span(0, 80_000)!)], 0)
    }
}

extension MeetingRecordingTests {
    private func abandon(_ id: UUID, in directory: LocalCallsDirectory) async throws {
        let store = try await MeetingStore.open(in: directory)
        let writer = try await store.createRecording(id: id)
        for channel in [Channel.mic, .remote] {
            _ = try await writer.accept(Array(repeating: 78, count: 24_000), channel: channel, startUS: 0)
            let saved = await writer.checkpoint(channel)
            XCTAssertGreaterThan(saved, 0)
        }
        // The recording and its intent survive, but neither Stop nor attach ran.
    }

    func testRecoveryReopensBothTracksBindsIntentSkipsSyntheticAndRepairsOldCompletedText() async throws {
        let directory = try LocalCallsDirectory(root: root)
        let event = meetingEvent("Blue lagoon", Date().addingTimeInterval(-3600))
        let id = UUID(), orphan = UUID(), synthetic = UUID()
        let db = try MeetDatabase(url: nil)
        try await db.beginRecording(orphan, for: MeetMeeting(event: event), at: event.start)
        try await db.beginRecording(id, for: MeetMeeting(event: event), at: event.start)
        try await abandon(id, in: directory)
        let deadline = ContinuousClock.now + .seconds(2)
        let store: MeetingStore
        while true {
            do { store = try await MeetingStore.open(in: directory); break }
            catch MeetingAudioError.busy where ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertEqual(store.takeRecoveredRecordings().map(\.id), [id])
        let fixture = try await store.createRecording(id: synthetic)
        _ = try await fixture.close(endUS: 0)
        try await store.disk.db.write {
            try $0.execute(sql: "INSERT INTO syntheticVoiceMeetings VALUES (?)", arguments: [synthetic.uuidString])
        }
        let queue = ProcessingQueue(store: store, transcribe: { track, _ in
            ([TimedWord(text: track.channel == .mic ? "Cobalt" : "Sky", span: Span(0, 60_000)!)], 0)
        }, diarize: { _, _, _ in [Activity(group: 2, span: Span(0, 80_000)!)] })
        let controller = MeetingRecording(database: db, settings: settings())
        let task = Task { await controller.run(store: store, queue: queue) }
        defer { task.cancel() }
        let note = RecordingNote.id(id)
        try await waitFor { try db.note(note)?.transcriptStatus == .ready }
        let text = try XCTUnwrap(db.note(note)?.transcript)
        XCTAssertTrue(text.contains("**Me** · 00:00\nCobalt"), text)
        XCTAssertTrue(text.contains("Sky"), text)
        XCTAssertEqual(try db.meetingSnapshot().links, [.init(noteID: note, meetingID: event.meetingID, link: .manual)])
        for channel in [Channel.mic, .remote] {
            let samples = try await store.samples(id, channel: channel, range: Span(0, 1_000_000)!)
            XCTAssertEqual(samples, Array(repeating: 78, count: 24_000))
        }
        task.cancel()
        await task.value
        try await db.updateRecording(id, status: .ready, seconds: 0, text: "old")
        let restarted = MeetingRecording(database: db, settings: settings())
        let other = Task { await restarted.run(store: store, queue: queue) }
        defer { other.cancel() }
        try await waitFor { try db.note(note)?.transcript == text }
        XCTAssertEqual(try db.notes().map(\.id), [note])
        XCTAssertEqual(try db.note(note)?.transcriptSHA256, MeetDatabase.hash(text))
        let count = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingIntents") }
        XCTAssertEqual(count, 0)
        other.cancel()
        await other.value
        try await store.close()
    }

    private func openMeeting(in db: MeetDatabase, controller: MeetingRecording) async throws -> (MeetModel, MeetMeeting) {
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        try await waitFor { model.feedLoaded }
        let event = meetingEvent("Blue", Date().addingTimeInterval(600))
        model.openUpcoming(event)
        try await waitFor { model.selectedNote?.meeting?.id == event.meetingID && model.selectedTab == .notes }
        return (model, MeetMeeting(event: event))
    }

    func testRecordFromOpenMeetingSelectsItsTranscript() async throws {
        let db = try MeetDatabase(url: root.appending(path: "meet.sqlite"))
        let devices = allowed
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices },
                                          capture: { _, store, id in FixtureCall(writer: try await store.createRecording(id: id)) })
        let work = Task { await controller.run() }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let (model, meeting) = try await openMeeting(in: db, controller: controller)
        model.record(meeting)
        try await waitFor { model.selectedNote?.recording != nil && model.selectedTab == .transcript }
        let id = try XCTUnwrap(controller.activeID)
        model.refreshFeed(now: Date(), timeZone: .gmt)
        XCTAssertEqual(model.selectedID, RecordingNote.id(id))
        XCTAssertEqual(model.selectedNote?.meeting?.id, meeting.id)
        XCTAssertEqual(model.selectedTab, .transcript)
        await controller.stop()
        work.cancel()
        await work.value
    }

    func testBackgroundAttachmentKeepsOpenMeetingAndNotesAcrossStaleFeedRefresh() async throws {
        let db = try MeetDatabase(url: root.appending(path: "meet.sqlite"))
        let controller = MeetingRecording(database: db, settings: settings())
        let (model, meeting) = try await openMeeting(in: db, controller: controller)
        let id = UUID()
        try await db.beginRecording(id, for: meeting, at: Date())
        // A clock refresh can land after commit, before the observation delivers the recording.
        let token = db.notesModel.onCardIDChange { _ in
            model.refreshFeed(now: Date(), timeZone: .gmt)
            XCTAssertEqual(model.selectedNote?.meeting?.id, meeting.id)
        }
        defer { db.notesModel.removeSubscriber(token) }
        try await db.attachRecording(id, recoveredStart: Date())
        try await waitFor { model.feedItem(RecordingNote.id(id)) != nil }
        XCTAssertEqual(model.selectedID, RecordingNote.id(id))
        XCTAssertEqual(model.selectedNote?.meeting?.id, meeting.id)
        XCTAssertEqual(model.selectedTab, .notes)
    }

    func testCalendarMeetingLinkDraftSurvivesRecordingAttachInRealSplitWindow() async throws {
        let db = try MeetDatabase(url: root.appending(path: "meet.sqlite"))
        let (model, meeting) = try await openMeeting(in: db, controller: MeetingRecording(database: db, settings: settings()))
        let (win, host) = MeetUITestHelpers.makeWindow(rootView: MeetView(model: model).frame(width: 960, height: 640), width: 960, height: 640)
        defer { MeetOpenPopovers.open.reversed().forEach { $0.dismiss() }; MeetUITestHelpers.tearDownWindow(win) }
        win.makeKeyAndOrderFront(nil); await MeetUITestHelpers.settle(host)

        func openLinkEditor() throws -> NSTextField {
            let ev = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber, context: nil,
                characters: "l", charactersIgnoringModifiers: "l", isARepeat: false, keyCode: 37))
            if MeetOpenDialogs.handleKeyDown(ev) != nil { _ = win.performKeyEquivalent(with: ev) }
            MeetUITestHelpers.drain(0.05)
            return try XCTUnwrap(MeetUITestHelpers.findSubview(of: NSTextField.self, in: MeetOpenPopovers.open.last?.panel?.contentView))
        }
        func setURL(_ field: NSTextField, _ text: String) {
            field.window?.makeFirstResponder(field); MeetUITestHelpers.drain(0.03)
            if let editor = field.currentEditor() as? NSTextView {
                editor.setSelectedRange(NSRange(location: 0, length: (editor.string as NSString).length))
                editor.insertText(text, replacementRange: editor.selectedRange())
            } else {
                field.stringValue = text
                NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
            }
            MeetUITestHelpers.drain(0.05)
        }
        func closePopovers() {
            MeetOpenPopovers.open.reversed().forEach { $0.dismiss() }
            host.layoutSubtreeIfNeeded(); MeetUITestHelpers.drain(0.05)
        }

        let otherMeeting = UUID(), promiseID = UUID(), spaceID = UUID()
        model.linkDrafts.editor(for: .meeting(otherMeeting)).url = "https://example.com/other-meeting"
        model.linkDrafts.editor(for: .promise(promiseID)).url = "https://example.com/promise"
        model.linkDrafts.editor(for: .space(spaceID)).url = "https://example.com/space"

        setURL(try openLinkEditor(), "https://example.com/before-recording")
        closePopovers()

        let id = UUID()
        try await db.beginRecording(id, for: meeting, at: Date())
        try await db.attachRecording(id, recoveredStart: Date())
        try await waitFor { model.selectedID == RecordingNote.id(id) }
        host.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(host)

        let afterAttach = try openLinkEditor()
        XCTAssertEqual(afterAttach.stringValue, "https://example.com/before-recording")
        setURL(afterAttach, "")
        setURL(afterAttach, "https://example.com/after-recording")
        closePopovers()

        XCTAssertEqual(try openLinkEditor().stringValue, "https://example.com/after-recording")
        closePopovers()
        XCTAssertFalse(model.linkDrafts.hasDraft(for: .meeting(meeting.id)))
        XCTAssertEqual(model.linkDrafts.editor(for: .meeting(otherMeeting)).url, "https://example.com/other-meeting")
        XCTAssertEqual(model.linkDrafts.editor(for: .promise(promiseID)).url, "https://example.com/promise")
        XCTAssertEqual(model.linkDrafts.editor(for: .space(spaceID)).url, "https://example.com/space")
    }

    func testRecordRetriesFailedIntentCleanupWithoutTakingAnotherOwnersLock() async throws {
        let db = try MeetDatabase(url: nil)
        let directory = try LocalCallsDirectory(root: root)
        let devices = allowed
        var starts = 0
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices },
                                          capture: { _, store, id in
            starts += 1
            return FixtureCall(writer: try await store.createRecording(id: id))
        })
        let (model, meeting) = try await openMeeting(in: db, controller: controller)
        try await db.beginRecording(UUID(), for: meeting, at: Date())
        try await db.writer.write {
            try $0.execute(sql: """
                CREATE TRIGGER fail_cleanup BEFORE DELETE ON recordingIntents
                BEGIN SELECT RAISE(ABORT, 'fixture'); END
                """)
        }
        await controller.run()
        XCTAssertEqual(controller.problem, "Couldn’t open the recording library")
        XCTAssertTrue(controller.libraryUnavailable)
        XCTAssertFalse(controller.startFailed)
        XCTAssertFalse(controller.canStart)
        let owner = try await MeetingStore.open(in: directory)
        try await db.writer.write { try $0.execute(sql: "DROP TRIGGER fail_cleanup") }
        model.record(meeting)
        try await waitFor { controller.problem == "Another app is using the recording library. Close it and reopen Since." }
        XCTAssertTrue(controller.startFailed)
        XCTAssertEqual(starts, 0)
        let closed = try await owner.closedMeetingIDs()
        XCTAssertTrue(closed.isEmpty)
        try await owner.close()
        model.record(meeting)
        model.record(meeting)
        try await waitFor { controller.activeID != nil && !controller.busy }
        XCTAssertEqual(starts, 1)
        XCTAssertNil(controller.problem)
        XCTAssertFalse(controller.startFailed)
        XCTAssertFalse(controller.libraryUnavailable)
        let intents = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingIntents") }
        XCTAssertEqual(intents, 0)
        do {
            let duplicate = try await MeetingStore.open(in: directory)
            try await duplicate.close()
            XCTFail("The reopened library must hold the exclusive lock")
        } catch MeetingAudioError.busy {}
        await controller.stop()
    }

    func testActivationReopensLibraryReconcilesCallsAndDoesNotStartCapture() async throws {
        let db = try MeetDatabase(url: nil)
        let directory = try LocalCallsDirectory(root: root)
        let owner = try await MeetingStore.open(in: directory)
        let deleted = UUID(), saved = UUID()
        try await saveCall(in: owner, id: deleted, value: 2)
        try await db.attachRecording(deleted, recoveredStart: Date())
        try await db.commitNoteDeletion(XCTUnwrap(db.note(RecordingNote.id(deleted))), at: Date())
        let controller = MeetingRecording(database: db, settings: settings(), request: {
            XCTFail("Activation must not request microphone access")
            return self.allowed
        })
        let (model, meeting) = try await openMeeting(in: db, controller: controller)
        try await db.beginRecording(saved, for: meeting, at: Date())
        try await saveCall(in: owner, id: saved, value: 3)
        await controller.run()
        XCTAssertTrue(controller.libraryUnavailable)
        try await owner.close()
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await waitFor { controller.canStart && model.selectedNote?.recording?.recordingID == saved }
        XCTAssertNil(controller.problem)
        XCTAssertFalse(controller.libraryUnavailable)
        XCTAssertEqual(model.selectedNote?.meeting?.id, meeting.id)
        XCTAssertEqual(model.selectedTab, .notes)
        let store = try XCTUnwrap(controller.store)
        let ids = try await store.closedMeetingIDs()
        XCTAssertEqual(ids, [saved])
        XCTAssertTrue(try db.isDeleted(RecordingNote.source(deleted)))
        XCTAssertNil(controller.activeID)
    }

    func testActivationAfterSchedulerFailureReleasesLibraryEvenWithOutstandingReader() async throws {
        let db = try MeetDatabase(url: nil)
        let controller = MeetingRecording(database: db, settings: settings())
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        var reader: MeetingStore?
        let work = Task {
            await controller.run {
                reader = controller.store
                // Only this connection fails its first scheduler observation.
                do {
                    try reader?.disk.db.write {
                        try $0.execute(sql: "CREATE TEMP VIEW visibleRuns AS SELECT * FROM missingFixture")
                    }
                } catch { XCTFail("Could not arrange scheduler failure: \(error)") }
            }
        }
        defer { work.cancel() }
        try await waitFor { controller.libraryUnavailable }
        XCTAssertEqual(controller.problem, "Couldn’t open the recording library")
        XCTAssertNotNil(reader)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await waitFor { controller.canStart }
        XCTAssertNil(controller.problem)
        withExtendedLifetime((model, reader)) {}
    }

    func testLockedLibraryExplainsHowToRecoverBeforeAnyRecordingStarts() async throws {
        let owner = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let db = try MeetDatabase(url: nil)
        let controller = MeetingRecording(database: db, settings: settings())
        let work = Task { await controller.run() }
        defer { work.cancel() }
        try await waitFor { controller.problem != nil || controller.canStart }
        XCTAssertFalse(controller.canStart)
        XCTAssertTrue(try db.notes().isEmpty)
        XCTAssertEqual(controller.problem, "Another app is using the recording library. Close it and reopen Since.")
        try await owner.close()
        let retry = MeetingRecording(database: db, settings: settings())
        let restart = Task { await retry.run() }
        defer { restart.cancel() }
        try await waitFor { retry.canStart }
        XCTAssertNil(retry.problem)
        restart.cancel()
        await restart.value
    }

    func testBusyEngineReleasesIntentAndLeavesExistingNotesAlone() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let devices = allowed
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices },
                                          capture: { _, _, _ in throw RecordingLock.Failure.busy })
        let task = Task { await controller.run(store: store) }
        defer { task.cancel() }
        try await waitFor { controller.canStart }
        let id = await controller.start(MeetMeeting(event: meetingEvent("Blue", Date())))
        XCTAssertNil(id)
        XCTAssertTrue(controller.canStart)
        XCTAssertEqual(controller.problem, "Another recording is already in progress")
        let count = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingIntents") }
        XCTAssertEqual(count, 0)
        XCTAssertTrue(try db.notes().isEmpty)
        task.cancel()
        await task.value
        try await store.close()
    }
}

extension MeetingRecordingTests {
    func testTransientCatalogReadFailureDoesNotEndTheSession() async throws {
        try await exerciseRetry(catalogFailure: true)
    }

    func testTransientTextWriteFailureRecoversWithoutNewEngineEvents() async throws {
        try await exerciseRetry(catalogFailure: false)
    }

    func testPersistentWriteFailureBacksOffAndWaitsForRetryWithoutRerunningRecognition() async throws {
        try await exerciseRetry(catalogFailure: false, persistent: true)
    }

    func testAlertCanRetryAnInterruptedRecordingWithoutACard() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let id = UUID(), event = meetingEvent("Lake", Date())
        try await db.beginRecording(id, for: MeetMeeting(event: event), at: event.start)
        let writer = try await store.createRecording(id: id)
        _ = try await writer.accept(Array(repeating: 35, count: 2400), channel: .mic, startUS: 0)
        _ = try await writer.close(endUS: 100_000)
        try await db.writer.write {
            try $0.execute(sql: "CREATE TRIGGER offline BEFORE INSERT ON notes BEGIN SELECT RAISE(ABORT, 'offline'); END")
        }
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in
            ([TimedWord(text: "Lake", span: Span(0, 80_000)!)], 0)
        }, diarize: { _, _, _ in [] })
        let controller = MeetingRecording(database: db, settings: settings())
        let task = Task { await controller.run(store: store, queue: queue) }
        defer { task.cancel() }
        try await waitFor { controller.failedUpdates.contains(id) }
        XCTAssertTrue(try db.notes().isEmpty)
        XCTAssertEqual(controller.problem, "Couldn’t update the recording in Since")
        try await db.writer.write { try $0.execute(sql: "DROP TRIGGER offline") }
        controller.retryFailedUpdates()
        let note = RecordingNote.id(id)
        try await waitFor { try db.note(note)?.transcriptStatus == .ready }
        XCTAssertTrue(controller.failedUpdates.isEmpty)
        XCTAssertEqual(try db.meetingSnapshot().links, [.init(noteID: note, meetingID: event.meetingID, link: .manual)])
        task.cancel()
        await task.value
        try await store.close()
    }

    private func exerciseRetry(catalogFailure: Bool, persistent: Bool = false) async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let devices = allowed
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices }, capture: { _, store, id in
            let writer = try await store.createRecording(id: id)
            _ = try await writer.accept(Array(repeating: 90, count: 2400), channel: .mic, startUS: 0)
            return FixtureCall(writer: writer)
        })
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in
            ([TimedWord(text: "Cobalt", span: Span(0, 80_000)!)], 0)
        }, diarize: { _, _, _ in [] })
        let task = Task { await controller.run(store: store, queue: queue) }
        defer { task.cancel() }
        try await waitFor { controller.canStart }
        let start = await controller.start(MeetMeeting(event: meetingEvent("Blue", Date())))
        let id = try XCTUnwrap(start)
        let attempts = OSAllocatedUnfairLock(initialState: [ContinuousClock.Instant]())
        if catalogFailure {
            try await store.disk.db.write { try $0.execute(sql: "ALTER TABLE syntheticVoiceMeetings RENAME TO offline") }
        } else {
            try await db.writer.write { database in
                database.add(function: DatabaseFunction("rejectText", argumentCount: 0) { _ in
                    attempts.withLock { $0.append(.now) }
                    return 0
                })
                try database.execute(sql: """
                    CREATE TRIGGER offline BEFORE UPDATE ON notes
                    WHEN NEW.id='\(RecordingNote.id(id).uuidString)' AND NEW.transcriptStatus='ready'
                    BEGIN SELECT rejectText(); SELECT RAISE(ABORT, 'offline'); END
                    """)
            }
        }
        await controller.stop()
        try await waitFor { controller.problem != nil }
        // Keep the fault in place until Stop and the final run observation
        // have both drained. Repairing the database emits no scheduler event.
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(controller.canStart)
        if persistent {
            let next = await controller.start(MeetMeeting(event: meetingEvent("Green", Date())))
            let second = RecordingNote.id(try XCTUnwrap(next))
            await controller.stop()
            try await waitFor { try db.note(second)?.transcriptStatus == .ready }
            try await waitFor { attempts.withLock { $0.count >= 3 } }
            let times = attempts.withLock { $0 }
            guard times.count >= 3 else { return }
            XCTAssertGreaterThanOrEqual(times[1] - times[0], .seconds(1))
            XCTAssertGreaterThanOrEqual(times[2] - times[1], .seconds(2))
            try await Task.sleep(for: .milliseconds(1150))
            XCTAssertEqual(attempts.withLock { $0.count }, 3)
            XCTAssertEqual(controller.failedUpdates, [id])
            XCTAssertEqual(controller.reason(for: id), "Couldn’t save the transcript in Since")
        }
        if catalogFailure {
            try await store.disk.db.write { try $0.execute(sql: "ALTER TABLE offline RENAME TO syntheticVoiceMeetings") }
        } else {
            try await db.writer.write { try $0.execute(sql: "DROP TRIGGER offline") }
        }
        if persistent { await controller.retry(id) }
        try await waitFor { try db.note(RecordingNote.id(id))?.transcript.contains("Cobalt") == true }
        XCTAssertEqual(try db.notes().count, persistent ? 2 : 1)
        XCTAssertTrue(controller.failedUpdates.isEmpty)
        let samples = try await store.samples(id, channel: .mic, range: Span(0, 100_000)!)
        XCTAssertEqual(samples, Array(repeating: 90, count: 2400))
        let runs = try await store.disk.db.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM attempts JOIN runs ON attempts.run=runs.id WHERE meeting=?",
                             arguments: [id.uuidString])
        }
        XCTAssertEqual(runs, 1)
        task.cancel()
        await task.value
        try await store.close()
    }
}

extension MeetingRecordingTests {
    @discardableResult
    private func saveCall(in store: MeetingStore, id: UUID, value: Int16) async throws -> StoredRecording {
        let writer = try await store.createRecording(id: id)
        for channel in [Channel.mic, .remote] {
            _ = try await writer.accept(Array(repeating: channel == .mic ? value : -value, count: 24_000),
                                        channel: channel, startUS: 0)
        }
        return try await writer.close(endUS: 1_000_000)
    }

    func testImportedNoteUsesRecordingStopWhileAnalysisIsQueuedRunningOrFailed() async throws {
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let running = UUID(), queued = UUID(), failed = UUID()
        let cases: [(UUID, RunStatus, TimeInterval)] = [
            (running, .running, 1_700_000_000.25),
            (queued, .queued, 1_700_000_060.50),
            (failed, .failed, 1_700_000_120.75)
        ]
        for (id, _, stop) in cases {
            try await saveCall(in: store, id: id, value: 4)
            try await store.disk.db.write {
                try $0.execute(sql: "UPDATE runs SET stoppedAt=?, status=? WHERE meeting=?",
                               arguments: [stop, id == failed ? "failed" : "queued", id.uuidString])
            }
        }
        // Hold the first run so the next call stays queued throughout reconciliation.
        let gate = RecognitionGate()
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in try await gate.words() },
                                    diarize: { _, _, _ in [] })
        let db = try MeetDatabase(url: nil)
        let controller = MeetingRecording(database: db, settings: settings())
        let work = Task { await controller.run(store: store, queue: queue) }
        defer { work.cancel() }
        let deadline = ContinuousClock.now + .seconds(3)
        while await !gate.entered && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await waitFor { try db.notes().count == cases.count }
        for (id, status, stop) in cases {
            let run = try await store.analysisRun(for: id)
            XCTAssertEqual(run.kind, .afterStop)
            XCTAssertEqual(run.status, status)
            XCTAssertEqual(try db.note(RecordingNote.id(id))?.start,
                           MeetDatabase.timestamp(Date(timeIntervalSince1970: stop - 1)), status.rawValue)
        }
        work.cancel()
        await work.value
        try await store.close()
    }

    func testImportedNoteUsesFirstRecordingStopAndFallsBackToFilesForTrialsAndUnknownStops() async throws {
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let imported = UUID(), trial = UUID(), unknown = UUID()
        let before = Date().timeIntervalSince1970
        let writer = try await store.createRecording(id: imported)
        for channel in [Channel.mic, .remote] {
            _ = try await writer.accept(Array(repeating: 6, count: 24_000), channel: channel, startUS: 0)
            _ = try await writer.accept(Array(repeating: 6, count: 6_000), channel: channel, startUS: 1_000_000)
        }
        let recording = try await writer.close(endUS: 1_250_000)
        let after = Date().timeIntervalSince1970
        let actualStop = try await store.disk.db.read {
            try Double.fetchOne($0, sql: "SELECT stoppedAt FROM runs WHERE meeting=?", arguments: [imported.uuidString])
        }
        XCTAssertTrue((before...after).contains(try XCTUnwrap(actualStop)))
        let trialCall = try await saveCall(in: store, id: trial, value: 2)
        let unknownCall = try await saveCall(in: store, id: unknown, value: 3)
        func earliest(_ call: StoredRecording) throws -> String {
            let dates = try call.tracks.flatMap(\.parts).compactMap {
                try $0.file.resourceValues(forKeys: [.creationDateKey]).creationDate
            }
            return MeetDatabase.timestamp(try XCTUnwrap(dates.min()))
        }
        let stop = 1_700_000_000.75
        let start = MeetDatabase.timestamp(Date(timeIntervalSince1970: stop - 1.25))
        XCTAssertNotEqual(try earliest(recording), start)
        try await store.disk.db.write { db in
            try db.execute(sql: "UPDATE runs SET status='complete', stoppedAt=0")
            try db.execute(sql: "UPDATE runs SET kind='trial', stoppedAt=? WHERE meeting IN (?,?)",
                           arguments: [stop - 90, trial.uuidString, imported.uuidString])
            for (status, time) in [("complete", 0), ("failed", stop), ("complete", stop - 30), ("complete", stop + 45)] {
                try db.execute(sql: "INSERT INTO runs(id,meeting,status,kind,stoppedAt) VALUES (?,?,?,'afterStop',?)",
                               arguments: [UUID().uuidString, imported.uuidString, status, time])
            }
        }
        let db = try MeetDatabase(url: nil)
        for launch in 1...2 {
            if launch == 2 {
                try await store.disk.db.write {
                    try $0.execute(sql: "UPDATE runs SET stoppedAt=? WHERE meeting=?", arguments: [stop + 200, imported.uuidString])
                }
                try await db.updateRecording(imported, status: .ready, seconds: 1, text: "stale")
            }
            let controller = MeetingRecording(database: db, settings: settings())
            let work = Task { await controller.run(store: store) }
            defer { work.cancel() }
            try await waitFor {
                try db.notes().filter { $0.transcriptStatus == .ready && $0.transcript != "stale" }.count == 3
            }
            XCTAssertEqual(try db.note(RecordingNote.id(imported))?.start, start)
            XCTAssertEqual(try db.note(RecordingNote.id(trial))?.start, try earliest(trialCall))
            XCTAssertEqual(try db.note(RecordingNote.id(unknown))?.start, try earliest(unknownCall))
            work.cancel()
            await work.value
        }
        try await store.close()
    }

    func testReleaseExcludesMarkedSyntheticAndReconcilesOrdinaryCallsOnceWithoutCalendarLinks() async throws {
        let settings = try XCTUnwrap(RecordingSettings.live(bundleID: "io.darkdepot.meet", data: root.appending(path: "Meet")))
        let catalog = try LocalCallsDirectory(root: root.appending(path: "LocalCalls"))
        let source = try await MeetingStore.open(in: catalog)
        let tagged = UUID(), ordinary = UUID(), second = UUID(), removed = UUID(), probeID = UUID()
        let probe = try LocalCallsDirectory(root: catalog.probes.appending(path: "00F-Call-Fiction"))
        let isolated = try await MeetingStore.open(in: probe)
        try await saveCall(in: isolated, id: probeID, value: 7)
        try await isolated.close()
        let queue = ProcessingQueue(store: source, transcribe: { track, _ in
            ([TimedWord(text: track.channel == .mic ? "Jade" : "Bay", span: Span(0, 60_000)!)], 0)
        }, diarize: { _, _, _ in [Activity(group: 2, span: Span(0, 80_000)!)] })
        var originals = [URL: Data]()
        var removedFiles = [URL]()
        for id in [ordinary, second, removed] {
            let saved = try await saveCall(in: source, id: id, value: 81)
            for part in saved.tracks.flatMap(\.parts) {
                if id == removed { removedFiles.append(part.file) }
                else { originals[part.file] = try Data(contentsOf: part.file) }
            }
            try await queue.process(meeting: id)
            let run = try await source.analysisRun(for: id)
            try await source.assign(.new("Luna"), to: .group(2), in: run.key)
        }
        try await saveCall(in: source, id: tagged, value: 1)
        try await source.disk.db.write {
            try $0.execute(sql: "INSERT INTO syntheticVoiceMeetings VALUES (?)", arguments: [tagged.uuidString])
        }
        try await source.close()

        let db = try MeetDatabase(url: root.appending(path: "meet.sqlite"))
        try await db.writer.write {
            try $0.execute(sql: "INSERT INTO deletedPlaudIDs(id,plaudID) VALUES (?,?)",
                           arguments: [RecordingNote.id(removed).uuidString, RecordingNote.source(removed)])
        }
        let expected = Set([ordinary, second].map(RecordingNote.id))
        for launch in 1...2 {
            let controller = MeetingRecording(database: db, settings: settings)
            let work = Task { await controller.run() }
            defer { work.cancel() }
            try await waitFor {
                try controller.problem != nil || (controller.canStart && db.notes().filter { $0.transcriptStatus == .ready && $0.transcript.contains("Bay") }.count >= 2)
            }
            XCTAssertNil(controller.problem)
            let opened = try XCTUnwrap(controller.store)
            let notes = try db.notes()
            XCTAssertEqual(notes.count, 2)
            XCTAssertEqual(Set(notes.map(\.id)), expected)
            let note = try XCTUnwrap(db.note(RecordingNote.id(ordinary)))
            XCTAssertTrue(note.transcript.contains("**Luna** · 00:00\nBay"))
            let event = meetingEvent("Fiction", note.date)
            try await db.reconcile(.init(events: [event], lookups: [:], availableIDs: ["a"], enabledIDs: ["a"],
                                         interval: DateInterval(start: event.start.addingTimeInterval(-60), duration: 7200),
                                         now: event.end, firstDay: event.start.addingTimeInterval(-86400)))
            XCTAssertTrue(try db.meetingSnapshot().links.isEmpty)
            try await db.autoLinkImported(noteID: note.id, events: [event], enabledIDs: ["a"])
            XCTAssertTrue(try db.meetingSnapshot().links.isEmpty)
            let eligible = try await opened.closedMeetingIDs(excludingSynthetic: true)
            XCTAssertEqual(Set(eligible), [ordinary, second])
            XCTAssertFalse(removedFiles.isEmpty)
            for file in removedFiles { XCTAssertFalse(FileManager.default.fileExists(atPath: file.path)) }
            let taggedRun = try await opened.analysisRun(for: tagged)
            XCTAssertEqual(taggedRun.status, .queued)
            work.cancel()
            await work.value
            try await opened.close()
            if launch == 1 {
                try await db.updateRecording(ordinary, status: .ready, seconds: 1, text: "stale")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: catalog.root.appending(path: "Stand").path))
        for (file, data) in originals { XCTAssertEqual(try Data(contentsOf: file), data) }
        let reopened = try await MeetingStore.open(in: probe)
        let probes = try await reopened.closedMeetingIDs()
        XCTAssertEqual(probes, [probeID])
        try await reopened.close()
    }
}

extension MeetingRecordingTests {
    func testDeletingImportedCallRemovesAudioOwnerNotesSearchAndMCPOnlyAfterCommit() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let id = UUID()
        let recording = try await saveCall(in: store, id: id, value: 7)
        let files = recording.tracks.flatMap(\.parts).map(\.file)
        XCTAssertEqual(files.count, 2)
        let queue = ProcessingQueue(store: store, transcribe: { track, _ in
            ([TimedWord(text: track.channel == .mic ? "Pinecone" : "Pear", span: Span(0, 60_000)!)], 0)
        }, diarize: { _, _, _ in [Activity(group: 2, span: Span(0, 80_000)!)] })
        let controller = MeetingRecording(database: db, settings: settings())
        let work = Task { await controller.run(store: store, queue: queue) }
        defer { work.cancel() }
        let card = RecordingNote.id(id)
        try await waitFor { try db.note(card)?.transcriptStatus == .ready }
        let note = try XCTUnwrap(db.note(card))
        try db.notesModel.setBody("Valley", for: card)
        let directory = FileManager.default.temporaryDirectory.appending(path: "d-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let lease = try AgentInstanceLock(directory: directory)
        let socket = try AgentSocketServer(lease: lease) { request in
            guard request["operation"] as? String == "upcoming" else { throw MeetReadError.notFound }
            return ["ok": true, "meetings": []]
        }
        defer { socket.stop() }
        let server = MeetMCPServer(database: db, socketDirectory: directory)
        let args = ["meeting": card.uuidString]
        XCTAssertTrue(try XCTUnwrap(server.call("get_transcript", args)["text"] as? String).contains("Pinecone"))
        XCTAssertEqual(try db.appSearch("Pinecone").map(\.id), [card])
        try await db.writer.write {
            try $0.execute(sql: "CREATE TRIGGER refuse_delete BEFORE DELETE ON notes BEGIN SELECT RAISE(ABORT,'fixture'); END")
        }
        do { try await db.delete(note); XCTFail("Expected rollback") } catch {}
        XCTAssertFalse(try db.isDeleted(note.plaudID))
        XCTAssertEqual(try db.notesModel.body(for: card), "Valley")
        XCTAssertEqual(try db.note(card), note)
        for file in files { XCTAssertTrue(FileManager.default.fileExists(atPath: file.path)) }
        try await db.writer.write { try $0.execute(sql: "DROP TRIGGER refuse_delete") }
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        model.selectedID = card
        try await waitFor { model.selectedNote?.id == card }
        let page = NotePageScreen(model: model, note: try XCTUnwrap(model.selectedNote))
        let bar = MeetWindowTopBar(copyTranscript: model.selectedTranscriptCopy, deleteRecording: page.deleteRecordingAction)
        let action = try XCTUnwrap(bar.noteActions.first { $0.title == "Delete recording" })
        action.perform()
        XCTAssertEqual(model.pendingRecordingDeletion, .recording(id, linked: false))
        await model.confirmRecordingDeletion()
        XCTAssertNil(controller.problem)
        try await waitFor { model.selectedID == nil }
        XCTAssertTrue(try db.isDeleted(note.plaudID))
        XCTAssertNil(try db.note(card))
        XCTAssertTrue(try db.notesModel.body(for: card).isEmpty)
        XCTAssertTrue(try db.appSearch("Valley").isEmpty)
        XCTAssertTrue(try db.search("Pinecone").isEmpty)
        try await Task.detached {
            for method in ["get_meeting", "get_transcript"] {
                XCTAssertThrowsError(try server.call(method, args)) {
                    guard case MeetReadError.notFound = $0 else { return XCTFail("Unexpected error: \($0)") }
                }
            }
        }.value
        let remaining = try await store.closedMeetingIDs()
        XCTAssertEqual(remaining, [])
        for file in files { XCTAssertFalse(FileManager.default.fileExists(atPath: file.path)) }
        work.cancel()
        await work.value
        try await store.close()
    }

    func testDeletionDuringRecognitionCancelsBeforeReturningAndNextRecordingCompletes() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let id = UUID(), next = UUID()
        let recording = try await saveCall(in: store, id: id, value: 1)
        let gate = RecognitionGate()
        let queue = ProcessingQueue(store: store, transcribe: { track, _ in
            guard track.channel == .mic else { return ([], 0) }
            return try await gate.words()
        }, diarize: { _, _, _ in [] })
        let controller = MeetingRecording(database: db, settings: settings())
        let task = Task { await controller.run(store: store, queue: queue) }
        defer { task.cancel() }
        try await waitFor { try db.note(RecordingNote.id(id))?.transcriptStatus == .processing }
        let deadline = ContinuousClock.now + .seconds(3)
        while await !gate.entered && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let running = await gate.entered
        XCTAssertTrue(running)
        let note = try XCTUnwrap(db.note(RecordingNote.id(id)))
        try await saveCall(in: store, id: next, value: 2)
        try await db.delete(note)
        for part in recording.tracks.flatMap(\.parts) { XCTAssertFalse(FileManager.default.fileExists(atPath: part.file.path)) }
        await gate.succeed()
        try await waitFor { try db.note(RecordingNote.id(next))?.transcriptStatus == .ready }
        let remaining = try await store.closedMeetingIDs()
        XCTAssertEqual(remaining, [next])
        XCTAssertNil(try db.note(note.id))
        XCTAssertEqual(try db.search("Cobalt").map(\.id), [RecordingNote.id(next)])
        task.cancel()
        await task.value
        try await store.close()
    }
}

private extension RecognitionGate {
    func succeed() { fail = false; released = true }
}

extension MeetingRecordingTests {
    func testResetWaitsThroughPauseAndStopAndCannotRaceAnotherStart() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let meeting = MeetMeeting(event: meetingEvent("Lemon", Date()))
        let devices = allowed
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices }, capture: { _, store, id in
            let writer = try await store.createRecording(id: id)
            for channel in [Channel.mic, .remote] {
                _ = try await writer.accept(Array(repeating: 41, count: 2400), channel: channel, startUS: 0)
            }
            return FixtureCall(writer: writer)
        })
        let work = Task { await controller.run(store: store) }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let started = await controller.start(meeting)
        let id = try XCTUnwrap(started)
        let note = try XCTUnwrap(db.note(RecordingNote.id(id)))
        for _ in 0..<2 {
            do { try await db.notesModel.delete(note); XCTFail("Live recording deleted") }
            catch MeetingAudioError.recordingInProgress {}
            XCTAssertFalse(try db.isDeleted(note.plaudID))
            XCTAssertEqual(try db.note(note.id), note)
            await controller.togglePause()
        }
        await controller.togglePause()
        XCTAssertTrue(controller.progress.paused)
        let reset = Task { try await controller.resetMeetingData() }
        try await waitFor { controller.resetting }
        XCTAssertFalse(try db.isDeleted(note.plaudID))
        XCTAssertEqual(controller.activeID, id)
        XCTAssertEqual(try db.note(note.id), note)
        await controller.stop()
        XCTAssertNil(controller.activeID)
        XCTAssertFalse(controller.canStart)
        try await reset.value
        XCTAssertTrue(controller.canStart)
        XCTAssertTrue(try db.isDeleted(note.plaudID))
        XCTAssertTrue(try db.meetingSnapshot().meetings.isEmpty)
        XCTAssertNil(try db.note(note.id))
        let remaining = try await store.closedMeetingIDs()
        XCTAssertTrue(remaining.isEmpty)
        work.cancel()
        await work.value
        try await store.close()
    }

    func testResetIncludesUnlinkedEngineCallsAndProtectsStandEvenAcrossRelaunch() async throws {
        let db = try MeetDatabase(url: root.appending(path: "test.sqlite"))
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let id = UUID(), missing = UUID(), stand = UUID()
        let saved = try await saveCall(in: store, id: id, value: 5)
        let other = try await saveCall(in: store, id: stand, value: 6)
        try await store.disk.db.write {
            try $0.execute(sql: "INSERT INTO syntheticVoiceMeetings VALUES (?)", arguments: [stand.uuidString])
        }
        let controller = MeetingRecording(database: db, settings: settings())
        let work = Task { await controller.run(store: store) }
        defer { work.cancel() }
        try await waitFor { try db.note(RecordingNote.id(id)) != nil }
        try db.notesModel.setBody("Yellow", for: RecordingNote.id(id))
        let orphan = try await saveCall(in: store, id: missing, value: 7)
        try await controller.resetMeetingData()
        XCTAssertTrue(try db.isDeleted(RecordingNote.source(id)))
        XCTAssertTrue(try db.isDeleted(RecordingNote.source(missing)))
        XCTAssertFalse(try db.isDeleted(RecordingNote.source(stand)))
        XCTAssertTrue(try db.appSearch("Yellow").isEmpty)
        for part in (saved.tracks + orphan.tracks).flatMap(\.parts) { XCTAssertFalse(FileManager.default.fileExists(atPath: part.file.path)) }
        for part in other.tracks.flatMap(\.parts) { XCTAssertTrue(FileManager.default.fileExists(atPath: part.file.path)) }
        work.cancel()
        await work.value
        try await store.close()
        let reopened = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let second = MeetingRecording(database: db, settings: settings())
        let restart = Task { await second.run(store: reopened) }
        defer { restart.cancel() }
        try await waitFor { second.canStart }
        let remaining = try await reopened.closedMeetingIDs()
        XCTAssertEqual(remaining, [stand])
        XCTAssertTrue(try db.notes().isEmpty)
        restart.cancel()
        await restart.value
        try await reopened.close()
    }
}

extension MeetingRecordingTests {
    func testLaunchFinishesEveryTombstoneBeforeProcessingEvenIfOneDeleteFails() async throws {
        let directory = try LocalCallsDirectory(root: root)
        let url = root.appending(path: "test.sqlite")
        let db = try MeetDatabase(url: url)
        let store = try await MeetingStore.open(in: directory)
        let first = UUID(), second = UUID()
        for id in [first, second] {
            try await saveCall(in: store, id: id, value: 3)
            try await db.attachRecording(id, recoveredStart: Date())
            try await db.commitNoteDeletion(XCTUnwrap(db.note(RecordingNote.id(id))), at: Date())
        }
        try await store.disk.db.write {
            try $0.execute(sql: """
                CREATE TRIGGER interrupt_delete BEFORE DELETE ON meetings WHEN old.id = '\(first.uuidString)'
                BEGIN SELECT RAISE(ABORT, 'fixture'); END
                """)
        }
        try db.writer.close()
        try await store.close()
        for launch in 1...2 {
            let reopened = try await MeetingStore.open(in: directory)
            let database = try MeetDatabase(url: url)
            let controller = MeetingRecording(database: database, settings: settings())
            let queue = ProcessingQueue(store: reopened, transcribe: { _, _ in
                XCTFail("Deleted recording reached recognition")
                throw CancellationError()
            }, diarize: { _, _, _ in [] })
            let work = Task { await controller.run(store: reopened, queue: queue) }
            defer { work.cancel() }
            try await waitFor { controller.canStart }
            let remaining = try await reopened.closedMeetingIDs()
            XCTAssertEqual(remaining, launch == 1 ? [first] : [])
            XCTAssertTrue(try database.notes().isEmpty)
            if launch == 1 {
                XCTAssertEqual(controller.problem, MeetingRecording.cleanupWarning)
                try await reopened.disk.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_delete") }
            } else {
                XCTAssertNil(controller.problem)
            }
            work.cancel()
            await work.value
            try await reopened.close()
            try database.writer.close()
        }
    }
}

extension MeetingRecordingTests {
    func testCalendarMenuDeletesOnlySelectedCallAndKeepsNotesWithSurvivingCard() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let event = meetingEvent("Gold", Date().addingTimeInterval(-3600))
        let first = UUID(), last = UUID()
        for (id, offset) in [(first, 0.0), (last, 60)] {
            try await db.beginRecording(id, for: MeetMeeting(event: event), at: event.start.addingTimeInterval(offset))
            try await saveCall(in: store, id: id, value: 21)
            try await db.attachRecording(id)
            try db.notesModel.setBody(id == first ? "First" : "Last", for: RecordingNote.id(id))
        }
        let controller = MeetingRecording(database: db, settings: settings())
        let work = Task { await controller.run(store: store) }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        model.selectedID = try db.openMeeting(event)
        try await waitFor { model.selectedNote?.id == RecordingNote.id(last) }
        let page = NotePageScreen(model: model, note: try XCTUnwrap(model.selectedNote))
        try XCTUnwrap(page.deleteRecordingAction)()
        XCTAssertEqual(model.pendingRecordingDeletion, .recording(last, linked: true))
        await model.confirmRecordingDeletion()
        let remaining = try await store.closedMeetingIDs()
        XCTAssertEqual(remaining, [first])
        XCTAssertEqual(try db.openMeeting(event), RecordingNote.id(first))
        XCTAssertEqual(try db.notesModel.body(for: RecordingNote.id(first)), "First\n\nLast")
        let samples = try await store.samples(first, channel: .mic, range: Span(0, 1_000_000)!)
        XCTAssertEqual(samples.count, 24_000)
        try await db.notesModel.delete(XCTUnwrap(db.note(RecordingNote.id(first))))
        XCTAssertEqual(try db.openMeeting(event), event.meetingID)
        XCTAssertEqual(try db.notesModel.body(for: event.meetingID), "First\n\nLast")
        work.cancel()
        await work.value
        try await store.close()
    }
}

extension MeetingRecordingTests {
    func testFloatingWarningsFollowTheSourceAndLeaveTheCapsuleInPlace() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil)
        let devices = allowed
        var captured: FixtureCall?
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices }) { _, store, id in
            let call = FixtureCall(writer: try await store.createRecording(id: id))
            captured = call
            return call
        }
        let work = Task { await controller.run() }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        let overlay = RecordingPanelController(visibleFrame: { NSRect(x: -8000, y: -8000, width: 800, height: 600) })
        overlay.connect(model: model) { XCTFail("Warnings must not open Meet") }
        model.record()
        try await waitFor { overlay.panel?.isVisible == true && !controller.busy }
        let panel = try XCTUnwrap(overlay.panel)
        defer { panel.orderOut(nil) }
        let call = try XCTUnwrap(captured)
        let capsule = panel.frame
        let host = try XCTUnwrap(panel.contentView)
        await call.setWarning("Microphone unavailable")
        try await waitFor { panel.frame.width > capsule.width }
        XCTAssertEqual(panel.frame.maxX, capsule.maxX)
        controller.problem = "Couldn’t change the recording pause"
        await call.setWarning(nil)
        try await waitFor { controller.progress.warning == nil }
        XCTAssertGreaterThan(panel.frame.width, capsule.width)
        controller.problem = nil
        try await waitFor { panel.frame == capsule }
        XCTAssertTrue(host === panel.contentView)
        await controller.stop()
        try await waitFor { !panel.isVisible }
        let problem = "Only part of the recording was saved"
        controller.problem = problem
        let background = RecordingControls(controller: controller, showInWindow: false)
        XCTAssertNil(controller.activeID)
        XCTAssertGreaterThan(NSHostingView(rootView: background).fittingSize.height, 0)
        let text = try renderedScreenText(background.frame(width: 640))
        XCTAssertEqual(controller.problem, problem)
        XCTAssertEqual(text.split(whereSeparator: \.isWhitespace).joined(separator: " "), problem)
        work.cancel()
        await work.value
    }

    func testPanelFollowsWindowlessCaptureThroughPauseAndStop() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil)
        let devices = allowed
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices },
                                          capture: { _, store, id in FixtureCall(writer: try await store.createRecording(id: id)) })
        let work = Task { await controller.run() }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        // Headless test processes have no NSScreen. Exercise a real panel offscreen.
        let overlay = RecordingPanelController(visibleFrame: { NSRect(x: -8000, y: -8000, width: 800, height: 600) })
        var opens = 0
        overlay.connect(model: model) { opens += 1 }
        XCTAssertNil(overlay.panel)
        model.record()
        try await waitFor { model.selectedNote?.recording != nil && !controller.busy }
        let panel = try XCTUnwrap(overlay.panel)
        defer { panel.orderOut(nil) }
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.isKeyWindow)
        XCTAssertFalse(overlay.showInWindow)
        func controlsHeight(_ show: Bool) -> CGFloat {
            NSHostingView(rootView: RecordingControls(controller: controller, showInWindow: show))
                .fittingSize.height
        }
        XCTAssertEqual(controlsHeight(overlay.showInWindow), 0)
        XCTAssertEqual(controlsHeight(true), 40 + 32)
        try click(panel, fromTop: 57) // Pause
        try await waitFor { controller.progress.paused && !controller.busy }
        XCTAssertTrue(overlay.panel === panel && panel.isVisible)
        XCTAssertEqual(opens, 0)
        model.selectedID = nil
        try click(panel, fromTop: 121) // Notes
        try await waitFor { opens == 1 }
        XCTAssertEqual(model.selectedNote?.title, "Call")
        XCTAssertEqual(model.selectedTab, .notes)
        try click(panel, fromTop: 57) // Resume
        try await waitFor { !controller.progress.paused && !controller.busy }
        try click(panel, fromTop: 89) // Stop
        try await waitFor { controller.activeID == nil && !panel.isVisible }
        XCTAssertEqual(opens, 1)
        XCTAssertNil(panel.contentView)
        work.cancel()
        await work.value
    }

    func testOnePlateAskOverEarliestMeetingOverCall() {
        let start = calendarDate("2026-12-18T14:00:00Z")
        let guest = [person("reed@example.test")]
        let early = peopleEvent("Early", start, participants: guest)
        let late = peopleEvent("Late", start.addingTimeInterval(120), participants: guest)
        let hint = CallHint(application: MicrophoneApplication(bundleID: "us.zoom.xos", name: "Zoom"))
        XCTAssertEqual(MeetModel.panelPlate(question: true, reminders: [late, early], hints: [hint]), .question)
        XCTAssertEqual(MeetModel.panelPlate(question: false, reminders: [late, early], hints: [hint]), .reminder(early))
        XCTAssertEqual(MeetModel.panelPlate(question: false, reminders: [late], hints: [hint]), .reminder(late))
        XCTAssertEqual(MeetModel.panelPlate(question: false, reminders: [], hints: [hint]), .hint(hint))
        XCTAssertNil(MeetModel.panelPlate(question: false, reminders: [], hints: []))
    }

    func testCrossOnEachPlateOpensTheNextAndACallCrossLastsUntilTheMicrophoneIsReleased() async throws {
        let zoom = MicrophoneApplication(bundleID: "us.zoom.xos", name: "Zoom")
        try await withIdleMicrophone { model, controller, read in
            let guest = [person("reed@example.test")]
            let early = peopleEvent("Early", calendarDate("2026-12-18T14:03:00Z"), participants: guest)
            let late = peopleEvent("Late", calendarDate("2026-12-18T14:05:00Z"), participants: guest)
            let calendars = CalendarModel(source: MeetingTestSource([late, early]),
                preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                clock: FakeCalendarClock(calendarDate("2026-12-18T14:07:00Z")))
            model.configureMeetings(calendars)
            await calendars.refresh()
            let overlay = RecordingPanelController { NSRect(x: -8000, y: -8000, width: 800, height: 600) }
            overlay.connect(model: model) { XCTFail("A cross must not open Meet") }
            read(0, [zoom])
            read(2, [zoom])
            let hint = try XCTUnwrap(controller.callHints.first)
            try await waitFor { overlay.panel?.isVisible == true }
            let panel = try XCTUnwrap(overlay.panel)
            defer { panel.orderOut(nil) }
            XCTAssertEqual(panel.frame.size, NSSize(width: 360, height: 64))
            try await waitFor { overlay.shownPlate == .reminder(early) }
            try click(panel, fromTop: 32, x: 333)
            try await waitFor { overlay.shownPlate == .reminder(late) }
            XCTAssertEqual(panel.frame.size, NSSize(width: 360, height: 64))
            try click(panel, fromTop: 32, x: 333)
            try await waitFor { overlay.shownPlate == .hint(hint) }
            XCTAssertEqual(panel.frame.size, NSSize(width: 360, height: 64))
            XCTAssertTrue(calendars.reminders.isEmpty)
            try click(panel, fromTop: 32, x: 333)
            try await waitFor { !panel.isVisible }
            for second in [3, 30, 300] { read(second, [zoom]) }
            XCTAssertNil(model.panelPlate)
            XCTAssertNil(controller.activeID)
            // Released and taken again is a new call.
            read(301, [])
            read(302, [zoom])
            read(303, [zoom])
            XCTAssertTrue(controller.callHints.isEmpty)
            read(304, [zoom])
            try await waitFor { panel.isVisible }
            XCTAssertNotEqual(controller.callHints.first, hint)
        }
    }

    func testReminderRecordsItsOwnMeetingWithoutAMainWindow() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil)
        let devices = allowed
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices },
                                          capture: { _, store, id in FixtureCall(writer: try await store.createRecording(id: id)) })
        let work = Task { await controller.run() }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let clock = FakeCalendarClock(calendarDate("2026-12-18T13:59:00Z"))
        let guest = [person("reed@example.test")]
        let nearby = peopleEvent("Other", clock.now, participants: guest)
        let target = peopleEvent("Weekly", clock.now.addingTimeInterval(60), participants: guest)
        let source = FakeCalendarSource(events: [target, nearby])
        let calendars = CalendarModel(source: source, preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: clock)
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), timeZone: .gmt, now: { clock.now }, recordings: controller)
        model.configureMeetings(calendars)
        var opens = 0
        let overlay = RecordingPanelController { NSRect(x: -8000, y: -8000, width: 800, height: 600) }
        overlay.connect(model: model) { opens += 1 }
        await calendars.refresh()
        try await waitFor { overlay.panel?.isVisible == true }
        let panel = try XCTUnwrap(overlay.panel)
        defer { panel.orderOut(nil) }
        XCTAssertEqual(panel.frame.size, NSSize(width: 360, height: 64))
        try await waitFor { overlay.shownPlate == .reminder(nearby) }
        try click(panel, fromTop: 32, x: 100)
        try await waitFor { opens == 1 }
        XCTAssertEqual(model.selectedID, nearby.meetingID)
        XCTAssertEqual(calendars.reminders, [nearby, target])
        XCTAssertNil(controller.activeID)
        try click(panel, fromTop: 32, x: 333)
        try await waitFor { overlay.shownPlate == .reminder(target) }
        XCTAssertEqual(calendars.reminders, [target])
        try click(panel, fromTop: 32, x: 265)
        try await waitFor { model.selectedNote?.recording != nil && !controller.busy }
        XCTAssertEqual(opens, 1)
        XCTAssertEqual(model.selectedNote?.meeting?.id, target.meetingID)
        XCTAssertTrue(calendars.reminders.isEmpty)
        await controller.stop()
        await calendars.refresh()
        XCTAssertTrue(calendars.reminders.isEmpty)
        work.cancel()
        await work.value
    }

    func testReminderMenuPreservesPausedCallThenStopAndRecordSavesBothTracksAndProcesses() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let devices = allowed
        var starts: [UUID] = []
        var instant = SuspendingClock.Instant.now
        var lastTick = instant
        let controller = MeetingRecording(database: db, settings: settings(), now: {
            lastTick = instant
            return instant
        }, request: { devices }) { _, store, id in
            if let first = starts.first {
                let previous = try await store.recording(first)
                XCTAssertEqual(previous.outcome, .saved)
            }
            starts.append(id)
            let writer = try await store.createRecording(id: id)
            for channel in [Channel.mic, .remote] {
                _ = try await writer.accept(Array(repeating: channel == .mic ? 90 : 75, count: 2400), channel: channel, startUS: 0)
            }
            return FixtureCall(writer: writer)
        }
        let queue = ProcessingQueue(store: store, transcribe: { track, _ in
            track.channel == .mic ? ([TimedWord(text: "Cobalt", span: Span(0, 80_000)!)], 0) : ([], 0)
        }, diarize: { _, _, _ in [] })
        let work = Task { await controller.run(store: store, queue: queue) }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let clock = FakeCalendarClock(calendarDate("2026-12-18T14:00:00Z"))
        let event = peopleEvent("Design", clock.now.addingTimeInterval(1200), participants: [person("reed@example.test")])
        let calendars = CalendarModel(source: FakeCalendarSource(events: [event]),
                                      preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: clock)
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), timeZone: .gmt, now: { clock.now }, recordings: controller)
        model.configureMeetings(calendars)
        model.record(callApp: "Telegram")
        try await waitFor { model.selectedNote?.recording != nil && !controller.busy }
        let first = try XCTUnwrap(controller.activeID)
        await controller.togglePause()
        var opens = 0
        let overlay = RecordingPanelController { NSRect(x: -8000, y: -8000, width: 800, height: 600) }
        overlay.connect(model: model) { opens += 1 }
        // While recording, the next meeting waits for its start instead of a minute before.
        clock.now = event.start.addingTimeInterval(-60)
        await calendars.refresh()
        XCTAssertEqual(calendars.reminders, [event])
        XCTAssertTrue(model.reminders.isEmpty)
        clock.now = event.start
        calendars.reminderTimer?.fire()
        let panel = try XCTUnwrap(overlay.panel)
        defer { panel.orderOut(nil) }
        try await waitFor { overlay.shownPlate == .reminder(event) && panel.frame.size == NSSize(width: 450, height: 150) }
        try click(panel, fromTop: 42, x: 100)
        try await waitFor { opens == 1 }
        XCTAssertEqual(model.selectedID, event.meetingID)
        XCTAssertEqual(model.recordingTitle, "Telegram call")
        XCTAssertEqual(controller.activeID, first)
        XCTAssertTrue(controller.progress.paused)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(calendars.reminders, [event])
        await model.recordReminder(event, replacing: nil) // A stale idle button.
        XCTAssertEqual(controller.activeID, first)
        instant += .seconds(600)
        try await waitFor { overlay.shownPlate == .question && panel.frame.size == NSSize(width: 410, height: 150) }
        let old = try XCTUnwrap(controller.question)
        try click(panel, fromTop: 41, x: 240)
        try await waitFor { overlay.shownPlate == .reminder(event) && panel.frame.size == NSSize(width: 450, height: 150) }
        try click(panel, fromTop: 42, x: 275)
        try await waitFor { starts.count == 2 && !controller.busy && model.selectedNote?.recording?.recordingID == starts.last }
        XCTAssertNil(controller.question)
        XCTAssertNil(controller.stoppedCall)
        instant += .seconds(61)
        try await waitFor { lastTick == instant }
        await controller.stop(answering: old.id)
        await model.recordReminder(event, replacing: first)
        XCTAssertEqual(starts.count, 2)
        XCTAssertEqual(controller.activeID, starts.last)
        XCTAssertEqual(model.selectedNote?.meeting?.id, event.meetingID)
        XCTAssertEqual(model.recordingTitle, "Design")
        XCTAssertTrue(calendars.reminders.isEmpty)
        try await waitFor { try db.note(RecordingNote.id(first))?.transcript.contains("Cobalt") == true }
        for channel in [Channel.mic, .remote] {
            let samples = try await store.samples(first, channel: channel, range: Span(0, 100_000)!)
            XCTAssertEqual(samples, Array(repeating: channel == .mic ? 90 : 75, count: 2400))
        }
        await controller.stop()
        work.cancel()
        await work.value
        try await store.close()
    }

    func testReminderReportsStartFailureWithNoMainWindow() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil)
        var devices = allowed
        devices.microphoneAccess = .denied
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices },
                                          capture: { _, _, _ in XCTFail("No permission"); throw CancellationError() })
        let work = Task { await controller.run() }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let clock = FakeCalendarClock(calendarDate("2026-12-18T14:00:00Z"))
        let event = peopleEvent("Design", clock.now, participants: [person("reed@example.test")])
        let calendars = CalendarModel(source: FakeCalendarSource(events: [event]),
                                      preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: clock)
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        model.configureMeetings(calendars)
        let overlay = RecordingPanelController { NSRect(x: -8000, y: -8000, width: 800, height: 600) }
        overlay.connect(model: model) { XCTFail("Record must not activate Meet") }
        await calendars.refresh()
        try await waitFor { overlay.panel?.isVisible == true }
        let panel = try XCTUnwrap(overlay.panel)
        defer { panel.orderOut(nil) }
        try click(panel, fromTop: 32, x: 265)
        try await waitFor { controller.problem != nil && !controller.busy }
        XCTAssertTrue(calendars.reminders.isEmpty)
        XCTAssertNil(controller.activeID)
        XCTAssertEqual(controller.problem, "Allow microphone access")
        try await waitFor { panel.isVisible && panel.frame.width < 360 }
        controller.problem = nil
        try await waitFor { !panel.isVisible }
        work.cancel()
        await work.value
    }

    func testReminderStartsNextMeetingAfterClosingWithAudioLossAndPreservesWarning() async throws {
        let db = try MeetDatabase(url: nil)
        let devices = allowed
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices }) { _, store, id in
            let writer = try await store.createRecording(id: id)
            _ = try await writer.accept(Array(repeating: 90, count: 2400), channel: .mic, startUS: 0)
            _ = try await writer.recordGap(Span(0, 100_000)!, channel: .remote, kind: .loss, reason: .noPackets)
            return FixtureCall(writer: writer)
        }
        let work = Task { await controller.run(store: store) }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let clock = FakeCalendarClock(calendarDate("2026-12-18T14:00:00Z"))
        let event = peopleEvent("Design", clock.now, participants: [person("reed@example.test")])
        let calendars = CalendarModel(source: FakeCalendarSource(events: [event]),
                                      preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: clock)
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        model.configureMeetings(calendars)
        await calendars.refresh()
        let id = await controller.start(at: clock.now, callApp: "Telegram") { nil }
        let first = try XCTUnwrap(id)
        await model.recordReminder(event, replacing: first)
        let saved = try await store.recording(first)
        XCTAssertEqual(saved.outcome, .partial)
        XCTAssertEqual(controller.activeMeetingID, event.meetingID)
        XCTAssertNotEqual(first, controller.activeID)
        XCTAssertEqual(controller.problem, "Only part of the recording was saved")
        await controller.stop()
        work.cancel()
        await work.value
        try await store.close()
    }

    func testReminderNeverReplacesAnUnsavedRecording() async throws {
        let db = try MeetDatabase(url: nil)
        let devices = allowed
        var starts = 0
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices }) { _, store, id in
            starts += 1
            let call = FixtureCall(writer: try await store.createRecording(id: id))
            await call.failNextStop()
            return call
        }
        let work = Task { await controller.run() }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let clock = FakeCalendarClock(calendarDate("2026-12-18T14:00:00Z"))
        let guest = [person("reed@example.test")]
        let first = peopleEvent("Weekly", clock.now, participants: guest)
        let next = peopleEvent("Design", clock.now.addingTimeInterval(1200), participants: guest)
        let calendars = CalendarModel(source: FakeCalendarSource(events: [first, next]),
                                      preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: clock)
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), timeZone: .gmt, now: { clock.now }, recordings: controller)
        model.configureMeetings(calendars)
        await calendars.refresh()
        model.record()
        try await waitFor { model.selectedNote?.recording != nil && !controller.busy }
        let active = try XCTUnwrap(controller.activeID)
        XCTAssertTrue(calendars.reminders.isEmpty)
        clock.now = next.start.addingTimeInterval(-60)
        calendars.reminderTimer?.fire()
        XCTAssertEqual(calendars.reminders, [next])
        XCTAssertTrue(model.reminders.isEmpty)
        clock.now = next.start
        calendars.reminderTimer?.fire()
        XCTAssertEqual(model.reminders, [next])
        await model.recordReminder(next, replacing: active)
        XCTAssertEqual(controller.activeID, active)
        XCTAssertEqual(model.selectedNote?.meeting?.id, first.meetingID)
        XCTAssertEqual(starts, 1)
        XCTAssertNotNil(controller.problem)
        XCTAssertTrue(calendars.reminders.isEmpty)
        await controller.stop()
        XCTAssertNil(controller.activeID)
        work.cancel()
        await work.value
    }

    private func click(_ panel: RecordingPanel, fromTop y: CGFloat, x: CGFloat = 21) throws {
        let host = try XCTUnwrap(panel.contentView)
        host.layoutSubtreeIfNeeded()
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type,
                location: NSPoint(x: x, y: panel.frame.height - y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            panel.sendEvent(event)
        }
    }

    func testRecordingNotesDismissPromiseDialogsAndKeepUnfinishedDrafts() async throws {
        let db = try MeetDatabase(url: nil)
        let devices = allowed
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices },
                                          capture: { _, store, id in FixtureCall(writer: try await store.createRecording(id: id)) })
        let work = Task { await controller.run() }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let (model, meeting) = try await openMeeting(in: db, controller: controller)
        let promises = PromisesPreview.model()
        model.spaces.promises = promises
        let existing = promises.store.allPromises()
        let promise = try XCTUnwrap(existing.first)
        model.record(meeting)
        try await waitFor { model.selectedNote?.recording != nil && !controller.busy }
        let note = RecordingNote.id(try XCTUnwrap(controller.activeID))

        let thread = UUID()
        promises.setCommentDraft("Not sent", for: promise.id)
        promises.setReplyDraft("Reply", for: promise.id, parent: thread)
        promises.present(promise.id)
        XCTAssertNotNil(promises.modalPromise)
        XCTAssertTrue(model.openRecordingNotes())
        XCTAssertNil(promises.modalPromiseID)
        XCTAssertEqual(model.selectedNote?.id, note)
        XCTAssertEqual(model.selectedTab, .notes)
        XCTAssertEqual(promises.commentDraft(for: promise.id), "Not sent")
        XCTAssertEqual(promises.replyDraft(for: promise.id, parent: thread), "Reply")
        XCTAssertEqual(promises.commentDraft(for: UUID()), "")

        for title in ["Send the outline", ""] {
            model.selectedTab = .transcript
            promises.startNew(direction: .owed, cardID: note)
            promises.editDraft {
                $0.title = title
                $0.personName = "Robin"
                $0.dueDate = "2026-12-21"
                if !title.isEmpty {
                    $0.direction = .owe
                    $0.cardID = nil
                }
            }
            let draft = try XCTUnwrap(promises.draft)
            XCTAssertTrue(model.openRecordingNotes())
            XCTAssertNil(promises.draft)
            XCTAssertEqual(model.selectedNote?.id, note)
            XCTAssertEqual(model.selectedTab, .notes)
            promises.startNew()
            XCTAssertEqual(promises.draft?.personName, "")
            promises.cancelNew()
            promises.startNew(direction: .owed, cardID: note)
            XCTAssertEqual(promises.draft, draft)
        }
        XCTAssertEqual(promises.store.allPromises().count, existing.count)
        await controller.stop()
        let unfinished = try XCTUnwrap(promises.draft)
        XCTAssertFalse(model.openRecordingNotes())
        XCTAssertEqual(promises.draft, unfinished)
        work.cancel()
        await work.value
    }

    func testCapsuleOpensNotesOfActiveRecordingAfterNavigatingAway() async throws {
        let db = try MeetDatabase(url: nil)
        let devices = allowed
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices },
                                          capture: { _, store, id in FixtureCall(writer: try await store.createRecording(id: id)) })
        let work = Task { await controller.run() }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let (model, meeting) = try await openMeeting(in: db, controller: controller)
        model.record(meeting)
        try await waitFor { model.selectedNote?.recording != nil && !controller.busy }
        let id = try XCTUnwrap(controller.activeID)
        model.openUpcoming(meetingEvent("Another meeting", Date().addingTimeInterval(3600)))
        XCTAssertNotEqual(model.selectedID, RecordingNote.id(id))
        model.openSearch()
        await controller.togglePause()
        XCTAssertTrue(model.openRecordingNotes())
        XCTAssertFalse(model.searchPresented)
        XCTAssertEqual(model.selectedNote?.id, RecordingNote.id(id))
        XCTAssertEqual(model.selectedTab, .notes)
        XCTAssertTrue(controller.progress.paused)
        model.selectedTab = .transcript
        XCTAssertTrue(model.openSettings())
        XCTAssertTrue(model.openRecordingNotes())
        XCTAssertFalse(model.settingsPresented)
        model.refreshFeed(now: Date(), timeZone: .gmt)
        XCTAssertEqual(model.selectedTab, .notes)
        await controller.stop()
        model.selectedID = nil
        XCTAssertFalse(model.openRecordingNotes())
        XCTAssertNil(model.selectedID)
        work.cancel()
        await work.value
    }

    func testNewRecordingWithoutWindowReservesStartAtTapAndStopsInTheSameSession() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let devices = allowed
        var starts = 0
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices }) { _, store, id in
            starts += 1
            let recorder = try await store.createRecording(id: id)
            for channel in [Channel.mic, .remote] {
                _ = try await recorder.accept(Array(repeating: 90, count: 2400), channel: channel, startUS: 0)
            }
            return FixtureCall(writer: recorder)
        }
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let work = Task { await controller.run(store: store, queue: queue) }
        defer { work.cancel() }
        try await waitFor { controller.canRequestRecording }
        let guests = [person("sky@example.test", "Sky"), person("reed@example.test", "Reed")]
        let first = peopleEvent("River", calendarDate("2026-11-10T14:00:00Z"), participants: guests)
        let second = peopleEvent("Hill", calendarDate("2026-11-10T14:20:00Z"), participants: guests)
        let source = MeetingTestSource([second, first])
        let clock = FakeCalendarClock(calendarDate("2026-11-10T14:10:00Z"))
        let calendars = CalendarModel(source: source, preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: clock)
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), timeZone: .gmt, now: { clock.now }, recordings: controller)
        model.configureMeetings(calendars)
        func menu() throws -> String {
            try renderedScreenText(VStack { MeetRecordingMenu(model: model) }.buttonStyle(.plain).frame(width: 220))
        }
        func toolbar() throws -> String {
            try renderedScreenText(MeetMeetingsToolbar(model: model).frame(width: 720))
        }
        let idle = try menu()
        for title in ["New recording", "Open Since", "Quit Since"] { XCTAssertTrue(idle.contains(title), title) }
        XCTAssertTrue(try toolbar().contains("New recording"))
        await source.pauseRead()
        model.record(callApp: "Telegram")
        for _ in 0..<200 {
            if await source.paused { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let paused = await source.paused
        XCTAssertTrue(paused)
        XCTAssertFalse(controller.canRequestRecording)
        model.record()
        model.record(MeetMeeting(event: second))
        clock.now = calendarDate("2026-11-10T14:50:00Z")
        await source.releaseRead()
        try await waitFor { model.selectedNote?.recording?.transcriptStatus == .recording && !controller.busy }
        let id = try XCTUnwrap(controller.activeID)
        XCTAssertEqual(model.selectedNote?.meeting?.id, first.meetingID)
        XCTAssertNil(model.selectedNote?.recording?.callApp)
        let live = try menu()
        for title in ["Recording 00:00", "Pause", "Stop", "Open Since"] { XCTAssertTrue(live.contains(title), title) }
        XCTAssertFalse(live.contains("New recording") || live.contains("Quit Since"))
        XCTAssertFalse(try toolbar().contains("New recording"))
        await controller.togglePause()
        XCTAssertTrue(controller.progress.paused)
        XCTAssertFalse(controller.canRequestRecording)
        let pausedMenu = try menu()
        XCTAssertTrue(pausedMenu.contains("Paused 00:00"), pausedMenu)
        XCTAssertFalse(pausedMenu.contains("Recording"), pausedMenu)
        XCTAssertTrue(pausedMenu.contains("Resume"), pausedMenu)
        XCTAssertFalse(try toolbar().contains("New recording"))
        model.record()
        await controller.togglePause()
        XCTAssertFalse(controller.progress.paused)
        XCTAssertTrue(try menu().contains("Recording 00:00"))
        await controller.stop()
        XCTAssertTrue(controller.canRequestRecording)
        XCTAssertEqual(try menu(), idle)
        XCTAssertTrue(try toolbar().contains("New recording"))
        XCTAssertEqual(starts, 1)
        try await waitFor { try db.note(RecordingNote.id(id))?.transcriptStatus == .ready }

        model.record()
        try await waitFor { model.selectedNote?.title == "Call" && !controller.busy }
        XCTAssertNil(model.selectedNote?.meeting)
        XCTAssertEqual(model.selectedNote?.date, clock.now)
        XCTAssertEqual(starts, 2)
        await controller.stop()
        work.cancel()
        await work.value
        try await store.close()
    }
}

extension MeetingRecordingTests {
    func testContinuationUsesOriginalNotesBlocksDeletionAndRebuildsBothPartsInSession() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let devices = allowed
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices }) { _, store, id in
            let writer = try await store.createRecording(id: id)
            for ch in [Channel.mic, .remote] {
                _ = try await writer.accept(Array(repeating: 87, count: 2400), channel: ch, startUS: 0)
            }
            return FixtureCall(writer: writer)
        }
        let queue = ProcessingQueue(store: store, transcribe: { track, _ in
            guard track.channel == .mic else { return ([], 0) }
            return (track.parts.map { part in
                TimedWord(text: part.startUS == 0 ? "First" : "Second", span: Span(part.startUS, part.startUS + 80_000)!)
            }, 0)
        }, diarize: { _, _, _ in [] })
        let task = Task { await controller.run(store: store, queue: queue) }
        defer { task.cancel() }
        try await waitFor { controller.canStart }
        let (model, event) = try await openMeeting(in: db, controller: controller)
        let initial = await controller.start(event)
        let first = try XCTUnwrap(initial)
        let note = RecordingNote.id(first)
        await controller.stop()
        try await waitFor { try db.note(note)?.transcriptStatus == .ready }
        let later = await controller.start(at: Date().addingTimeInterval(180), callApp: nil) { event }
        let second = try XCTUnwrap(later)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(controller.activeNoteID, note)
        model.openUpcoming(meetingEvent("Other", Date().addingTimeInterval(3600)))
        XCTAssertTrue(model.openRecordingNotes())
        try await waitFor { model.selectedID == note && model.selectedTab == .notes }
        XCTAssertEqual(try db.notes().map(\.id), [note])
        do { try await controller.delete(first); XCTFail("Deleted during capture"); return }
        catch MeetingAudioError.recordingInProgress { }
        await controller.stop()
        try await waitFor { try db.note(note)?.transcript.contains("Second") == true }
        let transcript = try await controller.transcript(for: first)
        XCTAssertEqual(transcript.lines.map(\.turn.text), ["First", "Second"])
        XCTAssertEqual(transcript.gapsBeforeLine[1]?.map(\.label), ["3 min not recorded"])
        XCTAssertEqual(try db.notes().map(\.id), [note])
        try await controller.delete(first)
        for id in [first, second] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "Meetings/\(id)").path))
        }
        task.cancel()
        await task.value
        try await store.close()
    }
}

extension MeetingRecordingTests {
    private func savedPart(_ id: UUID, in store: MeetingStore) async throws {
        let writer = try await store.createRecording(id: id)
        for channel in [Channel.mic, .remote] {
            _ = try await writer.accept(Array(repeating: 41, count: 2400), channel: channel, startUS: 0)
        }
        _ = try await writer.close(endUS: 100_000)
    }

    private func pending(_ db: MeetDatabase, store: MeetingStore, event: CalendarEvent) async throws -> RecordingContinuation {
        let link = RecordingContinuation(id: UUID(), original: UUID(), offsetUS: 100_000, gapUS: 180_000_000)
        let meeting = MeetMeeting(event: event)
        try await db.beginRecording(link.original, for: meeting, at: event.start)
        try await savedPart(link.original, in: store)
        try await db.attachRecording(link.original)
        try await db.beginRecording(link.id, for: meeting, at: event.start.addingTimeInterval(180), continuation: link)
        return link
    }

    func testContinuationRestartEitherSideOfCommitKeepsOneRunDividerAndNote() async throws {
        for committed in [false, true] {
            let folder = root.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let path = folder.appending(path: "meet.sqlite")
            let db = try MeetDatabase(url: path)
            let dir = try LocalCallsDirectory(root: folder.appending(path: "audio"))
            let seed = try await MeetingStore.open(in: dir)
            let link = try await self.pending(db, store: seed, event: meetingEvent("Blue", Date()))
            try await savedPart(link.id, in: seed)
            let note = RecordingNote.id(link.original)
            if committed { try await seed.appendRecording(link.id, to: link.original, at: link.offsetUS) }
            let previous = try await seed.analysisRun(for: link.original)
            let card = try XCTUnwrap(db.note(note))
            do { try await db.commitNoteDeletion(card, at: Date()); XCTFail("Deleted before joining") }
            catch MeetingAudioError.recordingInProgress { }
            try await seed.close()
            try db.writer.close()

            let reopened = try MeetDatabase(url: path)
            let store = try await MeetingStore.open(in: dir, continuations: [link.id])
            let controller = MeetingRecording(database: reopened, settings: settings())
            let counts = OSAllocatedUnfairLock(initialState: [Int]())
            let queue = ProcessingQueue(store: store, transcribe: { track, _ in
                guard track.channel == .mic else { return ([], 0) }
                counts.withLock { $0.append(track.parts.count) }
                return (track.parts.map { part in
                    TimedWord(text: "Blue", span: Span(part.startUS, part.startUS + 70_000)!)
                }, 0)
            }, diarize: { _, _, _ in [] })
            let task = Task { await controller.run(store: store, queue: queue) }
            defer { task.cancel() }
            try await waitFor { try reopened.note(note)?.transcriptStatus == .ready }
            XCTAssertEqual(try reopened.notes().map(\.id), [note])
            let current = try await store.analysisRun(for: link.original)
            XCTAssertEqual(previous.id == current.id, committed)
            XCTAssertEqual(counts.withLock { $0 }, [2])
            let joined = try await store.recording(link.original)
            XCTAssertEqual(joined.durationUS, 200_000)
            let transcript = try await controller.transcript(for: link.original)
            XCTAssertEqual(transcript.gapsBeforeLine, [1: [link]])
            XCTAssertEqual(transcript.lines.count, 2)
            try await controller.delete(link.original)
            let after = try await reopened.recordingContinuations(completedFor: link.original)
            XCTAssertTrue(after.isEmpty)
            task.cancel()
            await task.value
            try await store.close()
            try reopened.writer.close()
        }
    }

    func testContinuationWithoutAudioReleasesSourceOnLaunchAndRecoversRealFragments() async throws {
        for state in ["absent", "empty", "audio"] {
            let db = try MeetDatabase(url: nil)
            let dir = try LocalCallsDirectory(root: root.appending(path: state))
            let lastSound = Date().addingTimeInterval(-21 * 60)
            func interrupt() async throws -> RecordingContinuation {
                let seed = try await MeetingStore.open(in: dir)
                let link = try await self.pending(db, store: seed, event: meetingEvent("Cobalt", Date()))
                if state != "absent" {
                    let writer = try await seed.createRecording(id: link.id)
                    if state == "audio" {
                        _ = try await writer.accept(Array(repeating: 88, count: 2400), channel: .mic, startUS: 0)
                        let saved = await writer.checkpoint(.mic)
                        XCTAssertEqual(saved, 100_000)
                        let audio = try await seed.recording(link.id)
                        let part = try XCTUnwrap(audio.tracks.flatMap(\.parts).last)
                        try FileManager.default.setAttributes([.modificationDate: lastSound], ofItemAtPath: part.file.path)
                    }
                }
                // Leave the interrupted writer without Stop or an orderly catalog close.
                return link
            }
            let link = try await interrupt()
            let deadline = ContinuousClock.now + .seconds(2)
            let store: MeetingStore
            while true {
                do { store = try await MeetingStore.open(in: dir, continuations: [link.id]); break }
                catch MeetingAudioError.busy where ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            }
            XCTAssertEqual(store.takeRecoveredRecordings().map(\.id), state == "audio" ? [link.id] : [])
            let calls = OSAllocatedUnfairLock(initialState: [Int]())
            let queue = ProcessingQueue(store: store, transcribe: { track, _ in
                if track.channel == .mic { calls.withLock { $0.append(track.parts.count) } }
                return ([], 0)
            }, diarize: { _, _, _ in [] })
            let controller = MeetingRecording(database: db, settings: settings())
            let task = Task { await controller.run(store: store, queue: queue) }
            defer { task.cancel() }
            let note = RecordingNote.id(link.original)
            try await waitFor { try db.note(note)?.transcriptStatus == .ready }
            let pending = try await db.recordingContinuations()
            XCTAssertTrue(pending.isEmpty)
            XCTAssertEqual(calls.withLock { $0 }, [state == "audio" ? 2 : 1])
            let ids = try await store.closedMeetingIDs()
            XCTAssertEqual(ids, [link.original])
            if state == "audio" {
                let end = try await store.lastRecordingStop(for: link.original)
                XCTAssertEqual(try XCTUnwrap(end).timeIntervalSince(lastSound), 0, accuracy: 1)
            }
            XCTAssertEqual(try db.notes().map(\.id), [note])
            try await controller.delete(link.original)
            task.cancel()
            await task.value
            try await store.close()
        }
    }
}

extension MeetingRecordingTests {
    func testContinuationFailedStartDropsIntentAndUnblocksLatestLocalNoteEvenWithNewerPlaud() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let event = meetingEvent("Amber", Date().addingTimeInterval(-3600))
        let meeting = MeetMeeting(event: event)
        let remote = try PlaudRecording(id: "plaud", name: "Field", start: event.start.addingTimeInterval(120), duration: 15)
        let imported = try XCTUnwrap(db.save(recording: remote, transcript: "Imported"))
        try await db.link(noteID: imported.id, to: event)
        let devices = allowed
        var captures = 0
        var observed = [UUID?]()
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices }) { _, store, id in
            let links = try await db.recordingContinuations()
            observed.append(links.first?.original)
            captures += 1
            if captures == 1 {
                let writer = try await store.createRecording(id: id)
                for ch in [Channel.mic, .remote] {
                    _ = try await writer.accept(Array(repeating: 42, count: 2400), channel: ch, startUS: 0)
                }
                return FixtureCall(writer: writer)
            }
            XCTAssertEqual(links.map(\.id), [id])
            if captures == 3 { _ = try await store.createRecording(id: id) }
            throw CocoaError(.fileWriteUnknown)
        }
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let task = Task { await controller.run(store: store, queue: queue) }
        defer { task.cancel() }
        try await waitFor { controller.canStart }
        let initial = await controller.start(at: event.start, callApp: nil) { meeting }
        let first = try XCTUnwrap(initial)
        await controller.stop()
        try await waitFor { try db.note(RecordingNote.id(first))?.transcriptStatus == .ready }
        XCTAssertEqual(try db.notes().count, 2)
        let next = await controller.start(meeting)
        XCTAssertNil(next)
        let latest = UUID()
        try await db.beginRecording(latest, for: meeting, at: event.start.addingTimeInterval(60))
        try await db.attachRecording(latest)
        try await savedPart(latest, in: store)
        let failed = await controller.start(meeting)
        XCTAssertNil(failed)
        XCTAssertEqual(observed, [nil, first, latest])
        let pending = try await db.recordingContinuations()
        XCTAssertTrue(pending.isEmpty)
        let intents = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingIntents") }
        XCTAssertEqual(intents, 0)
        let ids = try await store.closedMeetingIDs()
        XCTAssertEqual(Set(ids), [first, latest])
        try await controller.delete(latest)
        try await controller.delete(first)
        XCTAssertEqual(try db.notes().map(\.id), [imported.id])
        task.cancel()
        await task.value
        try await store.close()
    }
}

extension MeetingRecordingTests {
    func testContinuationOfExplicitCallSurvivesCaptureFailureAfterAudioWithoutCalendarOrExtraNote() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let original = UUID()
        try await db.beginRecording(original, for: nil, at: Date(), callApp: "Fixture")
        try await db.attachRecording(original)
        try await savedPart(original, in: store)
        let devices = allowed
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices }) { _, store, id in
            let writer = try await store.createRecording(id: id)
            _ = try await writer.accept(Array(repeating: 99, count: 2400), channel: .mic, startUS: 0)
            let saved = await writer.checkpoint(.mic)
            XCTAssertEqual(saved, 100_000)
            throw CocoaError(.fileWriteUnknown)
        }
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let task = Task { await controller.run(store: store, queue: queue) }
        defer { task.cancel() }
        try await waitFor { controller.canStart }
        let failed = await controller.start(at: Date().addingTimeInterval(60), callApp: nil, continuing: original) { nil }
        XCTAssertNil(failed)
        let audio = try await store.samples(original, channel: .mic, range: Span(100_000, 200_000)!)
        XCTAssertEqual(audio, Array(repeating: 99, count: 2400))
        let links = try await db.recordingContinuations(completedFor: original)
        XCTAssertEqual(links.map(\.label), ["1 min not recorded"])
        XCTAssertEqual(try db.notes().map(\.id), [RecordingNote.id(original)])
        try await controller.delete(original)
        task.cancel()
        await task.value
        try await store.close()
    }
}

extension MeetingRecordingTests {
    func testContinuationStartsDuringPendingJoinAndKeepsBothDividersInOrder() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let event = meetingEvent("Cobalt", Date())
        let link = try await pending(db, store: store, event: event)
        try await savedPart(link.id, in: store)
        let saved = try await store.recording(link.id)
        let part = try XCTUnwrap(saved.tracks.flatMap(\.parts).first)
        let hidden = root.appending(path: "unavailable.wav")
        try FileManager.default.moveItem(at: part.file, to: hidden)
        let devices = allowed
        var starts = 0
        let controller = MeetingRecording(database: db, settings: settings(), request: { devices }) { _, store, id in
            starts += 1
            if starts == 2 { throw RecordingFailure.microphoneDenied }
            let writer = try await store.createRecording(id: id)
            for channel in [Channel.mic, .remote] {
                _ = try await writer.accept(Array(repeating: 59, count: 2400), channel: channel, startUS: 0)
            }
            return FixtureCall(writer: writer)
        }
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let task = Task { await controller.run(store: store, queue: queue) }
        defer { task.cancel() }
        try await waitFor { controller.canStart && controller.problem != nil }
        let started = await controller.start(at: Date().addingTimeInterval(300), callApp: nil) { MeetMeeting(event: event) }
        let third = try XCTUnwrap(started)
        XCTAssertEqual(controller.activeNoteID, RecordingNote.id(link.original))
        await controller.stop()
        let denied = await controller.start(MeetMeeting(event: event))
        XCTAssertNil(denied)
        XCTAssertEqual(starts, 2)
        let pending = try await db.recordingContinuations()
        XCTAssertEqual(pending.map(\.id), [link.id, third])
        task.cancel()
        await task.value
        try FileManager.default.moveItem(at: hidden, to: part.file)
        let again = MeetingRecording(database: db, settings: settings())
        let next = Task { await again.run(store: store, queue: queue) }
        defer { next.cancel() }
        try await waitFor { try db.note(RecordingNote.id(link.original))?.transcriptStatus == .ready }
        let joined = try await store.recording(link.original)
        XCTAssertEqual(joined.durationUS, 300_000)
        let samples = try await store.samples(link.original, channel: .mic, range: Span(100_000, 300_000)!)
        XCTAssertEqual(samples, Array(repeating: 41, count: 2400) + Array(repeating: 59, count: 2400))
        let dividers = try await db.recordingContinuations(completedFor: link.original)
        XCTAssertEqual(dividers.map(\.offsetUS), [100_000, 200_000])
        XCTAssertEqual(dividers.map(\.label), ["3 min not recorded", "5 min not recorded"])
        XCTAssertEqual(try db.notes().map(\.id), [RecordingNote.id(link.original)])
        next.cancel()
        await next.value
        try await store.close()
    }
}

extension MeetingRecordingTests {
    func testContinueKeepsWatchingTheCallAppWhenAnotherAppAlsoHoldsTheMicrophone() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let devices = allowed
        let telegram = MicrophoneApplication(bundleID: "ru.keepcoder.Telegram", name: "Telegram")
        let other = MicrophoneApplication(bundleID: "test.audio", name: "Audio")
        let start = SuspendingClock.Instant.now
        var instant = start
        var samples = [(0, MicrophoneSample.applications([telegram])), (1, .applications([])), (9, .applications([]))]
        var finished = false
        let controller = MeetingRecording(database: db, settings: settings(), now: { instant }, microphoneUpdates: {
            AsyncStream(unfolding: {
                await MainActor.run {
                    guard !samples.isEmpty else { finished = true; return nil }
                    let (second, sample) = samples.removeFirst()
                    instant = start + .seconds(second)
                    return sample
                }
            })
        }, request: { devices }) { _, store, id in
            let writer = try await store.createRecording(id: id)
            for channel in [Channel.mic, .remote] {
                _ = try await writer.accept(Array(repeating: 71, count: 2400), channel: channel, startUS: 0)
            }
            return FixtureCall(writer: writer)
        }
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let work = Task { await controller.run(store: store, queue: queue) }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        model.record(application: telegram)
        try await waitFor { finished && !controller.busy }
        let first = try XCTUnwrap(controller.activeID)
        let question = try XCTUnwrap(controller.question)
        await controller.stop(answering: question.id)

        // Both qualify together. A fresh selection would choose Audio by name.
        finished = false
        samples = [(10, .applications([telegram, other])), (17, .applications([telegram, other])),
                   (18, .applications([telegram])), (26, .applications([telegram])),
                   (27, .applications([])), (35, .applications([]))]
        model.continueRecording(first)
        try await waitFor { finished && !controller.busy }
        let next = try XCTUnwrap(controller.question)
        XCTAssertEqual(next.asked - start, .seconds(35), "Audio releasing at 18 must not trigger a question at 26")
        guard case .microphone(let app, _) = next.reason else { return XCTFail("Expected microphone release") }
        XCTAssertEqual(app, telegram)
        await controller.stop()
        work.cancel()
        await work.value
        try await store.close()
    }

    func testCallEndDeadlineStopsBothTracksAndPanelContinuesIntoSameNoteAfterThreeMinutes() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let devices = allowed
        let start = SuspendingClock.Instant.now
        var instant = start
        let app = MicrophoneApplication(bundleID: "ru.keepcoder.Telegram", name: "Telegram")
        var samples = [(0, MicrophoneSample.applications([app])), (1, .applications([])), (9, .applications([]))]
        let controller = MeetingRecording(database: db, settings: settings(), now: { instant }, microphoneUpdates: {
            AsyncStream(unfolding: {
                await MainActor.run {
                    guard !samples.isEmpty else { return nil }
                    let (second, sample) = samples.removeFirst()
                    instant = start + .seconds(second)
                    return sample
                }
            })
        }, request: { devices }) { _, store, id in
            let writer = try await store.createRecording(id: id)
            for channel in [Channel.mic, .remote] {
                _ = try await writer.accept(Array(repeating: channel == .mic ? 71 : 86, count: 2400), channel: channel, startUS: 0)
            }
            return FixtureCall(writer: writer)
        }
        let queue = ProcessingQueue(store: store, transcribe: { track, _ in
            guard track.channel == .mic else { return ([], 0) }
            return (track.parts.map { TimedWord(text: $0.startUS == 0 ? "First" : "Second",
                                              span: Span($0.startUS, $0.startUS + 80_000)!) }, 0)
        }, diarize: { _, _, _ in [] })
        let work = Task { await controller.run(store: store, queue: queue) }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        var date = Date()
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), now: { date }, recordings: controller)
        let overlay = RecordingPanelController { NSRect(x: -8000, y: -8000, width: 800, height: 600) }
        overlay.connect(model: model) { XCTFail("Call controls must not activate Meet") }
        model.record(application: app)
        try await waitFor { controller.question != nil && !controller.busy }
        let first = try XCTUnwrap(controller.activeID)
        let question = try XCTUnwrap(controller.question)
        XCTAssertEqual(question.deadline, start + .seconds(69))
        let panel = try XCTUnwrap(overlay.panel)
        defer { panel.orderOut(nil) }
        try await waitFor { panel.frame.size == NSSize(width: 410, height: 150) }
        instant = start + .seconds(27)
        try await waitFor { controller.secondsRemaining == 42 }
        let asking = try XCTUnwrap(model.callEndPlate)
        XCTAssertEqual(asking.stripe, .borderStrong)
        let text = try renderedScreenText(asking)
        for label in ["Telegram call", "Call ended", "Stopping in 42 s", "Keep", "Stop"] {
            XCTAssertTrue(text.contains(label), text)
        }
        instant = start + .seconds(68)
        try await waitFor { controller.secondsRemaining == 1 }
        XCTAssertEqual(controller.activeID, first)
        instant = start + .seconds(69)
        try await waitFor { controller.stoppedCall?.id == first && !controller.busy }
        XCTAssertNil(controller.question)
        XCTAssertEqual(controller.stoppedCall?.application, app)
        try await waitFor { !panel.isVisible }
        XCTAssertNil(model.callEndPlate)
        for channel in [Channel.mic, .remote] {
            let saved = try await store.samples(first, channel: channel, range: Span(0, 100_000)!)
            XCTAssertEqual(saved, Array(repeating: channel == .mic ? 71 : 86, count: 2400))
        }
        let menu = try renderedScreenText(VStack { MeetRecordingMenu(model: model) }.buttonStyle(.plain).frame(width: 220))
        for label in ["New recording", "Open Since", "Quit Since"] { XCTAssertTrue(menu.contains(label), menu) }
        XCTAssertFalse(menu.contains("Continue") || menu.contains("Recording stopped"), menu)
        try await waitFor { model.selectedNote?.id == RecordingNote.id(first) }
        let item = try XCTUnwrap(model.continueMenuItem(for: XCTUnwrap(model.selectedNote)))
        XCTAssertEqual(item.title, "Continue")
        date = Date().addingTimeInterval(180)
        item.perform()
        try await waitFor { controller.activeID != nil && !controller.busy }
        XCTAssertNotEqual(controller.activeID, first)
        XCTAssertEqual(controller.activeNoteID, RecordingNote.id(first))
        XCTAssertNil(controller.stoppedCall)
        await controller.stop(answering: question.id)
        XCTAssertNotNil(controller.activeID)
        await controller.stop()
        try await waitFor { try db.note(RecordingNote.id(first))?.transcript.contains("Second") == true }
        let transcript = try await controller.transcript(for: first)
        XCTAssertEqual(transcript.lines.map(\.turn.text), ["First", "Second"])
        XCTAssertEqual(transcript.gapsBeforeLine[1]?.map(\.label), ["3 min not recorded"])
        XCTAssertEqual(try db.notes().map(\.id), [RecordingNote.id(first)])
        work.cancel()
        await work.value
        try await store.close()
    }
}

extension MeetingRecordingTests {
    func testCallEndPanelKeepResumeStopAndRemovalOfContinueOnDeletionResetOrNewStart() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let devices = allowed
        var instant = SuspendingClock.Instant.now
        var fixture: FixtureCall?
        let controller = MeetingRecording(database: db, settings: settings(), now: { instant }, request: { devices }) { _, store, id in
            let writer = try await store.createRecording(id: id)
            for channel in [Channel.mic, .remote] {
                _ = try await writer.accept(Array(repeating: 88, count: 2400), channel: channel, startUS: 0)
            }
            let call = FixtureCall(writer: writer)
            fixture = call
            return call
        }
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let work = Task { await controller.run(store: store, queue: queue) }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        let overlay = RecordingPanelController { NSRect(x: -8000, y: -8000, width: 800, height: 600) }
        overlay.connect(model: model) { XCTFail("Unexpected Open Meet") }
        let meeting = MeetMeeting(event: meetingEvent("Weekly sync", Date()))
        let started = await controller.start(meeting)
        let first = try XCTUnwrap(started)
        await controller.togglePause()
        let panel = try XCTUnwrap(overlay.panel)
        defer { panel.orderOut(nil) }
        func ask() async throws {
            instant += .seconds(600)
            try await waitFor { controller.question?.reason == .silence && panel.frame.width == 410 }
        }
        func checkRemoved(_ old: UUID) throws {
            XCTAssertNil(controller.stoppedCall)
            XCTAssertNil(model.callEndPlate)
            let menu = try renderedScreenText(VStack { MeetRecordingMenu(model: model) }.buttonStyle(.plain).frame(width: 220))
            XCTAssertFalse(menu.contains("Continue") || menu.contains("Recording stopped"), menu)
            model.continueRecording(old)
            XCTAssertNil(controller.activeID)
        }
        try await ask()
        XCTAssertEqual(model.callEndPlate?.stripe, CalendarTone.forIdentifier(meeting.calendarID).token)
        XCTAssertEqual(model.callEndPlate?.title, "Weekly sync")
        try click(panel, fromTop: 41, x: 240)
        try await waitFor { controller.question == nil && panel.frame.width == 42 }
        XCTAssertEqual(controller.activeID, first)
        XCTAssertTrue(controller.progress.paused)
        try await ask()
        await controller.togglePause()
        XCTAssertNil(controller.question)
        XCTAssertEqual(controller.activeID, first)
        await controller.togglePause()
        try await ask()
        try click(panel, fromTop: 41, x: 310)
        try await waitFor { controller.stoppedCall?.id == first && !controller.busy }
        XCTAssertNil(model.callEndPlate)
        try await controller.delete(first)
        try checkRemoved(first)
        try await waitFor { !panel.isVisible }

        let next = await controller.start(at: Date(), callApp: nil) { nil }
        let second = try XCTUnwrap(next)
        await controller.togglePause()
        try await ask()
        instant += .seconds(60)
        try await waitFor { controller.stoppedCall?.id == second && !controller.busy }
        try await controller.resetMeetingData()
        try checkRemoved(second)
        try await waitFor { !panel.isVisible }

        let third = await controller.start(at: Date(), callApp: nil) { nil }
        let thirdID = try XCTUnwrap(third)
        await controller.togglePause()
        try await ask()
        let question = try XCTUnwrap(controller.question)
        await controller.stop(answering: question.id)
        XCTAssertEqual(controller.stoppedCall?.id, thirdID)
        let fourth = await controller.start(meeting)
        XCTAssertNotNil(fourth)
        XCTAssertNil(controller.stoppedCall)
        await controller.togglePause()
        try await ask()
        await fixture?.failNextStop()
        let failed = try XCTUnwrap(controller.question)
        await controller.stop(answering: failed.id)
        XCTAssertNotNil(controller.problem)
        XCTAssertEqual(controller.activeID, fourth)
        XCTAssertNil(controller.stoppedCall)
        XCTAssertNil(controller.question)
        instant += .seconds(600)
        try await waitFor { controller.question?.reason == .silence }
        let retried = try XCTUnwrap(controller.question)
        XCTAssertNotEqual(retried.id, failed.id)
        XCTAssertEqual(retried.deadline, instant + .seconds(60))
        // The error message is a separate, potentially wider plate.
        let retryPlate = try XCTUnwrap(model.callEndPlate)
        XCTAssertEqual(NSHostingView(rootView: retryPlate).fittingSize, NSSize(width: 360, height: 82))
        await controller.stop()
        XCTAssertNil(controller.problem)
        XCTAssertEqual(controller.stoppedCall?.id, fourth)
        XCTAssertNil(model.callEndPlate)
        model.continueRecording(thirdID)
        XCTAssertNil(controller.activeID)
        work.cancel()
        await work.value
        try await store.close()
    }
}

extension MeetingRecordingTests {
    func testNewRecordingNamesTheFirstQualifiedAppAndWatchesItsRelease() async throws {
        let telegram = MicrophoneApplication(bundleID: "ru.keepcoder.Telegram", name: "Telegram")
        let zoom = MicrophoneApplication(bundleID: "us.zoom.xos", name: "Zoom")
        let start = SuspendingClock.Instant.now
        var instant = start
        var samples: [(Int, MicrophoneSample)] = [
            (0, .applications([zoom])), (2, .applications([zoom, telegram])), (9, .applications([zoom, telegram]))
        ]
        var finished = false
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let devices = allowed
        let controller = MeetingRecording(database: db, settings: settings(), now: { instant }, microphoneUpdates: {
            AsyncStream(unfolding: {
                await MainActor.run {
                    guard !samples.isEmpty else { finished = true; return nil }
                    let (second, sample) = samples.removeFirst()
                    instant = start + .seconds(second)
                    return sample
                }
            })
        }, request: { devices }) { _, store, id in
            FixtureCall(writer: try await store.createRecording(id: id))
        }
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let work = Task { await controller.run(store: store, queue: queue) }
        defer { work.cancel() }
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        controller.observeCallHints()
        try await waitFor { controller.canStart && finished }
        XCTAssertNil(controller.activeID)
        finished = false
        samples = [(10, .applications([zoom, telegram])), (11, .applications([telegram])), (19, .applications([telegram]))]
        model.record()
        try await waitFor { finished && model.selectedNote != nil && !controller.busy }
        XCTAssertEqual(model.selectedNote?.title, "Zoom call")
        XCTAssertEqual(model.selectedNote?.recording?.callApp, "Zoom")
        guard case .microphone(let app, _) = controller.question?.reason else {
            return XCTFail("The call must follow Zoom immediately, even while Telegram holds the mic")
        }
        XCTAssertEqual(app, zoom)
        await controller.stop()
        work.cancel()
        await work.value
        try await store.close()
    }
}

extension MeetingRecordingTests {
    func testCallHintPanelDisappearsWithoutATapOnlyAfterEightObservedSeconds() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil)
        let start = SuspendingClock.Instant.now
        var instant = start
        let controller = MeetingRecording(database: db, settings: settings(), now: { instant })
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        let overlay = RecordingPanelController { NSRect(x: -8000, y: -8000, width: 800, height: 600) }
        overlay.connect(model: model) { XCTFail("A hint must not activate Meet") }
        let app = MicrophoneApplication(bundleID: "ru.keepcoder.Telegram", name: "Telegram")
        func read(_ second: Int, _ sample: MicrophoneSample) {
            instant = start + .seconds(second)
            controller.readCallHints(sample)
        }
        read(0, .applications([app]))
        read(6, .applications([app]))
        XCTAssertTrue(controller.callHints.isEmpty)
        read(7, .applications([app]))
        try await waitFor { overlay.panel?.isVisible == true }
        let panel = try XCTUnwrap(overlay.panel)
        defer { panel.orderOut(nil) }
        XCTAssertEqual(panel.frame.size, NSSize(width: 360, height: 64))
        let original = try XCTUnwrap(controller.callHints.first)
        read(8, .applications([]))
        read(9, .applications([app]))
        read(10, .applications([]))
        read(17, .applications([]))
        read(18, .unavailable)
        read(48, .applications([]))
        XCTAssertEqual(controller.callHints, [original])
        XCTAssertTrue(panel.isVisible)
        read(49, .applications([]))
        try await waitFor { !panel.isVisible }
        XCTAssertNil(controller.activeID)
        XCTAssertTrue(controller.callHints.isEmpty)
    }
}

extension MeetingRecordingTests {
    private func withIdleMicrophone(
        _ body: (MeetModel, MeetingRecording, (_ second: Int, _ apps: Set<MicrophoneApplication>) -> Void) async throws -> Void
    ) async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let devices = allowed
        let start = SuspendingClock.Instant.now
        var instant = start
        let controller = MeetingRecording(database: db, settings: settings(), now: { instant }, request: { devices }) { _, store, id in
            let writer = try await store.createRecording(id: id)
            for channel in [Channel.mic, .remote] {
                _ = try await writer.accept(Array(repeating: 71, count: 2400), channel: channel, startUS: 0)
            }
            return FixtureCall(writer: writer)
        }
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let work = Task { await controller.run(store: store, queue: queue) }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), timeZone: .gmt,
                              now: { calendarDate("2026-12-18T14:07:00Z") }, recordings: controller)
        try await body(model, controller) { second, apps in
            instant = start + .seconds(second)
            controller.readCallHints(.applications(apps))
        }
        await controller.stop()
        work.cancel()
        await work.value
        try await store.close()
    }

    func testNewRecordingNamesTelegramOnlyAfterSevenSecondsAtTap() async throws {
        let app = MicrophoneApplication(bundleID: "ru.keepcoder.Telegram", name: "Telegram")
        try await withIdleMicrophone { model, controller, read in
            for (offset, second, expected) in [(0, 3, "Call"), (5, 7, "Telegram call")] {
                read(offset, [app])
                read(offset + second, [app])
                model.record()
                read(offset + second + 1, [])
                try await waitFor { controller.activeID != nil && !controller.busy && model.selectedNote?.title == expected }
                XCTAssertEqual(model.selectedNote?.recording?.callApp, second == 3 ? nil : "Telegram")
                await controller.stop()
            }
        }
    }

    func testNewRecordingImmediatelyAfterStopKeepsTheFirstContinuousHolder() async throws {
        let telegram = MicrophoneApplication(bundleID: "ru.keepcoder.Telegram", name: "Telegram")
        let zoom = MicrophoneApplication(bundleID: "us.zoom.xos", name: "Zoom")
        try await withIdleMicrophone { model, controller, read in
            read(0, [telegram])
            read(7, [telegram])
            model.record()
            try await waitFor { controller.activeID != nil && !controller.busy }
            let first = try XCTUnwrap(controller.activeID)
            read(10, [telegram, zoom])
            read(18, [telegram, zoom])
            XCTAssertTrue(controller.callHints.isEmpty)
            await controller.stop()
            XCTAssertEqual(controller.manualApplication, telegram)
            model.record()
            try await waitFor { controller.activeID != nil && !controller.busy }
            let next = try XCTUnwrap(controller.activeID)
            XCTAssertNotEqual(first, next)
            let note = try XCTUnwrap(controller.database.note(RecordingNote.id(next)))
            XCTAssertEqual(note.title, "Telegram call")
            XCTAssertEqual(note.callApp, "Telegram")
        }
    }

    func testStopKeepsOnlyCurrentHoldersButHintsRequireSevenSecondsOutsideRecording() async throws {
        let telegram = MicrophoneApplication(bundleID: "ru.keepcoder.Telegram", name: "Telegram")
        let zoom = MicrophoneApplication(bundleID: "net.whatsapp.WhatsApp", name: "WhatsApp")
        try await withIdleMicrophone { model, controller, read in
            read(0, [telegram])
            read(7, [telegram])
            model.record()
            try await waitFor { controller.activeID != nil && !controller.busy }
            read(10, [zoom])
            read(13, [zoom])
            await controller.stop()
            XCTAssertNil(controller.manualApplication)
            read(14, [zoom])
            read(17, [zoom])
            XCTAssertEqual(controller.manualApplication, zoom)
            read(20, [zoom])
            XCTAssertTrue(controller.callHints.isEmpty)
            read(21, [zoom])
            XCTAssertEqual(controller.callHints.map(\.application), [zoom])
        }
    }

    func testDiscordInTwoSecondsSilentAfterManualStopUntilReleaseThenEachCallGetsItsOwnNote() async throws {
        let discord = MicrophoneApplication(bundleID: "com.hnc.Discord", name: "Discord")
        try await withIdleMicrophone { model, controller, read in
            let overlay = RecordingPanelController { NSRect(x: -8000, y: -8000, width: 800, height: 600) }
            overlay.connect(model: model) { XCTFail("Record must not open Meet") }
            read(0, [discord])
            read(1, [discord])
            XCTAssertTrue(controller.callHints.isEmpty)
            read(2, [discord])
            try await waitFor { overlay.panel?.isVisible == true }
            let panel = try XCTUnwrap(overlay.panel)
            defer { panel.orderOut(nil) }
            try click(panel, fromTop: 32, x: 265)
            try await waitFor { controller.activeID != nil && !controller.busy }
            let first = try XCTUnwrap(controller.activeID)
            read(30, [discord])
            // Stopped by hand while the call goes on: Meet stays quiet until it ends.
            await controller.stop()
            try await waitFor { !panel.isVisible }
            for second in [31, 40, 120] { read(second, [discord]) }
            XCTAssertTrue(controller.callHints.isEmpty)
            XCTAssertFalse(panel.isVisible)
            // Left the channel and joined another call.
            read(121, [])
            read(122, [discord])
            read(123, [discord])
            XCTAssertTrue(controller.callHints.isEmpty)
            read(124, [discord])
            try await waitFor { panel.isVisible && overlay.shownPlate == controller.callHints.first.map { .hint($0) } }
            try click(panel, fromTop: 32, x: 265)
            try await waitFor { controller.activeID != nil && !controller.busy }
            let second = try XCTUnwrap(controller.activeID)
            XCTAssertNotEqual(second, first)
            XCTAssertEqual(controller.activeNoteID, RecordingNote.id(second))
            // Left the call before the stop: nothing stays, the next call is offered at once.
            read(130, [])
            await controller.stop()
            try await waitFor { !panel.isVisible }
            read(131, [discord])
            read(133, [discord])
            try await waitFor { panel.isVisible && overlay.shownPlate == controller.callHints.first.map { .hint($0) } }
            try click(panel, fromTop: 32, x: 265)
            try await waitFor { controller.activeID != nil && !controller.busy }
            let third = try XCTUnwrap(controller.activeID)
            XCTAssertEqual(controller.activeNoteID, RecordingNote.id(third))
            XCTAssertEqual(Set([first, second, third]).count, 3)
        }
    }

    func testContinueOnlyInTheMenuOfTheLastStoppedRecordingUntilTheNextStart() async throws {
        try await withIdleMicrophone { model, controller, _ in
            @MainActor func recordAndStop(_ app: String) async throws -> NoteFeedItem {
                model.record(callApp: app)
                try await waitFor { controller.activeID != nil && !controller.busy }
                let id = try XCTUnwrap(controller.activeID)
                try await waitFor { model.selectedNote?.id == RecordingNote.id(id) }
                let note = try XCTUnwrap(model.selectedNote)
                XCTAssertNil(model.continueMenuItem(for: note))
                await controller.stop()
                return try XCTUnwrap(model.selectedNote)
            }
            let first = try await recordAndStop("Telegram")
            XCTAssertNotNil(model.continueMenuItem(for: first))
            let second = try await recordAndStop("Discord")
            XCTAssertNil(model.continueMenuItem(for: first))
            let item = try XCTUnwrap(model.continueMenuItem(for: second))
            XCTAssertEqual(item.title, "Continue")
            XCTAssertTrue(item.enabled)
            let menu = try renderedScreenText(VStack { MeetRecordingMenu(model: model) }.buttonStyle(.plain).frame(width: 220))
            XCTAssertFalse(menu.contains("Continue"), menu)
            item.perform()
            try await waitFor { controller.activeID != nil && !controller.busy }
            XCTAssertEqual(controller.activeNoteID, second.id)
            XCTAssertNil(model.continueMenuItem(for: second))
            XCTAssertNil(model.continueMenuItem(for: first))
        }
    }

    func testHintButtonStartsItsOwnCallWithPropertiesAndContinueSuppressesOnlyThatApp() async throws {
        let telegram = MicrophoneApplication(bundleID: "ru.keepcoder.Telegram", name: "Telegram")
        let zoom = MicrophoneApplication(bundleID: "us.zoom.xos", name: "Zoom")
        try await withIdleMicrophone { model, controller, read in
            let overlay = RecordingPanelController { NSRect(x: -8000, y: -8000, width: 800, height: 600) }
            overlay.connect(model: model) { XCTFail("Record must not open Meet") }
            read(0, [zoom])
            read(1, [zoom, telegram])
            read(8, [zoom, telegram])
            XCTAssertEqual(controller.callHints.map(\.application), [zoom, telegram])
            try await waitFor { overlay.panel?.isVisible == true }
            let panel = try XCTUnwrap(overlay.panel)
            defer { panel.orderOut(nil) }
            XCTAssertEqual(panel.frame.size, NSSize(width: 360, height: 64))
            let first = try XCTUnwrap(controller.callHints.first)
            try await waitFor { overlay.shownPlate == .hint(first) }
            try click(panel, fromTop: 32, x: 333)
            let hint = try XCTUnwrap(controller.callHints.last)
            try await waitFor { overlay.shownPlate == .hint(hint) }
            XCTAssertEqual(hint.application, telegram)
            let plate = try XCTUnwrap(model.callHintPlate(hint))
            guard case .hint(let stale, _) = plate.action else { return XCTFail("Expected Record") }
            XCTAssertEqual(controller.manualApplication, zoom)
            try click(panel, fromTop: 32, x: 265)
            try await waitFor { model.selectedNote?.recording?.transcriptStatus == .recording && !controller.busy }
            let note = try XCTUnwrap(model.selectedNote)
            XCTAssertEqual(note.title, "Telegram call")
            XCTAssertEqual(note.recording?.callApp, "Telegram")
            XCTAssertNil(note.meeting)
            XCTAssertEqual(model.selectedTab, .transcript)
            XCTAssertEqual(NoteDateLine.text(note, model: model), "Dec 18 · 14:07")
            // PDF rendering skips the native scroll views around these two columns.
            let text = try renderedScreenText(NoteScreen(model: model, note: note)
                .environment(\.meetNativeControls, false).frame(width: 700, height: 800))
            for label in ["Telegram call", "Transcript", "Recording"] { XCTAssertTrue(text.contains(label), text) }
            let properties = try renderedScreenText(NotePageScreen(model: model, note: note).sidebar)
            for label in ["Date", "App", "Telegram", "This Mac"] {
                XCTAssertTrue(properties.contains(label), properties)
            }
            read(9, [zoom])
            read(16, [zoom])
            XCTAssertTrue(controller.callHints.isEmpty)
            XCTAssertNil(controller.manualApplication)
            try await waitFor { panel.frame.width == 42 }
            await controller.togglePause()
            read(616, [])
            try await waitFor { controller.question?.reason == .silence }
            let question = try XCTUnwrap(controller.question)
            await controller.stop(answering: question.id)
            XCTAssertEqual(controller.stoppedCall?.application, telegram)
            XCTAssertNil(model.callEndPlate)
            // Both let go of the microphone before the stop: each is a new call now.
            read(617, [telegram, zoom])
            read(619, [telegram, zoom])
            XCTAssertEqual(controller.callHints.map(\.application), [zoom])
            read(624, [telegram, zoom])
            XCTAssertEqual(controller.callHints.map(\.application), [zoom, telegram])
            stale()
            await Task.yield()
            XCTAssertNil(controller.activeID)
            XCTAssertFalse(controller.busy)
        }
    }

    func testZoomHintKeepsNeutralRecordButtonAndPicksTheNearestMeetingAtTap() async throws {
        let zoom = MicrophoneApplication(bundleID: "us.zoom.xos", name: "Zoom")
        try await withIdleMicrophone { model, controller, read in
            let guests = [person("robin@silverline.test", "Robin"), person("sky@example.test", "Sky"), person("reed@example.test", "Reed")]
            let first = peopleEvent("River", calendarDate("2026-12-18T14:00:00Z"), participants: guests)
            let second = peopleEvent("Hill", calendarDate("2026-12-18T14:20:00Z"), participants: guests)
            let calendars = CalendarModel(source: MeetingTestSource([second, first]),
                preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                clock: FakeCalendarClock(calendarDate("2026-12-18T14:07:00Z")))
            model.configureMeetings(calendars)
            let overlay = RecordingPanelController { NSRect(x: -8000, y: -8000, width: 800, height: 600) }
            overlay.connect(model: model) { XCTFail("Record must not open Meet") }
            read(0, [zoom])
            read(7, [zoom])
            try await waitFor { overlay.panel?.isVisible == true }
            let panel = try XCTUnwrap(overlay.panel)
            defer { panel.orderOut(nil) }
            let hint = try XCTUnwrap(controller.callHints.first)
            let plate = try XCTUnwrap(model.callHintPlate(hint))
            XCTAssertEqual(plate.stripe, .borderStrong)
            let text = try renderedScreenText(plate)
            for label in ["Zoom call", "Call in progress", "Record"] { XCTAssertTrue(text.contains(label), text) }
            XCTAssertFalse(text.contains("River"))
            try click(panel, fromTop: 32, x: 265)
            try await waitFor { model.selectedNote?.recording != nil && !controller.busy }
            XCTAssertEqual(controller.activeMeetingID, first.meetingID)
            XCTAssertEqual(model.selectedNote?.meeting?.id, first.meetingID)
            XCTAssertNil(model.selectedNote?.recording?.callApp)
            XCTAssertTrue(controller.callHints.isEmpty)
        }
    }
}

actor GatedQuitCall: MeetingCapture {
    let writer: MeetingRecorder
    var paused = false
    private var holdStop = false
    private var failNextStopFlag = false
    private(set) var stopCalls = 0
    private(set) var stopEntered = false
    private var stopGate: CheckedContinuation<Void, Never>?

    init(writer: MeetingRecorder) { self.writer = writer }
    func pause() { paused = true }
    func resume() { paused = false }
    func meter() -> RecordingMeter {
        .init(elapsedUS: 100_000, paused: paused, level: paused ? 0 : 0.42, warning: nil)
    }
    func holdNextStop(fail: Bool = false) {
        holdStop = true
        failNextStopFlag = fail
        stopEntered = false
    }
    func failNextStop() { failNextStopFlag = true }
    func releaseStop() {
        holdStop = false
        let gate = stopGate
        stopGate = nil
        gate?.resume()
    }
    func stop() async throws -> StoredRecording {
        stopCalls += 1
        stopEntered = true
        if holdStop {
            await withCheckedContinuation { stopGate = $0 }
        }
        if failNextStopFlag {
            failNextStopFlag = false
            throw CocoaError(.fileWriteUnknown)
        }
        return try await writer.close(endUS: 100_000)
    }
}

@MainActor final class RecordingQuitSpyPresenter: RecordingQuitPresenter {
    private(set) var presentCount = 0
    private(set) var focusCount = 0
    private(set) var dismissCount = 0
    private(set) var isVisible = false
    private var onCancel: (() -> Void)?
    private var onConfirm: (() -> Void)?

    func present(onCancel: @escaping () -> Void, onConfirm: @escaping () -> Void) {
        presentCount += 1
        isVisible = true
        self.onCancel = onCancel
        self.onConfirm = onConfirm
    }

    func focus() { focusCount += 1 }

    func dismiss() {
        dismissCount += 1
        isVisible = false
        onCancel = nil
        onConfirm = nil
    }

    func tapCancel() { onCancel?() }
    func tapConfirm() { onConfirm?() }
}

@MainActor struct RecordingQuitTestHarness {
    let db: MeetDatabase
    let store: MeetingStore
    let controller: MeetingRecording
    let model: MeetModel
    let presenter: RecordingQuitSpyPresenter
    let calls: () -> [GatedQuitCall]
    let work: Task<Void, Never>

    static let allowedDevices = RecordingDevices(
        microphones: [.init(id: 8, uid: "fixture", name: "Fixture")],
        outputs: [],
        microphoneAccess: .allowed,
        macAccess: 0
    )

    static func make(
        root: URL,
        defaults: UserDefaults,
        requestOverride: (() async -> RecordingDevices)? = nil
    ) async throws -> Self {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let settings = RecordingSettings(
            root: root,
            preferences: RecordingPreferences(defaults: defaults),
            models: SpeechModels(inspect: { [] }, prepare: { _ in }),
            voiceNamingEnabled: false
        )
        let devices = allowedDevices
        var created: [GatedQuitCall] = []
        let controller = MeetingRecording(
            database: db,
            settings: settings,
            request: requestOverride ?? { devices }
        ) { _, store, id in
            let writer = try await store.createRecording(id: id)
            for channel in [Channel.mic, .remote] {
                _ = try await writer.accept(Array(repeating: 64, count: 2400), channel: channel, startUS: 0)
            }
            let call = GatedQuitCall(writer: writer)
            created.append(call)
            return call
        }
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let work = Task { await controller.run(store: store, queue: queue) }
        for _ in 0..<400 where !controller.canStart {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(controller.canStart, "Timed out waiting for recording controller to start")
        let presenter = RecordingQuitSpyPresenter()
        let model = MeetModel(
            source: ImportSource([[]]),
            databaseResult: .success(db),
            preferences: MemoryFeedPreferences(.distantPast),
            recordings: controller,
            quitPresenter: presenter
        )
        return Self(
            db: db,
            store: store,
            controller: controller,
            model: model,
            presenter: presenter,
            calls: { created },
            work: work
        )
    }

    func tearDown() async throws {
        work.cancel()
        await work.value
        try await store.close()
    }
}

extension MeetingRecordingTests {
    private func makeQuitHarness(
        requestOverride: (() async -> RecordingDevices)? = nil
    ) async throws -> RecordingQuitTestHarness {
        let suite = "RecordingQuitTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return try await RecordingQuitTestHarness.make(
            root: root,
            defaults: defaults,
            requestOverride: requestOverride
        )
    }

    func testQuitWithoutRecordingTerminatesImmediatelyWithoutPrompt() async throws {
        let h = try await makeQuitHarness()
        let (store, model, presenter, work) = (h.store, h.model, h.presenter, h.work)
        defer { work.cancel() }
        var replies: [Bool] = []
        let decision = model.requestTermination { replies.append($0) }
        XCTAssertEqual(decision, .terminateNow)
        XCTAssertTrue(replies.isEmpty)
        XCTAssertEqual(presenter.presentCount, 0)
        XCTAssertFalse(model.quitCoordinator.isPromptPresented)
        work.cancel()
        await work.value
        try await store.close()
    }

    func testQuitDuringRecordingAndPausePromptsCancelKeepsRecordingAndStopAndQuitWaitsForStandardStop() async throws {
        let h = try await makeQuitHarness()
        let (store, controller, model, presenter, calls, work) = (h.store, h.controller, h.model, h.presenter, h.calls, h.work)
        defer { work.cancel() }
        let started = await controller.start(MeetMeeting(event: meetingEvent("River", Date())))
        let id = try XCTUnwrap(started)
        let call = try XCTUnwrap(calls().last)

        // Active recording -> prompt shown, Cancel keeps recording uninterrupted.
        var cancelReplies: [Bool] = []
        XCTAssertEqual(model.requestTermination { cancelReplies.append($0) }, .terminateLater)
        XCTAssertEqual(presenter.presentCount, 1)
        XCTAssertTrue(model.quitCoordinator.isPromptPresented)
        XCTAssertTrue(cancelReplies.isEmpty)

        // Repeated quit while prompt is open does not create a second prompt.
        XCTAssertEqual(model.requestTermination { cancelReplies.append($0) }, .terminateLater)
        XCTAssertEqual(presenter.presentCount, 1)
        XCTAssertEqual(presenter.focusCount, 1)

        presenter.tapCancel()
        XCTAssertEqual(cancelReplies, [false])
        XCTAssertFalse(model.quitCoordinator.isPromptPresented)
        XCTAssertEqual(controller.activeID, id)
        let stopCountAfterCancel = await call.stopCalls
        XCTAssertEqual(stopCountAfterCancel, 0)

        // Paused recording -> prompt still shown; "Stop and quit" uses standard stop and quits only after completion.
        await controller.togglePause()
        XCTAssertTrue(controller.progress.paused)
        await call.holdNextStop()

        var confirmReplies: [Bool] = []
        XCTAssertEqual(model.requestTermination { confirmReplies.append($0) }, .terminateLater)
        XCTAssertEqual(presenter.presentCount, 2)
        XCTAssertTrue(model.quitCoordinator.isPromptPresented)

        presenter.tapConfirm()
        XCTAssertFalse(model.quitCoordinator.isPromptPresented)
        XCTAssertEqual(model.quitCoordinator.state, .stopping)
        for _ in 0..<200 {
            if await call.stopEntered { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let entered = await call.stopEntered
        XCTAssertTrue(entered)
        // Must not quit before stop finishes.
        XCTAssertTrue(confirmReplies.isEmpty)

        // Repeated quit while stopping does not open a prompt or trigger a second stop.
        XCTAssertEqual(model.requestTermination { confirmReplies.append($0) }, .terminateLater)
        XCTAssertEqual(presenter.presentCount, 2)

        await call.releaseStop()
        try await waitFor { confirmReplies == [true] }
        XCTAssertNil(controller.activeID)
        XCTAssertEqual(model.quitCoordinator.state, .idle)
        let finalStopCalls = await call.stopCalls
        XCTAssertEqual(finalStopCalls, 1)
        let saved = try await store.recording(id)
        XCTAssertEqual(saved.outcome, .saved)

        work.cancel()
        await work.value
        try await store.close()
    }

    func testQuitFailedStopCancelsTerminationAndShowsStandardStopFailureMessage() async throws {
        let h = try await makeQuitHarness()
        let (store, controller, model, presenter, calls, work) = (h.store, h.controller, h.model, h.presenter, h.calls, h.work)
        defer { work.cancel() }
        let started = await controller.start(MeetMeeting(event: meetingEvent("Lake", Date())))
        let id = try XCTUnwrap(started)
        let call = try XCTUnwrap(calls().last)
        await call.failNextStop()

        var replies: [Bool] = []
        XCTAssertEqual(model.requestTermination { replies.append($0) }, .terminateLater)
        XCTAssertEqual(presenter.presentCount, 1)

        presenter.tapConfirm()
        try await waitFor { replies == [false] }
        XCTAssertEqual(controller.activeID, id)
        XCTAssertEqual(controller.problem, "Couldn’t finish saving the recording. Try Stop again.")
        XCTAssertEqual(model.quitCoordinator.state, .idle)

        // Retrying quit after failure prompts again and succeeds once stop works.
        var retryReplies: [Bool] = []
        XCTAssertEqual(model.requestTermination { retryReplies.append($0) }, .terminateLater)
        XCTAssertEqual(presenter.presentCount, 2)
        presenter.tapConfirm()
        try await waitFor { retryReplies == [true] }
        XCTAssertNil(controller.activeID)
        XCTAssertNil(controller.problem)

        work.cancel()
        await work.value
        try await store.close()
    }

    func testQuitWhileStopAlreadyInProgressWaitsWithoutPromptForSuccessAndFailure() async throws {
        let h = try await makeQuitHarness()
        let (store, controller, model, presenter, calls, work) = (h.store, h.controller, h.model, h.presenter, h.calls, h.work)
        defer { work.cancel() }

        // 1. In-flight stop fails -> quit waits without prompt, then cancels termination with standard message.
        let started = await controller.start(MeetMeeting(event: meetingEvent("Cove", Date())))
        let id = try XCTUnwrap(started)
        let call = try XCTUnwrap(calls().last)
        await call.holdNextStop(fail: true)

        let failingStop = Task { await controller.stop() }
        for _ in 0..<200 {
            if await call.stopEntered { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(controller.isStopping)

        var failReplies: [Bool] = []
        XCTAssertEqual(model.requestTermination { failReplies.append($0) }, .terminateLater)
        XCTAssertEqual(presenter.presentCount, 0)
        XCTAssertEqual(model.quitCoordinator.state, .stopping)
        XCTAssertTrue(failReplies.isEmpty)

        await call.releaseStop()
        _ = await failingStop.value
        try await waitFor { failReplies == [false] }
        XCTAssertEqual(controller.activeID, id)
        XCTAssertEqual(controller.problem, "Couldn’t finish saving the recording. Try Stop again.")
        XCTAssertEqual(presenter.presentCount, 0)

        // 2. In-flight stop succeeds -> quit waits without prompt, then exits once stop finishes.
        await call.holdNextStop(fail: false)
        let succeedingStop = Task { await controller.stop() }
        for _ in 0..<200 {
            if await call.stopEntered { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(controller.isStopping)

        var okReplies: [Bool] = []
        XCTAssertEqual(model.requestTermination { okReplies.append($0) }, .terminateLater)
        XCTAssertEqual(presenter.presentCount, 0)
        XCTAssertTrue(okReplies.isEmpty)

        await call.releaseStop()
        _ = await succeedingStop.value
        try await waitFor { okReplies == [true] }
        XCTAssertNil(controller.activeID)
        XCTAssertEqual(presenter.presentCount, 0)
        let stopCount = await call.stopCalls
        XCTAssertEqual(stopCount, 2)

        work.cancel()
        await work.value
        try await store.close()
    }

    func testExternalStopWhileQuitPromptIsOpenDismissesStalePromptWithoutQuitting() async throws {
        let h = try await makeQuitHarness()
        let (store, controller, model, presenter, work) = (h.store, h.controller, h.model, h.presenter, h.work)
        defer { work.cancel() }
        let started = await controller.start(MeetMeeting(event: meetingEvent("Pine", Date())))
        _ = try XCTUnwrap(started)

        var replies: [Bool] = []
        XCTAssertEqual(model.requestTermination { replies.append($0) }, .terminateLater)
        XCTAssertTrue(presenter.isVisible)

        await controller.stop()
        XCTAssertEqual(replies, [false])
        XCTAssertFalse(presenter.isVisible)
        XCTAssertEqual(model.quitCoordinator.state, .idle)

        work.cancel()
        await work.value
        try await store.close()
    }

    func testQuitWhileRecordingIsStartingWaitsForStartThenPromptsAndSupportsCancelAndStopAndQuit() async throws {
        var releaseStart: CheckedContinuation<RecordingDevices, Never>?
        let devices = allowed
        let h = try await makeQuitHarness {
            await withCheckedContinuation { releaseStart = $0 }
        }
        defer { h.work.cancel() }

        // 1. Start succeeds -> quit waits in .starting, then opens the normal confirmation prompt;
        // Cancel leaves the newly started recording uninterrupted.
        let firstStart = Task { await h.controller.start(MeetMeeting(event: meetingEvent("Spruce", Date()))) }
        try await waitFor { h.controller.busy && h.controller.activeID == nil && releaseStart != nil }

        var cancelReplies: [Bool] = []
        XCTAssertEqual(h.model.requestTermination { cancelReplies.append($0) }, .terminateLater)
        XCTAssertEqual(h.model.quitCoordinator.state, .starting)
        XCTAssertEqual(h.presenter.presentCount, 0)
        XCTAssertTrue(cancelReplies.isEmpty)

        // Repeated quit while starting must stay in .starting without opening a prompt.
        XCTAssertEqual(h.model.requestTermination { cancelReplies.append($0) }, .terminateLater)
        XCTAssertEqual(h.model.quitCoordinator.state, .starting)
        XCTAssertEqual(h.presenter.presentCount, 0)

        let gate1 = try XCTUnwrap(releaseStart)
        releaseStart = nil
        gate1.resume(returning: devices)
        let firstStarted = await firstStart.value
        let startedID = try XCTUnwrap(firstStarted)

        XCTAssertEqual(h.controller.activeID, startedID)
        XCTAssertEqual(h.model.quitCoordinator.state, .confirming)
        XCTAssertEqual(h.presenter.presentCount, 1)
        XCTAssertTrue(h.presenter.isVisible)
        XCTAssertTrue(cancelReplies.isEmpty)

        h.presenter.tapCancel()
        XCTAssertEqual(cancelReplies, [false])
        XCTAssertEqual(h.model.quitCoordinator.state, .idle)
        XCTAssertEqual(h.controller.activeID, startedID)
        let stopCountAfterCancel = await h.calls().last?.stopCalls
        XCTAssertEqual(stopCountAfterCancel, 0)
        _ = await h.controller.stop()
        XCTAssertNil(h.controller.activeID)

        // 2. Start succeeds -> confirming "Stop and quit" stops and saves the recording, then quits.
        let secondStart = Task { await h.controller.start(MeetMeeting(event: meetingEvent("Birch", Date()))) }
        try await waitFor { h.controller.busy && h.controller.activeID == nil && releaseStart != nil }

        var confirmReplies: [Bool] = []
        XCTAssertEqual(h.model.requestTermination { confirmReplies.append($0) }, .terminateLater)
        XCTAssertEqual(h.model.quitCoordinator.state, .starting)

        let gate2 = try XCTUnwrap(releaseStart)
        releaseStart = nil
        gate2.resume(returning: devices)
        let secondStarted = await secondStart.value
        let secondID = try XCTUnwrap(secondStarted)
        XCTAssertEqual(h.model.quitCoordinator.state, .confirming)
        XCTAssertEqual(h.presenter.presentCount, 2)

        h.presenter.tapConfirm()
        try await waitFor { confirmReplies == [true] }
        XCTAssertNil(h.controller.activeID)
        XCTAssertEqual(h.model.quitCoordinator.state, .idle)
        let saved = try await h.store.recording(secondID)
        XCTAssertEqual(saved.outcome, .saved)

        try await h.tearDown()
    }

    func testQuitWhileRecordingStartFailsProceedsWithoutPrompt() async throws {
        var releaseStart: CheckedContinuation<RecordingDevices, Never>?
        let denied = RecordingDevices(microphones: [], outputs: [], microphoneAccess: .denied, macAccess: 0)
        let h = try await makeQuitHarness {
            await withCheckedContinuation { releaseStart = $0 }
        }
        defer { h.work.cancel() }

        let startTask = Task { await h.controller.start(MeetMeeting(event: meetingEvent("Alder", Date()))) }
        try await waitFor { h.controller.busy && h.controller.activeID == nil && releaseStart != nil }

        var replies: [Bool] = []
        XCTAssertEqual(h.model.requestTermination { replies.append($0) }, .terminateLater)
        XCTAssertEqual(h.model.quitCoordinator.state, .starting)
        XCTAssertEqual(h.presenter.presentCount, 0)
        XCTAssertTrue(replies.isEmpty)

        releaseStart?.resume(returning: denied)
        let started = await startTask.value
        XCTAssertNil(started)
        XCTAssertEqual(replies, [true])
        XCTAssertEqual(h.presenter.presentCount, 0)
        XCTAssertEqual(h.model.quitCoordinator.state, .idle)

        try await h.tearDown()
    }

    func testQuitDialogCopyAndPanelVisibilityWithClosedAndOpenWindowAndEscOrClose() async throws {
        // Exact approved English copy in dialog.
        let text = try renderedScreenText(RecordingQuitDialog(showsScrim: false, cancel: {}, confirm: {}))
        for expected in ["Recording in progress. Stop and quit?", "Stop and quit", "Cancel"] {
            XCTAssertTrue(text.contains(expected), text)
        }

        // Closed main window (menu-bar mode): panel is still visible, worksWhenModal, centered on screen.
        let screen = NSRect(x: -8000, y: -8000, width: 1200, height: 800)
        var mainWindow: NSWindow? = nil
        let panelController = RecordingQuitPanelController(
            mainWindow: { mainWindow },
            visibleFrame: { screen },
            activateApp: {}
        )
        var cancelled = 0
        var confirmed = 0
        panelController.present(onCancel: { cancelled += 1 }, onConfirm: { confirmed += 1 })
        let panel = try XCTUnwrap(panelController.panel)
        defer { panelController.dismiss() }
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(panel.worksWhenModal)
        XCTAssertFalse(panelController.showsScrim)
        XCTAssertEqual(panel.frame.midX, screen.midX, accuracy: 2)
        XCTAssertEqual(panel.frame.midY, screen.midY, accuracy: 2)

        // Esc cancels without confirming.
        panel.cancelOperation(nil)
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(confirmed, 0)

        // Closing the prompt window cancels without confirming.
        panelController.present(onCancel: { cancelled += 1 }, onConfirm: { confirmed += 1 })
        panel.close()
        XCTAssertEqual(cancelled, 2)
        XCTAssertEqual(confirmed, 0)

        // Open main window: scrim mode covers the window frame.
        let host = NSWindow(contentRect: NSRect(x: -7800, y: -7700, width: 960, height: 640),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        host.orderFront(nil)
        defer { host.orderOut(nil) }
        mainWindow = host
        panelController.present(onCancel: { cancelled += 1 }, onConfirm: { confirmed += 1 })
        XCTAssertTrue(panelController.showsScrim)
        XCTAssertEqual(panel.frame, host.frame)
        panelController.dismiss()
        XCTAssertFalse(panel.isVisible)
    }

    func testRecordingMeterFormatsHoursAndPillVoiceOverMatches() throws {
        for (us, expected) in [(0, "00:00"), (724_000_000, "12:04"), (3_599_000_000, "59:59"), (3_600_000_000, "1:00:00"), (4_512_000_000, "1:15:12")] as [(Int64, String)] {
            XCTAssertEqual(RecordingMeter(elapsedUS: us).time, expected)
        }
        let pill = RecordingPill(progress: .init(elapsedUS: 4_512_000_000, paused: true), pause: {}, stop: {})
        XCTAssertEqual(pill.time, "1:15:12")
        XCTAssertTrue(MeetUITestHelpers.viewTreeDump(pill.body).contains("Paused 1:15:12"))
    }

    func testRecordingControlsShowStartingOnlyWhenStartingNotWhenStoppingContinuation() async throws {
        let db = try MeetDatabase(url: nil), store = try await MeetingStore.open(in: LocalCallsDirectory(root: root)), devices = allowed
        var hold = true, entered = false, gate: CheckedContinuation<Void, Never>?
        let controller = MeetingRecording(database: db, settings: settings(), request: {
            if hold { entered = true; await withCheckedContinuation { gate = $0 } }
            return devices
        }) { _, store, id in
            let writer = try await store.createRecording(id: id)
            for ch in [Channel.mic, .remote] { _ = try await writer.accept(Array(repeating: 61, count: 2400), channel: ch, startUS: 0) }
            return FixtureCall(writer: writer)
        }
        let work = Task { await controller.run(store: store, queue: ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })) }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let event = MeetMeeting(event: meetingEvent("River", Date()))

        let firstStart = Task { await controller.start(event) }
        try await waitFor { entered }
        let starting = RecordingControls(controller: controller, showInWindow: true)
        XCTAssertGreaterThan(NSHostingView(rootView: starting).fittingSize.height, 0)
        XCTAssertTrue(MeetUITestHelpers.viewTreeDump(starting.body).contains("Starting recording…"))
        hold = false; gate?.resume(); gate = nil
        let first = await firstStart.value; _ = try XCTUnwrap(first)
        await controller.stop(); try await waitFor { controller.canStart }

        let second = await controller.start(at: Date().addingTimeInterval(60), callApp: nil) { event }
        _ = try XCTUnwrap(second)
        var checkedGap = false, showedStarting = false
        let observed = withObservationTracking { controller.activeID } onChange: {
            Task { @MainActor in
                guard controller.activeID == nil, controller.busy else { return }
                checkedGap = true
                if NSHostingView(rootView: RecordingControls(controller: controller, showInWindow: true)).fittingSize.height > 0 { showedStarting = true }
            }
        }
        XCTAssertNotNil(observed)
        await controller.stop()
        XCTAssertTrue(checkedGap, "must observe activeID == nil && busy while joining continuation")
        XCTAssertFalse(showedStarting, "stopping a continuation must not show Starting recording…")
        work.cancel(); await work.value; try await store.close()
    }
}

// Each notification switch on the Recording page acts at once and only on its own plate.
extension MeetingRecordingTests {
    func testStopAutomaticallyOffKeepsSilenceQuestionAndTurningItOnGivesAFullMinute() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let devices = allowed
        var instant = SuspendingClock.Instant.now
        let settings = settings()
        let prefs = settings.preferences
        prefs.stopAutomatically = false
        let controller = MeetingRecording(database: db, settings: settings, now: { instant }, request: { devices }) { _, store, id in
            FixtureCall(writer: try await store.createRecording(id: id))
        }
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let work = Task { await controller.run(store: store, queue: queue) }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        let started = await controller.start(at: Date(), callApp: nil) { nil }
        let id = try XCTUnwrap(started)
        await controller.togglePause()
        instant += .seconds(600)
        try await waitFor { controller.question?.reason == .silence }
        let question = try XCTUnwrap(controller.question)
        func holds(for seconds: Int) async throws {
            instant += .seconds(seconds)
            // Several 125 ms meter ticks see the expired answer time.
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(controller.activeID, id)
            XCTAssertEqual(controller.question?.id, question.id)
            XCTAssertEqual(controller.secondsRemaining, 0)
            XCTAssertNil(controller.stoppedCall)
        }
        try await holds(for: 120)
        let quiet = try XCTUnwrap(model.callEndPlate)
        let text = try renderedScreenText(quiet)
        for label in ["Call ended", "Keep", "Stop"] { XCTAssertTrue(text.contains(label), text) }
        XCTAssertFalse(text.contains("Stopping in"), text)
        XCTAssertEqual(NSHostingView(rootView: quiet).fittingSize, NSSize(width: 360, height: 64))

        prefs.stopAutomatically = true
        try await waitFor { controller.secondsRemaining == 60 }
        XCTAssertEqual(controller.question?.id, question.id)
        XCTAssertEqual(controller.question?.deadline, instant + .seconds(60))
        let counting = try XCTUnwrap(model.callEndPlate)
        XCTAssertTrue(try renderedScreenText(counting).contains("Stopping in 60 s"))
        XCTAssertEqual(NSHostingView(rootView: counting).fittingSize, NSSize(width: 360, height: 82))
        instant += .seconds(30)
        try await waitFor { controller.secondsRemaining == 30 }
        // A quick off and on between two meter ticks still restarts the minute.
        prefs.stopAutomatically = false
        prefs.stopAutomatically = true
        try await waitFor { controller.secondsRemaining == 60 }
        XCTAssertEqual(controller.question?.deadline, instant + .seconds(60))
        instant += .seconds(30)
        try await waitFor { controller.secondsRemaining == 30 }

        prefs.stopAutomatically = false
        try await waitFor { controller.secondsRemaining == 0 }
        try await holds(for: 60)

        prefs.stopAutomatically = true
        try await waitFor { controller.secondsRemaining == 60 }
        instant += .seconds(59)
        try await waitFor { controller.secondsRemaining == 1 }
        XCTAssertEqual(controller.activeID, id)
        instant += .seconds(1)
        try await waitFor { controller.stoppedCall?.id == id && !controller.busy }
        XCTAssertNil(controller.activeID)
        work.cancel()
        await work.value
        try await store.close()
    }

    func testStopAutomaticallyOffKeepsCallEndedQuestionUntilAnsweredEvenWithoutCallDetection() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let devices = allowed
        let start = SuspendingClock.Instant.now
        var instant = start
        let app = MicrophoneApplication(bundleID: "ru.keepcoder.Telegram", name: "Telegram")
        var samples = [(0, MicrophoneSample.applications([app])), (1, .applications([])), (9, .applications([]))]
        let settings = settings()
        settings.preferences.stopAutomatically = false
        settings.preferences.callDetection = false
        let controller = MeetingRecording(database: db, settings: settings, now: { instant }, microphoneUpdates: {
            AsyncStream(unfolding: {
                await MainActor.run {
                    guard !samples.isEmpty else { return nil }
                    let (second, sample) = samples.removeFirst()
                    instant = start + .seconds(second)
                    return sample
                }
            })
        }, request: { devices }) { _, store, id in
            FixtureCall(writer: try await store.createRecording(id: id))
        }
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let work = Task { await controller.run(store: store, queue: queue) }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        model.record(application: app)
        try await waitFor { controller.question != nil && !controller.busy }
        guard case .microphone(let released, _) = controller.question?.reason else {
            return XCTFail("The call end is still asked about")
        }
        XCTAssertEqual(released, app)
        let id = try XCTUnwrap(controller.activeID)
        let question = try XCTUnwrap(controller.question)
        instant = start + .seconds(300)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(controller.activeID, id)
        XCTAssertEqual(controller.question?.id, question.id)
        XCTAssertEqual(controller.secondsRemaining, 0)
        let text = try renderedScreenText(XCTUnwrap(model.callEndPlate))
        for label in ["Telegram call", "Call ended", "Keep", "Stop"] { XCTAssertTrue(text.contains(label), text) }
        XCTAssertFalse(text.contains("Stopping in"), text)
        await controller.stop(answering: question.id)
        XCTAssertNil(controller.activeID)
        XCTAssertEqual(controller.stoppedCall?.id, id)
        work.cancel()
        await work.value
        try await store.close()
    }

    func testEachNotificationSwitchHidesOnlyItsOwnPlateAtOnce() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil)
        let start = SuspendingClock.Instant.now
        var instant = start
        let controller = MeetingRecording(database: db, settings: settings(), now: { instant })
        let prefs = controller.settings.preferences
        let clock = FakeCalendarClock(calendarDate("2026-12-18T13:59:00Z"))
        let target = peopleEvent("Weekly", clock.now.addingTimeInterval(60), participants: [person("reed@example.test")])
        let calendars = CalendarModel(source: FakeCalendarSource(events: [target]),
                                      preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: clock)
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), timeZone: .gmt, now: { clock.now }, recordings: controller)
        model.configureMeetings(calendars)
        let overlay = RecordingPanelController { NSRect(x: -8000, y: -8000, width: 800, height: 600) }
        overlay.connect(model: model) { XCTFail("A plate must not activate Meet") }
        await calendars.refresh()
        let app = MicrophoneApplication(bundleID: "ru.keepcoder.Telegram", name: "Telegram")
        controller.readCallHints(.applications([app]))
        instant = start + .seconds(7)
        controller.readCallHints(.applications([app]))
        try await waitFor { overlay.panel?.isVisible == true }
        let panel = try XCTUnwrap(overlay.panel)
        defer { panel.orderOut(nil) }
        let hint = try XCTUnwrap(controller.callHints.first)
        XCTAssertEqual(model.panelPlate, .reminder(target))

        prefs.meetingReminders = false
        try await waitFor { model.panelPlate == .hint(hint) }
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(model.reminders.isEmpty)
        XCTAssertEqual(calendars.reminders, [target])
        prefs.meetingReminders = true
        try await waitFor { model.panelPlate == .reminder(target) }

        prefs.callDetection = false
        prefs.meetingReminders = false
        try await waitFor { !panel.isVisible }
        XCTAssertNil(model.callHintPlate(hint))
        // Detection itself keeps running so a manual start still names the call.
        XCTAssertEqual(controller.callHints, [hint])
        XCTAssertEqual(controller.manualApplication, app)

        prefs.stopAutomatically = false
        prefs.meetingReminders = true
        try await waitFor { panel.isVisible && model.panelPlate == .reminder(target) }

        prefs.meetingReminders = false
        try await waitFor { !panel.isVisible }
        prefs.callDetection = true
        try await waitFor { panel.isVisible && model.panelPlate == .hint(hint) }
        XCTAssertNotNil(model.callHintPlate(hint))
        XCTAssertTrue(model.reminders.isEmpty)
    }
}

extension MeetingRecordingTests {
    func testMeetingRemindersSwitchAppliesWhenTheLibraryCannotOpen() async throws {
        let prefs = RecordingPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let page = RecordingSettings(root: root, preferences: prefs, models: SpeechModels(inspect: { [] }, prepare: { _ in }))
        let clock = FakeCalendarClock(calendarDate("2026-12-18T13:59:00Z"))
        let target = peopleEvent("Weekly", clock.now.addingTimeInterval(60), participants: [person("reed@example.test")])
        let calendars = CalendarModel(source: FakeCalendarSource(events: [target]),
                                      preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: clock)
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .failure(CocoaError(.fileReadCorruptFile)),
                              preferences: MemoryFeedPreferences(.distantPast), timeZone: .gmt, now: { clock.now },
                              recordingSettings: page)
        model.configureMeetings(calendars)
        await calendars.refresh()
        XCTAssertNil(model.recordings)
        XCTAssertEqual(model.reminders, [target])
        prefs.meetingReminders = false
        XCTAssertTrue(model.reminders.isEmpty)
    }
}
