import AppKit
import Foundation
import GRDB
import PDFKit
import SwiftUI
import XCTest
import WhisprCore
@testable import WhisprAnalysis
@testable import WhisprMeetings
@testable import MeetKit

/// End-to-end tests for audio-less PLAUD card archive migration:
/// - AC1: PLAUD card appears on the second Mac with text, date, and speaker/participant names
/// - AC2: Shared PLAUD card on two Macs stays a single card; non-empty local edits remain on each Mac,
///        while empty fields are filled from the received copy (both fetch-first and upload-conflict paths)
/// - AC3: Card deleted on another Mac is never resurrected in iCloud (fetch, conflict, and local-edit paths),
///        and locally deleted cards do not reappear
/// - AC4: PLAUD cards upload one-by-one interleaved by date with audio archive meetings, after new meetings
/// - AC5: On the second Mac, the received PLAUD card renders with no playback button and no missing-audio error
@MainActor final class CloudSyncPlaudArchiveTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: "cloud-sync-plaud-\(UUID().uuidString)")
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

        func close() async throws {
            defaults.removePersistentDomain(forName: suiteName)
            try await store.close()
        }
    }

    private func makeMac(_ name: String) async throws -> MacRig {
        let dir = root.appending(path: name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try MeetDatabase(url: dir.appending(path: "meet.sqlite"))
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: dir.appending(path: "LocalCalls")))
        let suite = "cloud-sync-plaud-\(name)-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return MacRig(dir: dir, db: db, store: store, defaults: defaults, suiteName: suite)
    }

    private func makeCalendarEvent(
        externalID: String,
        title: String,
        start: Date,
        participants: [CalendarParticipant]
    ) -> CalendarEvent {
        CalendarEvent(
            calendarItemExternalID: externalID,
            occurrenceStart: start,
            calendarID: "cal-plaud",
            calendarTitle: "Work",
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
    }

    private func recordAndProcessTone(
        in rig: MacRig,
        title: String,
        startedAt: Date,
        syncEligible: Bool
    ) async throws -> UUID {
        let recordingID = UUID()
        let durationUS: Int64 = 2 * sec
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
                let text = track.channel == .mic ? "Opening line for \(title)" : "Reply line for \(title)"
                return ([TimedWord(text: text, span: Span(0, self.sec)!)], 0)
            },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(0, self.sec)!)] },
            voiceNamingEnabled: false
        )
        try await queue.process(meeting: recordingID)
        let run = try await rig.store.analysisRun(for: recordingID)

        let event = makeCalendarEvent(
            externalID: "cal-rec-\(recordingID.uuidString)",
            title: title,
            start: startedAt,
            participants: [
                CalendarParticipant(email: "nora.lin@example.test", name: "Nora Lin", declined: false, organizer: true),
                CalendarParticipant(email: "owen.park@example.test", name: "Owen Park", declined: false, organizer: false)
            ]
        )
        try await rig.db.beginRecording(
            recordingID,
            for: MeetMeeting(event: event),
            at: startedAt,
            callApp: "Zoom",
            syncEligible: syncEligible,
            syncAccountHash: syncEligible ? ArchiveFakeCloudTransport.defaultAccountHash : nil
        )
        try await rig.db.attachRecording(recordingID)
        let review = try await rig.store.review(run.key)
        let people = try await rig.db.writer.read { try MeetDatabase.recordingPeople($0) }
        let transcript = try await RecordingTranscript(review: review, names: people.names, showVoiceNames: true).text()
        try await rig.db.updateRecording(recordingID, status: .ready, seconds: 2, text: transcript)
        return RecordingNote.id(recordingID)
    }

    private func renderedPDFText<V: View>(_ view: V) throws -> String {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view).render { size, draw in
            var bounds = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
            context.beginPDFPage(nil)
            draw(context)
            context.endPDFPage()
            context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data)?.string)
    }

    private var didConfigureAccessibilityBridge = false

    private func enableAccessibilityBridge() {
        guard !didConfigureAccessibilityBridge else { return }
        didConfigureAccessibilityBridge = true
        let app = NSApplication.shared
        let previous = app.value(forKey: "accessibilityEnhancedUserInterface")
        app.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        addTeardownBlock {
            MainActor.assumeIsolated {
                if let previous {
                    NSApplication.shared.setValue(previous, forKey: "accessibilityEnhancedUserInterface")
                }
            }
        }
    }

    private func mountView<V: View>(_ view: V, width: CGFloat = 1150, height: CGFloat = 650) -> (NSWindow, NSHostingView<AnyView>) {
        enableAccessibilityBridge()
        return MeetUITestHelpers.makeWindow(
            rootView: AnyView(view.frame(width: width, height: height).environment(\.meetNativeControls, false)),
            width: width,
            height: height
        )
    }

    private func axObject(_ node: NSObject, _ selector: Selector) -> Any? {
        guard node.responds(to: selector) else { return nil }
        return node.perform(selector)?.takeUnretainedValue()
    }

    /// SwiftUI's `AccessibilityNode` implements AppKit's Objective-C `NSAccessibility` selectors
    /// without conforming to Swift's `NSAccessibilityProtocol`, so query selectors on `NSObject`.
    private func accessibilityStrings(in root: Any) -> [String] {
        var collected: [String] = []
        var visited = Set<ObjectIdentifier>()

        func walk(_ node: Any) {
            guard let obj = node as? NSObject else { return }
            let id = ObjectIdentifier(obj)
            guard visited.insert(id).inserted else { return }

            for selector in [
                #selector(NSAccessibilityProtocol.accessibilityLabel),
                #selector(NSAccessibilityProtocol.accessibilityTitle),
                #selector(NSAccessibilityProtocol.accessibilityHelp),
                #selector(NSAccessibilityProtocol.accessibilityValue)
            ] {
                if let text = axObject(obj, selector) as? String, !text.isEmpty {
                    collected.append(text)
                }
            }
            if let direct = axObject(obj, #selector(NSAccessibilityProtocol.accessibilityChildren)) as? [Any] {
                for child in direct { walk(child) }
            }
            if let nav = axObject(obj, #selector(NSAccessibilityProtocol.accessibilityChildrenInNavigationOrder)) as? [Any] {
                for child in nav { walk(child) }
            }
            if let view = obj as? NSView {
                for subview in view.subviews { walk(subview) }
            }
        }

        walk(root)
        return collected
    }

    private func hasPlaybackAccessibilityControl(in host: NSView) -> Bool {
        accessibilityStrings(in: host).contains { text in
            text.hasPrefix("Play at ")
                || text == "Stop playback"
                || text == "Play this line"
        }
    }

    // MARK: - AC1 & AC2: Two fictional databases with distinct and shared PLAUD cards

    func testTwoDatabasesWithDistinctAndSharedPlaudCardsConvergePreservingLocalEdits() async throws {
        let dirA = root.appending(path: "two-db-a")
        let dirB = root.appending(path: "two-db-b")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let dbA = try MeetDatabase(url: dirA.appending(path: "meet.sqlite"))
        let dbB = try MeetDatabase(url: dirB.appending(path: "meet.sqlite"))

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a", enforceConflicts: true)
        let transportB = ArchiveFakeCloudTransport(server: server, clientID: "mac-b", enforceConflicts: true)

        try dbA.setSyncStateValue(Data("writer-a".utf8), forKey: CloudSyncService.writerIDKey)
        try dbB.setSyncStateValue(Data("writer-b".utf8), forKey: CloudSyncService.writerIDKey)

        // 1. Distinct card only on Mac A: with transcript (speaker names), date, manual title, summary, and linked meeting participants.
        let dateOnlyA = Date(timeIntervalSince1970: 1_798_540_000)
        let onlyA = try XCTUnwrap(try dbA.save(
            recording: PlaudRecording(id: "plaud-only-a", name: "PLAUD Design Sync", start: dateOnlyA, duration: 900),
            transcript: "00:00 Maya Sato: Let us finalize the onboarding steps.\n00:18 Liam Brooks: Looks clear to me."
        ))
        try dbA.rename(onlyA.id, to: "Onboarding Steps Review")
        _ = try await dbA.setSummary(id: onlyA.id, markdown: "Agreed on 3 onboarding steps.")
        let eventOnlyA = makeCalendarEvent(
            externalID: "cal-plaud-only-a",
            title: "Onboarding Steps",
            start: dateOnlyA,
            participants: [
                CalendarParticipant(email: "maya.sato@example.test", name: "Maya Sato", declined: false, organizer: true),
                CalendarParticipant(email: "liam.brooks@example.test", name: "Liam Brooks", declined: false, organizer: false)
            ]
        )
        let meetingOnlyA = MeetMeeting(event: eventOnlyA)
        try await dbA.link(noteID: onlyA.id, to: eventOnlyA)

        // 2. Distinct card only on Mac B.
        let dateOnlyB = Date(timeIntervalSince1970: 1_798_535_000)
        let onlyB = try XCTUnwrap(try dbB.save(
            recording: PlaudRecording(id: "plaud-only-b", name: "Vendor Kickoff", start: dateOnlyB, duration: 600),
            transcript: "00:00 Owen Park: Welcome to the kickoff."
        ))

        // 3. Distinct card on Mac A with transcriptStatus == .none (finalized without transcript) + still-processing card (must wait).
        let dateNoneA = Date(timeIntervalSince1970: 1_798_532_000)
        let noneA = try XCTUnwrap(try dbA.save(
            recording: PlaudRecording(id: "plaud-none-a", name: "Untranscribed Note", start: dateNoneA, duration: 300),
            transcript: nil,
            empty: .notTranscribed
        ))
        _ = try await dbA.setSummary(id: noneA.id, markdown: "Manual summary without transcript")
        let processingA = try XCTUnwrap(try dbA.save(
            recording: PlaudRecording(id: "plaud-processing-a", name: "Still Transcribing", start: Date(timeIntervalSince1970: 1_798_531_000), duration: 120),
            transcript: nil,
            empty: .pending
        ))
        XCTAssertEqual(processingA.transcriptStatus, .processing)

        // 4. Shared card on BOTH Macs (fetch-first convergence):
        //    Mac A has manual title + transcript + calendar link with participant name; Mac B has local summary,
        //    empty manual title, empty transcript (.none), and empty local name for the participant email.
        let dateSharedFetch = Date(timeIntervalSince1970: 1_798_530_000)
        let sharedPlaud1 = try PlaudRecording(id: "plaud-shared-fetch", name: "Weekly Product Sync", start: dateSharedFetch, duration: 1200)
        let sharedFetchA = try XCTUnwrap(try dbA.save(
            recording: sharedPlaud1,
            transcript: "00:00 Clara Reed: Roadmap updates for January."
        ))
        try dbA.rename(sharedFetchA.id, to: "Roadmap Sync (Mac A)")
        let eventShared = makeCalendarEvent(
            externalID: "cal-shared-fetch",
            title: "Weekly Product Sync",
            start: dateSharedFetch,
            participants: [
                CalendarParticipant(email: "clara.reed@example.test", name: "Clara Reed", declined: false, organizer: true)
            ]
        )
        try await dbA.link(noteID: sharedFetchA.id, to: eventShared)

        let sharedFetchB = try XCTUnwrap(try dbB.save(recording: sharedPlaud1, transcript: nil, empty: .notTranscribed))
        XCTAssertEqual(sharedFetchA.id, sharedFetchB.id)
        XCTAssertEqual(sharedFetchA.id, MeetDatabase.noteID(for: "plaud-shared-fetch"))
        _ = try await dbB.setSummary(id: sharedFetchB.id, markdown: "Mac B local summary must stay")
        // Seed participant on Mac B with an empty display name so incoming name fills it.
        let claraID = MeetDatabase.personID(for: "clara.reed@example.test")
        try await dbB.writer.write { db in
            try db.execute(sql: """
                INSERT INTO people(id, email, name, createdAt, updatedAt)
                VALUES (?, 'clara.reed@example.test', '', '2026-12-20T00:00:00Z', '2026-12-20T00:00:00Z')
                """, arguments: [claraID.uuidString])
        }

        // 5. Shared card on BOTH Macs where BOTH have non-empty edits on conflicting fields and empty fields on others:
        //    Mac A has manual title "Title A", summary "Summary A", transcript status .none.
        //    Mac B has manual title "Title B", empty summary row "", full transcript "00:00 David Cho: Local B transcript".
        let dateSharedBoth = Date(timeIntervalSince1970: 1_798_528_000)
        let sharedPlaud2 = try PlaudRecording(id: "plaud-shared-both", name: "Quarterly Review", start: dateSharedBoth, duration: 1500)
        let sharedBothA = try XCTUnwrap(try dbA.save(recording: sharedPlaud2, transcript: nil, empty: .notTranscribed))
        try dbA.rename(sharedBothA.id, to: "Title A")
        _ = try await dbA.setSummary(id: sharedBothA.id, markdown: "Summary A")

        let sharedBothB = try XCTUnwrap(try dbB.save(
            recording: sharedPlaud2,
            transcript: "00:00 David Cho: Local B transcript"
        ))
        try dbB.rename(sharedBothB.id, to: "Title B")
        _ = try await dbB.setSummary(id: sharedBothB.id, markdown: "   ")

        let serviceA = CloudSyncService(
            database: dbA,
            recordingStore: { nil },
            expectsRecordingStore: false,
            transportFactory: { transportA },
            pollInterval: .seconds(3600)
        )
        let serviceB = CloudSyncService(
            database: dbB,
            recordingStore: { nil },
            expectsRecordingStore: false,
            transportFactory: { transportB },
            pollInterval: .seconds(3600)
        )

        // Mac A syncs first -> uploads onlyA, noneA, sharedFetch, sharedBoth (NOT processingA).
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        let serverOnlyA = await server.record(named: onlyA.id.uuidString)
        let serverNoneA = await server.record(named: noneA.id.uuidString)
        let serverProcessingA = await server.record(named: processingA.id.uuidString)
        XCTAssertEqual(serverOnlyA?.metadata?.audio, [])
        XCTAssertEqual(serverNoneA?.metadata?.audio, [])
        XCTAssertNil(serverProcessingA, "Processing PLAUD cards must not migrate yet")

        // Mac B syncs -> fetches Mac A's cards, merges shared ones, and uploads onlyB.
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        // Mac A fetches onlyB from Mac B.
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // AC1: Distinct cards appear on the opposite Mac with text, date, and names.
        let onlyAOnB = try XCTUnwrap(try dbB.note(onlyA.id))
        XCTAssertEqual(onlyAOnB.id, MeetDatabase.noteID(for: "plaud-only-a"))
        XCTAssertEqual(onlyAOnB.title, "Onboarding Steps Review")
        XCTAssertEqual(onlyAOnB.start, onlyA.start)
        XCTAssertEqual(onlyAOnB.transcript, onlyA.transcript)
        XCTAssertEqual(try dbB.summary(onlyA.id)?.body, "Agreed on 3 onboarding steps.")
        let snapshotB = try dbB.meetingSnapshot()
        let linkedOnlyA = try XCTUnwrap(snapshotB.meetings.first(where: { $0.id == meetingOnlyA.id }))
        XCTAssertEqual(Set(linkedOnlyA.attendees), Set(["Maya Sato", "Liam Brooks"]))

        let noneAOnB = try XCTUnwrap(try dbB.note(noneA.id))
        XCTAssertEqual(noneAOnB.transcriptStatus, .none)
        XCTAssertEqual(try dbB.summary(noneA.id)?.body, "Manual summary without transcript")

        let onlyBOnA = try XCTUnwrap(try dbA.note(onlyB.id))
        XCTAssertEqual(onlyBOnA.title, "Vendor Kickoff")
        XCTAssertEqual(onlyBOnA.start, onlyB.start)
        XCTAssertEqual(onlyBOnA.transcript, onlyB.transcript)

        // AC2: Each shared card stays a SINGLE card on both Macs; non-empty local edits preserved, empty fields filled.
        let notesA = try dbA.notes()
        let notesB = try dbB.notes()
        XCTAssertEqual(notesA.filter { $0.plaudID == "plaud-shared-fetch" }.count, 1)
        XCTAssertEqual(notesB.filter { $0.plaudID == "plaud-shared-fetch" }.count, 1)
        XCTAssertEqual(notesA.filter { $0.plaudID == "plaud-shared-both" }.count, 1)
        XCTAssertEqual(notesB.filter { $0.plaudID == "plaud-shared-both" }.count, 1)

        // sharedFetch on Mac B: empty title/transcript/calendar/person-name filled; non-empty local summary preserved.
        let mergedFetchB = try XCTUnwrap(try dbB.note(sharedFetchA.id))
        XCTAssertEqual(mergedFetchB.title, "Roadmap Sync (Mac A)")
        XCTAssertEqual(mergedFetchB.transcriptStatus, .ready)
        XCTAssertEqual(mergedFetchB.transcript, "00:00 Clara Reed: Roadmap updates for January.")
        XCTAssertEqual(try dbB.summary(sharedFetchA.id)?.body, "Mac B local summary must stay")
        let claraNameOnB = try await dbB.writer.read { db in
            try String.fetchOne(db, sql: "SELECT name FROM people WHERE id = ?", arguments: [claraID.uuidString])
        }
        XCTAssertEqual(claraNameOnB, "Clara Reed")

        // sharedFetch on Mac A: untouched local edits preserved.
        XCTAssertEqual(try dbA.note(sharedFetchA.id)?.title, "Roadmap Sync (Mac A)")

        // sharedBoth on Mac B: non-empty local title & transcript preserved; empty summary filled from Mac A.
        let mergedBothB = try XCTUnwrap(try dbB.note(sharedBothA.id))
        XCTAssertEqual(mergedBothB.title, "Title B")
        XCTAssertEqual(mergedBothB.transcriptStatus, .ready)
        XCTAssertEqual(mergedBothB.transcript, "00:00 David Cho: Local B transcript")
        XCTAssertEqual(try dbB.summary(sharedBothA.id)?.body, "Summary A")

        // sharedBoth on Mac A: non-empty local title & summary preserved; server record belongs to writer-a.
        XCTAssertEqual(try dbA.note(sharedBothA.id)?.title, "Title A")
        XCTAssertEqual(try dbA.summary(sharedBothA.id)?.body, "Summary A")
        let serverSharedBoth = await server.record(named: sharedBothA.id.uuidString)
        XCTAssertEqual(serverSharedBoth?.metadata?.writer, "writer-a")
        XCTAssertEqual(serverSharedBoth?.metadata?.revision, 1)

        // Repeat pass makes zero extra saves on either Mac.
        let savesA = await transportA.saveCalls.count
        let savesB = await transportB.saveCalls.count
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        let savesAAfter = await transportA.saveCalls.count
        let savesBAfter = await transportB.saveCalls.count
        XCTAssertEqual(savesAAfter, savesA)
        XCTAssertEqual(savesBAfter, savesB)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - AC2 & U9: Concurrent upload conflict (inline & omitted CKAsset content) never overwrites server

    func testSharedPlaudCardUploadConflictAdoptsForeignRecordWithoutOverwritingServer() async throws {
        for omitContent in [false, true] {
            let suffix = omitContent ? "omitted" : "inline"
            let dirA = root.appending(path: "conflict-\(suffix)-a")
            let dirB = root.appending(path: "conflict-\(suffix)-b")
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
            let dbA = try MeetDatabase(url: dirA.appending(path: "meet.sqlite"))
            let dbB = try MeetDatabase(url: dirB.appending(path: "meet.sqlite"))

            let server = ArchiveFakeCloudServer()
            let transportA = ArchiveFakeCloudTransport(server: server, clientID: "a-\(suffix)", enforceConflicts: true)
            let transportB = ArchiveFakeCloudTransport(
                server: server,
                clientID: "b-\(suffix)",
                enforceConflicts: true,
                omitContentOnConflict: omitContent
            )
            try dbA.setSyncStateValue(Data("writer-a".utf8), forKey: CloudSyncService.writerIDKey)
            try dbB.setSyncStateValue(Data("writer-b".utf8), forKey: CloudSyncService.writerIDKey)

            let date = Date(timeIntervalSince1970: 1_798_545_000)
            let sharedPlaud = try PlaudRecording(id: "plaud-race-\(suffix)", name: "Race Card", start: date, duration: 480)
            let noteA = try XCTUnwrap(try dbA.save(recording: sharedPlaud, transcript: "00:00 Nora: Server text from A"))
            try dbA.rename(noteA.id, to: "Server Title A")
            _ = try await dbA.setSummary(id: noteA.id, markdown: "Server Summary A")

            let noteB = try XCTUnwrap(try dbB.save(recording: sharedPlaud, transcript: nil, empty: .notTranscribed))
            try dbB.rename(noteB.id, to: "Local Title B")

            let serviceA = CloudSyncService(
                database: dbA, recordingStore: { nil }, expectsRecordingStore: false,
                transportFactory: { transportA }, pollInterval: .seconds(3600)
            )
            await serviceA.setEnabled(true)
            await serviceA.waitForIdle()

            // Advance transportB's cursor past Mac A's upload so Mac B hits a real server conflict during archive upload.
            await transportB.seedCursorToLatest()

            let serviceB = CloudSyncService(
                database: dbB, recordingStore: { nil }, expectsRecordingStore: false,
                transportFactory: { transportB }, pollInterval: .seconds(3600)
            )
            await serviceB.setEnabled(true)
            await serviceB.waitForIdle()

            // U9: Server record belongs to writer-a at rev 1 with empty audio (never overwritten by Mac B).
            let serverRec = await server.record(named: noteA.id.uuidString)
            XCTAssertEqual(serverRec?.metadata?.writer, "writer-a")
            XCTAssertEqual(serverRec?.metadata?.revision, 1)
            XCTAssertEqual(serverRec?.metadata?.audio, [])

            // AC2: Mac B keeps its non-empty manual title and fills its empty transcript & summary from Mac A.
            let afterB = try XCTUnwrap(try dbB.note(noteB.id))
            XCTAssertEqual(afterB.title, "Local Title B")
            XCTAssertEqual(afterB.transcriptStatus, .ready)
            XCTAssertEqual(afterB.transcript, "00:00 Nora: Server text from A")
            XCTAssertEqual(try dbB.summary(noteB.id)?.body, "Server Summary A")

            // Mac B adopted as `.received` & `.synced`; later local edits or repeat syncs never overwrite server.
            let syncB = try XCTUnwrap(try dbB.syncMeeting(noteB.id))
            XCTAssertEqual(syncB.origin, .received)
            XCTAssertEqual(syncB.stage, .synced)
            XCTAssertEqual(syncB.writer, "writer-a")

            let savesBefore = await transportB.saveCalls.count
            try dbB.rename(noteB.id, to: "Edited Again On B")
            await serviceB.syncNow()
            await serviceB.waitForIdle()
            let savesAfter = await transportB.saveCalls.count
            let serverRecAfter = await server.record(named: noteA.id.uuidString)
            XCTAssertEqual(savesAfter, savesBefore)
            XCTAssertEqual(serverRecAfter?.metadata?.writer, "writer-a")

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }
    }

    // MARK: - AC3: Card deleted on another Mac never returns to iCloud

    func testPlaudCardDeletedOnAnotherMacNeverResurrectsInICloud() async throws {
        let dirA = root.appending(path: "del-a")
        let dirB = root.appending(path: "del-b")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let dbA = try MeetDatabase(url: dirA.appending(path: "meet.sqlite"))
        let dbB = try MeetDatabase(url: dirB.appending(path: "meet.sqlite"))

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a", enforceConflicts: true)
        let transportB = ArchiveFakeCloudTransport(server: server, clientID: "mac-b", enforceConflicts: true)
        try dbA.setSyncStateValue(Data("writer-a".utf8), forKey: CloudSyncService.writerIDKey)
        try dbB.setSyncStateValue(Data("writer-b".utf8), forKey: CloudSyncService.writerIDKey)

        // 1. Card deleted on another Mac (tombstone in iCloud), discovered by Mac A on fetch.
        let fetchDeleted = try XCTUnwrap(try dbA.save(
            recording: PlaudRecording(id: "plaud-del-fetch", name: "Deleted Remotely Fetch", start: Date(timeIntervalSince1970: 1_798_550_000), duration: 300),
            transcript: "00:00 Nora: Local copy on A"
        ))
        let tombstoneFetch = SyncMeetingPackage.tombstone(
            noteID: fetchDeleted.id, revision: 2, writer: "writer-b",
            baseRevision: 1, baseWriter: "writer-b", deletedAt: Date(timeIntervalSince1970: 1_798_555_000)
        )
        await server.put(CloudSyncIncomingRecord(
            recordName: fetchDeleted.id.uuidString, recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName, metadata: tombstoneFetch.metadata,
            compressedContent: nil, serverRecordArchive: Data("tombstone-fetch".utf8)
        ))

        // 2. Card deleted locally on Mac B (`deletedPlaudIDs`): Mac A uploads it, Mac B must NOT resurrect it locally.
        let localDeletedPlaud = try PlaudRecording(
            id: "plaud-del-local-b", name: "Deleted Locally On B",
            start: Date(timeIntervalSince1970: 1_798_546_000), duration: 240
        )
        let localDeletedOnA = try XCTUnwrap(try dbA.save(recording: localDeletedPlaud, transcript: "00:00 Maya: Present on A"))
        let localDeletedOnB = try XCTUnwrap(try dbB.save(recording: localDeletedPlaud, transcript: "00:00 Maya: Present on B"))
        try await dbB.delete(localDeletedOnB)
        XCTAssertNil(try dbB.note(localDeletedOnB.id))

        let clock = ArchiveLockedBox<Date>(Date(timeIntervalSince1970: 1_798_560_000))
        let serviceA = CloudSyncService(
            database: dbA, recordingStore: { nil }, expectsRecordingStore: false,
            transportFactory: { transportA }, pollInterval: .seconds(3600),
            editCoalesceSeconds: 0, now: { clock.value }
        )

        // First run: Mac A fetches tombstone #1, uploads localDeletedOnA.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        // 3. Card deleted on another Mac (tombstone in iCloud), discovered by Mac A on upload conflict.
        let conflictCard = try XCTUnwrap(try dbA.save(
            recording: PlaudRecording(id: "plaud-del-conflict-2", name: "Conflict Tombstone Card", start: Date(timeIntervalSince1970: 1_798_549_000), duration: 300),
            transcript: "00:00 Liam: Race with remote delete"
        ))
        let tombstoneRace = SyncMeetingPackage.tombstone(
            noteID: conflictCard.id, revision: 3, writer: "writer-b",
            baseRevision: 2, baseWriter: "writer-b", deletedAt: Date(timeIntervalSince1970: 1_798_557_000)
        )
        await server.put(CloudSyncIncomingRecord(
            recordName: conflictCard.id.uuidString, recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName, metadata: tombstoneRace.metadata,
            compressedContent: nil, serverRecordArchive: Data("tombstone-race".utf8)
        ))
        await transportA.seedCursorToLatest()

        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // AC3 & U9: Both tombstones remain deleted in iCloud, while Mac A keeps its local cards intact.
        let serverFetch = await server.record(named: fetchDeleted.id.uuidString)
        XCTAssertNotNil(serverFetch?.metadata?.deletedAt)
        XCTAssertEqual(serverFetch?.metadata?.revision, 2)
        XCTAssertNotNil(try dbA.note(fetchDeleted.id))

        let serverRace = await server.record(named: conflictCard.id.uuidString)
        XCTAssertNotNil(serverRace?.metadata?.deletedAt)
        XCTAssertEqual(serverRace?.metadata?.revision, 3)
        XCTAssertNotNil(try dbA.note(conflictCard.id))

        // Even after local edits on Mac A to tombstoned cards, they MUST NOT resurrect in iCloud!
        let savesBeforeEdit = await transportA.saveCalls.count
        try dbA.rename(fetchDeleted.id, to: "Renamed Locally After Remote Delete")
        _ = try await dbA.setSummary(id: conflictCard.id, markdown: "Summary added locally after remote delete")
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        let savesAfterEdit = await transportA.saveCalls.count
        let serverFetchAfter = await server.record(named: fetchDeleted.id.uuidString)
        let serverRaceAfter = await server.record(named: conflictCard.id.uuidString)
        XCTAssertEqual(savesAfterEdit, savesBeforeEdit)
        XCTAssertNotNil(serverFetchAfter?.metadata?.deletedAt)
        XCTAssertNotNil(serverRaceAfter?.metadata?.deletedAt)

        // Mac B syncs: tombstones stay hidden (absent cards never shown), and locally deleted card never reappears.
        let serviceB = CloudSyncService(
            database: dbB, recordingStore: { nil }, expectsRecordingStore: false,
            transportFactory: { transportB }, pollInterval: .seconds(3600)
        )
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        XCTAssertNil(try dbB.note(fetchDeleted.id))
        XCTAssertNil(try dbB.note(conflictCard.id))
        XCTAssertNil(try dbB.note(localDeletedOnA.id), "Locally deleted PLAUD card on Mac B must not reappear")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - AC4: Interleaved date order with audio meetings, strictly after new meetings

    func testPlaudAndAudioArchiveMigrateOneByOneInterleavedByDateAfterNewMeetings() async throws {
        let macA = try await makeMac("ac4-a")
        defer { Task { try? await macA.close() } }

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a", enforceConflicts: true)

        // New meeting (oldest timestamp, must still upload FIRST).
        let newNote = try await recordAndProcessTone(
            in: macA, title: "New Call", startedAt: Date(timeIntervalSince1970: 1_798_500_000), syncEligible: true
        )
        // Interleaved archive: audio1 (t=10k), plaud1 (t=20k), audio2 (t=30k), plaud2 (t=40k).
        let audioOld = try await recordAndProcessTone(
            in: macA, title: "Old Audio", startedAt: Date(timeIntervalSince1970: 1_798_510_000), syncEligible: false
        )
        let plaudMiddle = try XCTUnwrap(try macA.db.save(
            recording: PlaudRecording(id: "plaud-mid", name: "Middle PLAUD", start: Date(timeIntervalSince1970: 1_798_520_000), duration: 400),
            transcript: "00:00 Maya: Middle PLAUD line"
        ))
        let audioNewer = try await recordAndProcessTone(
            in: macA, title: "Newer Audio", startedAt: Date(timeIntervalSince1970: 1_798_530_000), syncEligible: false
        )
        let plaudNewest = try XCTUnwrap(try macA.db.save(
            recording: PlaudRecording(id: "plaud-newest", name: "Newest PLAUD", start: Date(timeIntervalSince1970: 1_798_540_000), duration: 200),
            transcript: nil,
            empty: .notTranscribed
        ))

        let events = ArchiveLockedBox<[String]>([])
        await transportA.setSaveMeetingHook { outgoing in
            let tag = outgoing.metadata.audio.isEmpty ? "text" : "audioRev"
            events.mutate { $0.append("\(tag):\(outgoing.metadata.noteID.uuidString)") }
        }
        await transportA.setSaveAudioHook { recordName in
            events.mutate { $0.append("audio:\(String(recordName.prefix(36)))") }
        }

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600)
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        let expected: [String] = [
            "text:\(newNote.uuidString)",
            "audio:\(newNote.uuidString)",
            "audio:\(newNote.uuidString)",
            "audioRev:\(newNote.uuidString)",
            "text:\(plaudNewest.id.uuidString)",
            "text:\(audioNewer.uuidString)",
            "audio:\(audioNewer.uuidString)",
            "audio:\(audioNewer.uuidString)",
            "audioRev:\(audioNewer.uuidString)",
            "text:\(plaudMiddle.id.uuidString)",
            "text:\(audioOld.uuidString)",
            "audio:\(audioOld.uuidString)",
            "audio:\(audioOld.uuidString)",
            "audioRev:\(audioOld.uuidString)"
        ]
        XCTAssertEqual(events.value, expected, "AC4: PLAUD cards must interleave with audio meetings newest-first after new meetings")

        // Verify PLAUD cards uploaded with empty audio and never created entries in localcalls.sqlite.
        let serverPlaudNewest = await server.record(named: plaudNewest.id.uuidString)
        let serverPlaudMiddle = await server.record(named: plaudMiddle.id.uuidString)
        XCTAssertEqual(serverPlaudNewest?.metadata?.audio, [])
        XCTAssertEqual(serverPlaudMiddle?.metadata?.audio, [])
        let closedIDs = try await macA.store.closedMeetingIDs()
        XCTAssertFalse(closedIDs.contains(plaudNewest.id))
        XCTAssertFalse(closedIDs.contains(plaudMiddle.id))

        await serviceA.setEnabled(false)
    }

    // MARK: - AC5: Second Mac shows no playback button and no missing-audio error

    func testReceivedPlaudCardOnSecondMacRendersWithoutPlaybackButtonOrMissingAudioError() async throws {
        let macA = try await makeMac("ac5-a")
        let macB = try await makeMac("ac5-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a", enforceConflicts: true)
        let transportB = ArchiveFakeCloudTransport(server: server, clientID: "mac-b", enforceConflicts: true)

        // Seed BOTH a Whispr recording (positive control with playback button) and a PLAUD card on Mac A.
        let controlStart = Date(timeIntervalSince1970: 1_798_558_000)
        let whisprNoteID = try await recordAndProcessTone(
            in: macA, title: "Control Whispr Call", startedAt: controlStart, syncEligible: true
        )

        let start = Date(timeIntervalSince1970: 1_798_560_000)
        let plaudTranscript = "00:00 Nora Lin: We shipped the calendar update.\n00:12 Owen Park: Great, let us monitor feedback."
        let savedA = try XCTUnwrap(try macA.db.save(
            recording: PlaudRecording(id: "plaud-ui-check", name: "Calendar Launch Sync", start: start, duration: 720),
            transcript: plaudTranscript
        ))
        let event = makeCalendarEvent(
            externalID: "cal-plaud-ui",
            title: "Calendar Launch Sync",
            start: start,
            participants: [
                CalendarParticipant(email: "nora.lin@example.test", name: "Nora Lin", declined: false, organizer: true),
                CalendarParticipant(email: "owen.park@example.test", name: "Owen Park", declined: false, organizer: false)
            ]
        )
        try await macA.db.link(noteID: savedA.id, to: event)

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

        // Verify sync metadata and recording store on Mac B.
        let syncB = try XCTUnwrap(try macB.db.syncMeeting(savedA.id))
        XCTAssertEqual(syncB.origin, .received)
        XCTAssertTrue(syncB.audioRefs.isEmpty)
        let closedOnB = try await macB.store.closedMeetingIDs()
        XCTAssertFalse(closedOnB.contains(savedA.id), "PLAUD card must not create a Whispr recording row on Mac B")

        // Open Mac B in a real MeetModel wired to Mac B's database & recording controller.
        let recModels = SpeechModels(inspect: { [] }, prepare: { _ in })
        let recPrefs = RecordingPreferences(defaults: macB.defaults)
        let recSettings = RecordingSettings(root: macB.dir, preferences: recPrefs, models: recModels)
        let controller = MeetingRecording(database: macB.db, settings: recSettings)
        let controllerTask = Task { await controller.run(store: macB.store) }
        defer { controllerTask.cancel() }
        for _ in 0..<200 where controller.store == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(controller.store)
        let model = MeetModel(
            source: PlaudArchiveStubSource(),
            databaseResult: .success(macB.db),
            preferences: PlaudArchiveStubPreferences(),
            timeZone: .gmt,
            recordings: controller
        )
        model.refreshFeed(now: start.addingTimeInterval(3600), timeZone: .gmt)

        // Positive control: mount NotePageScreen for the received Whispr recording and verify the accessibility
        // tree exposes its per-line playback button.
        model.selectedID = whisprNoteID
        model.selectedTab = .transcript
        for _ in 0..<200 where model.selectedNote?.id != whisprNoteID {
            try await Task.sleep(for: .milliseconds(10))
        }
        let whisprItem = try XCTUnwrap(model.selectedNote)
        let (controlWindow, controlHost) = mountView(NotePageScreen(model: model, note: whisprItem))
        defer { MeetUITestHelpers.tearDownWindow(controlWindow) }
        var controlFoundPlay = false
        for _ in 0..<80 {
            controlHost.layoutSubtreeIfNeeded()
            MeetUITestHelpers.drain(0.02)
            if hasPlaybackAccessibilityControl(in: controlHost) {
                controlFoundPlay = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(
            controlFoundPlay,
            "Positive control: Whispr recording must expose a playback button in accessibility tree; saw: \(accessibilityStrings(in: controlHost))"
        )

        // Target card: switch to the received PLAUD card and mount NotePageScreen.
        model.selectedID = savedA.id
        model.selectedTab = .transcript
        for _ in 0..<200 where model.selectedTranscript != .ready(plaudTranscript) || model.selectedNote?.id != savedA.id {
            try await Task.sleep(for: .milliseconds(10))
        }

        let item = try XCTUnwrap(model.selectedNote)
        XCTAssertNil(item.recording?.recordingID, "PLAUD card must have nil Whispr recordingID")
        XCTAssertEqual(item.recording?.isReceivedSync, true)
        XCTAssertEqual(model.selectedTranscript, .ready(plaudTranscript))
        XCTAssertNil(model.transcriptError)

        let (plaudWindow, plaudHost) = mountView(NotePageScreen(model: model, note: item))
        defer { MeetUITestHelpers.tearDownWindow(plaudWindow) }
        for _ in 0..<10 {
            plaudHost.layoutSubtreeIfNeeded()
            MeetUITestHelpers.drain(0.02)
            try await Task.sleep(for: .milliseconds(15))
        }
        let plaudAX = accessibilityStrings(in: plaudHost)
        XCTAssertTrue(plaudAX.contains { $0.contains("We shipped the calendar update.") }, "Sanity check: PLAUD transcript must appear in accessibility tree")
        XCTAssertFalse(hasPlaybackAccessibilityControl(in: plaudHost), "AC5: PLAUD card must have no playback button in accessibility tree")
        XCTAssertFalse(plaudAX.contains { $0.contains(NoteScreen.recordingUnavailable) || $0.contains("Audio not downloaded") })

        // Render the real SwiftUI NoteScreen and sidebar and assert text + names with no missing-audio errors.
        let screenText = try renderedPDFText(
            NoteScreen(model: model, note: item)
                .frame(width: 720)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.meetNativeControls, false)
        )
        let sidebarText = try renderedPDFText(
            NotePageScreen(model: model, note: item).sidebar
                .frame(width: 320)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.meetNativeControls, false)
        )

        XCTAssertTrue(screenText.contains("We shipped the calendar update."), screenText)
        XCTAssertTrue(screenText.contains("Nora Lin"), screenText)
        XCTAssertTrue(screenText.contains("Owen Park"), screenText)
        XCTAssertTrue(sidebarText.contains("Nora Lin") && sidebarText.contains("Owen Park"), sidebarText)

        // AC5: No missing-audio error and no delete-recording action for audio-less PLAUD cards.
        XCTAssertFalse(screenText.contains(NoteScreen.recordingUnavailable), screenText)
        XCTAssertFalse(screenText.contains("Recording unavailable"), screenText)
        XCTAssertFalse(screenText.contains("Audio not downloaded"), screenText)

        let page = NotePageScreen(model: model, note: item)
        XCTAssertNil(page.deleteRecordingAction)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - P2 Regression: Own Whispr recording with WAV stays playable & editable after remote tombstone

    func testOwnWhisprArchiveRecordingReceivingRemoteTombstoneStaysPlayableEditableAndNotReuploaded() async throws {
        let macA = try await makeMac("tombstone-whispr-a")
        defer { Task { try? await macA.close() } }

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a", enforceConflicts: true)
        try macA.db.setSyncStateValue(Data("writer-a".utf8), forKey: CloudSyncService.writerIDKey)

        // Case A: Own archive Whispr recording with WAV on disk and NO `syncMeetings` row yet (fetch path).
        let noteNoRow = try await recordAndProcessTone(
            in: macA, title: "Own Local Fetch Tombstone", startedAt: Date(timeIntervalSince1970: 1_798_572_000), syncEligible: false
        )
        let recNoRow = try XCTUnwrap(RecordingNote.recordingID(try XCTUnwrap(try macA.db.note(noteNoRow)).plaudID))
        let tombNoRow = SyncMeetingPackage.tombstone(
            noteID: noteNoRow, revision: 2, writer: "writer-other",
            baseRevision: 1, baseWriter: "writer-other", deletedAt: Date(timeIntervalSince1970: 1_798_573_000)
        )
        await server.put(CloudSyncIncomingRecord(
            recordName: noteNoRow.uuidString, recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName, metadata: tombNoRow.metadata,
            compressedContent: nil, serverRecordArchive: Data("tomb-norow".utf8)
        ))

        let serviceA = CloudSyncService(
            database: macA.db, recordingStore: { macA.store },
            transportFactory: { transportA }, pollInterval: .seconds(3600), editCoalesceSeconds: 0
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        // Case B: Own archive Whispr recording with WAV on disk and `revision == 0` in `syncMeetings` (upload-conflict path).
        let noteRev0 = try await recordAndProcessTone(
            in: macA, title: "Own Local Rev0 Tombstone", startedAt: Date(timeIntervalSince1970: 1_798_571_000), syncEligible: false
        )
        let recRev0 = try XCTUnwrap(RecordingNote.recordingID(try XCTUnwrap(try macA.db.note(noteRev0)).plaudID))
        _ = try await macA.db.enqueueArchiveSyncMeeting(
            noteID: noteRev0,
            accountHash: ArchiveFakeCloudTransport.defaultAccountHash,
            sortTime: try XCTUnwrap(try macA.db.note(noteRev0)).start
        )
        let tombRev0 = SyncMeetingPackage.tombstone(
            noteID: noteRev0, revision: 3, writer: "writer-other",
            baseRevision: 2, baseWriter: "writer-other", deletedAt: Date(timeIntervalSince1970: 1_798_574_000)
        )
        await server.put(CloudSyncIncomingRecord(
            recordName: noteRev0.uuidString, recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName, metadata: tombRev0.metadata,
            compressedContent: nil, serverRecordArchive: Data("tomb-rev0".utf8)
        ))
        await transportA.seedCursorToLatest()

        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Both own Whispr recordings must remain `origin == .own`, playable from local WAV, and editable.
        let recModels = SpeechModels(inspect: { [] }, prepare: { _ in })
        let recPrefs = RecordingPreferences(defaults: macA.defaults)
        let recSettings = RecordingSettings(root: macA.dir, preferences: recPrefs, models: recModels)
        let controller = MeetingRecording(database: macA.db, settings: recSettings)
        let controllerTask = Task { await controller.run(store: macA.store) }
        defer { controllerTask.cancel() }
        let cloudDownloadCalled = ArchiveLockedBox(false)
        controller.ensureAudioAvailable = { _, _ in
            cloudDownloadCalled.mutate { $0 = true }
            throw MeetingAudioError.audioNotDownloaded
        }
        for _ in 0..<200 where controller.store == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(controller.store)
        let model = MeetModel(
            source: PlaudArchiveStubSource(),
            databaseResult: .success(macA.db),
            preferences: PlaudArchiveStubPreferences(),
            timeZone: .gmt,
            recordings: controller
        )
        model.refreshFeed(now: Date(timeIntervalSince1970: 1_798_580_000), timeZone: .gmt)
        for _ in 0..<200 where model.feedItems.first(where: { $0.id == noteNoRow }) == nil
            || model.feedItems.first(where: { $0.id == noteRev0 }) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }

        for (noteID, recID) in [(noteNoRow, recNoRow), (noteRev0, recRev0)] {
            let sync = try XCTUnwrap(try macA.db.syncMeeting(noteID))
            XCTAssertEqual(sync.origin, .own, "Own Whispr recording with WAV must keep origin .own after remote tombstone")
            XCTAssertEqual(sync.stage, .synced)
            XCTAssertNotNil(sync.deletedAt)
            let isReceived: Bool = try await macA.db.isReceivedSyncMeeting(noteID)
            XCTAssertFalse(isReceived)

            // Playable locally without invoking cloud audio download.
            try await controller.ensureAudioReady(for: recID, channel: .mic)
            XCTAssertFalse(cloudDownloadCalled.value)
            let readFrames = ArchiveLockedBox(0)
            try await macA.store.playbackSamples(recID, channel: .mic, range: try XCTUnwrap(Span(0, 500_000))) { chunk in
                readFrames.mutate { $0 += chunk.count }
            }
            XCTAssertGreaterThan(readFrames.value, 0)

            // Editable (not refused as received).
            let feedItem = try XCTUnwrap(model.feedItems.first(where: { $0.id == noteID }))
            XCTAssertEqual(feedItem.recording?.isReceivedSync, false)
            await model.refreshTrimSource(for: recID)
            XCTAssertNotEqual(model.trimAvailability(for: feedItem), .hidden)
        }

        // Neither recording is uploaded again on repeat sync or after a local rename.
        let savesBefore = await transportA.saveCalls.count
        try macA.db.rename(noteNoRow, to: "Edited After Remote Tombstone")
        try macA.db.rename(noteRev0, to: "Edited Rev0 After Remote Tombstone")
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        let savesAfter = await transportA.saveCalls.count
        XCTAssertEqual(savesAfter, savesBefore)
        let serverNoRow = await server.record(named: noteNoRow.uuidString)
        let serverRev0 = await server.record(named: noteRev0.uuidString)
        XCTAssertNotNil(serverNoRow?.metadata?.deletedAt)
        XCTAssertNotNil(serverRev0?.metadata?.deletedAt)

        await serviceA.setEnabled(false)
    }

    // MARK: - P2 Regression: Late PLAUD transcript marks own synced card dirty without ping-pong

    func testLatePlaudTranscriptOnSyncedOwnCardReachesSecondDatabaseWithoutPingPong() async throws {
        let dirA = root.appending(path: "late-plaud-a")
        let dirB = root.appending(path: "late-plaud-b")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let dbA = try MeetDatabase(url: dirA.appending(path: "meet.sqlite"))
        let dbB = try MeetDatabase(url: dirB.appending(path: "meet.sqlite"))

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a", enforceConflicts: true)
        let transportB = ArchiveFakeCloudTransport(server: server, clientID: "mac-b", enforceConflicts: true)
        try dbA.setSyncStateValue(Data("writer-a".utf8), forKey: CloudSyncService.writerIDKey)
        try dbB.setSyncStateValue(Data("writer-b".utf8), forKey: CloudSyncService.writerIDKey)

        let plaud = try PlaudRecording(
            id: "plaud-late-transcript",
            name: "Late Transcript Meeting",
            start: Date(timeIntervalSince1970: 1_798_575_000),
            duration: 600
        )
        let initialA = try XCTUnwrap(try dbA.save(recording: plaud, transcript: nil, empty: .notTranscribed))
        XCTAssertEqual(initialA.transcriptStatus, .none)

        let serviceA = CloudSyncService(
            database: dbA, recordingStore: { nil }, expectsRecordingStore: false,
            transportFactory: { transportA }, pollInterval: .seconds(3600), editCoalesceSeconds: 0
        )
        let serviceB = CloudSyncService(
            database: dbB, recordingStore: { nil }, expectsRecordingStore: false,
            transportFactory: { transportB }, pollInterval: .seconds(3600), editCoalesceSeconds: 0
        )

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()

        XCTAssertEqual(try dbA.syncMeeting(initialA.id)?.revision, 1)
        XCTAssertEqual(try dbA.syncMeeting(initialA.id)?.stage, .synced)
        XCTAssertEqual(try dbB.note(initialA.id)?.transcriptStatus, TranscriptStatus.none)
        XCTAssertEqual(try dbB.syncMeeting(initialA.id)?.origin, .received)

        // PLAUD later delivers the transcript on Mac A -> marks own synced card dirty and uploads Rev 2.
        let lateText = "00:00 Maya Sato: Transcript arrived after initial sync."
        _ = try dbA.save(recording: plaud, transcript: lateText)
        let dirtySyncA = try XCTUnwrap(try dbA.syncMeeting(initialA.id))
        XCTAssertEqual(dirtySyncA.stage, .pending)
        XCTAssertNotNil(dirtySyncA.dirtyAt)
        XCTAssertEqual(dirtySyncA.dirtySeq, 1)

        await serviceA.syncNow()
        await serviceA.waitForIdle()
        await serviceB.syncNow()
        await serviceB.waitForIdle()

        let updatedB = try XCTUnwrap(try dbB.note(initialA.id))
        XCTAssertEqual(updatedB.transcriptStatus, .ready)
        XCTAssertEqual(updatedB.transcript, lateText)
        let syncedA = try XCTUnwrap(try dbA.syncMeeting(initialA.id))
        XCTAssertEqual(syncedA.revision, 2)
        XCTAssertEqual(syncedA.stage, .synced)

        // Repeated identical PLAUD import on Mac A must NOT mark dirty or upload anything.
        let savesBeforeRepeatA = await transportA.saveCalls.count
        _ = try dbA.save(recording: plaud, transcript: lateText)
        XCTAssertEqual(try dbA.syncMeeting(initialA.id)?.stage, .synced)
        XCTAssertEqual(try dbA.syncMeeting(initialA.id)?.dirtySeq, syncedA.dirtySeq)
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        let savesAfterRepeatA = await transportA.saveCalls.count
        XCTAssertEqual(savesAfterRepeatA, savesBeforeRepeatA)

        // PLAUD import on Mac B (received card) must NOT mark dirty or upload back (no ping-pong).
        let savesBeforeB = await transportB.saveCalls.count
        _ = try dbB.save(recording: plaud, transcript: "00:00 Maya Sato: Re-imported on receiver")
        XCTAssertEqual(try dbB.syncMeeting(initialA.id)?.stage, .synced)
        XCTAssertEqual(try dbB.syncMeeting(initialA.id)?.dirtySeq, 0)
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        let savesAfterB = await transportB.saveCalls.count
        XCTAssertEqual(savesAfterB, savesBeforeB)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - U9 & R9: Future minReader, own-writer crash recovery, and account switch stop

    func testPlaudArchiveHandlesFutureMinReaderOwnCrashRecoveryAndAccountSwitch() async throws {
        let dirA = root.appending(path: "u9-edge-a")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        let dbA = try MeetDatabase(url: dirA.appending(path: "meet.sqlite"))

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_plaud-acct-a")
        let hashB = CloudSyncAccountIdentity.hash(recordName: "_plaud-acct-b")
        let serverA = ArchiveFakeCloudServer()
        let serverB = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(
            server: serverA,
            clientID: "mac-a",
            accountState: .available(accountHash: hashA),
            enforceConflicts: true
        )
        let ownWriter = "writer-plaud-own"
        try dbA.setSyncStateValue(Data(ownWriter.utf8), forKey: CloudSyncService.writerIDKey)

        // 1. Future minReader already on server -> must NOT overwrite, must mark .needsUpdate.
        let futureCard = try XCTUnwrap(try dbA.save(
            recording: PlaudRecording(id: "plaud-future-format", name: "Future PLAUD", start: Date(timeIntervalSince1970: 1_798_570_000), duration: 300),
            transcript: "00:00 Nora: Local copy"
        ))
        await serverA.put(CloudSyncIncomingRecord(
            recordName: futureCard.id.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName,
            metadata: SyncMeetingMetadata(
                noteID: futureCard.id, format: 99, minReader: 99, revision: 1,
                writer: "writer-other", contentSHA256: "future-sha"
            ),
            compressedContent: nil,
            serverRecordArchive: Data("future-tag".utf8)
        ))

        // 2. Own crashed Rev 1 already on server (same writer) -> must adopt cleanly as .synced.
        let ownCrashedCard = try XCTUnwrap(try dbA.save(
            recording: PlaudRecording(id: "plaud-own-crash", name: "Own Crashed PLAUD", start: Date(timeIntervalSince1970: 1_798_565_000), duration: 300),
            transcript: "00:00 Owen: Already uploaded before crash"
        ))
        let ownPkg = try await SyncMeetingTransfer(database: dbA, store: nil).exportPackage(
            noteID: ownCrashedCard.id, writer: ownWriter, revision: 1
        )
        await serverA.put(CloudSyncIncomingRecord(
            recordName: ownCrashedCard.id.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName,
            metadata: ownPkg.metadata,
            compressedContent: ownPkg.compressedContent,
            serverRecordArchive: Data("own-crash-tag".utf8)
        ))

        // Seed cursor past both records so both hit real upload conflicts.
        await transportA.seedCursorToLatest()

        let serviceA = CloudSyncService(
            database: dbA, recordingStore: { nil }, expectsRecordingStore: false,
            transportFactory: { transportA }, pollInterval: .seconds(3600)
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        let serverFuture = await serverA.record(named: futureCard.id.uuidString)
        XCTAssertEqual(serverFuture?.metadata?.minReader, 99)
        XCTAssertEqual(try dbA.syncMeeting(futureCard.id)?.stage, .needsUpdate)
        let status = await serviceA.currentStatus()
        XCTAssertEqual(status.waitReason, CloudSyncStatus.updateRequiredMessage)

        let ownSync = try XCTUnwrap(try dbA.syncMeeting(ownCrashedCard.id))
        XCTAssertEqual(ownSync.origin, .own)
        XCTAssertEqual(ownSync.stage, .synced)
        XCTAssertEqual(ownSync.revision, 1)
        XCTAssertEqual(ownSync.writer, ownWriter)

        // 3. Switch to Account B -> un-migrated PLAUD card must NOT leak into Account B!
        let laterCard = try XCTUnwrap(try dbA.save(
            recording: PlaudRecording(id: "plaud-after-switch", name: "Account A Legacy Card", start: Date(timeIntervalSince1970: 1_798_560_000), duration: 200),
            transcript: "00:00 Maya: Stays on Mac during account switch"
        ))
        await transportA.setAccountState(.available(accountHash: hashB), server: serverB)
        await serviceA.accountStatusDidChange()
        await serviceA.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let serverBCount = await serverB.recordCount()
        XCTAssertEqual(serverBCount, 0)
        XCTAssertNil(try dbA.syncMeeting(laterCard.id))
        XCTAssertNotNil(try dbA.note(laterCard.id))

        await serviceA.setEnabled(false)
    }
}

private struct PlaudArchiveStubSource: PlaudSource {
    func authentication() async throws -> PlaudAuthentication { .notSignedIn }
    func signIn() async throws {}
    func recordings(_ request: PlaudListRequest) async throws -> PlaudRecordingsPage {
        PlaudRecordingsPage(data: [], page: request.page, pageSize: request.pageSize)
    }
    func transcript(recordingID: String, cursor: String?, limit: Int) async throws -> PlaudTranscriptPage {
        PlaudTranscriptPage(total: 0, offset: 0, limit: limit, nextCursor: nil, segments: [])
    }
}

private final class PlaudArchiveStubPreferences: FeedPreferences {
    var firstLaunch = Date(timeIntervalSince1970: 1_798_500_000)
    var lastSync: Date?
    var lastFullScan: Date?
    var automaticSync = false
    var hasConnected = false
    var plaudEnabled: Bool? = false
    var unreadableRecordings: [StoredUnreadableRecording] = []
}
