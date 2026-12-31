import Foundation
import SwiftUI
import XCTest
import WhisprCore
@testable import WhisprAnalysis
@testable import WhisprMeetings
@testable import MeetKit

@MainActor final class SidebarRecordingOriginTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: "sidebar-recording-origin-\(UUID().uuidString)")
    private let sec: Int64 = 1_000_000

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private struct MacRig {
        let dir: URL
        let db: MeetDatabase
        let store: MeetingStore
        let defaults: UserDefaults
        let suiteName: String

        func close() async throws {
            defaults.removePersistentDomain(forName: suiteName)
            try await store.close()
        }
    }

    @MainActor private final class StubPreferences: FeedPreferences {
        let firstLaunch = Date(timeIntervalSince1970: 1_798_000_000)
        var lastSync: Date?
        var lastFullScan: Date?
        var automaticSync = false
        var hasConnected = false
        var plaudEnabled: Bool?
        init(plaudEnabled: Bool = true) { self.plaudEnabled = plaudEnabled }
    }

    private func makeMac(_ name: String) async throws -> MacRig {
        let dir = root.appending(path: name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try MeetDatabase(url: dir.appending(path: "meet.sqlite"))
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: dir.appending(path: "LocalCalls")))
        let suite = "sidebar-recording-origin-\(name)-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return MacRig(dir: dir, db: db, store: store, defaults: defaults, suiteName: suite)
    }

    private func makeEvent(externalID: String, title: String, start: Date) -> CalendarEvent {
        CalendarEvent(
            calendarItemExternalID: externalID,
            occurrenceStart: start,
            calendarID: "cal-work",
            calendarTitle: "Work",
            title: title,
            start: start,
            end: start.addingTimeInterval(3600),
            isAllDay: false,
            isDeclined: false,
            hasRecurrenceRules: false,
            isDetached: false,
            attendees: ["Nora Lin", "Owen Park"],
            participants: [
                CalendarParticipant(email: "nora.lin@example.test", name: "Nora Lin", declined: false, organizer: true),
                CalendarParticipant(email: "owen.park@example.test", name: "Owen Park", declined: false, organizer: false)
            ],
            ownerEmails: ["nora.lin@example.test"]
        )
    }

    private func recordAndProcess(
        in rig: MacRig,
        event: CalendarEvent,
        startedAt: Date,
        durationSeconds: Int,
        syncEligible: Bool
    ) async throws -> UUID {
        let recordingID = UUID()
        try await rig.db.beginRecording(
            recordingID,
            for: MeetMeeting(event: event),
            at: startedAt,
            callApp: "Zoom",
            syncEligible: syncEligible,
            syncAccountHash: syncEligible ? ArchiveFakeCloudTransport.defaultAccountHash : nil
        )
        let durationUS = Int64(durationSeconds) * sec
        let totalFrames = Int(durationUS * 3 / 125)
        let samples: [Int16] = (0..<totalFrames).map { i in
            let angle = 2.0 * Double.pi * 440.0 * Double(i) / Double(PCMClock.rate)
            return Int16((sin(angle) * 8_000).rounded())
        }
        let writer = try await rig.store.createRecording(id: recordingID)
        var frame = 0
        while frame < totalFrames {
            let count = min(24_000, totalFrames - frame)
            let startUS = Int64(frame) * 125 / 3
            _ = try await writer.accept(Array(samples[frame..<frame + count]), channel: .mic, startUS: startUS)
            _ = try await writer.accept(Array(samples[frame..<frame + count]), channel: .remote, startUS: startUS)
            frame += count
        }
        _ = try await writer.close(endUS: durationUS)

        let queue = ProcessingQueue(
            store: rig.store,
            transcribe: { track, _ in
                let text = track.channel == .mic ? "Opening line for \(event.title)" : "Reply line for \(event.title)"
                return ([TimedWord(text: text, span: Span(0, self.sec)!)], 0)
            },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(0, self.sec)!)] },
            voiceNamingEnabled: false
        )
        try await queue.process(meeting: recordingID)
        let run = try await rig.store.analysisRun(for: recordingID)

        try await rig.db.attachRecording(recordingID)
        let review = try await rig.store.review(run.key)
        let people = try await rig.db.writer.read { try MeetDatabase.recordingPeople($0) }
        let transcript = try await RecordingTranscript(review: review, names: people.names, showVoiceNames: true).text()
        try await rig.db.updateRecording(recordingID, status: .ready, seconds: durationSeconds, text: transcript)
        return RecordingNote.id(recordingID)
    }

    private func makeModel(for rig: MacRig, plaudEnabled: Bool = true, now: Date) async throws -> (MeetModel, Task<Void, Never>) {
        let recModels = SpeechModels(inspect: { [] }, prepare: { _ in })
        let recPrefs = RecordingPreferences(defaults: rig.defaults)
        let recSettings = RecordingSettings(root: rig.dir, preferences: recPrefs, models: recModels)
        let controller = MeetingRecording(database: rig.db, settings: recSettings)
        let task = Task { await controller.run(store: rig.store) }
        for _ in 0..<200 where controller.store == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(controller.store)
        let model = MeetModel(
            source: ImportSource([[]]),
            databaseResult: .success(rig.db),
            preferences: StubPreferences(plaudEnabled: plaudEnabled),
            timeZone: .gmt,
            recordings: controller
        )
        model.refreshFeed(now: now, timeZone: .gmt)
        return (model, task)
    }

    private func sidebarText(model: MeetModel, noteID: UUID) async throws -> String {
        model.selectedID = noteID
        for _ in 0..<200 where model.selectedNote?.id != noteID {
            try await Task.sleep(for: .milliseconds(10))
        }
        let note = try XCTUnwrap(model.selectedNote)
        return try MeetUITestHelpers.renderedText(
            NotePageScreen(model: model, note: note).sidebar
                .frame(width: 396)
                .fixedSize(horizontal: false, vertical: true)
        )
    }

    func testSidebarRecordingLabelsAndIcons() async throws {
        let thisWithLen = MeetSidebarRecording(id: UUID(), source: .thisMac, length: "36 min", isCurrent: true)
        XCTAssertEqual(thisWithLen.label, "This Mac · 36 min")
        XCTAssertEqual(thisWithLen.icon, .objectMic)

        let thisNoLen = MeetSidebarRecording(id: UUID(), source: .thisMac, length: nil, isCurrent: true)
        XCTAssertEqual(thisNoLen.label, "This Mac")
        XCTAssertEqual(thisNoLen.icon, .objectMic)

        let anotherWithLen = MeetSidebarRecording(id: UUID(), source: .anotherMac, length: "36 min", isCurrent: true)
        XCTAssertEqual(anotherWithLen.label, "Another Mac · 36 min")
        XCTAssertEqual(anotherWithLen.icon, .objectMic)

        let anotherNoLen = MeetSidebarRecording(id: UUID(), source: .anotherMac, length: nil, isCurrent: true)
        XCTAssertEqual(anotherNoLen.label, "Another Mac")
        XCTAssertEqual(anotherNoLen.icon, .objectMic)

        let anotherPlaudHidden = MeetSidebarRecording(id: UUID(), source: .anotherMac, length: nil, isCurrent: true, showPlaudName: false)
        XCTAssertEqual(anotherPlaudHidden.label, "Another Mac")
        XCTAssertEqual(anotherPlaudHidden.icon, .objectMic)

        let plaudWithLen = MeetSidebarRecording(id: UUID(), source: .plaud, length: "36 min", isCurrent: true)
        XCTAssertEqual(plaudWithLen.label, "Plaud · 36 min")
        XCTAssertEqual(plaudWithLen.icon, .objectWaveform)

        let plaudNoLen = MeetSidebarRecording(id: UUID(), source: .plaud, length: nil, isCurrent: true)
        XCTAssertEqual(plaudNoLen.label, "Plaud")
        XCTAssertEqual(plaudNoLen.icon, .objectWaveform)

        let plaudHiddenWithLen = MeetSidebarRecording(id: UUID(), source: .plaud, length: "36 min", isCurrent: true, showPlaudName: false)
        XCTAssertEqual(plaudHiddenWithLen.label, "36 min")
        XCTAssertEqual(plaudHiddenWithLen.icon, .objectWaveform)

        let plaudHiddenNoLen = MeetSidebarRecording(id: UUID(), source: .plaud, length: nil, isCurrent: true, showPlaudName: false)
        XCTAssertEqual(plaudHiddenNoLen.label, "Recording")
        XCTAssertEqual(plaudHiddenNoLen.icon, .objectWaveform)

        let noDurationSidebar = try MeetUITestHelpers.renderedText(
            MeetNoteSidebar(
                date: "Nov 10",
                recordings: [MeetSidebarRecording(id: UUID(), source: .anotherMac, length: nil, isCurrent: true)]
            )
            .frame(width: 396)
            .fixedSize(horizontal: false, vertical: true)
        )
        XCTAssertTrue(noDurationSidebar.contains("Another Mac"), noDurationSidebar)
        XCTAssertFalse(noDurationSidebar.contains("Another Mac ·"), noDurationSidebar)

        let withDurationSidebar = try MeetUITestHelpers.renderedText(
            MeetNoteSidebar(
                date: "Nov 10",
                recordings: [MeetSidebarRecording(id: UUID(), source: .anotherMac, length: "36 min", isCurrent: true)]
            )
            .frame(width: 396)
            .fixedSize(horizontal: false, vertical: true)
        )
        XCTAssertTrue(withDurationSidebar.contains("Another Mac · 36 min"), withDurationSidebar)

        // NotePageScreen.sidebar uses MeetNoteSummary.isReceivedSync without duration when still recording.
        let model = try await MeetUITestHelpers.signedInModel()
        let receivedWithoutDuration = NoteFeedItem(
            recording: MeetNoteSummary(
                id: UUID(),
                plaudID: RecordingNote.source(UUID()),
                title: "Remote Meeting",
                plaudTitle: "Remote Meeting",
                manualTitle: nil,
                start: "2026-11-10T10:00:00Z",
                durationSeconds: 0,
                transcriptStatus: .recording,
                isReceivedSync: true
            ),
            meeting: nil
        )
        let receivedNoDurationText = try MeetUITestHelpers.renderedText(
            NotePageScreen(model: model, note: receivedWithoutDuration).sidebar
                .frame(width: 396)
                .fixedSize(horizontal: false, vertical: true)
        )
        XCTAssertTrue(receivedNoDurationText.contains("Another Mac"), receivedNoDurationText)
        XCTAssertFalse(receivedNoDurationText.contains("Another Mac ·"), receivedNoDurationText)
        XCTAssertFalse(receivedNoDurationText.contains("This Mac"), receivedNoDurationText)
    }

    func testSidebarRecordingLabelsAfterRealSyncReceive() async throws {
        let macA = try await makeMac("mac-a")
        let macB = try await makeMac("mac-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a", enforceConflicts: true)
        let transportB = ArchiveFakeCloudTransport(server: server, clientID: "mac-b", enforceConflicts: true)

        let start = Date(timeIntervalSince1970: 1_798_560_000)
        let sharedEvent = makeEvent(externalID: "cal-shared-sync", title: "Weekly Architecture Sync", start: start)
        let plaudOnlyEvent = makeEvent(externalID: "cal-plaud-only", title: "Customer Feedback", start: start.addingTimeInterval(3600))

        // Mac A records a 4 s Whispr meeting and imports a 48 min Plaud recording for the shared meeting,
        // plus a standalone 25 min Plaud recording.
        let macARecordingID = try await recordAndProcess(
            in: macA, event: sharedEvent, startedAt: start, durationSeconds: 4, syncEligible: true
        )
        let plaudShared = try XCTUnwrap(try macA.db.save(
            recording: PlaudRecording(id: "plaud-shared-1", name: "Weekly Architecture Sync", start: start.addingTimeInterval(60), duration: 48 * 60),
            transcript: "00:00 Nora Lin: Shared meeting Plaud copy."
        ))
        try await macA.db.link(noteID: plaudShared.id, to: sharedEvent, kind: .manual)

        let plaudStandalone = try XCTUnwrap(try macA.db.save(
            recording: PlaudRecording(id: "plaud-standalone-1", name: "Customer Feedback", start: plaudOnlyEvent.start, duration: 25 * 60),
            transcript: "00:00 Owen Park: Standalone Plaud recording."
        ))
        try await macA.db.link(noteID: plaudStandalone.id, to: plaudOnlyEvent, kind: .manual)

        let serviceA = CloudSyncService(
            database: macA.db, recordingStore: { macA.store },
            transportFactory: { transportA }, pollInterval: .seconds(3600)
        )
        let serviceB = CloudSyncService(
            database: macB.db, recordingStore: { macB.store },
            transportFactory: { transportB }, pollInterval: .seconds(3600)
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Verify real sync origin in syncMeetings on both Macs.
        XCTAssertEqual(try macA.db.syncMeeting(macARecordingID)?.origin, .own)
        XCTAssertEqual(try macB.db.syncMeeting(macARecordingID)?.origin, .received)
        XCTAssertEqual(try macB.db.syncMeeting(plaudShared.id)?.origin, .received)
        XCTAssertEqual(try macB.db.syncMeeting(plaudStandalone.id)?.origin, .received)

        // AC1 & AC2: On Mac B, the received Whispr recording says "Another Mac · 4 s",
        // while the received standalone Plaud recording still says "Plaud · 25 min".
        let now = start.addingTimeInterval(7200)
        let (modelA, taskA) = try await makeModel(for: macA, plaudEnabled: true, now: now)
        defer { taskA.cancel() }
        let (modelB, taskB) = try await makeModel(for: macB, plaudEnabled: true, now: now)
        defer { taskB.cancel() }

        let macAOnlyText = try await sidebarText(model: modelA, noteID: macARecordingID)
        XCTAssertTrue(macAOnlyText.contains("This Mac · 4 s"), macAOnlyText)
        XCTAssertTrue(macAOnlyText.contains("Plaud · 48 min"), macAOnlyText)
        XCTAssertFalse(macAOnlyText.contains("Another Mac"), macAOnlyText)

        let macBStandalonePlaud = try await sidebarText(model: modelB, noteID: plaudStandalone.id)
        XCTAssertTrue(macBStandalonePlaud.contains("Plaud · 25 min"), macBStandalonePlaud)
        XCTAssertFalse(macBStandalonePlaud.contains("This Mac"), macBStandalonePlaud)
        XCTAssertFalse(macBStandalonePlaud.contains("Another Mac"), macBStandalonePlaud)

        let macBReceivedBeforeOwn = try await sidebarText(model: modelB, noteID: macARecordingID)
        XCTAssertTrue(macBReceivedBeforeOwn.contains("Another Mac · 4 s"), macBReceivedBeforeOwn)
        XCTAssertTrue(macBReceivedBeforeOwn.contains("Plaud · 48 min"), macBReceivedBeforeOwn)
        XCTAssertFalse(macBReceivedBeforeOwn.contains("This Mac"), macBReceivedBeforeOwn)

        // AC3 & AC4: Add an own 2 s Whispr recording on Mac B to the same calendar meeting.
        // Now the meeting has all three kinds of recordings: This Mac, Another Mac, and Plaud.
        let macBOwnID = try await recordAndProcess(
            in: macB, event: sharedEvent, startedAt: start.addingTimeInterval(120), durationSeconds: 2, syncEligible: false
        )
        modelB.refreshFeed(now: now, timeZone: .gmt)
        for _ in 0..<200 {
            if let card = modelB.feedItems.first(where: { $0.id == macARecordingID }),
               modelB.meetingRecordings(for: card).count >= 3 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let macBMultiText = try await sidebarText(model: modelB, noteID: macARecordingID)
        XCTAssertTrue(macBMultiText.contains("Another Mac · 4 s"), macBMultiText)
        XCTAssertTrue(macBMultiText.contains("This Mac · 2 s"), macBMultiText)
        XCTAssertTrue(macBMultiText.contains("Plaud · 48 min"), macBMultiText)
        XCTAssertEqual(modelB.meetingRecordings(for: try XCTUnwrap(modelB.selectedNote)).count, 3)

        // Also check when viewing from the own recording's card on Mac B.
        let macBFromOwnText = try await sidebarText(model: modelB, noteID: macBOwnID)
        XCTAssertTrue(macBFromOwnText.contains("Another Mac · 4 s"), macBFromOwnText)
        XCTAssertTrue(macBFromOwnText.contains("This Mac · 2 s"), macBFromOwnText)
        XCTAssertTrue(macBFromOwnText.contains("Plaud · 48 min"), macBFromOwnText)

        // With Plaud disabled on Mac B, Mac labels stay intact and Plaud hides its name.
        let (modelBNoPlaud, taskBNoPlaud) = try await makeModel(for: macB, plaudEnabled: false, now: now)
        defer { taskBNoPlaud.cancel() }
        let noPlaudText = try await sidebarText(model: modelBNoPlaud, noteID: macARecordingID)
        XCTAssertTrue(noPlaudText.contains("Another Mac · 4 s"), noPlaudText)
        XCTAssertTrue(noPlaudText.contains("This Mac · 2 s"), noPlaudText)
        XCTAssertTrue(noPlaudText.contains("48 min"), noPlaudText)
        XCTAssertFalse(noPlaudText.localizedCaseInsensitiveContains("plaud"), noPlaudText)

        // Unsynced own recording on Mac B has no syncMeetings row yet, and must still say "This Mac".
        XCTAssertNil(try macB.db.syncMeeting(macBOwnID))

        // Main risk guard: after Mac B syncs its own 2 s recording to Mac A, Mac A must still label
        // its own 4 s recording "This Mac", while Mac B's 2 s recording arrives as "Another Mac · 2 s".
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(macARecordingID)?.origin, .own)
        XCTAssertEqual(try macA.db.syncMeeting(macBOwnID)?.origin, .received)
        modelA.refreshFeed(now: now, timeZone: .gmt)
        for _ in 0..<200 {
            if let card = modelA.feedItems.first(where: { $0.id == macARecordingID }),
               modelA.meetingRecordings(for: card).count >= 3 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let macAAfterRoundTrip = try await sidebarText(model: modelA, noteID: macARecordingID)
        XCTAssertEqual(modelA.meetingRecordings(for: try XCTUnwrap(modelA.selectedNote)).count, 3)
        XCTAssertTrue(macAAfterRoundTrip.contains("This Mac · 4 s"), macAAfterRoundTrip)
        XCTAssertFalse(macAAfterRoundTrip.contains("Another Mac · 4 s"), macAAfterRoundTrip)
        XCTAssertTrue(macAAfterRoundTrip.contains("Another Mac · 2 s"), macAAfterRoundTrip)
        XCTAssertTrue(macAAfterRoundTrip.contains("Plaud · 48 min"), macAAfterRoundTrip)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }
}
