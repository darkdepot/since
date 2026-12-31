import CloudKit
import Foundation
import GRDB
import PDFKit
import SwiftUI
import XCTest
import WhisprCore
@testable import WhisprAnalysis
@testable import WhisprMeetings
@testable import MeetKit

@MainActor final class CloudSyncAccountAndStorageTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: "cloud-sync-u14-\(UUID().uuidString)")
    private let sec: Int64 = 1_000_000

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    // MARK: - Helpers

    private struct MacRig {
        let dir: URL
        let db: MeetDatabase
        let store: MeetingStore
        let defaults: UserDefaults
        let suiteName: String
        let localCallsRoot: URL

        func close() async throws {
            defaults.removePersistentDomain(forName: suiteName)
            try await store.close()
        }
    }

    private struct LocalDataSnapshot: Equatable {
        let noteCount: Int
        let noteIDs: Set<String>
        let totalWordCount: Int
        let audioFiles: [String: UInt64]
    }

    private func makeMac(_ name: String) async throws -> MacRig {
        let dir = root.appending(path: name)
        let localCallsRoot = dir.appending(path: "LocalCalls")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try MeetDatabase(url: dir.appending(path: "meet.sqlite"))
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: localCallsRoot))
        let suite = "cloud-sync-u14-\(name)-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return MacRig(dir: dir, db: db, store: store, defaults: defaults, suiteName: suite, localCallsRoot: localCallsRoot)
    }

    private func snapshotLocalData(of rig: MacRig) async throws -> LocalDataSnapshot {
        let (noteCount, noteIDs) = try await rig.db.writer.read { db -> (Int, Set<String>) in
            let ids = try String.fetchAll(db, sql: "SELECT id FROM notes")
            return (ids.count, Set(ids))
        }
        let callsDB = try DatabaseQueue(path: rig.localCallsRoot.appending(path: "localcalls.sqlite").path)
        let wordCount = try await callsDB.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM words") ?? 0
        }
        var audioFiles: [String: UInt64] = [:]
        if let enumerator = FileManager.default.enumerator(at: rig.localCallsRoot, includingPropertiesForKeys: [.fileSizeKey]) {
            while let url = enumerator.nextObject() as? URL {
                let ext = url.pathExtension.lowercased()
                guard ext == "wav" || ext == "m4a" else { continue }
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(UInt64.init) ?? 0
                let relative = url.path.replacingOccurrences(of: rig.localCallsRoot.path, with: "")
                audioFiles[relative] = size
            }
        }
        return LocalDataSnapshot(noteCount: noteCount, noteIDs: noteIDs, totalWordCount: wordCount, audioFiles: audioFiles)
    }

    private func setVerifiedAt(_ timestamp: TimeInterval, for recordingID: UUID, in rig: MacRig) throws {
        let callsDB = try DatabaseQueue(path: rig.localCallsRoot.appending(path: "localcalls.sqlite").path)
        try callsDB.write { db in
            try db.execute(
                sql: "UPDATE packedAudio SET verifiedAt = ? WHERE meeting = ?",
                arguments: [timestamp, recordingID.uuidString]
            )
        }
    }

    private func recordAndProcess(
        in rig: MacRig,
        recordingID: UUID = UUID(),
        calendarMeeting: MeetMeeting? = nil,
        startedAt: Date = Date(timeIntervalSince1970: 1_798_538_400),
        callApp: String? = "Zoom",
        syncEligible: Bool? = nil,
        syncAccountHash: String? = nil,
        lines: [(voice: Int?, startSec: Int64, endSec: Int64, text: String)]
    ) async throws -> (recordingID: UUID, noteID: UUID) {
        let durationSec = (lines.map(\.endSec).max() ?? 8) + 2
        let durationUS = durationSec * sec
        let totalFrames = Int(durationUS * 3 / 125)
        let samples = [Int16](repeating: 350, count: totalFrames)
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

        let micWords = lines.filter { $0.voice == nil }.map {
            TimedWord(text: $0.text, span: Span($0.startSec * sec, $0.endSec * sec)!)
        }
        let remoteWords = lines.filter { $0.voice != nil }.map {
            TimedWord(text: $0.text, span: Span($0.startSec * sec, $0.endSec * sec)!)
        }
        let activities = lines.compactMap { line -> Activity? in
            guard let voice = line.voice else { return nil }
            return Activity(group: voice, span: Span(line.startSec * sec, line.endSec * sec)!)
        }
        let queue = ProcessingQueue(
            store: rig.store,
            transcribe: { track, _ in (track.channel == .mic ? micWords : remoteWords, 0) },
            diarize: { _, _, _ in activities },
            voiceNamingEnabled: false
        )
        try await queue.process(meeting: recordingID)
        let run = try await rig.store.analysisRun(for: recordingID)

        let isEligible = syncEligible ?? (syncAccountHash != nil)
        try await rig.db.beginRecording(
            recordingID,
            for: calendarMeeting,
            at: startedAt,
            callApp: callApp,
            syncEligible: isEligible,
            syncAccountHash: syncAccountHash
        )
        try await rig.db.attachRecording(recordingID)
        let review = try await rig.store.review(run.key)
        let people = try await rig.db.writer.read { try MeetDatabase.recordingPeople($0) }
        let transcript = try await RecordingTranscript(review: review, names: people.names, showVoiceNames: true).text()
        try await rig.db.updateRecording(recordingID, status: .ready, seconds: Int(durationSec), text: transcript)
        return (recordingID, RecordingNote.id(recordingID))
    }

    private func makeCalendarMeeting(
        externalID: String,
        title: String,
        start: Date
    ) -> MeetMeeting {
        let participants = [
            CalendarParticipant(email: "nora.lin@example.test", name: "Nora Lin", declined: false, organizer: true),
            CalendarParticipant(email: "owen.park@example.test", name: "Owen Park", declined: false, organizer: false)
        ]
        let event = CalendarEvent(
            calendarItemExternalID: externalID,
            occurrenceStart: start,
            calendarID: "cal-team",
            calendarTitle: "Team",
            title: title,
            start: start,
            end: start.addingTimeInterval(1800),
            isAllDay: false,
            isDeclined: false,
            hasRecurrenceRules: false,
            isDetached: false,
            attendees: participants.map(\.name),
            participants: participants,
            ownerEmails: ["nora.lin@example.test"]
        )
        return MeetMeeting(event: event)
    }

    private func renderGeneralText(_ model: GeneralSettingsModel, scheme: ColorScheme) throws -> String {
        let view = GeneralScreen(model: model).padding(.top, 18).frame(width: 700).environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: view)
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 700, height: 700)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            throw XCTSkip("PDF context unavailable")
        }
        renderer.render { size, draw in
            box = CGRect(origin: .zero, size: size)
            ctx.beginPDFPage(nil)
            draw(ctx)
            ctx.endPDFPage()
            ctx.closePDF()
        }
        let doc = try XCTUnwrap(PDFDocument(data: data as Data))
        return doc.string ?? ""
    }

    // MARK: - AC1: Sign-out and account switch preserve meetings, words, and audio files

    func testAC1SignOutAndSwitchPreserveMeetingsWordsAndAudioFilesAndStopOriginalRemoval() async throws {
        let macA = try await makeMac("ac1-a")
        let macB = try await makeMac("ac1-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let rawUserA = "_icloud-user-alpha-001"
        let rawUserB = "_icloud-user-beta-002"
        let hashA = CloudSyncAccountIdentity.hash(recordName: rawUserA)
        let hashB = CloudSyncAccountIdentity.hash(recordName: rawUserB)

        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()
        let transportA = FakeCloudTransport(server: serverA, clientID: "mac-a", accountState: .available(accountHash: hashA))
        let transportB = FakeCloudTransport(server: serverA, clientID: "mac-b", accountState: .available(accountHash: hashA))

        let logs = U14Box<[CloudSyncLogEvent]>([])
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            log: { event in logs.mutate { $0.append(event) } }
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600)
        )

        // Pre-toggle own meeting on Mac A.
        _ = try await recordAndProcess(
            in: macA,
            calendarMeeting: makeCalendarMeeting(externalID: "ac1-pre", title: "Alpha Pre Toggle", start: Date(timeIntervalSince1970: 1_798_500_000)),
            startedAt: Date(timeIntervalSince1970: 1_798_500_000),
            syncAccountHash: nil,
            lines: [(nil, 0, 2, "Pre toggle words"), (1, 3, 5, "Stay local")]
        )

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Own synced meeting on Mac A.
        let (_, ownSyncedNote) = try await recordAndProcess(
            in: macA,
            calendarMeeting: makeCalendarMeeting(externalID: "ac1-own", title: "Alpha Synced Call", start: Date(timeIntervalSince1970: 1_798_510_000)),
            startedAt: Date(timeIntervalSince1970: 1_798_510_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Synced call opening"), (1, 3, 5, "Confirmed milestones")]
        )
        await serviceA.recordingBecameReady(noteID: ownSyncedNote)
        await serviceA.waitForIdle()

        // Meeting recorded on Mac B and received by Mac A.
        let (_, receivedNote) = try await recordAndProcess(
            in: macB,
            calendarMeeting: makeCalendarMeeting(externalID: "ac1-recv", title: "Remote Partner Sync", start: Date(timeIntervalSince1970: 1_798_520_000)),
            startedAt: Date(timeIntervalSince1970: 1_798_520_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Partner update"), (1, 3, 5, "Action items logged")]
        )
        await serviceB.recordingBecameReady(noteID: receivedNote)
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        XCTAssertNotNil(try macA.db.note(receivedNote))

        // Own still-pending meeting on Mac A (not yet uploaded).
        _ = try await recordAndProcess(
            in: macA,
            calendarMeeting: makeCalendarMeeting(externalID: "ac1-pend", title: "Alpha Pending Call", start: Date(timeIntervalSince1970: 1_798_530_000)),
            startedAt: Date(timeIntervalSince1970: 1_798_530_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Pending local line")]
        )

        let allowedBeforeSignOut = await serviceA.isOriginalRemovalAllowed(forAccountHash: hashA)
        XCTAssertTrue(allowedBeforeSignOut)

        let baseline = try await snapshotLocalData(of: macA)
        XCTAssertEqual(baseline.noteCount, 4)
        XCTAssertGreaterThan(baseline.totalWordCount, 0)
        XCTAssertFalse(baseline.audioFiles.isEmpty)

        // 1. Sign out of iCloud via custom CKSyncEngine accountChange event handler.
        await transportA.setAccountState(.signedOut)
        await transportA.emitAccountEvent(.signOut(previousAccountHash: hashA))
        let signOutDeadline = ContinuousClock.now + .seconds(5)
        while (await serviceA.currentStatus().waitReason) != CloudSyncStatus.signInRequiredMessage
                && ContinuousClock.now < signOutDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await serviceA.waitForIdle()

        let allowedAfterSignOut = await serviceA.isOriginalRemovalAllowed(forAccountHash: hashA)
        XCTAssertFalse(allowedAfterSignOut, "Sign-out must immediately stop original removal (U14)")
        let signOutStatus = await serviceA.currentStatus()
        XCTAssertEqual(signOutStatus.waitReason, CloudSyncStatus.signInRequiredMessage)
        XCTAssertNil(signOutStatus.activeAccountHash)

        let savesBeforeSignedOutSync = await transportA.saveCalls.count
        let fetchesBeforeSignedOutSync = await transportA.fetchCalls.count
        await serviceA.systemDidWake()
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        let savesAfterSignedOutSync = await transportA.saveCalls.count
        let fetchesAfterSignedOutSync = await transportA.fetchCalls.count
        XCTAssertEqual(savesAfterSignedOutSync, savesBeforeSignedOutSync, "No uploads while signed out")
        XCTAssertEqual(fetchesAfterSignedOutSync, fetchesBeforeSignedOutSync, "No fetches while signed out")

        let afterSignOut = try await snapshotLocalData(of: macA)
        XCTAssertEqual(afterSignOut, baseline, "AC1: Sign-out must preserve every meeting, word, and audio file")

        // 2. Switch to Account B.
        let commitsBeforeSwitchToB = await transportA.commitCalls
        await transportA.setAccountState(.available(accountHash: hashB), server: serverB)
        await transportA.emitAccountEvent(.switchAccounts(previousAccountHash: hashA, currentAccountHash: hashB))
        try await waitForCloudSyncCondition("Account B sync pass did not complete after switch") {
            let active = await serviceA.activeAccount()
            let commits = await transportA.commitCalls
            return active == hashB && commits > commitsBeforeSwitchToB
        }
        await serviceA.waitForIdle()

        let allowedAOnB = await serviceA.isOriginalRemovalAllowed(forAccountHash: hashA)
        let allowedBOnB = await serviceA.isOriginalRemovalAllowed(forAccountHash: hashB)
        XCTAssertFalse(allowedAOnB, "Account A original removal must stay stopped while on Account B")
        XCTAssertTrue(allowedBOnB)

        let afterSwitch = try await snapshotLocalData(of: macA)
        XCTAssertEqual(afterSwitch, baseline, "AC1: Account switch must preserve every meeting, word, and audio file")

        // U15 privacy check: logs never contain raw user IDs, account hashes, titles, or names.
        let renderedLogs = logs.value.map(\.formattedLine).joined(separator: "\n")
        for forbidden in [rawUserA, rawUserB, hashA, hashB, "Alpha Pre Toggle", "Alpha Synced Call", "Nora Lin", "Owen Park"] {
            XCTAssertFalse(renderedLogs.contains(forbidden), "U15 violation: log contained '\(forbidden)': \(renderedLogs)")
        }

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - AC2 & AE3: No prior meeting leaks into new account; only new recordings upload

    func testAC2NoPriorMeetingLeaksIntoNewAccountOnlyNewRecordingsUpload() async throws {
        let macA = try await makeMac("ac2-a")
        let macB = try await makeMac("ac2-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-a")
        let hashB = CloudSyncAccountIdentity.hash(recordName: "_acct-b")

        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()
        let transportA = FakeCloudTransport(server: serverA, clientID: "mac-a", accountState: .available(accountHash: hashA))
        let transportB = FakeCloudTransport(server: serverA, clientID: "mac-b", accountState: .available(accountHash: hashA))

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600)
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600)
        )

        // 1. Pre-toggle meeting (never opted into sync).
        _ = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_500_000),
            syncAccountHash: nil,
            lines: [(nil, 0, 2, "Before sync enabled")]
        )

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // 2. Own synced meeting under Account A.
        let (_, ownSyncedA) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_510_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Account A synced meeting")]
        )
        await serviceA.recordingBecameReady(noteID: ownSyncedA)
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(ownSyncedA)?.accountHash, hashA)
        XCTAssertEqual(try macA.db.syncMeeting(ownSyncedA)?.stage, .synced)

        // 3. Received meeting from Account A.
        let (_, receivedA) = try await recordAndProcess(
            in: macB,
            startedAt: Date(timeIntervalSince1970: 1_798_515_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Account A received meeting")]
        )
        await serviceB.recordingBecameReady(noteID: receivedA)
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(receivedA)?.origin, .received)
        XCTAssertEqual(try macA.db.syncMeeting(receivedA)?.accountHash, hashA)

        // 4. Own pending meeting recorded under Account A (not yet uploaded before switch).
        let (_, ownPendingA) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_520_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Account A unsent pending meeting")]
        )
        XCTAssertEqual(try macA.db.syncMeeting(ownPendingA)?.accountHash, hashA)

        // 5. Own quota-waiting meeting recorded under Account A.
        let (_, ownQuotaA) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_525_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Account A quota wait meeting")]
        )
        try await macA.db.updateSyncMeetingStage(ownQuotaA, stage: .quotaWait)

        // 6. Sign out of Account A, then sign into Account B via CKAccountChanged (`accountStatusDidChange`).
        let resetsBeforeSignOut = await transportA.resetCalls
        await transportA.setAccountState(.signedOut)
        await transportA.emitAccountEvent(.signOut(previousAccountHash: hashA))
        try await waitForCloudSyncCondition("Sign-out did not reset transport state") {
            let waitReason = await serviceA.currentStatus().waitReason
            let resets = await transportA.resetCalls
            return waitReason == CloudSyncStatus.signInRequiredMessage && resets > resetsBeforeSignOut
        }
        await serviceA.waitForIdle()

        await transportA.setAccountState(.available(accountHash: hashB), server: serverB)
        await serviceA.accountStatusDidChange()
        await serviceA.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let serverBCountBeforeNew = await serverB.recordCount()
        XCTAssertEqual(serverBCountBeforeNew, 0, "AC2: Zero prior Account A meetings may upload into Account B")

        // 8. Only a NEW meeting recorded while on Account B uploads to Account B.
        let activeB = await serviceA.activeAccount()
        XCTAssertEqual(activeB, hashB)
        let (_, newMeetingB) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_540_000),
            syncAccountHash: activeB,
            lines: [(nil, 0, 2, "Brand new Account B call")]
        )
        XCTAssertEqual(try macA.db.syncMeeting(newMeetingB)?.accountHash, hashB)

        await serviceA.recordingBecameReady(noteID: newMeetingB)
        await serviceA.waitForIdle()

        let serverBRecordNames = await serverB.recordNames()
        XCTAssertEqual(serverBRecordNames, [newMeetingB.uuidString], "Only new Account B recording may upload to Account B")
        XCTAssertEqual(try macA.db.syncMeeting(newMeetingB)?.stage, .synced)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - AC3: Returning to the prior account resumes without duplicates

    func testAC3ReturnToPriorAccountResumesByIDWithoutDuplicates() async throws {
        let macA = try await makeMac("ac3-a")
        let macB = try await makeMac("ac3-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-return-a")
        let hashB = CloudSyncAccountIdentity.hash(recordName: "_acct-return-b")

        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()
        let transportA = FakeCloudTransport(server: serverA, clientID: "mac-a", accountState: .available(accountHash: hashA))
        let transportB = FakeCloudTransport(server: serverA, clientID: "mac-b", accountState: .available(accountHash: hashA))

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600)
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600)
        )

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Sync M_A1 (Mac A -> serverA) and M_B1 (Mac B -> serverA -> Mac A).
        let (_, noteA1) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_510_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Original Mac A call")]
        )
        await serviceA.recordingBecameReady(noteID: noteA1)
        await serviceA.waitForIdle()

        let (_, noteB1) = try await recordAndProcess(
            in: macB,
            startedAt: Date(timeIntervalSince1970: 1_798_515_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Original Mac B call")]
        )
        await serviceB.recordingBecameReady(noteID: noteB1)
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Record M_A2 on Mac A while Account A is active, but switch to Account B before M_A2 uploads.
        let (_, noteA2Pending) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_520_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Deferred Account A call")]
        )

        // Switch Mac A -> Account B and record M_B_new.
        let commitsBeforeSwitchToB = await transportA.commitCalls
        await transportA.setAccountState(.available(accountHash: hashB), server: serverB)
        await transportA.emitAccountEvent(.switchAccounts(previousAccountHash: hashA, currentAccountHash: hashB))
        try await waitForCloudSyncCondition("Account B sync pass did not complete after switch") {
            let active = await serviceA.activeAccount()
            let commits = await transportA.commitCalls
            return active == hashB && commits > commitsBeforeSwitchToB
        }
        await serviceA.waitForIdle()

        let (_, noteNewB) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_530_000),
            syncAccountHash: hashB,
            lines: [(nil, 0, 2, "Account B meeting on Mac A")]
        )
        await serviceA.recordingBecameReady(noteID: noteNewB)
        await serviceA.waitForIdle()
        let serverBNames = await serverB.recordNames()
        XCTAssertEqual(serverBNames, [noteNewB.uuidString])

        // While Mac A is on Account B, Mac B uploads M_B2 to Account A.
        let (_, noteB2WhileAway) = try await recordAndProcess(
            in: macB,
            startedAt: Date(timeIntervalSince1970: 1_798_535_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Mac B call recorded while Mac A was on Account B")]
        )
        await serviceB.recordingBecameReady(noteID: noteB2WhileAway)
        await serviceB.waitForIdle()

        // Switch Mac A BACK to Account A.
        let commitsBeforeSwitchToA = await transportA.commitCalls
        await transportA.setAccountState(.available(accountHash: hashA), server: serverA)
        await transportA.emitAccountEvent(.switchAccounts(previousAccountHash: hashB, currentAccountHash: hashA))
        try await waitForCloudSyncCondition("Account A sync did not resume deferred upload and fetch after return") {
            let active = await serviceA.activeAccount()
            let commits = await transportA.commitCalls
            let deferredStage = try macA.db.syncMeeting(noteA2Pending)?.stage
            let importedNote = try macA.db.note(noteB2WhileAway)
            return active == hashA
                && commits > commitsBeforeSwitchToA
                && deferredStage == .synced
                && importedNote != nil
        }
        await serviceA.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Verify: zero duplicates, M_A1 was NOT re-uploaded, M_A2 uploaded once, M_B2 imported, M_newB stayed off serverA.
        let noteCount = try await macA.db.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM notes") }
        let syncCount = try await macA.db.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM syncMeetings") }
        XCTAssertEqual(noteCount, 5, "AC3: Expected exactly 5 distinct notes with zero duplicates")
        XCTAssertEqual(syncCount, 5, "AC3: Expected exactly 5 distinct syncMeetings rows")

        let savesOfA1 = await transportA.saveCalls.filter { $0.metadata.noteID == noteA1 }
        let savesOfA2 = await transportA.saveCalls.filter { $0.metadata.noteID == noteA2Pending }
        XCTAssertEqual(savesOfA1.filter { $0.metadata.audio.isEmpty }.count, 1, "Already synced Account A meeting text must not re-upload on return")
        XCTAssertEqual(savesOfA1.count, 2, "Already synced Account A meeting must stay at text rev 1 + audio rev 2")
        XCTAssertEqual(savesOfA2.filter { $0.metadata.audio.isEmpty }.count, 1, "Deferred Account A meeting text must upload once on return")
        XCTAssertEqual(savesOfA2.count, 2, "Deferred Account A meeting must upload text rev 1 + verified audio rev 2 once on return")

        let serverANames = await serverA.recordNames()
        XCTAssertEqual(serverANames, Set([noteA1.uuidString, noteB1.uuidString, noteA2Pending.uuidString, noteB2WhileAway.uuidString]))
        XCTAssertFalse(serverANames.contains(noteNewB.uuidString), "Account B meeting must never upload to Account A")
        XCTAssertNotNil(try macA.db.note(noteB2WhileAway), "New Account A meeting from Mac B must arrive on return")
        XCTAssertNotNil(try macA.db.note(noteNewB), "Account B meeting must remain intact locally on return to Account A")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - AC4 & AE2: Quota exceeded records locally, retries every hour and on launch, uploads once

    func testAC4QuotaExceededRecordsLocallyWaitsOneHourRetriesOnLaunchAndUploadsOnce() async throws {
        XCTAssertEqual(CloudSyncService.defaultQuotaRetrySeconds, 3600.0, "U14: Default quota retry interval must be 1 hour")

        let macA = try await makeMac("ac4-a")
        defer { Task { try? await macA.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-quota")
        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a", accountState: .available(accountHash: hashA))
        await transport.queueSaveErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.quotaExceeded.rawValue, category: .quotaExceeded)
        ])

        let clock = U14Box<Date>(Date(timeIntervalSince1970: 1_798_600_000))
        let requestedSleeps = U14Box<[Duration]>([])
        let quotaSleepGate = U14Box<CheckedContinuation<Void, Error>?>(nil)
        let quotaSleepScheduled = expectation(description: "1-hour quota sleep scheduled")

        let general = GeneralSettingsModel(defaults: macA.defaults, login: U14LoginController(), iCloudSyncAvailable: true)
        let service = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transport },
            pollInterval: .seconds(7200),
            quotaRetrySeconds: CloudSyncService.defaultQuotaRetrySeconds,
            now: { clock.value },
            sleep: { duration in
                if duration == .seconds(3600) {
                    requestedSleeps.mutate { $0.append(duration) }
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { cont in
                            var shouldFulfill = false
                            quotaSleepGate.mutate {
                                if $0 == nil { shouldFulfill = true }
                                $0 = cont
                            }
                            if shouldFulfill {
                                quotaSleepScheduled.fulfill()
                            }
                        }
                    } onCancel: {
                        quotaSleepGate.mutate { cont in
                            cont?.resume(throwing: CancellationError())
                            cont = nil
                        }
                    }
                } else {
                    try await Task.sleep(for: .seconds(7200))
                }
            },
            onStatusChange: { status in
                Task { @MainActor in
                    general.iCloudSyncWaitReason = status.waitReason
                }
            }
        )

        general.iCloudSyncEnabled = true
        await service.setEnabled(true)
        await service.waitForIdle()

        // Record and process a call while iCloud storage is full: local capture/processing must succeed normally!
        let (_, note1) = try await recordAndProcess(
            in: macA,
            calendarMeeting: makeCalendarMeeting(externalID: "ac4-1", title: "Full iCloud Call", start: clock.value),
            startedAt: clock.value,
            syncAccountHash: hashA,
            lines: [(nil, 0, 3, "Call recorded while iCloud is full")]
        )
        let localNote1 = try XCTUnwrap(try macA.db.note(note1))
        XCTAssertEqual(localNote1.transcriptStatus, .ready)
        XCTAssertTrue(localNote1.transcript.contains("Call recorded while iCloud is full"))

        await service.recordingBecameReady(noteID: note1)
        await fulfillment(of: [quotaSleepScheduled], timeout: 5)
        await service.waitForIdle()

        // Verify durable `.quotaWait` stage, 1-hour timer, and single-line settings reason.
        XCTAssertEqual(try macA.db.syncMeeting(note1)?.stage, .quotaWait)
        XCTAssertEqual(requestedSleeps.value, [.seconds(3600)])
        let statusWhileFull = await service.currentStatus()
        XCTAssertEqual(statusWhileFull.waitReason, CloudSyncStatus.storageFullMessage)

        let settingsDeadline = ContinuousClock.now + .seconds(2)
        while general.iCloudSyncWaitReason != CloudSyncStatus.storageFullMessage && ContinuousClock.now < settingsDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let settingsText = try renderGeneralText(general, scheme: .light)
        XCTAssertTrue(settingsText.contains(CloudSyncStatus.storageFullMessage), settingsText)

        // Normal 5-minute poll/wake inside the 1-hour cooldown must NOT hammer CloudKit uploads.
        clock.mutate { $0 = $0.addingTimeInterval(300) }
        await service.systemDidWake()
        await service.waitForIdle()
        let savesDuringCooldown = await transport.saveCalls.count
        XCTAssertEqual(savesDuringCooldown, 1, "Uploads must respect 1-hour quota cooldown")
        let stillFullStatus = await service.currentStatus()
        XCTAssertEqual(stillFullStatus.waitReason, CloudSyncStatus.storageFullMessage)

        // Space is freed and 1 hour elapses: retry fires and uploads note1 exactly once.
        clock.mutate { $0 = $0.addingTimeInterval(3305) }
        quotaSleepGate.mutate { cont in
            cont?.resume()
            cont = nil
        }

        let syncDeadline = ContinuousClock.now + .seconds(5)
        while (try macA.db.syncMeeting(note1)?.stage) != .synced && ContinuousClock.now < syncDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await service.waitForIdle()

        XCTAssertEqual(try macA.db.syncMeeting(note1)?.stage, .synced)
        let serverCountAfterFree = await server.recordCount()
        XCTAssertEqual(serverCountAfterFree, 1)
        let clearedStatus = await service.currentStatus()
        XCTAssertNil(clearedStatus.waitReason, "Wait reason must clear after upload succeeds")

        // Repeated triggers must NOT upload note1 a second time.
        await service.syncNow()
        await service.waitForIdle()
        let savesForNote1 = await transport.saveCalls.filter { $0.metadata.noteID == note1 }
        XCTAssertEqual(savesForNote1.count, 3, "Exactly 1 failed quota attempt + rev 1 text + rev 2 verified audio")
        await service.setEnabled(false)

        // Part 2: App launch (`.startup`) immediately retries a `.quotaWait` meeting without waiting 1 hour.
        let (_, note2) = try await recordAndProcess(
            in: macA,
            startedAt: clock.value.addingTimeInterval(60),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Queued before relaunch")]
        )
        try await macA.db.updateSyncMeetingStage(note2, stage: .quotaWait)

        let transport2 = FakeCloudTransport(server: server, clientID: "mac-a-relaunch", accountState: .available(accountHash: hashA))
        let service2 = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transport2 },
            pollInterval: .seconds(3600),
            quotaRetrySeconds: CloudSyncService.defaultQuotaRetrySeconds
        )
        await service2.setEnabled(true, trigger: .startup)
        await service2.waitForIdle()

        XCTAssertEqual(try macA.db.syncMeeting(note2)?.stage, .synced, "Startup must immediately retry quota-waiting meetings")
        let relaunchTextSaves = await transport2.saveCalls.filter { $0.metadata.audio.isEmpty }.map(\.metadata.noteID)
        let relaunchAudioSaves = await transport2.saveCalls.filter { !$0.metadata.audio.isEmpty }.map(\.metadata.noteID)
        XCTAssertEqual(relaunchTextSaves, [note2], "Relaunch must upload the queued meeting text once")
        XCTAssertEqual(relaunchAudioSaves, [note2], "Relaunch must upload the queued meeting audio once")
        await service2.setEnabled(false)
    }

    // MARK: - AC5: Encrypted data key reset recreates zones, re-uploads own meetings, restarts 7-day countdown

    func testAC5EncryptedDataKeyResetRecreatesZoneReuploadsOwnMeetingsAndClearsVerifiedAt() async throws {
        let macA = try await makeMac("ac5-a")
        let macB = try await makeMac("ac5-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-key-reset-a")
        let hashB = CloudSyncAccountIdentity.hash(recordName: "_acct-key-reset-b")

        let serverA = FakeCloudServer()
        let transportA = FakeCloudTransport(server: serverA, clientID: "mac-a", accountState: .available(accountHash: hashA))
        let transportB = FakeCloudTransport(server: serverA, clientID: "mac-b", accountState: .available(accountHash: hashA))

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600)
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600)
        )

        // Pre-toggle local meeting on Mac A (must never upload on key reset).
        let (_, preNote) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_500_000),
            syncAccountHash: nil,
            lines: [(nil, 0, 2, "Pre toggle stays local")]
        )

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Two own synced meetings on Mac A.
        let (recOwn1, noteOwn1) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_510_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Own meeting one")]
        )
        let (recOwn2, noteOwn2) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_520_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Own meeting two")]
        )
        await serviceA.recordingBecameReady(noteID: noteOwn2)
        await serviceA.waitForIdle()

        // One received meeting from Mac B on Account A (must NOT be re-uploaded by Mac A).
        let (recRecv, noteRecv) = try await recordAndProcess(
            in: macB,
            startedAt: Date(timeIntervalSince1970: 1_798_525_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Received from Mac B")]
        )
        await serviceB.recordingBecameReady(noteID: noteRecv)
        await serviceB.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        XCTAssertNotNil(try macA.db.note(noteRecv))

        // One own meeting belonging to a DIFFERENT account (Account B).
        let (recOtherAcct, noteOtherAcct) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_528_000),
            syncAccountHash: nil,
            lines: [(nil, 0, 2, "Belongs to Account B")]
        )
        try await macA.db.saveSyncMeeting(SyncMeetingRecord(
            noteID: noteOtherAcct,
            accountHash: hashB,
            origin: .own,
            revision: 1,
            writer: "writer-b",
            baseRevision: nil,
            baseWriter: nil,
            contentSHA256: "hash-b",
            format: 1,
            minReader: 1,
            stage: .synced,
            deletedAt: nil,
            lastAccepted: nil,
            sortTime: MeetDatabase.timestamp(Date(timeIntervalSince1970: 1_798_528_000)),
            updatedAt: MeetDatabase.timestamp(Date(timeIntervalSince1970: 1_798_528_000))
        ))

        // Seed packedAudio with verifiedAt timestamps and stale archived server records.
        _ = try await macA.store.packMeeting(recOwn1)
        _ = try await macA.store.packMeeting(recOwn2)
        _ = try await macA.store.packMeeting(recOtherAcct)
        let verifiedTimestamp: TimeInterval = 1_798_550_000
        try setVerifiedAt(verifiedTimestamp, for: recOwn1, in: macA)
        try setVerifiedAt(verifiedTimestamp, for: recOwn2, in: macA)
        try setVerifiedAt(verifiedTimestamp, for: recRecv, in: macA)
        try setVerifiedAt(verifiedTimestamp, for: recOtherAcct, in: macA)
        try macA.db.setSyncStateValue(Data("stale-archive-1".utf8), forKey: "server_record:\(noteOwn1.uuidString)")
        try macA.db.setSyncStateValue(Data("stale-archive-2".utf8), forKey: "server_record:\(noteOwn2.uuidString)")

        let verifiedBefore = try await macA.store.packedAudio(for: recOwn1, channel: .mic)?.verifiedAt
        XCTAssertEqual(verifiedBefore, verifiedTimestamp)

        let baseline = try await snapshotLocalData(of: macA)

        // Simulate iCloud encrypted data key reset: server zones wiped, fetch throws CKErrorUserDidResetEncryptedDataKey.
        await serverA.clear()
        await serverA.clearAllAudio()
        let ckResetError = NSError(
            domain: CKErrorDomain,
            code: CKError.zoneNotFound.rawValue,
            userInfo: [CKErrorUserDidResetEncryptedDataKey: true]
        )
        await transportA.queueFetchErrors([CloudSyncTransportError.classify(ckResetError)])

        let savesBeforeReset = await transportA.saveCalls.count
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Verify zone recreated, own Account A meetings (both new and migrated archive) re-uploaded
        // without stale archives, and received / other-account meetings NOT uploaded.
        let ensureCount = await transportA.ensureZoneCalls
        let resetCount = await transportA.resetCalls
        XCTAssertGreaterThanOrEqual(ensureCount, 1, "Zones must be recreated after key reset")
        XCTAssertGreaterThanOrEqual(resetCount, 1, "Transport state must reset after key reset")

        let reuploaded = await Array(transportA.saveCalls.dropFirst(savesBeforeReset))
        let reuploadedText = reuploaded.filter { $0.metadata.audio.isEmpty }
        let reuploadedAudio = reuploaded.filter { !$0.metadata.audio.isEmpty }
        let expectedOwnA = Set([preNote, noteOwn1, noteOwn2])
        XCTAssertEqual(Set(reuploadedText.map(\.metadata.noteID)), expectedOwnA, "AC5: All own meetings for active account must re-upload text")
        XCTAssertEqual(Set(reuploadedAudio.map(\.metadata.noteID)), expectedOwnA, "AC5: All own meetings for active account must re-upload verified audio")
        for save in reuploadedText {
            XCTAssertNil(save.serverRecordArchive, "Stale server archive must be cleared before re-uploading to recreated zone")
            XCTAssertEqual(save.metadata.revision, 3, "Re-uploaded text revision must advance monotonically")
            XCTAssertEqual(save.metadata.baseRevision, 2)
        }
        for save in reuploadedAudio {
            XCTAssertEqual(save.metadata.revision, 4, "Re-uploaded audio revision must advance monotonically")
            XCTAssertEqual(save.metadata.baseRevision, 3)
        }
        let serverNames = await serverA.recordNames()
        XCTAssertEqual(serverNames, Set([preNote.uuidString, noteOwn1.uuidString, noteOwn2.uuidString]))
        XCTAssertFalse(serverNames.contains(noteRecv.uuidString))
        XCTAssertFalse(serverNames.contains(noteOtherAcct.uuidString))

        // U14: 7-day verification countdown restarted for own Account A meetings only (old timestamp wiped,
        // then freshly re-verified in the recreated audio zone with a new timestamp > verifiedTimestamp).
        let verifiedOwn1After = try await macA.store.packedAudio(for: recOwn1, channel: .mic)?.verifiedAt
        let verifiedOwn2After = try await macA.store.packedAudio(for: recOwn2, channel: .mic)?.verifiedAt
        let verifiedRecvAfter = try await macA.store.packedAudio(for: recRecv, channel: .mic)?.verifiedAt
        let verifiedOtherAfter = try await macA.store.packedAudio(for: recOtherAcct, channel: .mic)?.verifiedAt
        XCTAssertNotNil(verifiedOwn1After, "Own meeting audio must re-verify into the recreated zone")
        XCTAssertNotNil(verifiedOwn2After, "Own meeting audio must re-verify into the recreated zone")
        XCTAssertGreaterThan(verifiedOwn1After ?? 0, verifiedTimestamp, "Own meeting verifiedAt must restart from new verification time")
        XCTAssertGreaterThan(verifiedOwn2After ?? 0, verifiedTimestamp, "Own meeting verifiedAt must restart from new verification time")
        XCTAssertEqual(verifiedRecvAfter, verifiedTimestamp, "Received meeting verifiedAt must not be modified")
        XCTAssertEqual(verifiedOtherAfter, verifiedTimestamp, "Other account meeting verifiedAt must not be modified")

        let afterReset = try await snapshotLocalData(of: macA)
        XCTAssertEqual(afterReset, baseline, "Key reset must preserve all local meetings, words, and audio files")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testEncryptedDataKeyResetDuringUploadAndTransientEnsureFailurePreservesRequeue() async throws {
        let macA = try await makeMac("ac5-upload-reset")
        defer { Task { try? await macA.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-upload-reset")
        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a", accountState: .available(accountHash: hashA))

        let service = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transport },
            pollInterval: .seconds(7200),
            retryBaseSeconds: 0.01,
            retryMaxSeconds: 0.05,
            sleep: { duration in
                if duration >= .seconds(3600) {
                    try await Task.sleep(for: duration)
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
        )
        await service.setEnabled(true)
        await service.waitForIdle()

        // First own meeting already synced.
        let (_, note1) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_510_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Previously synced own meeting")]
        )
        await service.recordingBecameReady(noteID: note1)
        await service.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(note1)?.stage, .synced)

        // Second own meeting triggers upload; server wiped + save throws key reset, then ensureZones fails once transiently.
        let (_, note2) = try await recordAndProcess(
            in: macA,
            startedAt: Date(timeIntervalSince1970: 1_798_520_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "New meeting hitting key reset")]
        )
        await server.clear()
        let ckResetAsUserDeleted = NSError(
            domain: CKErrorDomain,
            code: CKError.userDeletedZone.rawValue,
            userInfo: [CKErrorUserDidResetEncryptedDataKey: true]
        )
        await transport.queueSaveErrors([CloudSyncTransportError.classify(ckResetAsUserDeleted)])
        await transport.queueEnsureZoneErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.networkFailure.rawValue, category: .networkTransient)
        ])

        await service.recordingBecameReady(noteID: note2)
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let s1 = try macA.db.syncMeeting(note1)?.stage
            let s2 = try macA.db.syncMeeting(note2)?.stage
            let count = await server.recordCount()
            if s1 == .synced && s2 == .synced && count >= 2 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        await service.waitForIdle()

        let names = await server.recordNames()
        XCTAssertEqual(names, Set([note1.uuidString, note2.uuidString]), "Both previously synced and new own meetings must re-upload after transient ensureZones failure")
        await service.setEnabled(false)
    }

    // MARK: - U14: User deleted zone turns off toggle and preserves all local data

    func testUserDeletedZoneTurnsOffTogglePersistsOffAndPreservesLocalData() async throws {
        let macA = try await makeMac("u14-purged")
        defer { Task { try? await macA.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-purged")
        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a", accountState: .available(accountHash: hashA))

        let (_, note1) = try await recordAndProcess(
            in: macA,
            calendarMeeting: makeCalendarMeeting(externalID: "purged-1", title: "Preserved Local Meeting", start: Date(timeIntervalSince1970: 1_798_560_000)),
            startedAt: Date(timeIntervalSince1970: 1_798_560_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Must survive iCloud deletion")]
        )

        let model = MeetModel(
            source: U14PlaudSource(),
            database: macA.db,
            preferences: U14FeedPreferences()
        )
        let general = GeneralSettingsModel(defaults: macA.defaults, login: U14LoginController(), iCloudSyncAvailable: true)

        var capturedService: CloudSyncService?
        model.configureCloudSync(general, configuration: CloudSyncConfiguration(containerIdentifier: "iCloud.com.example.since")) { _, db, _, status, imported in
            let svc = CloudSyncService(
                database: db,
                recordingStore: { macA.store },
                transportFactory: { transport },
                pollInterval: .seconds(3600),
                onStatusChange: status,
                onMeetingImported: imported
            )
            capturedService = svc
            return svc
        }

        general.iCloudSyncEnabled = true
        let syncDeadline = ContinuousClock.now + .seconds(5)
        while (try macA.db.syncMeeting(note1)?.stage) != .synced && ContinuousClock.now < syncDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let baseline = try await snapshotLocalData(of: macA)

        // Owner deletes app data in iCloud Settings (`CKError.userDeletedZone` WITHOUT reset key).
        let purgedError = NSError(domain: CKErrorDomain, code: CKError.userDeletedZone.rawValue, userInfo: nil)
        await transport.queueFetchErrors([CloudSyncTransportError.classify(purgedError)])

        let service = try XCTUnwrap(capturedService)
        await service.syncNow()
        await service.waitForIdle()

        let disableDeadline = ContinuousClock.now + .seconds(5)
        while general.iCloudSyncEnabled && ContinuousClock.now < disableDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertFalse(general.iCloudSyncEnabled, "U14: Toggle must turn OFF when owner deleted iCloud data")
        XCTAssertFalse(macA.defaults.bool(forKey: GeneralSettingsModel.iCloudSyncEnabledKey), "Disabled state must persist in UserDefaults")
        XCTAssertEqual(CloudSyncStatus.cloudDataDeletedMessage, "iCloud data was deleted")
        XCTAssertEqual(general.iCloudSyncDetail, "iCloud data was deleted")
        let removalAllowed = await service.isOriginalRemovalAllowed(forAccountHash: hashA)
        XCTAssertFalse(removalAllowed)

        for scheme in [ColorScheme.light, .dark] {
            let text = try renderGeneralText(general, scheme: scheme)
            XCTAssertTrue(text.contains("iCloud data was deleted"), text)
            XCTAssertFalse(text.contains("iCloud data was deleted."), text)
        }

        // B3: Restarting Since keeps the toggle off and preserves the disabled reason.
        let restartedGeneral = GeneralSettingsModel(defaults: macA.defaults, login: U14LoginController(), iCloudSyncAvailable: true)
        XCTAssertFalse(restartedGeneral.iCloudSyncEnabled)
        XCTAssertEqual(restartedGeneral.iCloudSyncDetail, "iCloud data was deleted")

        let afterPurge = try await snapshotLocalData(of: macA)
        XCTAssertEqual(afterPurge, baseline, "Deleting data in iCloud must never delete local meetings, words, or audio files")

        // Turning toggle back ON clears the disabled reason in memory and UserDefaults.
        restartedGeneral.iCloudSyncEnabled = true
        XCTAssertNil(restartedGeneral.iCloudSyncDisabledReason)
        XCTAssertNil(macA.defaults.string(forKey: GeneralSettingsModel.iCloudSyncDisabledReasonKey))
        restartedGeneral.iCloudSyncEnabled = false
        XCTAssertEqual(restartedGeneral.iCloudSyncDetail, "New meetings sync across your Macs.")
        general.iCloudSyncEnabled = false
    }

    // MARK: - Error classification, restricted & temporarily unavailable accounts

    func testCloudKitErrorClassificationPrioritiesAndAccountEdgeStates() async throws {
        // 1. CKErrorUserDidResetEncryptedDataKey takes precedence even on userDeletedZone and inside partialFailure.
        let zoneReset = NSError(
            domain: CKErrorDomain,
            code: CKError.zoneNotFound.rawValue,
            userInfo: [CKErrorUserDidResetEncryptedDataKey: true]
        )
        XCTAssertEqual(CloudSyncTransportError.classify(zoneReset).category, .encryptedDataReset)

        let deletedWithReset = NSError(
            domain: CKErrorDomain,
            code: CKError.userDeletedZone.rawValue,
            userInfo: [CKErrorUserDidResetEncryptedDataKey: true]
        )
        XCTAssertEqual(CloudSyncTransportError.classify(deletedWithReset).category, .encryptedDataReset)

        let deletedWithoutReset = NSError(domain: CKErrorDomain, code: CKError.userDeletedZone.rawValue, userInfo: nil)
        XCTAssertEqual(CloudSyncTransportError.classify(deletedWithoutReset).category, .userDeletedZone)

        let partialReset = NSError(
            domain: CKErrorDomain,
            code: CKError.partialFailure.rawValue,
            userInfo: [
                CKPartialErrorsByItemIDKey: [
                    "item-1": NSError(domain: CKErrorDomain, code: CKError.networkFailure.rawValue, userInfo: nil),
                    "item-2": deletedWithReset
                ]
            ]
        )
        XCTAssertEqual(CloudSyncTransportError.classify(partialReset).category, .encryptedDataReset)

        let partialQuota = NSError(
            domain: CKErrorDomain,
            code: CKError.partialFailure.rawValue,
            userInfo: [
                CKPartialErrorsByItemIDKey: [
                    "item-1": NSError(domain: CKErrorDomain, code: CKError.quotaExceeded.rawValue, userInfo: nil)
                ]
            ]
        )
        XCTAssertEqual(CloudSyncTransportError.classify(partialQuota).category, .quotaExceeded)

        // 2. accountTemporarilyUnavailable is retryable and distinct from notAuthenticated.
        let tempUnavail = CloudSyncTransportError.classify(
            NSError(domain: CKErrorDomain, code: CKError.accountTemporarilyUnavailable.rawValue, userInfo: nil)
        )
        XCTAssertEqual(tempUnavail.category, .accountTemporarilyUnavailable)
        XCTAssertTrue(tempUnavail.isRetryable)

        let notAuth = CloudSyncTransportError.classify(
            NSError(domain: CKErrorDomain, code: CKError.notAuthenticated.rawValue, userInfo: nil)
        )
        XCTAssertEqual(notAuth.category, .notAuthenticated)
        XCTAssertFalse(notAuth.isRetryable)

        // 3. Restricted account stops sync without deleting local data and shows one-line reason.
        let mac = try await makeMac("restricted")
        defer { Task { try? await mac.close() } }
        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-restricted")
        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-r", accountState: .restricted)
        let service = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transport },
            pollInterval: .seconds(3600)
        )
        await service.setEnabled(true)
        await service.waitForIdle()
        let restrictedStatus = await service.currentStatus()
        XCTAssertEqual(restrictedStatus.waitReason, CloudSyncStatus.restrictedAccountMessage)
        let restrictedRemovalAllowed = await service.isOriginalRemovalAllowed(forAccountHash: hashA)
        XCTAssertFalse(restrictedRemovalAllowed)
        let fetchesWhileRestricted = await transport.fetchCalls.count
        XCTAssertEqual(fetchesWhileRestricted, 0)
        await service.setEnabled(false)

        // 4. Temporarily unavailable account retries and recovers without treating as account switch.
        let transportTemp = FakeCloudTransport(server: server, clientID: "mac-t", accountState: .temporarilyUnavailable)
        let (_, noteID) = try await recordAndProcess(
            in: mac,
            startedAt: Date(timeIntervalSince1970: 1_798_590_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Temporary outage test")]
        )
        let serviceTemp = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transportTemp },
            pollInterval: .seconds(7200),
            retryBaseSeconds: 0.01,
            retryMaxSeconds: 0.05,
            sleep: { duration in
                if duration >= .seconds(3600) {
                    try await Task.sleep(for: duration)
                } else {
                    await transportTemp.setAccountState(.available(accountHash: hashA))
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
        )
        await serviceTemp.setEnabled(true)
        let recoverDeadline = ContinuousClock.now + .seconds(5)
        while (try mac.db.syncMeeting(noteID)?.stage) != .synced && ContinuousClock.now < recoverDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await serviceTemp.waitForIdle()
        XCTAssertEqual(try mac.db.syncMeeting(noteID)?.stage, .synced)
        await serviceTemp.setEnabled(false)
    }

    // MARK: - Review Round 1 Regressions

    /// Finding 1: Legacy pre-upgrade rows with empty `accountHash` must NEVER be adopted into a
    /// newly active account or uploaded/re-uploaded on key reset (AC2).
    func testLegacyUnassignedRowsNeverLeakIntoNewAccountOrKeyReset() async throws {
        let mac = try await makeMac("r1-legacy-empty")
        defer { Task { try? await mac.close() } }

        let hashB = CloudSyncAccountIdentity.hash(recordName: "_acct-after-upgrade-b")

        // Seed two legacy pre-upgrade rows with empty accountHash (one pending, one synced) and NO sync_last_account_hash.
        let (_, legacyPending) = try await recordAndProcess(
            in: mac,
            startedAt: Date(timeIntervalSince1970: 1_798_500_000),
            syncEligible: true,
            syncAccountHash: nil,
            lines: [(nil, 0, 2, "Legacy pending from Account A")]
        )
        let (_, legacySynced) = try await recordAndProcess(
            in: mac,
            startedAt: Date(timeIntervalSince1970: 1_798_510_000),
            syncEligible: true,
            syncAccountHash: nil,
            lines: [(nil, 0, 2, "Legacy synced from Account A")]
        )
        try await mac.db.writer.write { db in
            try db.execute(
                sql: "UPDATE syncMeetings SET accountHash = '' WHERE noteID IN (?, ?)",
                arguments: [legacyPending.uuidString, legacySynced.uuidString]
            )
        }
        try await mac.db.updateSyncMeetingStage(legacySynced, stage: .synced)

        let serverB = FakeCloudServer()
        let transportB = FakeCloudTransport(server: serverB, clientID: "mac-b", accountState: .available(accountHash: hashB))
        let serviceB = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600)
        )

        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        let countAfterFirstSync = await serverB.recordCount()
        XCTAssertEqual(countAfterFirstSync, 0, "Legacy unassigned meetings must never upload into Account B")
        XCTAssertEqual(try mac.db.syncMeeting(legacyPending)?.accountHash, "")
        XCTAssertEqual(try mac.db.syncMeeting(legacySynced)?.accountHash, "")

        // Even after an encrypted data key reset on Account B, legacy rows must remain unadopted and un-uploaded.
        let resetError = NSError(
            domain: CKErrorDomain,
            code: CKError.zoneNotFound.rawValue,
            userInfo: [CKErrorUserDidResetEncryptedDataKey: true]
        )
        await transportB.queueFetchErrors([CloudSyncTransportError.classify(resetError)])
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        let countAfterKeyReset = await serverB.recordCount()
        XCTAssertEqual(countAfterKeyReset, 0, "Key reset on Account B must never re-upload legacy unassigned meetings")
        XCTAssertEqual(try mac.db.syncMeeting(legacySynced)?.stage, .synced)

        await serviceB.setEnabled(false)
    }

    /// Finding 2 + QA B1 scenario 5: Account A closed, B signed in, check fails at first,
    /// recording starts while unconfirmed -> queued as `pendingSyncAccountHash` (NEVER stale hashA),
    /// then when B is confirmed it binds to B and uploads once to B, and NEVER moves to A on return.
    func testRecordingWhileAccountVerificationUnavailableNeverStampsStalePriorAccount() async throws {
        let mac = try await makeMac("r1-stale-bind")
        defer { Task { try? await mac.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-stale-a")
        let hashB = CloudSyncAccountIdentity.hash(recordName: "_acct-stale-b")

        // Prior session worked on Account A, persisting `sync_last_account_hash = hashA`.
        try mac.db.setSyncStateValue(Data(hashA.utf8), forKey: CloudSyncService.lastAccountHashKey)

        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()
        let transport = FakeCloudTransport(server: serverB, clientID: "mac", accountState: .temporarilyUnavailable)

        let general = GeneralSettingsModel(defaults: mac.defaults, login: U14LoginController(), iCloudSyncAvailable: true)
        general.iCloudSyncEnabled = true

        let observedAccountHash = U14Box<String?>("sentinel")
        let statusUpdated = expectation(description: "status published")
        let statusFulfilled = U14Box<Bool>(false)

        let service = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transport },
            pollInterval: .seconds(7200),
            retryBaseSeconds: 0.01,
            retryMaxSeconds: 0.05,
            sleep: { _ in try await Task.sleep(for: .seconds(7200)) },
            onStatusChange: { status in
                observedAccountHash.mutate { $0 = status.activeAccountHash }
                if status.waitReason == CloudSyncStatus.waitingForICloudMessage {
                    var shouldFulfill = false
                    statusFulfilled.mutate {
                        if !$0 { $0 = true; shouldFulfill = true }
                    }
                    if shouldFulfill { statusUpdated.fulfill() }
                }
            }
        )

        await service.setEnabled(true, trigger: .startup)
        await fulfillment(of: [statusUpdated], timeout: 5)
        await service.waitForIdle()

        // Account is NOT confirmed yet -> activeAccount() and status.activeAccountHash are nil!
        let activeWhileUnavailable = await service.activeAccount()
        XCTAssertNil(activeWhileUnavailable)
        XCTAssertNil(observedAccountHash.value)

        // Toggle is ON -> recording IS queued as `pendingSyncAccountHash`, NEVER stamped with stale hashA.
        let (_, noteDuringOutage) = try await recordAndProcess(
            in: mac,
            startedAt: Date(timeIntervalSince1970: 1_798_540_000),
            syncEligible: true,
            syncAccountHash: activeWhileUnavailable,
            lines: [(nil, 0, 2, "Recorded during temporary outage after switching to B")]
        )
        let queuedRow = try XCTUnwrap(try mac.db.syncMeeting(noteDuringOutage))
        XCTAssertEqual(queuedRow.accountHash, MeetDatabase.pendingSyncAccountHash)
        XCTAssertEqual(queuedRow.stage, .pending)

        // Verification later confirms Account B -> claims the meeting for B and uploads once to B!
        await transport.setAccountState(.available(accountHash: hashB), server: serverB)
        await service.syncNow()
        await service.waitForIdle()

        XCTAssertEqual(try mac.db.syncMeeting(noteDuringOutage)?.accountHash, hashB)
        XCTAssertEqual(try mac.db.syncMeeting(noteDuringOutage)?.stage, .synced)
        let serverBNames = await serverB.recordNames()
        XCTAssertEqual(serverBNames, [noteDuringOutage.uuidString], "Outage recording must bind to B and upload once to B")

        // Returning to Account A must NEVER upload that meeting to A.
        await transport.setAccountState(.available(accountHash: hashA), server: serverA)
        await service.handleAccountEvent(.switchAccounts(previousAccountHash: hashB, currentAccountHash: hashA))
        await service.waitForIdle()

        let serverACount = await serverA.recordCount()
        XCTAssertEqual(serverACount, 0, "Recording claimed by B must never upload to Account A on return")
        let savesForOutageNote = await transport.saveCalls.filter { $0.metadata.noteID == noteDuringOutage }
        XCTAssertEqual(savesForOutageNote.filter { $0.metadata.audio.isEmpty }.count, 1)
        XCTAssertEqual(savesForOutageNote.count, 2)
        await service.setEnabled(false)
    }

    /// Finding 3: A temporary account or network error while handling `CKAccountChanged` after sign-out
    /// must schedule a retry so sync automatically recovers once iCloud becomes reachable without another notification.
    func testTemporaryErrorDuringAccountChangedNotificationSchedulesRetryAndRecovers() async throws {
        let mac = try await makeMac("r1-acct-retry")
        defer { Task { try? await mac.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-recover-a")
        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac", accountState: .available(accountHash: hashA))

        let retryAttempts = U14Box<Int>(0)
        let service = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transport },
            pollInterval: .seconds(7200),
            retryBaseSeconds: 0.01,
            retryMaxSeconds: 0.05,
            sleep: { duration in
                if duration >= .seconds(3600) {
                    try await Task.sleep(for: duration)
                } else {
                    retryAttempts.mutate { $0 += 1 }
                    await transport.setAccountState(.available(accountHash: hashA))
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
        )

        await service.setEnabled(true)
        await service.waitForIdle()

        // Enqueue an own meeting under Account A, then sign out before it uploads.
        let (_, pendingNote) = try await recordAndProcess(
            in: mac,
            startedAt: Date(timeIntervalSince1970: 1_798_550_000),
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Must upload once sign-in recovers")]
        )

        await transport.setAccountState(.signedOut)
        await service.handleAccountEvent(.signOut(previousAccountHash: hashA))
        await service.waitForIdle()
        let statusAfterSignOut = await service.currentStatus()
        XCTAssertEqual(statusAfterSignOut.waitReason, CloudSyncStatus.signInRequiredMessage)

        // User signs back in; CKAccountChanged fires while currentAccount() transiently fails with network error,
        // and then becomes available with NO second notification.
        await transport.queueAccountErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.networkUnavailable.rawValue, category: .networkTransient)
        ])
        await transport.setAccountState(.temporarilyUnavailable)
        await service.accountStatusDidChange()

        let deadline = ContinuousClock.now + .seconds(5)
        while (try mac.db.syncMeeting(pendingNote)?.stage) != .synced && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        await service.waitForIdle()

        XCTAssertGreaterThanOrEqual(retryAttempts.value, 1, "accountStatusDidChange must schedule retry on temporary error")
        XCTAssertEqual(try mac.db.syncMeeting(pendingNote)?.stage, .synced, "Sync must recover automatically and upload pending meeting")
        let finalStatus = await service.currentStatus()
        XCTAssertNil(finalStatus.waitReason)
        XCTAssertEqual(finalStatus.activeAccountHash, hashA)
        await service.setEnabled(false)
    }

    /// Finding 4: A stale `notAuthenticated` error thrown by a cancelled pass from Account A must NOT
    /// overwrite or stop Account B after switching accounts.
    func testCancelledPassNotAuthenticatedErrorDoesNotOverwriteNewAccountState() async throws {
        let mac = try await makeMac("r1-stale-err")
        defer { Task { try? await mac.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-stale-err-a")
        let hashB = CloudSyncAccountIdentity.hash(recordName: "_acct-stale-err-b")

        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()
        let transport = FakeCloudTransport(server: serverA, clientID: "mac", accountState: .available(accountHash: hashA))

        let fetchEntered = expectation(description: "Account A fetch started")
        let releaseFetch = U14Box<CheckedContinuation<Void, Never>?>(nil)
        await transport.setFetchHook {
            fetchEntered.fulfill()
            await withCheckedContinuation { cont in
                releaseFetch.mutate { $0 = cont }
            }
            // Simulate CloudKit throwing notAuthenticated instead of CancellationError when switched mid-fetch!
            throw CloudSyncTransportError(domain: "ck", code: CKError.notAuthenticated.rawValue, category: .notAuthenticated)
        }

        let service = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transport },
            pollInterval: .seconds(7200)
        )

        await service.setEnabled(true)
        await fulfillment(of: [fetchEntered], timeout: 5)

        // While Account A's fetch is suspended, switch to Account B.
        await transport.setAccountState(.available(accountHash: hashB), server: serverB)
        await service.handleAccountEvent(.switchAccounts(previousAccountHash: hashA, currentAccountHash: hashB))

        // Release Account A's suspended fetch so it throws notAuthenticated into the cancelled pass!
        releaseFetch.mutate { cont in
            cont?.resume()
            cont = nil
        }
        await service.waitForIdle()

        // Account B must remain active and unaffected!
        let activeAfterRace = await service.activeAccount()
        let statusAfterRace = await service.currentStatus()
        XCTAssertEqual(activeAfterRace, hashB, "Stale notAuthenticated from cancelled Account A pass must not sign out Account B")
        XCTAssertNil(statusAfterRace.waitReason)

        // New Account B meeting uploads cleanly.
        let (_, noteB) = try await recordAndProcess(
            in: mac,
            startedAt: Date(timeIntervalSince1970: 1_798_560_000),
            syncAccountHash: hashB,
            lines: [(nil, 0, 2, "Account B meeting after race")]
        )
        await service.recordingBecameReady(noteID: noteB)
        await service.waitForIdle()

        XCTAssertEqual(try mac.db.syncMeeting(noteB)?.stage, .synced)
        let serverBNames = await serverB.recordNames()
        XCTAssertEqual(serverBNames, [noteB.uuidString])
        await service.setEnabled(false)
    }

    /// Round 2 Finding: Disabling sync or receiving `CKAccountChanged` while verification fails with a
    /// network/temporary error must clear the prior confirmed in-memory account hash so new recordings
    /// never inherit the previous account on toggle-off -> switch -> toggle-on or notification retry.
    func testDisableReenableAndAccountChangedNetworkErrorClearPriorConfirmedAccountBinding() async throws {
        let mac = try await makeMac("r2-reverify-binding")
        defer { Task { try? await mac.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-r2-a")
        let hashB = CloudSyncAccountIdentity.hash(recordName: "_acct-r2-b")

        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()
        let transport = FakeCloudTransport(server: serverA, clientID: "mac", accountState: .available(accountHash: hashA))

        let publishedHashes = U14Box<[String?]>([])
        let service = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transport },
            pollInterval: .seconds(7200),
            retryBaseSeconds: 0.01,
            retryMaxSeconds: 0.05,
            sleep: { _ in try await Task.sleep(for: .seconds(7200)) },
            onStatusChange: { status in
                publishedHashes.mutate { $0.append(status.activeAccountHash) }
            }
        )

        // 1. Confirm Account A in the running service.
        await service.setEnabled(true)
        await service.waitForIdle()
        let confirmedA = await service.activeAccount()
        XCTAssertEqual(confirmedA, hashA)

        // 2. Disable sync, switch iCloud to Account B while disabled, then re-enable with a network error.
        await service.setEnabled(false)
        await service.waitForIdle()
        await transport.setAccountState(.available(accountHash: hashB), server: serverB)
        await transport.queueAccountErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.networkUnavailable.rawValue, category: .networkTransient)
        ])

        await service.setEnabled(true)
        await service.waitForIdle()

        // Prior Account A binding MUST NOT be exposed before Account B is verified!
        let activeDuringNetworkError = await service.activeAccount()
        let statusDuringNetworkError = await service.currentStatus()
        XCTAssertNil(activeDuringNetworkError, "Re-enabling after disable must clear prior confirmed account until re-verified")
        XCTAssertNil(statusDuringNetworkError.activeAccountHash)
        XCTAssertEqual(statusDuringNetworkError.waitReason, CloudSyncStatus.waitingForNetworkMessage)

        // Recording started during the unverified outage gets `pendingSyncAccountHash`, NEVER stale Account A.
        let (_, noteDuringToggleOutage) = try await recordAndProcess(
            in: mac,
            startedAt: Date(timeIntervalSince1970: 1_798_570_000),
            syncEligible: true,
            syncAccountHash: activeDuringNetworkError,
            lines: [(nil, 0, 2, "Recorded after re-enable before B verified")]
        )
        XCTAssertEqual(try mac.db.syncMeeting(noteDuringToggleOutage)?.accountHash, MeetDatabase.pendingSyncAccountHash)

        // 3. Network recovers and confirms Account B -> claims and uploads the recording to B once!
        await service.syncNow()
        await service.waitForIdle()
        let confirmedB = await service.activeAccount()
        XCTAssertEqual(confirmedB, hashB)
        XCTAssertEqual(try mac.db.syncMeeting(noteDuringToggleOutage)?.accountHash, hashB)
        XCTAssertEqual(try mac.db.syncMeeting(noteDuringToggleOutage)?.stage, .synced)

        // 4. While Account B is confirmed, CKAccountChanged fires while currentAccount() fails with a network error.
        await transport.queueAccountErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.networkFailure.rawValue, category: .networkTransient)
        ])
        await service.accountStatusDidChange()

        let activeAfterFailedAccountChange = await service.activeAccount()
        let statusAfterFailedAccountChange = await service.currentStatus()
        XCTAssertNil(activeAfterFailedAccountChange, "Unverified CKAccountChanged must clear prior confirmed account binding")
        XCTAssertNil(statusAfterFailedAccountChange.activeAccountHash)

        // 5. Returning to Account A must never upload the outage recording to Account A.
        await transport.setAccountState(.available(accountHash: hashA), server: serverA)
        await service.handleAccountEvent(.switchAccounts(previousAccountHash: hashB, currentAccountHash: hashA))
        await service.waitForIdle()

        let serverACount = await serverA.recordCount()
        let serverBNames = await serverB.recordNames()
        XCTAssertEqual(serverACount, 0)
        XCTAssertEqual(serverBNames, [noteDuringToggleOutage.uuidString])
        await service.setEnabled(false)
    }

    // MARK: - QA B1 Regressions: Always queue when toggle is on; bind once to first confirmed account

    /// B1 Scenario 1: Launch without network, record while offline, then account appears -> uploads once.
    func testB1LaunchWithoutNetworkQueuesRecordingAndUploadsOnceWhenAccountAppears() async throws {
        let mac = try await makeMac("b1-offline-launch")
        defer { Task { try? await mac.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-b1-offline")
        try mac.db.setSyncStateValue(Data(hashA.utf8), forKey: CloudSyncService.lastAccountHashKey)

        let serverA = FakeCloudServer()
        let transport = FakeCloudTransport(server: serverA, clientID: "mac", accountState: .available(accountHash: hashA))
        await transport.queueAccountErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.networkUnavailable.rawValue, category: .networkTransient)
        ])

        let clock = U14Box<Date>(Date(timeIntervalSince1970: 1_798_600_000))
        let networkGate = U14Box<CheckedContinuation<Void, Error>?>(nil)
        let retryScheduled = expectation(description: "offline retry scheduled")
        let retryFulfilled = U14Box<Bool>(false)

        let service = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transport },
            pollInterval: .seconds(7200),
            retryBaseSeconds: 1.0,
            retryMaxSeconds: 5.0,
            now: { clock.value },
            sleep: { duration in
                if duration >= .seconds(3600) {
                    try await Task.sleep(for: duration)
                } else {
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { cont in
                            var shouldFulfill = false
                            retryFulfilled.mutate {
                                if !$0 { $0 = true; shouldFulfill = true }
                            }
                            networkGate.mutate { $0 = cont }
                            if shouldFulfill { retryScheduled.fulfill() }
                        }
                    } onCancel: {
                        networkGate.mutate { cont in
                            cont?.resume(throwing: CancellationError())
                            cont = nil
                        }
                    }
                }
            }
        )

        await service.setEnabled(true, trigger: .startup)
        await fulfillment(of: [retryScheduled], timeout: 5)
        await service.waitForIdle()

        // Launch happened offline -> account not confirmed yet, but toggle is ON so recording queues as pending-account!
        let activeOffline = await service.activeAccount()
        XCTAssertNil(activeOffline)
        let (_, noteID) = try await recordAndProcess(
            in: mac,
            startedAt: Date(timeIntervalSince1970: 1_798_600_000),
            syncEligible: true,
            syncAccountHash: activeOffline,
            lines: [(nil, 0, 3, "Recorded offline after launch")]
        )
        XCTAssertEqual(try mac.db.syncMeeting(noteID)?.accountHash, MeetDatabase.pendingSyncAccountHash)
        XCTAssertEqual(try mac.db.syncMeeting(noteID)?.stage, .pending)

        // Network appears -> retry triggers past backoff -> confirms Account A, claims noteID, uploads once!
        clock.mutate { $0 = $0.addingTimeInterval(10) }
        networkGate.mutate { cont in
            cont?.resume()
            cont = nil
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while (try mac.db.syncMeeting(noteID)?.stage) != .synced && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        await service.waitForIdle()

        XCTAssertEqual(try mac.db.syncMeeting(noteID)?.accountHash, hashA)
        XCTAssertEqual(try mac.db.syncMeeting(noteID)?.stage, .synced)
        let serverNames = await serverA.recordNames()
        XCTAssertEqual(serverNames, [noteID.uuidString])

        // Further syncs never upload a second time.
        await service.syncNow()
        await service.waitForIdle()
        let saves = await transport.saveCalls.filter { $0.metadata.noteID == noteID }
        XCTAssertEqual(saves.filter { $0.metadata.audio.isEmpty }.count, 1)
        XCTAssertEqual(saves.count, 2)
        await service.setEnabled(false)
    }

    /// B1 Scenario 2: Toggle switched ON just before recording starts (via real MeetModel + MeetingRecording
    /// before account check finishes) -> queued immediately and uploads once when account confirms.
    func testB1ToggleOnJustBeforeRecordingQueuesViaMeetModelAndUploadsOnce() async throws {
        let mac = try await makeMac("b1-toggle-race")
        defer { Task { try? await mac.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-b1-toggle")
        let serverA = FakeCloudServer()
        let transport = FakeCloudTransport(server: serverA, clientID: "mac", accountState: .available(accountHash: hashA))
        // Hold the initial account check via a transient error so the toggle turns ON while account is still unconfirmed.
        await transport.queueAccountErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.networkUnavailable.rawValue, category: .networkTransient)
        ])

        let models = SpeechModels(inspect: { [] }, prepare: { _ in })
        let prefs = RecordingPreferences(defaults: mac.defaults)
        let recSettings = RecordingSettings(root: mac.dir, preferences: prefs, models: models)
        let controller = MeetingRecording(
            database: mac.db,
            settings: recSettings,
            request: {
                RecordingDevices(
                    microphones: [.init(id: 1, uid: "mic", name: "Test Mic")],
                    outputs: [],
                    microphoneAccess: .allowed,
                    macAccess: 0
                )
            },
            capture: { _, store, id in
                let writer = try await store.createRecording(id: id)
                _ = try await writer.accept([Int16](repeating: 300, count: 24_000), channel: .mic, startUS: 0)
                return B1TestCapture(writer: writer)
            }
        )

        let model = MeetModel(
            source: U14PlaudSource(),
            databaseResult: .success(mac.db),
            preferences: U14FeedPreferences(),
            recordings: controller,
            includeLiveRecordingSettings: false,
            defaults: mac.defaults,
            disablesBackgroundWork: true
        )
        let general = GeneralSettingsModel(defaults: mac.defaults, login: U14LoginController(), iCloudSyncAvailable: true)

        let clock = U14Box<Date>(Date(timeIntervalSince1970: 1_798_605_000))
        var capturedService: CloudSyncService?
        model.configureCloudSync(general, configuration: CloudSyncConfiguration(containerIdentifier: "iCloud.com.example.since")) { _, db, _, status, imported in
            let svc = CloudSyncService(
                database: db,
                recordingStore: { mac.store },
                transportFactory: { transport },
                pollInterval: .seconds(7200),
                retryBaseSeconds: 1.0,
                retryMaxSeconds: 5.0,
                now: { clock.value },
                sleep: { _ in try await Task.sleep(for: .seconds(7200)) },
                onStatusChange: status,
                onMeetingImported: imported
            )
            capturedService = svc
            return svc
        }
        let service = try XCTUnwrap(capturedService)

        let queue = ProcessingQueue(
            store: mac.store,
            transcribe: { track, _ in
                track.channel == .mic ? ([TimedWord(text: "Immediate call", span: Span(0, 1_000_000)!)], 0) : ([], 0)
            },
            diarize: { _, _, _ in [] },
            voiceNamingEnabled: false
        )
        let readyExp = expectation(description: "recording controller ready")
        let runTask = Task { await controller.run(store: mac.store, queue: queue) { readyExp.fulfill() } }
        await fulfillment(of: [readyExp], timeout: 5)

        // Flip toggle ON and immediately start recording before account check completes!
        // Real MeetModel.wireRecordingCloudSync must report isSyncEnabled == true even while syncAccountHash == nil.
        general.iCloudSyncEnabled = true
        XCTAssertTrue(controller.isSyncEnabled(), "B1: MeetModel.wireRecordingCloudSync must queue when toggle is ON even before account confirms")
        XCTAssertNil(controller.syncAccountHash())
        let startedRec = await controller.start(at: Date(timeIntervalSince1970: 1_798_605_000), callApp: "Zoom") { nil }
        let recID = try XCTUnwrap(startedRec)
        let noteID = RecordingNote.id(recID)
        _ = await controller.stop()
        try await queue.process(meeting: recID)
        try await controller.reconcile(recID, in: mac.store)

        XCTAssertEqual(try mac.db.syncMeeting(noteID)?.accountHash, MeetDatabase.pendingSyncAccountHash)

        // Now account check completes past backoff -> claims and uploads once!
        clock.mutate { $0 = $0.addingTimeInterval(10) }
        await service.syncNow()
        await service.waitForIdle()

        XCTAssertEqual(try mac.db.syncMeeting(noteID)?.accountHash, hashA)
        XCTAssertEqual(try mac.db.syncMeeting(noteID)?.stage, .synced)
        let serverNames = await serverA.recordNames()
        XCTAssertEqual(serverNames, [noteID.uuidString])

        runTask.cancel()
        await runTask.value
        general.iCloudSyncEnabled = false
    }

    /// B1 Scenario 3: Recording started while signed out with toggle ON queues as pending-account,
    /// binds once to the first account signed into, uploads once, and never moves to a second account.
    func testB1SignedOutWhileRecordingQueuesAndUploadsOnceAfterSignIn() async throws {
        let mac = try await makeMac("b1-signed-out")
        defer { Task { try? await mac.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-b1-out-a")
        let hashB = CloudSyncAccountIdentity.hash(recordName: "_acct-b1-out-b")
        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()
        let transport = FakeCloudTransport(server: serverA, clientID: "mac", accountState: .signedOut)

        let service = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transport },
            pollInterval: .seconds(7200)
        )
        await service.setEnabled(true)
        await service.waitForIdle()
        let statusOut = await service.currentStatus()
        XCTAssertEqual(statusOut.waitReason, CloudSyncStatus.signInRequiredMessage)

        // Record while signed out (toggle ON) -> stored as pending-account, not uploaded yet.
        let (_, noteID) = try await recordAndProcess(
            in: mac,
            startedAt: Date(timeIntervalSince1970: 1_798_610_000),
            syncEligible: true,
            syncAccountHash: nil,
            lines: [(nil, 0, 2, "Recorded while signed out")]
        )
        await service.recordingBecameReady(noteID: noteID)
        await service.waitForIdle()
        XCTAssertEqual(try mac.db.syncMeeting(noteID)?.accountHash, MeetDatabase.pendingSyncAccountHash)
        let countWhileOut = await serverA.recordCount()
        XCTAssertEqual(countWhileOut, 0)

        // Sign in to Account A -> claims the meeting once and uploads once!
        await transport.setAccountState(.available(accountHash: hashA), server: serverA)
        await service.handleAccountEvent(.signIn(accountHash: hashA))
        await service.waitForIdle()

        XCTAssertEqual(try mac.db.syncMeeting(noteID)?.accountHash, hashA)
        XCTAssertEqual(try mac.db.syncMeeting(noteID)?.stage, .synced)
        let serverANames = await serverA.recordNames()
        XCTAssertEqual(serverANames, [noteID.uuidString])

        // Switching later to Account B must NEVER move this meeting to Account B.
        await transport.setAccountState(.available(accountHash: hashB), server: serverB)
        await service.handleAccountEvent(.switchAccounts(previousAccountHash: hashA, currentAccountHash: hashB))
        await service.waitForIdle()
        let serverBCount = await serverB.recordCount()
        XCTAssertEqual(serverBCount, 0)
        let saves = await transport.saveCalls.filter { $0.metadata.noteID == noteID }
        XCTAssertEqual(saves.filter { $0.metadata.audio.isEmpty }.count, 1)
        XCTAssertEqual(saves.count, 2)
        await service.setEnabled(false)
    }

    /// B1 Scenario 4: App restarts between unconfirmed recording and account confirmation ->
    /// `pendingSyncAccountHash` survives restart, binds once to the confirmed account, and uploads once.
    func testB1RestartBetweenRecordingAndConfirmationPreservesPendingAccountAndUploadsOnce() async throws {
        let mac = try await makeMac("b1-restart-pending")
        defer { Task { try? await mac.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-b1-restart")
        let serverA = FakeCloudServer()

        // Session 1: Offline launch, recording starts while account is unconfirmed, then app quits.
        let transport1 = FakeCloudTransport(server: serverA, clientID: "mac-s1", accountState: .temporarilyUnavailable)
        let service1 = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transport1 },
            pollInterval: .seconds(7200),
            sleep: { _ in try await Task.sleep(for: .seconds(7200)) }
        )
        await service1.setEnabled(true, trigger: .startup)
        await service1.waitForIdle()

        let (_, noteID) = try await recordAndProcess(
            in: mac,
            startedAt: Date(timeIntervalSince1970: 1_798_615_000),
            syncEligible: true,
            syncAccountHash: nil,
            lines: [(nil, 0, 2, "Recorded before app restart")]
        )
        XCTAssertEqual(try mac.db.syncMeeting(noteID)?.accountHash, MeetDatabase.pendingSyncAccountHash)
        await service1.setEnabled(false)
        await service1.waitForIdle()

        // Session 2: App restarts (fresh database handle & service) after network returns -> claims and uploads once!
        let reopenedDB = try MeetDatabase(url: mac.dir.appending(path: "meet.sqlite"))
        XCTAssertEqual(try reopenedDB.syncMeeting(noteID)?.accountHash, MeetDatabase.pendingSyncAccountHash)

        let transport2 = FakeCloudTransport(server: serverA, clientID: "mac-s2", accountState: .available(accountHash: hashA))
        let service2 = CloudSyncService(
            database: reopenedDB,
            recordingStore: { mac.store },
            transportFactory: { transport2 },
            pollInterval: .seconds(7200)
        )
        await service2.setEnabled(true, trigger: .startup)
        await service2.waitForIdle()

        XCTAssertEqual(try reopenedDB.syncMeeting(noteID)?.accountHash, hashA)
        XCTAssertEqual(try reopenedDB.syncMeeting(noteID)?.stage, .synced)
        let serverANames = await serverA.recordNames()
        XCTAssertEqual(serverANames, [noteID.uuidString])
        let saves = await transport2.saveCalls.filter { $0.metadata.noteID == noteID }
        XCTAssertEqual(saves.filter { $0.metadata.audio.isEmpty }.count, 1)
        XCTAssertEqual(saves.count, 2)
        await service2.setEnabled(false)
    }

    /// B1 Scenario 5: Account A ran and closed, Mac switched to Account B, initial check fails on launch,
    /// new recording starts, then Account B is confirmed -> new recording goes to B (never A) and A's
    /// earlier meeting stays in A (never moves to B).
    func testB1AccountAClosedThenBSignedInCheckFailsAtFirstRecordsThenBConfirmedUploadsToBNotA() async throws {
        let mac = try await makeMac("b1-a-closed-b-outage")
        defer { Task { try? await mac.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-b1-5-a")
        let hashB = CloudSyncAccountIdentity.hash(recordName: "_acct-b1-5-b")
        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()

        // 1. Session 1: Account A is signed in, records and syncs Meeting A, then app closes.
        let transportA = FakeCloudTransport(server: serverA, clientID: "mac-a", accountState: .available(accountHash: hashA))
        let serviceA = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transportA },
            pollInterval: .seconds(7200)
        )
        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()

        let activeA = await serviceA.activeAccount()
        XCTAssertEqual(activeA, hashA)
        let (_, noteA) = try await recordAndProcess(
            in: mac,
            startedAt: Date(timeIntervalSince1970: 1_798_620_000),
            syncEligible: true,
            syncAccountHash: activeA,
            lines: [(nil, 0, 2, "Meeting recorded under Account A")]
        )
        await serviceA.recordingBecameReady(noteID: noteA)
        await serviceA.waitForIdle()
        XCTAssertEqual(try mac.db.syncMeeting(noteA)?.accountHash, hashA)
        XCTAssertEqual(try mac.db.syncMeeting(noteA)?.stage, .synced)
        let serverABeforeClose = await serverA.recordNames()
        XCTAssertEqual(serverABeforeClose, [noteA.uuidString])

        // App closes.
        await serviceA.setEnabled(false)
        await serviceA.waitForIdle()

        // 2. While closed, user signs into Account B. App relaunches with toggle ON,
        //    but initial account check fails with a transient error.
        let clock = U14Box<Date>(Date(timeIntervalSince1970: 1_798_625_000))
        let reopenedDB = try MeetDatabase(url: mac.dir.appending(path: "meet.sqlite"))
        let transportB = FakeCloudTransport(server: serverB, clientID: "mac-b", accountState: .available(accountHash: hashB))
        await transportB.queueAccountErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.networkUnavailable.rawValue, category: .networkTransient)
        ])

        let serviceB = CloudSyncService(
            database: reopenedDB,
            recordingStore: { mac.store },
            transportFactory: { transportB },
            pollInterval: .seconds(7200),
            retryBaseSeconds: 1.0,
            retryMaxSeconds: 5.0,
            now: { clock.value },
            sleep: { _ in try await Task.sleep(for: .seconds(7200)) }
        )
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()

        let activeDuringFailure = await serviceB.activeAccount()
        XCTAssertNil(activeDuringFailure, "Account must remain unconfirmed while initial check fails")

        // 3. New recording starts during initial outage -> stored as pending-account (NOT Account A!).
        let (_, noteB) = try await recordAndProcess(
            in: MacRig(dir: mac.dir, db: reopenedDB, store: mac.store, defaults: mac.defaults, suiteName: mac.suiteName, localCallsRoot: mac.localCallsRoot),
            startedAt: Date(timeIntervalSince1970: 1_798_625_500),
            syncEligible: true,
            syncAccountHash: activeDuringFailure,
            lines: [(nil, 0, 2, "Meeting recorded under Account B during initial check failure")]
        )
        XCTAssertEqual(try reopenedDB.syncMeeting(noteB)?.accountHash, MeetDatabase.pendingSyncAccountHash)

        // 4. Account B is now confirmed -> claims noteB and uploads it to Server B once (never to Server A),
        //    while noteA remains bound to Account A and never uploads to Server B.
        clock.mutate { $0 = $0.addingTimeInterval(10) }
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        XCTAssertEqual(try reopenedDB.syncMeeting(noteB)?.accountHash, hashB)
        XCTAssertEqual(try reopenedDB.syncMeeting(noteB)?.stage, .synced)
        XCTAssertEqual(try reopenedDB.syncMeeting(noteA)?.accountHash, hashA)

        let serverANames = await serverA.recordNames()
        let serverBNames = await serverB.recordNames()
        XCTAssertEqual(serverANames, [noteA.uuidString], "noteB must never go to Account A")
        XCTAssertEqual(serverBNames, [noteB.uuidString], "noteB must go to Account B, and noteA must never move to Account B")

        let savesB = await transportB.saveCalls.filter { $0.metadata.noteID == noteB }
        XCTAssertEqual(savesB.filter { $0.metadata.audio.isEmpty }.count, 1)
        XCTAssertEqual(savesB.count, 2)

        // Even if the user later returns to Account A, noteB never moves to A.
        await transportB.setAccountState(.available(accountHash: hashA), server: serverA)
        await serviceB.handleAccountEvent(.switchAccounts(previousAccountHash: hashB, currentAccountHash: hashA))
        await serviceB.waitForIdle()
        let serverAAfterReturn = await serverA.recordNames()
        XCTAssertEqual(serverAAfterReturn, [noteA.uuidString])
        await serviceB.setEnabled(false)
    }

    // MARK: - Audio + Account Isolation & Cancellation

    /// Audio upload queues must ignore empty and `pending-account` rows, and claiming a pending row
    /// makes its audio uploadable for that confirmed account only.
    func testAudioUploadQueueIgnoresEmptyAndPendingAccountUntilClaimedBySingleAccount() async throws {
        let mac = try await makeMac("audio-queue-acct")
        defer { Task { try? await mac.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-audio-q-a")
        let hashB = CloudSyncAccountIdentity.hash(recordName: "_acct-audio-q-b")

        let (_, noteLegacy) = try await recordAndProcess(
            in: mac,
            startedAt: Date(timeIntervalSince1970: 1_798_630_000),
            syncEligible: true,
            syncAccountHash: nil,
            lines: [(nil, 0, 2, "Legacy empty hash audio")]
        )
        let (_, notePending) = try await recordAndProcess(
            in: mac,
            startedAt: Date(timeIntervalSince1970: 1_798_630_100),
            syncEligible: true,
            syncAccountHash: nil,
            lines: [(nil, 0, 2, "Pending account audio")]
        )
        let (_, noteAcctA) = try await recordAndProcess(
            in: mac,
            startedAt: Date(timeIntervalSince1970: 1_798_630_200),
            syncEligible: true,
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Account A audio")]
        )

        // Move all 3 rows into `audioPending` with distinct accountHash states (`""`, `pending-account`, `hashA`).
        try await mac.db.writer.write { db in
            try db.execute(
                sql: "UPDATE syncMeetings SET accountHash = '', stage = 'audioPending' WHERE noteID = ?",
                arguments: [noteLegacy.uuidString]
            )
            try db.execute(
                sql: "UPDATE syncMeetings SET stage = 'audioPending' WHERE noteID IN (?, ?)",
                arguments: [notePending.uuidString, noteAcctA.uuidString]
            )
        }

        // Empty and sentinel queries return nothing; Account A sees only its own row; Account B sees nothing yet.
        let emptyQueue = try await mac.db.pendingAudioUploadSyncMeetings(accountHash: "")
        let sentinelQueue = try await mac.db.pendingAudioUploadSyncMeetings(accountHash: MeetDatabase.pendingSyncAccountHash)
        let queueA = try await mac.db.pendingAudioUploadSyncMeetings(accountHash: hashA)
        let queueBBefore = try await mac.db.pendingAudioUploadSyncMeetings(accountHash: hashB)
        XCTAssertTrue(emptyQueue.isEmpty)
        XCTAssertTrue(sentinelQueue.isEmpty)
        XCTAssertEqual(queueA.map(\.noteID), [noteAcctA])
        XCTAssertTrue(queueBBefore.isEmpty)

        // Confirm Account B: claims ONLY `pending-account` row and uploads ONLY its audio to Server B.
        let serverB = FakeCloudServer()
        let transportB = FakeCloudTransport(server: serverB, clientID: "mac-b", accountState: .available(accountHash: hashB))
        let serviceB = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transportB },
            pollInterval: .seconds(7200)
        )
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        XCTAssertEqual(try mac.db.syncMeeting(notePending)?.accountHash, hashB)
        XCTAssertEqual(try mac.db.syncMeeting(notePending)?.stage, .synced)
        XCTAssertEqual(try mac.db.syncMeeting(noteLegacy)?.accountHash, "")
        XCTAssertEqual(try mac.db.syncMeeting(noteLegacy)?.stage, .audioPending)
        XCTAssertEqual(try mac.db.syncMeeting(noteAcctA)?.accountHash, hashA)
        XCTAssertEqual(try mac.db.syncMeeting(noteAcctA)?.stage, .audioPending)

        let uploadedAudioNames = await serverB.audioRecordNames()
        XCTAssertEqual(uploadedAudioNames.count, 2, "Both mic and remote tracks of the claimed pending row must upload")
        XCTAssertTrue(uploadedAudioNames.allSatisfy { $0.hasPrefix(notePending.uuidString) },
                      "Only the claimed pending row's audio must upload to Account B")
        let queueAAfter = try await mac.db.pendingAudioUploadSyncMeetings(accountHash: hashA)
        XCTAssertEqual(queueAAfter.map(\.noteID), [noteAcctA], "Account A's pending audio must stay exclusively with Account A")

        await serviceB.setEnabled(false)
    }

    /// Sign-out and account switch must cancel in-flight audio uploads and downloads of the previous account,
    /// and never upload or download audio (background or on-demand) for a different account.
    func testSignOutAndAccountSwitchCancelInFlightAudioTransfersAndIsolateAudioDownloads() async throws {
        let macSender = try await makeMac("audio-acct-sender")
        let macLocal = try await makeMac("audio-acct-local")
        defer { Task { try? await macSender.close(); try? await macLocal.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_acct-audio-iso-a")
        let hashB = CloudSyncAccountIdentity.hash(recordName: "_acct-audio-iso-b")
        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()

        // 1. Mac Sender (Account A) uploads Meeting R (text + audio) to Server A.
        let (recRecvA, noteRecvA) = try await recordAndProcess(
            in: macSender,
            startedAt: Date(timeIntervalSince1970: 1_798_640_000),
            syncEligible: true,
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Remote Account A meeting with audio")]
        )
        let senderTransport = FakeCloudTransport(server: serverA, clientID: "sender-a", accountState: .available(accountHash: hashA))
        let senderService = CloudSyncService(
            database: macSender.db,
            recordingStore: { macSender.store },
            transportFactory: { senderTransport },
            pollInterval: .seconds(7200)
        )
        await senderService.setEnabled(true)
        await senderService.waitForIdle()
        await senderService.setEnabled(false)

        // 2. Mac Local (Account A) receives Meeting R text with low free space (< 1 GB) so its audio stays `.remote`.
        let freeSpace = U14Box<Int64>(100_000_000) // 100 MB -> defers automatic background download
        let localTransport = FakeCloudTransport(server: serverA, clientID: "local", accountState: .available(accountHash: hashA))
        let localService = CloudSyncService(
            database: macLocal.db,
            recordingStore: { macLocal.store },
            transportFactory: { localTransport },
            pollInterval: .seconds(7200),
            availableDiskBytes: { _ in freeSpace.value }
        )
        await localService.setEnabled(true)
        await localService.waitForIdle()
        XCTAssertEqual(try macLocal.db.syncMeeting(noteRecvA)?.accountHash, hashA)
        let initialRemoteState = try await macLocal.store.packedAudio(for: recRecvA, channel: .mic)?.state
        XCTAssertEqual(initialRemoteState, .remote)

        // 3. Part A: Sign-out mid-audio-upload cancels the in-flight Account A audio upload cleanly.
        let (recOwnA, noteOwnA) = try await recordAndProcess(
            in: macLocal,
            startedAt: Date(timeIntervalSince1970: 1_798_640_500),
            syncEligible: true,
            syncAccountHash: hashA,
            lines: [(nil, 0, 2, "Own Account A meeting cancelled on sign-out")]
        )
        let uploadEntered = expectation(description: "audio upload entered")
        let uploadWasCancelled = U14Box<Bool>(false)
        await localTransport.setSaveAudioHook { _ in
            uploadEntered.fulfill()
            do {
                try await Task.sleep(for: .seconds(30))
            } catch is CancellationError {
                uploadWasCancelled.mutate { $0 = true }
                throw CancellationError()
            }
        }
        await localService.recordingBecameReady(noteID: noteOwnA)
        await fulfillment(of: [uploadEntered], timeout: 5)

        await localTransport.setAccountState(.signedOut)
        await localService.handleAccountEvent(.signOut(previousAccountHash: hashA))
        await localService.waitForIdle()
        await localTransport.setSaveAudioHook(nil)

        XCTAssertTrue(uploadWasCancelled.value, "Sign-out must cancel in-flight audio upload of the previous account")
        let ownAVerifiedAfterSignOut = try await macLocal.store.packedAudio(for: recOwnA, channel: .mic)?.verifiedAt
        XCTAssertNil(ownAVerifiedAfterSignOut, "Cancelled upload must not mark audio verified")
        XCTAssertEqual(try macLocal.db.syncMeeting(noteOwnA)?.stage, .audioPending)

        // 4. Part B: Re-sign into Account A, start on-demand download for Meeting R, and switch to Account B mid-download.
        await localTransport.setAccountState(.available(accountHash: hashA), server: serverA)
        // Pause auto-upload of ownA while we test on-demand download cancellation on account switch.
        await localTransport.setSaveAudioHook { _ in try await Task.sleep(for: .seconds(30)) }
        let downloadEntered = expectation(description: "on-demand audio download entered")
        let downloadWasCancelled = U14Box<Bool>(false)
        await localTransport.setFetchAudioHook { _ in
            downloadEntered.fulfill()
            do {
                try await Task.sleep(for: .seconds(30))
            } catch is CancellationError {
                downloadWasCancelled.mutate { $0 = true }
                throw CancellationError()
            }
        }
        await localService.handleAccountEvent(.signIn(accountHash: hashA))
        let deadlineA = ContinuousClock.now + .seconds(5)
        while (await localService.activeAccount()) != hashA && ContinuousClock.now < deadlineA {
            try await Task.sleep(for: .milliseconds(10))
        }

        let downloadTask = Task {
            try await localService.downloadAudioOnDemand(recordingID: recRecvA, channel: .mic)
        }
        await fulfillment(of: [downloadEntered], timeout: 5)

        // Switch to Account B with plenty of disk space!
        freeSpace.mutate { $0 = 10_000_000_000 }
        await localTransport.setSaveAudioHook(nil)
        await localTransport.setAccountState(.available(accountHash: hashB), server: serverB)
        await localService.handleAccountEvent(.switchAccounts(previousAccountHash: hashA, currentAccountHash: hashB))

        do {
            try await downloadTask.value
            XCTFail("Account switch must cancel Account A's in-flight audio download")
        } catch {
            // Expected cancellation / audioNotDownloaded error
        }
        await localTransport.setFetchAudioHook(nil)
        await localService.waitForIdle()

        XCTAssertTrue(downloadWasCancelled.value, "Account switch must cancel in-flight audio download of previous account")
        let stateAfterSwitch = try await macLocal.store.packedAudio(for: recRecvA, channel: .mic)?.state
        XCTAssertEqual(stateAfterSwitch, .remote, "Cancelled Account A download must not install audio under Account B")

        // 5. Under Account B with 10 GB free space, sync must NEVER upload Account A's `.audioPending`
        //    own meeting to Server B and NEVER download Account A's received meeting from Server B.
        let saveAudioBeforeB = await localTransport.saveAudioCalls.count
        let fetchAudioBeforeB = await localTransport.fetchAudioCalls.count
        let baselineB = try await snapshotLocalData(of: macLocal)

        await localService.syncNow()
        await localService.waitForIdle()

        let saveAudioAfterB = await localTransport.saveAudioCalls.count
        let fetchAudioAfterB = await localTransport.fetchAudioCalls.count
        let serverBAudioCount = await serverB.audioCount()
        XCTAssertEqual(saveAudioAfterB, saveAudioBeforeB, "Account B must never upload Account A's audio")
        XCTAssertEqual(fetchAudioAfterB, fetchAudioBeforeB, "Account B must never background-download Account A's received audio")
        XCTAssertEqual(serverBAudioCount, 0)

        // On-demand download for Account A's meeting while signed into Account B must fail without calling transport.
        do {
            try await localService.downloadAudioOnDemand(recordingID: recRecvA, channel: .mic)
            XCTFail("On-demand download must reject meetings belonging to a different account")
        } catch MeetingAudioError.audioNotDownloaded {
            // Expected
        }
        let fetchAudioAfterOnDemand = await localTransport.fetchAudioCalls.count
        XCTAssertEqual(fetchAudioAfterOnDemand, fetchAudioBeforeB, "Rejected cross-account on-demand download must not call transport")

        let afterB = try await snapshotLocalData(of: macLocal)
        XCTAssertEqual(afterB, baselineB, "All local meetings, words, and audio files must stay intact")

        await localService.setEnabled(false)
    }
}

@MainActor
func waitForCloudSyncCondition(
    timeout: Duration = .seconds(5),
    pollInterval: Duration = .milliseconds(10),
    _ message: String = "Timed out waiting for sync condition",
    file: StaticString = #filePath,
    line: UInt = #line,
    condition: () async throws -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if try await condition() {
            return
        }
        try await Task.sleep(for: pollInterval)
    }
    if try await condition() {
        return
    }
    XCTFail(message, file: file, line: line)
}

private actor B1TestCapture: MeetingCapture {
    private let writer: MeetingRecorder
    init(writer: MeetingRecorder) { self.writer = writer }
    func meter() -> RecordingMeter { .init(elapsedUS: 1_000_000, paused: false, level: 0.2, warning: nil) }
    func pause() {}
    func resume() {}
    func stop() async throws -> StoredRecording { try await writer.close(endUS: 1_000_000) }
}

// MARK: - Test Doubles

@MainActor private final class U14LoginController: LoginItemController {
    var status: LoginItemStatus = .disabled
    func setEnabled(_ enabled: Bool) async throws { status = enabled ? .enabled : .disabled }
}

private final class U14FeedPreferences: FeedPreferences {
    var firstLaunch = Date(timeIntervalSince1970: 1_798_500_000)
    var lastSync: Date?
    var lastFullScan: Date?
    var automaticSync = false
    var hasConnected = false
    var plaudEnabled: Bool? = false
    var unreadableRecordings: [StoredUnreadableRecording] = []
}

private struct U14PlaudSource: PlaudSource {
    func authentication() async throws -> PlaudAuthentication { .notSignedIn }
    func signIn() async throws {}
    func recordings(_ request: PlaudListRequest) async throws -> PlaudRecordingsPage {
        PlaudRecordingsPage(data: [], page: request.page, pageSize: request.pageSize)
    }
    func transcript(recordingID: String, cursor: String?, limit: Int) async throws -> PlaudTranscriptPage {
        PlaudTranscriptPage(total: 0, offset: 0, limit: limit, nextCursor: nil, segments: [])
    }
}

private final class U14Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ initial: T) { storage = initial }
    var value: T { lock.withLock { storage } }
    func mutate(_ block: (inout T) -> Void) { lock.withLock { block(&storage) } }
}
