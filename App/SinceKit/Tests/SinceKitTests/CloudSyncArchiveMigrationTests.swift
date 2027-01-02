import CloudKit
import Foundation
import GRDB
import XCTest
import SinceCore
@testable import SinceAnalysis
@testable import SinceMeetings
@testable import SinceKit

/// End-to-end tests for automatic background archive migration of pre-sync meetings
/// (one at a time, newest-first after new meetings, local m4a eviction, call/processing yield,
/// disk/quota guards, damaged audio handling, edit journal & audio-edit re-upload,
/// U9 never-overwrite server conflict rules, and disable/sign-out/account-switch stop).
@MainActor final class CloudSyncArchiveMigrationTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: "cloud-sync-archive-\(UUID().uuidString)")
    private let sec: Int64 = 1_000_000

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    // MARK: - Helpers

    private struct MacRig {
        let dir: URL
        let db: AppDatabase
        let store: MeetingStore
        let defaults: UserDefaults
        let suiteName: String
        let engineRoot: URL

        func close() async throws {
            defaults.removePersistentDomain(forName: suiteName)
            try await store.close()
        }
    }

    private func makeMac(_ name: String) async throws -> MacRig {
        let dir = root.appending(path: name)
        let engineRoot = dir.appending(path: "Recordings")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase(url: dir.appending(path: "since.sqlite"))
        let store = try await MeetingStore.open(in: EngineDirectory(root: engineRoot))
        let suite = "cloud-sync-archive-\(name)-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return MacRig(dir: dir, db: db, store: store, defaults: defaults, suiteName: suite, engineRoot: engineRoot)
    }

    private func makeToneSamples(frames: Int, frequencyHz: Double, amplitude: Double = 9_000) -> [Int16] {
        (0..<frames).map { i in
            let angle = 2.0 * Double.pi * frequencyHz * Double(i) / Double(PCMClock.rate)
            return Int16(max(-32767.0, min(32767.0, (sin(angle) * amplitude).rounded())))
        }
    }

    private func makeCalendarMeeting(
        externalID: String,
        title: String,
        start: Date,
        participants: [CalendarParticipant] = [
            CalendarParticipant(email: "clara.reed@example.test", name: "Clara Reed", declined: false, organizer: true),
            CalendarParticipant(email: "david.cho@example.test", name: "David Cho", declined: false, organizer: false)
        ]
    ) -> CalendarMeeting {
        let event = CalendarEvent(
            calendarItemExternalID: externalID,
            occurrenceStart: start,
            calendarID: "cal-archive",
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
            ownerEmails: ["clara.reed@example.test"]
        )
        return CalendarMeeting(event: event)
    }

    private func recordAndProcessTone(
        in rig: MacRig,
        recordingID: UUID = UUID(),
        calendarMeeting: CalendarMeeting? = nil,
        title: String = "Archive Meeting",
        startedAt: Date,
        durationSeconds: Int64 = 4,
        micHz: Double = 440,
        remoteHz: Double = 660,
        syncEligible: Bool = false,
        syncAccountHash: String? = nil,
        splitParts: Bool = false,
        lines: [(voice: Int?, startSec: Int64, endSec: Int64, text: String)]? = nil
    ) async throws -> (recordingID: UUID, noteID: UUID, key: ReviewKey) {
        let durationUS = durationSeconds * sec
        let totalFrames = Int(durationUS * 3 / 125)
        let micSamples = makeToneSamples(frames: totalFrames, frequencyHz: micHz)
        let remoteSamples = makeToneSamples(frames: totalFrames, frequencyHz: remoteHz)

        let writer = try await rig.store.createRecording(id: recordingID)
        if splitParts {
            // Create two distinct 1-second WAV parts per channel separated by a 1-second gap.
            let chunk = PCMClock.rate
            _ = try await writer.accept(Array(micSamples.prefix(chunk)), channel: .mic, startUS: 0)
            _ = try await writer.accept(Array(remoteSamples.prefix(chunk)), channel: .remote, startUS: 0)
            _ = try await writer.accept(Array(micSamples.dropFirst(chunk).prefix(chunk)), channel: .mic, startUS: 2 * sec)
            _ = try await writer.accept(Array(remoteSamples.dropFirst(chunk).prefix(chunk)), channel: .remote, startUS: 2 * sec)
            _ = try await writer.close(endUS: 3 * sec)
        } else {
            var frame = 0
            while frame < totalFrames {
                let count = min(24_000, totalFrames - frame)
                let startUS = Int64(frame) * 125 / 3
                _ = try await writer.accept(Array(micSamples[frame..<frame + count]), channel: .mic, startUS: startUS)
                _ = try await writer.accept(Array(remoteSamples[frame..<frame + count]), channel: .remote, startUS: startUS)
                frame += count
            }
            _ = try await writer.close(endUS: durationUS)
        }

        let effectiveLines = lines ?? [
            (nil, 0, 1, "Opening update for \(title)"),
            (1, 2, 3, "Follow-up response for \(title)")
        ]
        let micWords = effectiveLines.filter { $0.voice == nil }.map {
            TimedWord(text: $0.text, span: Span($0.startSec * sec, $0.endSec * sec)!)
        }
        let remoteWords = effectiveLines.filter { $0.voice != nil }.map {
            TimedWord(text: $0.text, span: Span($0.startSec * sec, $0.endSec * sec)!)
        }
        let activities = effectiveLines.compactMap { line -> Activity? in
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

        let meeting = calendarMeeting ?? makeCalendarMeeting(
            externalID: "cal-\(recordingID.uuidString)",
            title: title,
            start: startedAt
        )
        try await rig.db.beginRecording(
            recordingID,
            for: meeting,
            at: startedAt,
            callApp: "Zoom",
            syncEligible: syncEligible,
            syncAccountHash: syncEligible ? (syncAccountHash ?? ArchiveFakeCloudTransport.defaultAccountHash) : nil
        )
        try await rig.db.attachRecording(recordingID)
        let review = try await rig.store.review(run.key)
        let people = try await rig.db.writer.read { try AppDatabase.recordingPeople($0) }
        let transcript = try await RecordingTranscript(review: review, names: people.names, showVoiceNames: true).text()
        try await rig.db.updateRecording(recordingID, status: .ready, seconds: Int(durationSeconds), text: transcript)
        return (recordingID, RecordingNote.id(recordingID), run.key)
    }

    private func refreshTranscript(in rig: MacRig, recordingID: UUID) async throws {
        let run = try await rig.store.analysisRun(for: recordingID)
        let review = try await rig.store.review(run.key)
        let people = try await rig.db.writer.read { try AppDatabase.recordingPeople($0) }
        let transcript = try await RecordingTranscript(review: review, names: people.names, showVoiceNames: true).text()
        let seconds = Int(try await rig.store.recording(recordingID).durationUS / sec)
        try await rig.db.updateRecording(recordingID, status: .ready, seconds: seconds, text: transcript)
    }

    private func m4aFiles(in rig: MacRig, for recordingID: UUID? = nil) -> [URL] {
        let base: URL
        if let recordingID {
            base = rig.engineRoot.appending(path: "Meetings").appending(path: recordingID.uuidString)
        } else {
            base = rig.engineRoot.appending(path: "Meetings")
        }
        guard let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { return [] }
        var found: [URL] = []
        while let url = enumerator.nextObject() as? URL {
            if url.lastPathComponent.hasSuffix(".m4a") {
                found.append(url)
            }
        }
        return found
    }

    private func wavDigests(in rig: MacRig) throws -> [String: String] {
        let base = rig.engineRoot.appending(path: "Meetings")
        guard let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { return [:] }
        var result: [String: String] = [:]
        while let url = enumerator.nextObject() as? URL {
            if url.pathExtension.lowercased() == "wav" {
                let relative = url.path.replacingOccurrences(of: rig.engineRoot.path, with: "")
                result[relative] = try CloudSyncSchema.fileDigestAndSize(at: url).sha256
            }
        }
        return result
    }

    // MARK: - AC1: One by one, newest to oldest, strictly after new meetings

    func testAC1ArchiveMigratesOneByOneNewestFirstStrictlyAfterNewMeetings() async throws {
        let macA = try await makeMac("ac1-a")
        defer { Task { try? await macA.close() } }

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a")

        // Seed 3 old archive meetings (NOT in syncMeetings) with distinct start times.
        let (recOldest, noteOldest, _) = try await recordAndProcessTone(
            in: macA, title: "Oldest Archive", startedAt: Date(timeIntervalSince1970: 1_798_500_000), syncEligible: false
        )
        let (recMiddle, noteMiddle, _) = try await recordAndProcessTone(
            in: macA, title: "Middle Archive", startedAt: Date(timeIntervalSince1970: 1_798_510_000), syncEligible: false
        )
        let (recNewest, noteNewest, _) = try await recordAndProcessTone(
            in: macA, title: "Newest Archive", startedAt: Date(timeIntervalSince1970: 1_798_520_000), syncEligible: false
        )

        // Seed 1 NEW meeting (`syncEligible: true`, `archive = false`) with an OLDER timestamp than Newest Archive,
        // proving new meetings ALWAYS run before archive meetings regardless of timestamp.
        let (_, noteNew, _) = try await recordAndProcessTone(
            in: macA, title: "Brand New Call", startedAt: Date(timeIntervalSince1970: 1_798_505_000), syncEligible: true
        )

        // Seed 1 PLAUD card without audio (migrates text-only in date order with archive meetings).
        let plaudNote = try XCTUnwrap(try macA.db.save(
            recording: PlaudRecording(
                id: "plaud-legacy-001",
                name: "PLAUD Legacy Card",
                start: Date(timeIntervalSince1970: 1_798_530_000),
                duration: 600
            ),
            transcript: "Legacy PLAUD text"
        ))

        // Track timeline events (meeting text saves, audio uploads, and active m4a counts on disk).
        let eventLog = ArchiveLockedBox<[String]>([])
        let maxConcurrentArchiveM4As = ArchiveLockedBox<Int>(0)
        await transportA.setSaveMeetingHook { outgoing in
            let tag = outgoing.metadata.audio.isEmpty ? "text" : "audioRev"
            eventLog.mutate { $0.append("\(tag):\(outgoing.metadata.noteID.uuidString)") }
        }
        await transportA.setSaveAudioHook { [engineRoot = macA.engineRoot] recordName in
            let notePrefix = String(recordName.prefix(36))
            eventLog.mutate { $0.append("audio:\(notePrefix)") }
            // Count how many distinct archive recordings have local m4a files on disk simultaneously.
            let archiveRecs = [recOldest, recMiddle, recNewest]
            var count = 0
            for rec in archiveRecs {
                let dir = engineRoot.appending(path: "Meetings").appending(path: rec.uuidString)
                let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
                if files.contains(where: { $0.hasSuffix(".m4a") }) { count += 1 }
            }
            maxConcurrentArchiveM4As.mutate { $0 = max($0, count) }
        }

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600)
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        // Verify strict ordering: New1 finishes completely (text + 2 audio + audioRev) BEFORE archive starts;
        // then archive runs strictly one-by-one newest to oldest, interleaving PLAUD cards by date.
        let events = eventLog.value
        let expected: [String] = [
            "text:\(noteNew.uuidString)",
            "audio:\(noteNew.uuidString)",
            "audio:\(noteNew.uuidString)",
            "audioRev:\(noteNew.uuidString)",
            "text:\(plaudNote.id.uuidString)",
            "text:\(noteNewest.uuidString)",
            "audio:\(noteNewest.uuidString)",
            "audio:\(noteNewest.uuidString)",
            "audioRev:\(noteNewest.uuidString)",
            "text:\(noteMiddle.uuidString)",
            "audio:\(noteMiddle.uuidString)",
            "audio:\(noteMiddle.uuidString)",
            "audioRev:\(noteMiddle.uuidString)",
            "text:\(noteOldest.uuidString)",
            "audio:\(noteOldest.uuidString)",
            "audio:\(noteOldest.uuidString)",
            "audioRev:\(noteOldest.uuidString)"
        ]
        XCTAssertEqual(events, expected, "AC1: New meeting first, then archive strictly one-by-one newest to oldest")
        XCTAssertLessThanOrEqual(maxConcurrentArchiveM4As.value, 1, "U2: At most one archive meeting compressed on disk at a time")

        // Verify `archive` flags in `syncMeetings` including text-only PLAUD card.
        XCTAssertEqual(try macA.db.syncMeeting(noteNew)?.archive, false)
        XCTAssertEqual(try macA.db.syncMeeting(plaudNote.id)?.archive, true)
        XCTAssertEqual(try macA.db.syncMeeting(plaudNote.id)?.stage, .synced)
        XCTAssertEqual(try macA.db.syncMeeting(plaudNote.id)?.audioRefs, [])
        XCTAssertEqual(try macA.db.syncMeeting(noteNewest)?.archive, true)
        XCTAssertEqual(try macA.db.syncMeeting(noteMiddle)?.archive, true)
        XCTAssertEqual(try macA.db.syncMeeting(noteOldest)?.archive, true)

        await serviceA.setEnabled(false)
    }

    // MARK: - AC2: Full fictional archive reaches Mac B with text, names, and audio; all originals stay on Mac A

    func testAC2FullFictionalArchiveReachesSecondDatabaseWithTextNamesAndAudioKeepingOriginals() async throws {
        let macA = try await makeMac("ac2-a")
        let macB = try await makeMac("ac2-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = ArchiveFakeCloudTransport(server: server, clientID: "mac-b")

        let (rec1, note1, key1) = try await recordAndProcessTone(
            in: macA, title: "Sprint Planning", startedAt: Date(timeIntervalSince1970: 1_798_500_000),
            micHz: 330, remoteHz: 550, syncEligible: false,
            lines: [
                (nil, 0, 1, "We should lock the scope today"),
                (1, 2, 3, "Agreed on the timeline")
            ]
        )
        let (rec2, note2, key2) = try await recordAndProcessTone(
            in: macA, title: "Design Critique", startedAt: Date(timeIntervalSince1970: 1_798_520_000),
            micHz: 440, remoteHz: 770, syncEligible: false,
            lines: [
                (nil, 0, 1, "Let us review the layout"),
                (1, 2, 3, "Navigation looks sharp")
            ]
        )

        // Assign speakers and manual titles on Mac A before sync is enabled.
        let david = try XCTUnwrap(try macA.db.person(email: "david.cho@example.test"))
        let guest = try macA.db.createSpeaker(named: "Maya Lin")
        try await macA.store.assign(.new(david.displayName), to: .group(1), in: key1, externalID: david.id.uuidString)
        try await refreshTranscript(in: macA, recordingID: rec1)
        try macA.db.rename(note1, to: "Q1 Sprint Planning")

        try await macA.store.assign(.new(guest.displayName), to: .group(1), in: key2, externalID: guest.id.uuidString)
        try await refreshTranscript(in: macA, recordingID: rec2)
        try macA.db.rename(note2, to: "Q1 Design Critique")

        let wavsBefore = try wavDigests(in: macA)
        XCTAssertGreaterThanOrEqual(wavsBefore.count, 4, "Original WAV parts must exist on disk")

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

        // Verify Mac B received the full archive with text, manual titles, speaker names, and audio.
        let notesB = try macB.db.notes()
        XCTAssertEqual(Set(notesB.map(\.id)), Set([note1, note2]))

        let summariesB = Dictionary(uniqueKeysWithValues: try macB.db.noteSummaries().map { ($0.id, $0) })
        XCTAssertEqual(summariesB[note1]?.title, "Q1 Sprint Planning")
        XCTAssertEqual(summariesB[note2]?.title, "Q1 Design Critique")

        let note1B = try XCTUnwrap(try macB.db.note(note1))
        let note2B = try XCTUnwrap(try macB.db.note(note2))
        XCTAssertTrue(note1B.transcript.contains("We should lock the scope today"))
        XCTAssertTrue(note1B.transcript.contains("David Cho"))
        XCTAssertTrue(note2B.transcript.contains("Navigation looks sharp"))
        XCTAssertTrue(note2B.transcript.contains("Maya Lin"))

        // Verify both channels' audio play on Mac B.
        for recID in [rec1, rec2] {
            for ch in [Channel.mic, .remote] {
                let packedB = try await macB.store.packedAudio(for: recID, channel: ch)
                XCTAssertEqual(packedB?.state, .ready)
                let samplesB = try await macB.store.samples(recID, channel: ch, range: Span(1 * sec, 2 * sec)!)
                XCTAssertEqual(samplesB.count, 24_000)
                XCTAssertTrue(samplesB.contains { abs(Int($0)) > 1_000 })
            }
        }

        // Verify Mac A kept ALL original WAVs byte-for-byte intact and has ZERO local m4a files.
        let wavsAfter = try wavDigests(in: macA)
        XCTAssertEqual(wavsAfter, wavsBefore, "AC2: All original WAV files must remain untouched on Mac A")
        XCTAssertTrue(m4aFiles(in: macA).isEmpty, "AC3: No archive m4a files may remain on Mac A after upload")

        // Verify repeated idle passes on Mac A perform zero uploads and zero re-compressions.
        let savesBefore = await transportA.saveCalls.count
        let audioSavesBefore = await transportA.saveAudioCalls.count
        await serviceA.syncNow()
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        let savesAfter = await transportA.saveCalls.count
        let audioSavesAfter = await transportA.saveAudioCalls.count
        XCTAssertEqual(savesAfter, savesBefore)
        XCTAssertEqual(audioSavesAfter, audioSavesBefore)
        XCTAssertTrue(m4aFiles(in: macA).isEmpty)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - AC3: Local m4a evicted after verified OR failed upload; plays from WAV; never auto-downloads back

    func testAC3EvictsLocalM4AAfterVerifiedOrFailedUploadPlaysFromOriginalWAVAndNeverRedownloads() async throws {
        let macA = try await makeMac("ac3-a")
        let macB = try await makeMac("ac3-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = ArchiveFakeCloudTransport(server: server, clientID: "mac-b")

        // Newer meeting will fail readback verification on attempt 1; older meeting is healthy.
        let (recOlder, noteOlder, _) = try await recordAndProcessTone(
            in: macA, title: "Older Healthy", startedAt: Date(timeIntervalSince1970: 1_798_500_000), syncEligible: false
        )
        let (recFailing, noteFailing, _) = try await recordAndProcessTone(
            in: macA, title: "Newer Transient Fail", startedAt: Date(timeIntervalSince1970: 1_798_520_000), syncEligible: false
        )

        // Corrupt readback once so the first archive meeting fails audio verification.
        await transportA.setCorruptNextAudioFetch { data in Data(data.reversed()) }

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            retryBaseSeconds: 3600,
            retryMaxSeconds: 3600
        )

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        // U2 / AC3: Failed meeting evicted its local m4a, stayed queued for retry, AND the older meeting succeeded!
        XCTAssertTrue(m4aFiles(in: macA, for: recFailing).isEmpty, "AC3: Failed upload must remove local m4a immediately")
        XCTAssertEqual(try macA.db.syncMeeting(noteFailing)?.stage, .audioPending)
        let failedMicPacked = try await macA.store.packedAudio(for: recFailing, channel: .mic)
        XCTAssertNil(failedMicPacked)

        XCTAssertEqual(try macA.db.syncMeeting(noteOlder)?.stage, .synced, "U2: Next archive meeting must proceed after per-meeting failure")
        XCTAssertTrue(m4aFiles(in: macA, for: recOlder).isEmpty, "AC3: Verified archive meeting must remove local m4a")
        for ch in [Channel.mic, .remote] {
            let packed = try await macA.store.packedAudio(for: recOlder, channel: ch)
            XCTAssertEqual(packed?.state, .remote)
            XCTAssertNotNil(packed?.verifiedAt)
        }

        // Play `recOlder` on Mac A via real `MeetingRecording.ensureAudioReady` + `store.samples`:
        // must play from original WAV and make ZERO `fetchAudio` calls.
        let fetchCountBeforePlay = await transportA.fetchAudioCalls.count
        let modelsA = SpeechModels(inspect: { [] }, prepare: { _ in })
        let prefsA = RecordingPreferences(defaults: macA.defaults)
        let recSettings = RecordingSettings(root: macA.dir, preferences: prefsA, models: modelsA)
        let controller = MeetingRecording(database: macA.db, settings: recSettings)
        let runTask = Task { await controller.run(store: macA.store) }
        defer { runTask.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while controller.store == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        controller.ensureAudioAvailable = { recID, ch in
            try await serviceA.downloadAudioOnDemand(recordingID: recID, channel: ch)
        }
        try await controller.ensureAudioReady(for: recOlder, channel: .remote)
        let playedSamples = try await macA.store.samples(recOlder, channel: .remote, range: Span(1 * sec, 2 * sec)!)
        XCTAssertEqual(playedSamples.count, 24_000)
        XCTAssertTrue(playedSamples.contains { abs(Int($0)) > 1_000 })
        let fetchCountAfterPlay = await transportA.fetchAudioCalls.count
        XCTAssertEqual(fetchCountAfterPlay, fetchCountBeforePlay, "AC3: Playing from WAV must never download remote m4a back")

        // Retry now that readback corruption cleared: `recFailing` succeeds and evicts its m4a too!
        let serviceA2 = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600)
        )
        await serviceA.setEnabled(false)
        await serviceA2.setEnabled(true)
        await serviceA2.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(noteFailing)?.stage, .synced)
        XCTAssertTrue(m4aFiles(in: macA).isEmpty)

        // Calling recordingBecameReady or syncNow must NOT re-compress or re-download either meeting.
        let audioSavesBeforeIdle = await transportA.saveAudioCalls.count
        await serviceA2.recordingBecameReady(noteID: noteOlder)
        await serviceA2.syncNow()
        await serviceA2.waitForIdle()
        let audioSavesAfterIdle = await transportA.saveAudioCalls.count
        XCTAssertEqual(audioSavesAfterIdle, audioSavesBeforeIdle, "AC3: Synced archive meeting must not re-compress")
        XCTAssertTrue(m4aFiles(in: macA).isEmpty)

        // Mac B receives both meetings cleanly.
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600)
        )
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        XCTAssertNotNil(try macB.db.note(noteOlder))
        XCTAssertNotNil(try macB.db.note(noteFailing))

        runTask.cancel()
        await runTask.value
        await serviceA2.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - AC4: Call & processing pause/resume, plus crash restart at every step without duplicates

    func testAC4CallAndProcessingInterruptArchiveAndResumeWithoutDuplicates() async throws {
        let macA = try await makeMac("ac4-call-a")
        let macB = try await makeMac("ac4-call-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = ArchiveFakeCloudTransport(server: server, clientID: "mac-b")

        let (rec1, note1, _) = try await recordAndProcessTone(
            in: macA, title: "Archive One", startedAt: Date(timeIntervalSince1970: 1_798_500_000), syncEligible: false
        )
        let (rec2, note2, _) = try await recordAndProcessTone(
            in: macA, title: "Archive Two", startedAt: Date(timeIntervalSince1970: 1_798_520_000), syncEligible: false
        )

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600)
        )

        // Interrupt archive transfer when the first audio upload starts (simulating a call starting mid-archive).
        let interruptedOnce = ArchiveLockedBox<Bool>(false)
        await transportA.setSaveAudioHook { _ in
            var shouldInterrupt = false
            interruptedOnce.mutate { flag in
                if !flag {
                    flag = true
                    shouldInterrupt = true
                }
            }
            if shouldInterrupt {
                await serviceA.setRecordingActive(true)
                throw CancellationError()
            }
        }

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        // While call is active: neither meeting finished audio, no local m4a files remain on disk!
        XCTAssertTrue(m4aFiles(in: macA).isEmpty, "AC4: Cancelled archive upload during call must remove local m4a")
        XCTAssertNil(try macA.db.syncMeeting(note1), "Older archive meeting must not start during active call")

        // Now simulate ProcessingScheduler busy right after call ends: archive must still wait!
        await transportA.setSaveAudioHook(nil)
        await serviceA.setProcessingActive(true)
        await serviceA.setRecordingActive(false)
        await serviceA.waitForIdle()
        XCTAssertNil(try macA.db.syncMeeting(note1), "U4: Archive must stay paused while processing is active")

        // Verify real ProcessingScheduler fires onProcessingActiveChanged(true -> false).
        let processingEvents = ArchiveLockedBox<[Bool]>([])
        let rec3 = UUID()
        let writer3 = try await macA.store.createRecording(id: rec3)
        _ = try await writer3.accept(makeToneSamples(frames: 24_000, frequencyHz: 500), channel: .mic, startUS: 0)
        _ = try await writer3.close(endUS: sec)
        let queue = ProcessingQueue(
            store: macA.store,
            transcribe: { track, _ in
                track.channel == .mic ? ([TimedWord(text: "Quick", span: Span(0, 500_000)!)], 0) : ([], 0)
            },
            diarize: { _, _, _ in [] },
            voiceNamingEnabled: false
        )
        let scheduler = ProcessingScheduler(queue: queue)
        scheduler.onProcessingActiveChanged = { active in
            processingEvents.mutate { $0.append(active) }
        }
        let schedTask = Task { try? await scheduler.run() }
        let runDeadline = ContinuousClock.now + .seconds(5)
        while processingEvents.value.count < 2 && ContinuousClock.now < runDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        schedTask.cancel()
        await schedTask.value
        XCTAssertEqual(Array(processingEvents.value.prefix(2)), [true, false], "ProcessingScheduler must emit processingActive true then false")

        // End processing -> archive migration resumes automatically and finishes both meetings cleanly!
        await serviceA.setProcessingActive(false)
        await serviceA.waitForIdle()

        XCTAssertEqual(try macA.db.syncMeeting(note1)?.stage, .synced)
        XCTAssertEqual(try macA.db.syncMeeting(note2)?.stage, .synced)
        XCTAssertTrue(m4aFiles(in: macA, for: rec1).isEmpty)
        XCTAssertTrue(m4aFiles(in: macA, for: rec2).isEmpty)

        // Verify Mac B receives both with zero duplicates.
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600)
        )
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        let notesB = try macB.db.notes()
        XCTAssertEqual(notesB.count, 2)
        XCTAssertEqual(Set(notesB.map(\.id)), Set([note1, note2]))

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testAC4CrashRestartAtEveryStepOfOneArchiveMeetingCreatesNoDuplicates() async throws {
        // Step 1 crash: interrupted while stage == .uploading (before server save).
        do {
            let mac = try await makeMac("crash-step1")
            defer { Task { try? await mac.close() } }
            let server = ArchiveFakeCloudServer()
            let (recID, noteID, _) = try await recordAndProcessTone(
                in: mac, title: "Crash Step 1", startedAt: Date(timeIntervalSince1970: 1_798_500_000), syncEligible: false
            )
            let record = try await mac.db.enqueueArchiveSyncMeeting(
                noteID: noteID, accountHash: ArchiveFakeCloudTransport.defaultAccountHash,
                sortTime: AppDatabase.timestamp(Date(timeIntervalSince1970: 1_798_500_000))
            )
            try await mac.db.updateSyncMeetingStage(record.noteID, stage: .uploading)

            let service = CloudSyncService(
                database: mac.db, recordingStore: { mac.store },
                transportFactory: { ArchiveFakeCloudTransport(server: server, clientID: "mac") },
                pollInterval: .seconds(3600)
            )
            await service.setEnabled(true)
            await service.waitForIdle()
            XCTAssertEqual(try mac.db.syncMeeting(noteID)?.stage, .synced)
            XCTAssertTrue(m4aFiles(in: mac, for: recID).isEmpty)
            let serverCount = await server.recordCount()
            XCTAssertEqual(serverCount, 1)
            await service.setEnabled(false)
        }

        // Step 2 crash: Rev 1 text saved on server under our own writer, process died BEFORE local DB updated from .pending.
        do {
            let mac = try await makeMac("crash-step2")
            defer { Task { try? await mac.close() } }
            let server = ArchiveFakeCloudServer()
            let (recID, noteID, _) = try await recordAndProcessTone(
                in: mac, title: "Crash Step 2", startedAt: Date(timeIntervalSince1970: 1_798_500_000), syncEligible: false
            )
            let ownWriter = "writer-crash-step2"
            try mac.db.setSyncStateValue(Data(ownWriter.utf8), forKey: CloudSyncService.writerIDKey)
            let pkg = try await SyncMeetingTransfer(database: mac.db, store: mac.store).exportPackage(
                noteID: noteID, writer: ownWriter, revision: 1
            )
            await server.put(CloudSyncIncomingRecord(
                recordName: noteID.uuidString,
                recordType: CloudSyncSchema.meetingRecordType,
                zoneName: CloudSyncZones.contentZoneName,
                metadata: pkg.metadata,
                compressedContent: pkg.compressedContent,
                serverRecordArchive: Data("tag-v1".utf8)
            ))
            // Seed transport cursor past Rev 1 so upload hits serverRecordChanged conflict with own writer!
            let transport = ArchiveFakeCloudTransport(server: server, clientID: "mac", enforceConflicts: true)
            await transport.seedCursorToLatest()

            let service = CloudSyncService(
                database: mac.db, recordingStore: { mac.store },
                transportFactory: { transport },
                pollInterval: .seconds(3600)
            )
            await service.setEnabled(true)
            await service.waitForIdle()
            let finalSync = try XCTUnwrap(try mac.db.syncMeeting(noteID))
            XCTAssertEqual(finalSync.stage, .synced)
            XCTAssertEqual(finalSync.audioRefs.count, 2, "Own writer crash recovery must proceed to audio upload")
            XCTAssertTrue(m4aFiles(in: mac, for: recID).isEmpty)
            await service.setEnabled(false)
        }

        // Step 3 crash: Local m4a packed on disk with stage == .audioPending, process died before saveAudio.
        do {
            let mac = try await makeMac("crash-step3")
            defer { Task { try? await mac.close() } }
            let server = ArchiveFakeCloudServer()
            let (recID, noteID, _) = try await recordAndProcessTone(
                in: mac, title: "Crash Step 3", startedAt: Date(timeIntervalSince1970: 1_798_500_000), syncEligible: false
            )
            let ownWriter = "writer-crash-step3"
            try mac.db.setSyncStateValue(Data(ownWriter.utf8), forKey: CloudSyncService.writerIDKey)
            let pkg = try await SyncMeetingTransfer(database: mac.db, store: mac.store).exportPackage(
                noteID: noteID, writer: ownWriter, revision: 1
            )
            await server.put(CloudSyncIncomingRecord(
                recordName: noteID.uuidString, recordType: CloudSyncSchema.meetingRecordType,
                zoneName: CloudSyncZones.contentZoneName, metadata: pkg.metadata,
                compressedContent: pkg.compressedContent, serverRecordArchive: Data("tag-v1".utf8)
            ))
            try mac.db.setSyncStateValue(Data("tag-v1".utf8), forKey: "server_record:\(noteID.uuidString)")
            try await mac.db.saveSyncMeeting(SyncMeetingRecord(
                noteID: noteID, accountHash: ArchiveFakeCloudTransport.defaultAccountHash, origin: .own,
                revision: 1, writer: ownWriter, baseRevision: nil, baseWriter: nil,
                contentSHA256: pkg.metadata.contentSHA256, format: 1, minReader: 1,
                stage: .audioPending, deletedAt: nil, lastAccepted: nil,
                sortTime: AppDatabase.timestamp(Date(timeIntervalSince1970: 1_798_500_000)),
                updatedAt: AppDatabase.timestamp(Date()), audioRefs: [], archive: true
            ))
            _ = try await mac.store.packMeeting(recID)
            XCTAssertEqual(m4aFiles(in: mac, for: recID).count, 2)

            let transport = ArchiveFakeCloudTransport(server: server, clientID: "mac", enforceConflicts: true)
            await transport.seedCursorToLatest()
            let service = CloudSyncService(
                database: mac.db, recordingStore: { mac.store },
                transportFactory: { transport }, pollInterval: .seconds(3600)
            )
            await service.setEnabled(true)
            await service.waitForIdle()
            XCTAssertEqual(try mac.db.syncMeeting(noteID)?.stage, .synced)
            XCTAssertTrue(m4aFiles(in: mac, for: recID).isEmpty)
            await service.setEnabled(false)
        }

        // Step 4 crash: Audio uploaded & verifiedAt written locally, process died BEFORE Meeting Rev 2 saved.
        do {
            let mac = try await makeMac("crash-step4")
            defer { Task { try? await mac.close() } }
            let server = ArchiveFakeCloudServer()
            let (recID, noteID, _) = try await recordAndProcessTone(
                in: mac, title: "Crash Step 4", startedAt: Date(timeIntervalSince1970: 1_798_500_000), syncEligible: false
            )
            let ownWriter = "writer-crash-step4"
            try mac.db.setSyncStateValue(Data(ownWriter.utf8), forKey: CloudSyncService.writerIDKey)
            let pkg = try await SyncMeetingTransfer(database: mac.db, store: mac.store).exportPackage(
                noteID: noteID, writer: ownWriter, revision: 1
            )
            await server.put(CloudSyncIncomingRecord(
                recordName: noteID.uuidString, recordType: CloudSyncSchema.meetingRecordType,
                zoneName: CloudSyncZones.contentZoneName, metadata: pkg.metadata,
                compressedContent: pkg.compressedContent, serverRecordArchive: Data("tag-v1".utf8)
            ))
            try mac.db.setSyncStateValue(Data("tag-v1".utf8), forKey: "server_record:\(noteID.uuidString)")
            try await mac.db.saveSyncMeeting(SyncMeetingRecord(
                noteID: noteID, accountHash: ArchiveFakeCloudTransport.defaultAccountHash, origin: .own,
                revision: 1, writer: ownWriter, baseRevision: nil, baseWriter: nil,
                contentSHA256: pkg.metadata.contentSHA256, format: 1, minReader: 1,
                stage: .audioPending, deletedAt: nil, lastAccepted: nil,
                sortTime: AppDatabase.timestamp(Date(timeIntervalSince1970: 1_798_500_000)),
                updatedAt: AppDatabase.timestamp(Date()), audioRefs: [], archive: true
            ))
            let packed = try await mac.store.packMeeting(recID)
            for (ch, track) in packed {
                let (sha, bytes) = try CloudSyncSchema.fileDigestAndSize(at: track.audio.file)
                let recName = SyncAudioRef.recordName(noteID: noteID, channel: ch.rawValue, sha256: sha)
                await server.putAudio(
                    recordName: recName,
                    metadata: CloudSyncAudioMetadata(sha256: sha, bytes: bytes, frames: track.audio.frames),
                    data: try Data(contentsOf: track.audio.file)
                )
                try await mac.store.markPackedAudioVerified(recID, channel: ch, sha256: sha)
            }

            let transport = ArchiveFakeCloudTransport(server: server, clientID: "mac", enforceConflicts: true)
            await transport.seedCursorToLatest()
            let service = CloudSyncService(
                database: mac.db, recordingStore: { mac.store },
                transportFactory: { transport }, pollInterval: .seconds(3600)
            )
            await service.setEnabled(true)
            await service.waitForIdle()
            XCTAssertEqual(try mac.db.syncMeeting(noteID)?.stage, .synced)
            let audioUploads = await transport.saveAudioCalls.count
            XCTAssertEqual(audioUploads, 0, "Already verified audio must not re-upload on restart")
            XCTAssertTrue(m4aFiles(in: mac, for: recID).isEmpty)
            await service.setEnabled(false)
        }

        // Step 5 crash: Rev 2 saved & stage == .synced, process died BEFORE local m4a evicted.
        do {
            let mac = try await makeMac("crash-step5")
            defer { Task { try? await mac.close() } }
            let server = ArchiveFakeCloudServer()
            let (recID, noteID, _) = try await recordAndProcessTone(
                in: mac, title: "Crash Step 5", startedAt: Date(timeIntervalSince1970: 1_798_500_000), syncEligible: false
            )
            let packed = try await mac.store.packMeeting(recID)
            var refs: [SyncAudioRef] = []
            for ch in [Channel.mic, .remote] {
                let track = try XCTUnwrap(packed[ch])
                let (sha, bytes) = try CloudSyncSchema.fileDigestAndSize(at: track.audio.file)
                try await mac.store.markPackedAudioVerified(recID, channel: ch, sha256: sha)
                refs.append(SyncAudioRef(
                    channel: ch.rawValue,
                    recordName: SyncAudioRef.recordName(noteID: noteID, channel: ch.rawValue, sha256: sha),
                    sha256: sha, bytes: bytes, frames: track.audio.frames
                ))
            }
            try await mac.db.saveSyncMeeting(SyncMeetingRecord(
                noteID: noteID, accountHash: ArchiveFakeCloudTransport.defaultAccountHash, origin: .own,
                revision: 2, writer: "writer-step5", baseRevision: 1, baseWriter: "writer-step5",
                contentSHA256: "sha-step5", format: 1, minReader: 1,
                stage: .synced, deletedAt: nil, lastAccepted: nil,
                sortTime: AppDatabase.timestamp(Date(timeIntervalSince1970: 1_798_500_000)),
                updatedAt: AppDatabase.timestamp(Date()), audioRefs: refs, archive: true
            ))
            XCTAssertEqual(m4aFiles(in: mac, for: recID).count, 2)

            let transport = ArchiveFakeCloudTransport(server: server, clientID: "mac")
            let service = CloudSyncService(
                database: mac.db, recordingStore: { mac.store },
                transportFactory: { transport }, pollInterval: .seconds(3600)
            )
            await service.setEnabled(true)
            await service.waitForIdle()
            XCTAssertTrue(m4aFiles(in: mac, for: recID).isEmpty, "Startup sweep must evict leftover m4a after crash")
            for ch in [Channel.mic, .remote] {
                let state = try await mac.store.packedAudio(for: recID, channel: ch)?.state
                XCTAssertEqual(state, .remote)
            }
            let saves = await transport.saveCalls.count
            XCTAssertEqual(saves, 0, "Already synced meeting must not re-upload on restart")
            await service.setEnabled(false)
        }
    }

    // MARK: - AC5: Fake disk space (< 1 GB + compressed copy) and full iCloud defer and resume

    func testAC5LowDiskSpaceAndFullICloudDeferArchiveAndResumeWhenSpaceReturns() async throws {
        let macA = try await makeMac("ac5-a")
        defer { Task { try? await macA.close() } }

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a")

        let (recID, noteID, _) = try await recordAndProcessTone(
            in: macA, title: "Disk Guarded Archive", startedAt: Date(timeIntervalSince1970: 1_798_500_000), syncEligible: false
        )
        let estimate = try await macA.store.archiveAudioEstimate(for: recID)
        XCTAssertGreaterThan(estimate.estimatedBytes, 0)

        let freeSpace = ArchiveLockedBox<Int64>(CloudSyncService.minimumFreeDiskBytes - 1)
        let clock = ArchiveLockedBox<Date>(Date(timeIntervalSince1970: 1_798_600_000))
        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(7200),
            quotaRetrySeconds: 3600,
            availableDiskBytes: { _ in freeSpace.value },
            now: { clock.value },
            sleep: { _ in try await Task.sleep(for: .seconds(7200)) }
        )

        // 1. Less than 1 GB free -> meeting not taken.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        var saveCount = await transportA.saveCalls.count
        XCTAssertEqual(saveCount, 0)
        XCTAssertNil(try macA.db.syncMeeting(noteID))
        XCTAssertTrue(m4aFiles(in: macA).isEmpty)

        // 2. Exact boundary: 1 GB + estimatedBytes (NOT strictly > 1 GB beyond compressed copy) -> still deferred.
        freeSpace.mutate { $0 = CloudSyncService.minimumFreeDiskBytes + estimate.estimatedBytes }
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        saveCount = await transportA.saveCalls.count
        XCTAssertEqual(saveCount, 0, "AC5: Meeting must require strictly > 1 GB beyond compressed copy")
        XCTAssertNil(try macA.db.syncMeeting(noteID))

        // 3. Space available on Mac, but iCloud storage is full (`quotaExceeded`) during audio upload!
        freeSpace.mutate { $0 = CloudSyncService.minimumFreeDiskBytes + estimate.estimatedBytes + 1_048_576 }
        await transportA.queueSaveAudioErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.quotaExceeded.rawValue, category: .quotaExceeded)
        ])
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        let statusDuringQuota = await serviceA.currentStatus()
        XCTAssertEqual(statusDuringQuota.waitReason, CloudSyncStatus.storageFullMessage)
        XCTAssertTrue(m4aFiles(in: macA).isEmpty, "Local m4a must be removed when iCloud quota is full")
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .audioPending)

        // 4. Advance clock past 1-hour quota cooldown and trigger wake -> meeting finishes automatically!
        clock.mutate { $0 = $0.addingTimeInterval(3605) }
        await serviceA.systemDidWake()
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .synced)
        let statusAfter = await serviceA.currentStatus()
        XCTAssertNil(statusAfter.waitReason)
        XCTAssertTrue(m4aFiles(in: macA).isEmpty)

        await serviceA.setEnabled(false)
    }

    // MARK: - AC6: Damaged audio part transfers text + readable audio; all-unreadable / missing folder transfers text only

    func testAC6DamagedPartTransfersTextAndRemainingAudioAndAllUnreadableTransfersTextOnly() async throws {
        let macA = try await makeMac("ac6-a")
        let macB = try await makeMac("ac6-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = ArchiveFakeCloudTransport(server: server, clientID: "mac-b")

        // 1. Newest: partial damage (2 WAV parts on remote; corrupt part 2, leave part 1 intact).
        let (recPartial, notePartial, _) = try await recordAndProcessTone(
            in: macA, title: "Partially Damaged", startedAt: Date(timeIntervalSince1970: 1_798_530_000),
            durationSeconds: 4, syncEligible: false, splitParts: true
        )
        let partialRecording = try await macA.store.recording(recPartial)
        let remoteTrack = try XCTUnwrap(partialRecording.tracks.first(where: { $0.channel == .remote }))
        XCTAssertEqual(remoteTrack.parts.count, 2)
        let corruptedPartFile = remoteTrack.parts[1].file
        try Data("corrupted-wav-bytes".utf8).write(to: corruptedPartFile, options: .atomic)
        let corruptedDigestBefore = try CloudSyncSchema.fileDigestAndSize(at: corruptedPartFile).sha256

        // 2. Missing folder entirely (U5: text-only).
        let (recNoFolder, noteNoFolder, _) = try await recordAndProcessTone(
            in: macA, title: "Missing Folder", startedAt: Date(timeIntervalSince1970: 1_798_520_000), syncEligible: false
        )
        try FileManager.default.removeItem(
            at: macA.engineRoot.appending(path: "Meetings").appending(path: recNoFolder.uuidString)
        )

        // 3. All WAV parts corrupted (U5: text-only).
        let (recAllCorrupt, noteAllCorrupt, _) = try await recordAndProcessTone(
            in: macA, title: "All Audio Corrupted", startedAt: Date(timeIntervalSince1970: 1_798_510_000), syncEligible: false
        )
        for track in try await macA.store.recording(recAllCorrupt).tracks {
            for part in track.parts {
                try Data("bad-bytes".utf8).write(to: part.file, options: .atomic)
            }
        }

        // 4. Oldest: completely healthy meeting behind all damaged ones.
        let (recHealthy, noteHealthy, _) = try await recordAndProcessTone(
            in: macA, title: "Healthy Behind Damaged", startedAt: Date(timeIntervalSince1970: 1_798_500_000), syncEligible: false
        )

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

        // All 4 meetings synced on Mac A without stalling.
        XCTAssertEqual(try macA.db.syncMeeting(notePartial)?.stage, .synced)
        XCTAssertEqual(try macA.db.syncMeeting(noteNoFolder)?.stage, .synced)
        XCTAssertEqual(try macA.db.syncMeeting(noteNoFolder)?.audioRefs, [], "Missing folder must transfer text only")
        XCTAssertEqual(try macA.db.syncMeeting(noteAllCorrupt)?.stage, .synced)
        XCTAssertEqual(try macA.db.syncMeeting(noteAllCorrupt)?.audioRefs, [], "All unreadable audio must transfer text only")
        XCTAssertEqual(try macA.db.syncMeeting(noteHealthy)?.stage, .synced)
        XCTAssertEqual(try macA.db.syncMeeting(noteHealthy)?.audioRefs.count, 2)

        // Original WAVs (including corrupted part 2) stayed untouched on Mac A, and keepOriginal == true on partial!
        XCTAssertTrue(FileManager.default.fileExists(atPath: corruptedPartFile.path))
        XCTAssertEqual(try CloudSyncSchema.fileDigestAndSize(at: corruptedPartFile).sha256, corruptedDigestBefore)
        let partialRemotePackedA = try await macA.store.packedAudio(for: recPartial, channel: .remote)
        XCTAssertEqual(partialRemotePackedA?.state, .remote)
        XCTAssertEqual(partialRemotePackedA?.keepOriginal, true)
        XCTAssertEqual(partialRemotePackedA?.unreadableParts, [remoteTrack.parts[1].number])
        XCTAssertTrue(m4aFiles(in: macA).isEmpty)

        // Mac B received ALL 4 meetings' text, partial meeting's surviving audio + unreadable gap, and healthy meeting's audio!
        XCTAssertEqual(Set(try macB.db.notes().map(\.id)), Set([notePartial, noteNoFolder, noteAllCorrupt, noteHealthy]))
        let partialRecB = try await macB.store.recording(recPartial)
        let remoteTrackB = try XCTUnwrap(partialRecB.tracks.first(where: { $0.channel == .remote }))
        XCTAssertTrue(remoteTrackB.audioGaps.contains(where: { $0.reason == .unreadable }))
        let survivingSamplesB = try await macB.store.samples(recPartial, channel: .remote, range: Span(0, sec)!)
        XCTAssertTrue(survivingSamplesB.contains { abs(Int($0)) > 1_000 })
        let healthySamplesB = try await macB.store.samples(recHealthy, channel: .remote, range: Span(1 * sec, 2 * sec)!)
        XCTAssertTrue(healthySamplesB.contains { abs(Int($0)) > 1_000 })

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - AC7: Unfinished split/trim waits; audio edit after sync re-uploads new audio

    func testAC7ConflictingEditJournalWaitsAndAudioEditReuploadsNewAudio() async throws {
        let macA = try await makeMac("ac7-a")
        let macB = try await makeMac("ac7-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = ArchiveFakeCloudTransport(server: server, clientID: "mac-b")

        let (recID, noteID, _) = try await recordAndProcessTone(
            in: macA, title: "Trimmed Archive", startedAt: Date(timeIntervalSince1970: 1_798_500_000),
            durationSeconds: 6, syncEligible: false,
            lines: [
                (nil, 0, 1, "Intro chatter"),
                (1, 2, 4, "Important decision"),
                (nil, 4, 5, "Closing remarks")
            ]
        )

        // Start a trim leaving splitJournal in pending-app (`hasConflictingJournal == true`).
        let op1 = UUID()
        let pendingTrim = try await macA.store.trimRecording(recID, .before, at: 2 * sec, operation: op1)
        let conflicting = try await macA.store.hasConflictingJournal(for: recID)
        XCTAssertTrue(conflicting)

        let serviceA = CloudSyncService(
            database: macA.db, recordingStore: { macA.store },
            transportFactory: { transportA }, pollInterval: .seconds(3600),
            editCoalesceSeconds: 0
        )
        let serviceB = CloudSyncService(
            database: macB.db, recordingStore: { macB.store },
            transportFactory: { transportB }, pollInterval: .seconds(3600)
        )

        // While trim journal is active, archive migration MUST NOT take the meeting.
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        let savesDuringEdit = await transportA.saveCalls.count
        XCTAssertEqual(savesDuringEdit, 0, "AC7: Meeting with unfinished trim/split journal must wait")
        XCTAssertNil(try macA.db.syncMeeting(noteID))

        // Finish the trim -> meeting migrates cleanly!
        try await macA.store.finishSplit(pendingTrim.operation, appCommitted: true)
        try await refreshTranscript(in: macA, recordingID: recID)
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let firstSync = try XCTUnwrap(try macA.db.syncMeeting(noteID))
        XCTAssertEqual(firstSync.stage, .synced)
        XCTAssertEqual(firstSync.audioRefs.count, 2)
        let oldAudioNames = Set(firstSync.audioRefs.map(\.recordName))
        XCTAssertTrue(m4aFiles(in: macA, for: recID).isEmpty)

        // Now trim the ALREADY-SYNCED archive meeting again (modifies `parts`, deletes `packedAudio`)
        // and run `syncNow()` without calling `recordingBecameReady` -> must detect changed `parts` and upload new audio!
        let op2 = UUID()
        let pendingTrim2 = try await macA.store.trimRecording(recID, .after, at: 2 * sec, operation: op2)
        try await macA.store.finishSplit(pendingTrim2.operation, appCommitted: true)
        try await refreshTranscript(in: macA, recordingID: recID)

        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let secondSync = try XCTUnwrap(try macA.db.syncMeeting(noteID))
        XCTAssertEqual(secondSync.stage, .synced)
        XCTAssertGreaterThan(secondSync.revision, firstSync.revision)
        let newAudioNames = Set(secondSync.audioRefs.map(\.recordName))
        XCTAssertEqual(newAudioNames.count, 2)
        XCTAssertNotEqual(newAudioNames, oldAudioNames, "AC7: Audio edit must publish new audio refs")
        XCTAssertTrue(m4aFiles(in: macA, for: recID).isEmpty, "AC3: Local m4a must be evicted after re-upload too")

        // Superseded server audio records were deleted, and Mac B receives the trimmed audio!
        let serverAudioNames = await server.audioRecordNames()
        XCTAssertEqual(serverAudioNames, newAudioNames)
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        let syncedAudioFramesB = try await macB.store.packedAudio(for: recID, channel: .remote)?.frames
        let expectedFramesA = try await macA.store.trackFrameCount(for: recID, channel: .remote)
        XCTAssertEqual(syncedAudioFramesB, expectedFramesA)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - AC8: Existing server record never overwritten (foreign adopted, deleted stays dead, future minReader waits, own resumes)

    func testAC8ExistingServerRecordNeverOverwrittenForeignAdoptedDeletedStaysDeadOwnResumed() async throws {
        let macA = try await makeMac("ac8-a")
        let macForeign = try await makeMac("ac8-foreign")
        defer { Task { try? await macA.close(); try? await macForeign.close() } }

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a", enforceConflicts: true)

        let ownWriter = "writer-mac-a"
        let foreignWriter = "writer-mac-foreign"
        try macA.db.setSyncStateValue(Data(ownWriter.utf8), forKey: CloudSyncService.writerIDKey)

        // 1. Foreign live record already on server (same recordingID, different title/writer).
        let foreignRecID = UUID()
        let (_, foreignNoteID, _) = try await recordAndProcessTone(
            in: macA, recordingID: foreignRecID, title: "Local Copy Before Conflict",
            startedAt: Date(timeIntervalSince1970: 1_798_530_000), syncEligible: false
        )
        _ = try await recordAndProcessTone(
            in: macForeign, recordingID: foreignRecID, title: "Authoritative Foreign Version",
            startedAt: Date(timeIntervalSince1970: 1_798_530_000), syncEligible: false,
            lines: [(nil, 0, 1, "Foreign Mac transcript line")]
        )
        try macForeign.db.rename(foreignNoteID, to: "Foreign Manual Title")
        let foreignPkg = try await SyncMeetingTransfer(database: macForeign.db, store: macForeign.store).exportPackage(
            noteID: foreignNoteID, writer: foreignWriter, revision: 1
        )
        await server.put(CloudSyncIncomingRecord(
            recordName: foreignNoteID.uuidString, recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName, metadata: foreignPkg.metadata,
            compressedContent: foreignPkg.compressedContent, serverRecordArchive: Data("foreign-tag-1".utf8)
        ))

        // 2. Deleted tombstone already on server for another local archive meeting.
        let (_, deletedNoteID, _) = try await recordAndProcessTone(
            in: macA, title: "Locally Present But Remotely Deleted",
            startedAt: Date(timeIntervalSince1970: 1_798_520_000), syncEligible: false
        )
        let tombstonePkg = SyncMeetingPackage.tombstone(
            noteID: deletedNoteID, revision: 2, writer: foreignWriter,
            baseRevision: 1, baseWriter: foreignWriter, deletedAt: Date(timeIntervalSince1970: 1_798_525_000)
        )
        await server.put(CloudSyncIncomingRecord(
            recordName: deletedNoteID.uuidString, recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName, metadata: tombstonePkg.metadata,
            compressedContent: nil, serverRecordArchive: Data("tombstone-tag-2".utf8)
        ))

        // 3. Future minReader record already on server for a third local archive meeting.
        let (_, futureNoteID, _) = try await recordAndProcessTone(
            in: macA, title: "Future Format On Server",
            startedAt: Date(timeIntervalSince1970: 1_798_510_000), syncEligible: false
        )
        let futureMeta = SyncMeetingMetadata(
            noteID: futureNoteID, format: 99, minReader: 99, revision: 1,
            writer: foreignWriter, contentSHA256: "future-sha"
        )
        await server.put(CloudSyncIncomingRecord(
            recordName: futureNoteID.uuidString, recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName, metadata: futureMeta,
            compressedContent: nil, serverRecordArchive: Data("future-tag-1".utf8)
        ))

        // 4. Own crashed Rev 1 record (same `ownWriter`) already on server for a fourth local archive meeting.
        let (ownRecID, ownNoteID, _) = try await recordAndProcessTone(
            in: macA, title: "Own Crashed Upload",
            startedAt: Date(timeIntervalSince1970: 1_798_500_000), syncEligible: false
        )
        let ownPkg = try await SyncMeetingTransfer(database: macA.db, store: macA.store).exportPackage(
            noteID: ownNoteID, writer: ownWriter, revision: 1
        )
        await server.put(CloudSyncIncomingRecord(
            recordName: ownNoteID.uuidString, recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName, metadata: ownPkg.metadata,
            compressedContent: ownPkg.compressedContent, serverRecordArchive: Data("own-tag-1".utf8)
        ))

        // Advance transportA cursor past all 4 pre-existing server records so archive upload hits
        // real server-side `.conflict` (serverRecordChanged) on EVERY ONE of the 4 cases!
        await transportA.seedCursorToLatest()

        let serviceA = CloudSyncService(
            database: macA.db, recordingStore: { macA.store },
            transportFactory: { transportA }, pollInterval: .seconds(3600)
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        // Case 1: Foreign record was NOT overwritten on server, AND was adopted into Mac A!
        let serverForeign = await server.record(named: foreignNoteID.uuidString)
        XCTAssertEqual(serverForeign?.metadata?.writer, foreignWriter, "AC8: Foreign server record must never be overwritten")
        XCTAssertEqual(serverForeign?.metadata?.revision, 1)
        let localForeignSync = try XCTUnwrap(try macA.db.syncMeeting(foreignNoteID))
        XCTAssertEqual(localForeignSync.writer, foreignWriter)
        XCTAssertEqual(localForeignSync.stage, .synced)
        let localForeignSummary = try XCTUnwrap(try macA.db.noteSummaries().first(where: { $0.id == foreignNoteID }))
        XCTAssertEqual(localForeignSummary.manualTitle, "Foreign Manual Title", "AC8: Foreign version must be accepted locally")

        // Case 2: Tombstone was NOT resurrected on server, AND local card stayed intact on Mac A!
        let serverDeleted = await server.record(named: deletedNoteID.uuidString)
        XCTAssertNotNil(serverDeleted?.metadata?.deletedAt, "AC8: Deleted server record must not be resurrected")
        XCTAssertEqual(serverDeleted?.metadata?.revision, 2)
        XCTAssertNotNil(try macA.db.note(deletedNoteID), "U9: Local card must remain intact on Mac A")
        let localDeletedSync = try XCTUnwrap(try macA.db.syncMeeting(deletedNoteID))
        XCTAssertNotNil(localDeletedSync.deletedAt)
        XCTAssertEqual(localDeletedSync.stage, .synced)

        // Case 3: Future minReader record was NOT overwritten and Mac A waits for Since update!
        let serverFuture = await server.record(named: futureNoteID.uuidString)
        XCTAssertEqual(serverFuture?.metadata?.minReader, 99, "AC8: Future minReader server record must not be overwritten")
        XCTAssertEqual(try macA.db.syncMeeting(futureNoteID)?.stage, .needsUpdate)
        let status = await serviceA.currentStatus()
        XCTAssertEqual(status.waitReason, CloudSyncStatus.updateRequiredMessage)

        // Case 4: Own crashed Rev 1 continued to audio upload & Rev 2 cleanly!
        let serverOwn = await server.record(named: ownNoteID.uuidString)
        XCTAssertEqual(serverOwn?.metadata?.writer, ownWriter)
        XCTAssertEqual(serverOwn?.metadata?.revision, 2)
        XCTAssertEqual(serverOwn?.metadata?.audio.count, 2, "AC8: Own record after crash must finish audio upload")
        XCTAssertEqual(try macA.db.syncMeeting(ownNoteID)?.stage, .synced)
        XCTAssertTrue(m4aFiles(in: macA, for: ownRecID).isEmpty)

        // Subsequent passes must NOT re-attempt foreign, deleted, or future records.
        let savesBeforeRepeat = await transportA.saveCalls.count
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        let savesAfterRepeat = await transportA.saveCalls.count
        XCTAssertEqual(savesAfterRepeat, savesBeforeRepeat)

        await serviceA.setEnabled(false)
    }

    // MARK: - AC9: Disable, sign-out, and account switch stop archive migration; everything stays on Mac

    func testAC9DisableSignOutAndAccountSwitchStopArchiveAndPreserveAllLocalData() async throws {
        let macA = try await makeMac("ac9-a")
        defer { Task { try? await macA.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_archive-acct-a")
        let hashB = CloudSyncAccountIdentity.hash(recordName: "_archive-acct-b")
        let serverA = ArchiveFakeCloudServer()
        let serverB = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: serverA, clientID: "mac-a", accountState: .available(accountHash: hashA))

        let (_, note1, _) = try await recordAndProcessTone(
            in: macA, title: "Archive 1", startedAt: Date(timeIntervalSince1970: 1_798_500_000), syncEligible: false
        )
        let (_, note2, _) = try await recordAndProcessTone(
            in: macA, title: "Archive 2", startedAt: Date(timeIntervalSince1970: 1_798_510_000), syncEligible: false
        )
        let (_, note3, _) = try await recordAndProcessTone(
            in: macA, title: "Archive 3", startedAt: Date(timeIntervalSince1970: 1_798_520_000), syncEligible: false
        )
        let wavsBefore = try wavDigests(in: macA)

        let service = CloudSyncService(
            database: macA.db, recordingStore: { macA.store },
            transportFactory: { transportA }, pollInterval: .seconds(3600)
        )

        // 1. Disable sync right after note3 finishes its audio Rev 2 -> note2 & note1 must NOT upload!
        await transportA.setSaveMeetingHook { outgoing in
            if outgoing.metadata.noteID == note3 && !outgoing.metadata.audio.isEmpty {
                Task { await service.setEnabled(false) }
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        await service.setEnabled(true)
        await service.waitForIdle()
        await transportA.setSaveMeetingHook(nil)
        await service.setEnabled(false)
        await service.waitForIdle()

        XCTAssertNil(try macA.db.syncMeeting(note1), "AC9: Turning sync off must stop archive migration")
        XCTAssertEqual(try wavDigests(in: macA), wavsBefore)
        XCTAssertEqual(try macA.db.notes().count, 3)

        // 2. Re-enable on Account A, then sign out mid-migration -> stops immediately, local data intact!
        await transportA.setSaveMeetingHook { outgoing in
            if outgoing.metadata.noteID == note2 && !outgoing.metadata.audio.isEmpty {
                await transportA.setAccountState(.signedOut)
                await transportA.emitAccountEvent(.signOut(previousAccountHash: hashA))
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        await service.setEnabled(true)
        await service.waitForIdle()
        await transportA.setSaveMeetingHook(nil)
        await service.syncNow()
        await service.waitForIdle()

        XCTAssertNil(try macA.db.syncMeeting(note1), "AC9: Sign-out must stop archive migration")
        XCTAssertEqual(try wavDigests(in: macA), wavsBefore)
        XCTAssertEqual(try macA.db.notes().count, 3)

        // 3. Switch to Account B -> ZERO remaining Account A archive meetings may upload to Account B!
        await transportA.setAccountState(.available(accountHash: hashB), server: serverB)
        await service.accountStatusDidChange()
        await service.waitForIdle()
        await service.syncNow()
        await service.waitForIdle()

        let serverBCount = await serverB.recordCount()
        XCTAssertEqual(serverBCount, 0, "AC9: Account switch must stop archive migration and never leak old meetings to Account B")
        XCTAssertNil(try macA.db.syncMeeting(note1))
        XCTAssertEqual(try wavDigests(in: macA), wavsBefore)
        XCTAssertEqual(try macA.db.notes().count, 3)

        // 4. Switch BACK to Account A -> remaining archive meeting (`note1`) finishes cleanly!
        await transportA.setAccountState(.available(accountHash: hashA), server: serverA)
        await transportA.emitAccountEvent(.switchAccounts(previousAccountHash: hashB, currentAccountHash: hashA))
        try await waitForCloudSyncCondition("Archive meeting did not finish syncing after returning to Account A") {
            try macA.db.syncMeeting(note1)?.stage == .synced
        }
        await service.waitForIdle()

        XCTAssertEqual(try macA.db.syncMeeting(note1)?.stage, .synced)
        XCTAssertEqual(try macA.db.syncMeeting(note1)?.accountHash, hashA)
        XCTAssertEqual(try wavDigests(in: macA), wavsBefore)
        XCTAssertTrue(m4aFiles(in: macA).isEmpty)

        await service.setEnabled(false)
    }

    // MARK: - Review Round 1 Regressions (Findings 1-8)

    func testRound1SplitChildCreatedUnderAccountBNeverLeaksIntoAccountAArchive() async throws {
        let macA = try await makeMac("r1-f1-split")
        defer { Task { try? await macA.close() } }

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_r1-f1-acct-a")
        let hashB = CloudSyncAccountIdentity.hash(recordName: "_r1-f1-acct-b")
        let serverA = ArchiveFakeCloudServer()
        let serverB = ArchiveFakeCloudServer()
        let transport = ArchiveFakeCloudTransport(server: serverA, clientID: "mac-a", accountState: .available(accountHash: hashA))

        let service = CloudSyncService(
            database: macA.db, recordingStore: { macA.store },
            transportFactory: { transport }, pollInterval: .seconds(3600)
        )
        // Bind archive to Account A.
        await service.setEnabled(true)
        await service.waitForIdle()

        // Switch to Account B and record a 6-second meeting under Account B.
        let commitsBeforeSwitchToB = await transport.commitCalls
        await transport.setAccountState(.available(accountHash: hashB), server: serverB)
        await transport.emitAccountEvent(.switchAccounts(previousAccountHash: hashA, currentAccountHash: hashB))
        try await waitForCloudSyncCondition("Account B sync pass did not complete after switch") {
            let active = await service.activeAccount()
            let commits = await transport.commitCalls
            return active == hashB && commits > commitsBeforeSwitchToB
        }
        await service.waitForIdle()

        let (recB, noteB, _) = try await recordAndProcessTone(
            in: macA, title: "Account B Split Call", startedAt: Date(timeIntervalSince1970: 1_798_550_000),
            durationSeconds: 6, syncEligible: true, syncAccountHash: hashB,
            lines: [
                (nil, 0, 2, "First half on account B"),
                (1, 3, 5, "Second half on account B")
            ]
        )
        await service.recordingBecameReady(noteID: noteB)
        await service.waitForIdle()

        // Split the Account B meeting through real AppDatabase.applyRecordingEdit!
        let op = UUID()
        let targetRec = UUID()
        let targetNote = RecordingNote.id(targetRec)
        let position = try await macA.store.recordingEditPosition(recB)
        try await macA.db.markRecordingEdit(op, source: recB, second: targetRec, startUS: position.startUS, revision: nil)
        let edit = try await macA.store.splitRecording(recB, at: 3 * sec, into: targetRec, operation: op)
        try await macA.db.applyRecordingEdit(edit, in: macA.store, calendar: { _ in .init() }, showVoiceNames: false)
        try await macA.store.finishSplit(edit.operation, appCommitted: true)

        // Child note must inherit Account B binding immediately!
        XCTAssertEqual(try macA.db.syncMeeting(targetNote)?.accountHash, hashB)

        // Switch BACK to Account A -> neither part of Account B's split meeting may upload to Account A!
        let commitsBeforeSwitchToA = await transport.commitCalls
        await transport.setAccountState(.available(accountHash: hashA), server: serverA)
        await transport.emitAccountEvent(.switchAccounts(previousAccountHash: hashB, currentAccountHash: hashA))
        try await waitForCloudSyncCondition("Account A sync pass did not complete after returning from Account B") {
            let active = await service.activeAccount()
            let commits = await transport.commitCalls
            return active == hashA && commits > commitsBeforeSwitchToA
        }
        await service.waitForIdle()
        await service.syncNow()
        await service.waitForIdle()

        let serverACount = await serverA.recordCount()
        XCTAssertEqual(serverACount, 0, "F1: Split child of Account B meeting must never leak into Account A")
        await service.setEnabled(false)
    }

    func testRound1UnacceptedArchiveConflictNeverCachesServerChangeTagToOverwriteOnRetry() async throws {
        let macA = try await makeMac("r1-f2-tag")
        defer { Task { try? await macA.close() } }

        let server = ArchiveFakeCloudServer()
        let transport = ArchiveFakeCloudTransport(server: server, clientID: "mac-a", enforceConflicts: true)

        let (_, noteUnparseable, _) = try await recordAndProcessTone(
            in: macA, title: "Local vs Unparseable Server", startedAt: Date(timeIntervalSince1970: 1_798_520_000), syncEligible: false
        )
        let (_, noteMissingContent, _) = try await recordAndProcessTone(
            in: macA, title: "Local vs Foreign Without Content", startedAt: Date(timeIntervalSince1970: 1_798_510_000), syncEligible: false
        )

        // 1. Server holds a record with undecodable metadata (`metadata == nil`) and a valid change tag.
        await server.put(CloudSyncIncomingRecord(
            recordName: noteUnparseable.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName,
            metadata: nil,
            compressedContent: nil,
            serverRecordArchive: Data("unparseable-tag-1".utf8)
        ))
        // 2. Server holds a foreign record whose conflict response omits CKAsset content (`compressedContent == nil`).
        let foreignMeta = SyncMeetingMetadata(
            noteID: noteMissingContent, format: 1, minReader: 1, revision: 1,
            writer: "foreign-writer-f2", contentSHA256: "foreign-sha"
        )
        await server.put(CloudSyncIncomingRecord(
            recordName: noteMissingContent.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName,
            metadata: foreignMeta,
            compressedContent: nil,
            serverRecordArchive: Data("foreign-nocontent-tag-1".utf8)
        ))
        await transport.seedCursorToLatest()

        let service = CloudSyncService(
            database: macA.db, recordingStore: { macA.store },
            transportFactory: { transport }, pollInterval: .seconds(3600)
        )
        // Run THREE full sync passes (initial + two retries): neither server record may ever be overwritten!
        await service.setEnabled(true)
        await service.waitForIdle()
        await service.syncNow()
        await service.waitForIdle()
        await service.syncNow()
        await service.waitForIdle()

        let serverRec1 = await server.record(named: noteUnparseable.uuidString)
        XCTAssertNil(serverRec1?.metadata, "F2: Unparseable server record must never be overwritten on retry")
        XCTAssertEqual(serverRec1?.serverRecordArchive, Data("unparseable-tag-1".utf8))
        XCTAssertNil(try macA.db.syncStateValue(forKey: "server_record:\(noteUnparseable.uuidString)"))

        let serverRec2 = await server.record(named: noteMissingContent.uuidString)
        XCTAssertEqual(serverRec2?.metadata?.writer, "foreign-writer-f2", "F2: Foreign record without content must never be overwritten on retry")
        XCTAssertEqual(serverRec2?.serverRecordArchive, Data("foreign-nocontent-tag-1".utf8))
        XCTAssertNil(try macA.db.syncStateValue(forKey: "server_record:\(noteMissingContent.uuidString)"))

        await service.setEnabled(false)
    }

    func testRound1ForeignVersionImportedWhileArchiveInAudioPendingStopsLocalAudioOverwrite() async throws {
        let macA = try await makeMac("r1-f3-a")
        let macB = try await makeMac("r1-f3-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a", enforceConflicts: true)

        let sharedRecID = UUID()
        let (_, noteID, _) = try await recordAndProcessTone(
            in: macA, recordingID: sharedRecID, title: "Local Archive Before B",
            startedAt: Date(timeIntervalSince1970: 1_798_520_000), syncEligible: false
        )
        _ = try await recordAndProcessTone(
            in: macB, recordingID: sharedRecID, title: "Mac B Newer Version",
            startedAt: Date(timeIntervalSince1970: 1_798_520_000), syncEligible: false,
            lines: [(nil, 0, 1, "Mac B authoritative update")]
        )
        try macB.db.rename(noteID, to: "Mac B Authoritative Title")

        let writerA = "writer-mac-a-f3"
        try macA.db.setSyncStateValue(Data(writerA.utf8), forKey: CloudSyncService.writerIDKey)
        // Mac A already uploaded Rev 1 text and is currently waiting in `.audioPending` with empty audioRefs.
        try await macA.db.saveSyncMeeting(SyncMeetingRecord(
            noteID: noteID, accountHash: ArchiveFakeCloudTransport.defaultAccountHash, origin: .own,
            revision: 1, writer: writerA, baseRevision: nil, baseWriter: nil,
            contentSHA256: "old-sha-a", format: 1, minReader: 1,
            stage: .audioPending, deletedAt: nil, lastAccepted: nil,
            sortTime: AppDatabase.timestamp(Date(timeIntervalSince1970: 1_798_520_000)),
            updatedAt: AppDatabase.timestamp(Date()), audioRefs: [], archive: true
        ))

        // Before Mac A publishes audio, Mac B saves Rev 2 (also with empty audioRefs) on the server!
        let pkgB = try await SyncMeetingTransfer(database: macB.db, store: macB.store).exportPackage(
            noteID: noteID, writer: "writer-mac-b-f3", revision: 2, baseRevision: 1, baseWriter: writerA, audio: []
        )
        await server.put(CloudSyncIncomingRecord(
            recordName: noteID.uuidString, recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName, metadata: pkgB.metadata,
            compressedContent: pkgB.compressedContent, serverRecordArchive: Data("tag-b-rev2".utf8)
        ))

        let serviceA = CloudSyncService(
            database: macA.db, recordingStore: { macA.store },
            transportFactory: { transportA }, pollInterval: .seconds(3600)
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // Mac A must adopt Mac B's Rev 2 as `.synced` and NEVER upload Mac A's audio or overwrite Mac B's record!
        let localSync = try XCTUnwrap(try macA.db.syncMeeting(noteID))
        XCTAssertEqual(localSync.writer, "writer-mac-b-f3")
        XCTAssertEqual(localSync.stage, .synced, "F3: Foreign version imported over archive audioPending must transition to .synced")
        let serverRec = await server.record(named: noteID.uuidString)
        XCTAssertEqual(serverRec?.metadata?.writer, "writer-mac-b-f3")
        XCTAssertEqual(serverRec?.metadata?.revision, 2)
        let saveCountA = await transportA.saveCalls.count
        let audioSaveCountA = await transportA.saveAudioCalls.count
        XCTAssertEqual(saveCountA, 0)
        XCTAssertEqual(audioSaveCountA, 0)

        await serviceA.setEnabled(false)
    }

    func testRound1TrimmedArchiveDoesNotPublishNewTranscriptWithStaleOldAudioOnQuotaError() async throws {
        let macA = try await makeMac("r1-f4-trim-quota")
        defer { Task { try? await macA.close() } }

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a")

        let (recID, noteID, _) = try await recordAndProcessTone(
            in: macA, title: "Trim Quota Consistency", startedAt: Date(timeIntervalSince1970: 1_798_500_000),
            durationSeconds: 6, syncEligible: false,
            lines: [
                (nil, 0, 1, "Prefix to remove"),
                (1, 2, 4, "Kept discussion"),
                (nil, 4, 5, "Ending note")
            ]
        )
        let clock = ArchiveLockedBox<Date>(Date(timeIntervalSince1970: 1_798_600_000))
        let serviceA = CloudSyncService(
            database: macA.db, recordingStore: { macA.store },
            transportFactory: { transportA }, pollInterval: .seconds(7200),
            editCoalesceSeconds: 0, quotaRetrySeconds: 3600, now: { clock.value },
            sleep: { _ in try await Task.sleep(for: .seconds(7200)) }
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        let rawBeforeTrim = await server.record(named: noteID.uuidString)
        let serverBeforeTrim = try XCTUnwrap(rawBeforeTrim)
        XCTAssertEqual(serverBeforeTrim.metadata?.revision, 2)
        let oldAudioRefs = serverBeforeTrim.metadata?.audio ?? []
        XCTAssertEqual(oldAudioRefs.count, 2)

        // Trim from the start, then inject quotaExceeded on saveAudio.
        let trim = try await macA.store.trimRecording(recID, .before, at: 2 * sec, operation: UUID())
        try await macA.store.finishSplit(trim.operation, appCommitted: true)
        try await refreshTranscript(in: macA, recordingID: recID)

        let savesBefore = await transportA.saveCalls.count
        await transportA.queueSaveAudioErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.quotaExceeded.rawValue, category: .quotaExceeded)
        ])
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        // F4: ZERO Meeting text saves may have happened before new audio succeeded!
        let savesAfterQuota = await transportA.saveCalls.count
        XCTAssertEqual(savesAfterQuota, savesBefore, "F4: Must not publish trimmed transcript with stale old audioRefs")
        let rawDuringQuota = await server.record(named: noteID.uuidString)
        let serverDuringQuota = try XCTUnwrap(rawDuringQuota)
        XCTAssertEqual(serverDuringQuota.metadata?.revision, 2)
        XCTAssertEqual(serverDuringQuota.metadata?.audio, oldAudioRefs)
        XCTAssertTrue(m4aFiles(in: macA, for: recID).isEmpty)

        // Advance clock past quota cooldown -> new audio uploads and Rev 3 publishes atomically together!
        clock.mutate { $0 = $0.addingTimeInterval(3605) }
        await serviceA.systemDidWake()
        await serviceA.waitForIdle()

        let rawAfterRecovery = await server.record(named: noteID.uuidString)
        let serverAfterRecovery = try XCTUnwrap(rawAfterRecovery)
        XCTAssertEqual(serverAfterRecovery.metadata?.revision, 3)
        XCTAssertEqual(serverAfterRecovery.metadata?.audio.count, 2)
        XCTAssertNotEqual(serverAfterRecovery.metadata?.audio, oldAudioRefs)
        XCTAssertTrue(m4aFiles(in: macA, for: recID).isEmpty)
        await serviceA.setEnabled(false)
    }

    func testRound1AudioEditCompletingDuringSaveMeetingIsNotLost() async throws {
        let macA = try await makeMac("r1-f5-inflight-edit")
        defer { Task { try? await macA.close() } }

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a")

        let (recID, noteID, _) = try await recordAndProcessTone(
            in: macA, title: "Concurrent Edit During Save", startedAt: Date(timeIntervalSince1970: 1_798_500_000),
            durationSeconds: 6, syncEligible: false,
            lines: [
                (nil, 0, 1, "Intro"),
                (1, 2, 4, "Body"),
                (nil, 4, 5, "Outro")
            ]
        )

        let serviceA = CloudSyncService(
            database: macA.db, recordingStore: { macA.store },
            transportFactory: { transportA }, pollInterval: .seconds(3600)
        )

        // Perform a real trim WHILE `transport.saveMeeting` for Rev 2 (audio publication) is in flight!
        let editedInFlight = ArchiveLockedBox<Bool>(false)
        let cutAt = 3 * sec
        await transportA.setSaveMeetingHook { outgoing in
            guard !outgoing.metadata.audio.isEmpty else { return }
            var shouldEdit = false
            editedInFlight.mutate { flag in
                if !flag {
                    flag = true
                    shouldEdit = true
                }
            }
            if shouldEdit {
                let trim = try await macA.store.trimRecording(recID, .after, at: cutAt, operation: UUID())
                try await macA.store.finishSplit(trim.operation, appCommitted: true)
            }
        }

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        await transportA.setSaveMeetingHook(nil)

        // F5: Because `parts` changed during `saveMeeting`, stage must be `.audioPending` (NOT `.synced`!)
        // or already have published a 3rd revision with the trimmed frame count!
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let finalSync = try XCTUnwrap(try macA.db.syncMeeting(noteID))
        let expectedFrames = try await macA.store.trackFrameCount(for: recID, channel: .remote)
        XCTAssertEqual(finalSync.stage, .synced)
        XCTAssertGreaterThanOrEqual(finalSync.revision, 3, "F5: Concurrent trim during saveMeeting must trigger follow-up audio publication")
        XCTAssertEqual(finalSync.audioRefs.first(where: { $0.channel == "remote" })?.frames, expectedFrames)
        XCTAssertTrue(m4aFiles(in: macA, for: recID).isEmpty)

        await serviceA.setEnabled(false)
    }

    func testRound1PartiallyDamagedArchivePlaysHealthyPartViaPlaybackSamplesOnOriginMacAndNoWAVReadsOnLaunch() async throws {
        let macA = try await makeMac("r1-f6-f8-origin")
        defer { Task { try? await macA.close() } }

        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "mac-a")

        let (recID, noteID, _) = try await recordAndProcessTone(
            in: macA, title: "Origin Damaged Playback", startedAt: Date(timeIntervalSince1970: 1_798_500_000),
            durationSeconds: 4, syncEligible: false, splitParts: true
        )
        let recording = try await macA.store.recording(recID)
        let remoteTrack = try XCTUnwrap(recording.tracks.first(where: { $0.channel == .remote }))
        let healthyPartFile = remoteTrack.parts[0].file
        let corruptedPartFile = remoteTrack.parts[1].file
        try Data("truncated".utf8).write(to: corruptedPartFile, options: .atomic)
        let corruptedDigest = try CloudSyncSchema.fileDigestAndSize(at: corruptedPartFile).sha256

        let serviceA = CloudSyncService(
            database: macA.db, recordingStore: { macA.store },
            transportFactory: { transportA }, pollInterval: .seconds(3600)
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .synced)
        XCTAssertTrue(m4aFiles(in: macA, for: recID).isEmpty)

        // F6: Play healthy part 1 on the ORIGIN Mac through real `playbackSamples` (which runs `PlaybackLevel.measure`
        // across ALL parts including corrupted part 2)! Must succeed without throwing `audioNotDownloaded`
        // and must NOT quarantine or modify the original corrupted WAV!
        var collectedFloats: [Float] = []
        try await macA.store.playbackSamples(recID, channel: .remote, range: Span(0, sec)!) { chunk in
            collectedFloats.append(contentsOf: chunk)
        }
        XCTAssertEqual(collectedFloats.count, 24_000)
        XCTAssertTrue(collectedFloats.contains { abs($0) > 0.05 }, "F6: Healthy part must play cleanly on origin Mac")
        XCTAssertTrue(FileManager.default.fileExists(atPath: corruptedPartFile.path), "F6: Corrupted WAV must not be quarantined or removed")
        XCTAssertEqual(try CloudSyncSchema.fileDigestAndSize(at: corruptedPartFile).sha256, corruptedDigest)

        // F8: Launch reconciliation calls `recordingBecameReady` for every synced archive meeting.
        // Prove it reads ZERO WAV bytes: make the healthy WAV unreadable (chmod 000) and call `recordingBecameReady`.
        // If `exportPackage`/`unreadableParts` ran, it would see unreadable audio and re-queue `.pending`!
        let savesBefore = await transportA.saveCalls.count
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: healthyPartFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: healthyPartFile.path) }

        await serviceA.recordingBecameReady(noteID: noteID)
        await serviceA.waitForIdle()

        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .synced, "F8: Unchanged synced archive must not re-read WAVs on launch reconcile")
        let savesAfter = await transportA.saveCalls.count
        XCTAssertEqual(savesAfter, savesBefore)

        await serviceA.setEnabled(false)
    }

    // MARK: - Round 2 Regression: Pre-v33 Split Child Account Isolation (P1)

    /// Verifies both the `v33-sync-archive` migration backfill and `nextArchiveSyncCandidates` defense-in-depth:
    /// a meeting recorded and split under Account B before upgrading from v32 must inherit Account B's binding
    /// and never leak into Account A's archive queue.
    func testRound2PreV32SplitChildFromAnotherAccountNeverLeaksIntoArchiveAccount() async throws {
        let dir = root.appending(path: "r2-prev32-split-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let hashA = CloudSyncAccountIdentity.hash(recordName: "_r2-account-a")
        let hashB = CloudSyncAccountIdentity.hash(recordName: "_r2-account-b")

        // Part 1: Upgrade an actual v32 database containing a split child recorded under Account B.
        let dbURL = dir.appending(path: "v32-upgrade.sqlite")
        let parentRecID = UUID()
        let childRecID = UUID()
        let grandchildRecID = UUID()
        let parentNoteID = RecordingNote.id(parentRecID)
        let childNoteID = RecordingNote.id(childRecID)
        let grandchildNoteID = RecordingNote.id(grandchildRecID)
        do {
            let initial = try AppDatabase(url: dbURL)
            let startStr = AppDatabase.timestamp(Date(timeIntervalSince1970: 1_760_100_000))
            try await initial.writer.write { db in
                try db.execute(sql: "DROP INDEX syncMeetings_archive_queue")
                try db.execute(sql: "ALTER TABLE syncMeetings DROP COLUMN archive")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v33-sync-archive'")

                for (noteID, recID, title) in [
                    (parentNoteID, parentRecID, "Account B parent"),
                    (childNoteID, childRecID, "Account B split child"),
                    (grandchildNoteID, grandchildRecID, "Account B split grandchild")
                ] {
                    try db.execute(sql: """
                        INSERT INTO notes (id, plaudID, title, start, transcriptStatus)
                        VALUES (?, ?, ?, ?, 'ready')
                        """, arguments: [noteID.uuidString, RecordingNote.source(recID), title, startStr])
                }
                // Only parent was in syncMeetings under v32 (bound to Account B).
                try db.execute(sql: """
                    INSERT INTO syncMeetings (
                        noteID, accountHash, origin, revision, writer,
                        baseRevision, baseWriter, contentSHA256, format, minReader,
                        stage, deletedAt, lastAccepted, sortTime, updatedAt, audioRefs
                    ) VALUES (?, ?, 'own', 2, 'writer-b', NULL, NULL, 'sha', 1, 1, 'synced', NULL, NULL, ?, ?, '[]')
                    """, arguments: [parentNoteID.uuidString, hashB, startStr, startStr])
                // Pre-v33 split chain: parent -> child -> grandchild.
                try db.execute(sql: "INSERT INTO recordingEdits VALUES (?,?,?,?,?,?)",
                               arguments: [UUID().uuidString, "split", parentRecID.uuidString, childRecID.uuidString, 1000, Data("[]".utf8)])
                try db.execute(sql: "INSERT INTO recordingEdits VALUES (?,?,?,?,?,?)",
                               arguments: [UUID().uuidString, "split", childRecID.uuidString, grandchildRecID.uuidString, 2000, Data("[]".utf8)])
            }
        }

        // Reopen DB: `v33-sync-archive` migration must backfill Account B binding onto both split descendants.
        let upgraded = try AppDatabase(url: dbURL)
        XCTAssertEqual(try upgraded.syncMeeting(childNoteID)?.accountHash, hashB)
        XCTAssertEqual(try upgraded.syncMeeting(grandchildNoteID)?.accountHash, hashB)

        // Under Account A, neither child nor grandchild may appear as an archive candidate.
        let candidatesA = try await upgraded.nextArchiveSyncCandidates(accountHash: hashA)
        XCTAssertFalse(candidatesA.map(\.noteID).contains(childNoteID))
        XCTAssertFalse(candidatesA.map(\.noteID).contains(grandchildNoteID))

        // Under Account B, both are queued as normal pending own meetings for Account B.
        let pendingB = try await upgraded.pendingUploadSyncMeetings(accountHash: hashB)
        XCTAssertTrue(pendingB.map(\.noteID).contains(childNoteID))
        XCTAssertTrue(pendingB.map(\.noteID).contains(grandchildNoteID))

        // Part 2: Defense-in-depth in `nextArchiveSyncCandidates` even if an un-enqueued split child exists.
        let extraChildRecID = UUID()
        let extraChildNoteID = RecordingNote.id(extraChildRecID)
        let startStr = AppDatabase.timestamp(Date(timeIntervalSince1970: 1_760_100_500))
        try await upgraded.writer.write { db in
            try db.execute(sql: """
                INSERT INTO notes (id, plaudID, title, start, transcriptStatus)
                VALUES (?, ?, 'Unenqueued Account B split', ?, 'ready')
                """, arguments: [extraChildNoteID.uuidString, RecordingNote.source(extraChildRecID), startStr])
            try db.execute(sql: "INSERT INTO recordingEdits VALUES (?,?,?,?,?,?)",
                           arguments: [UUID().uuidString, "split", parentRecID.uuidString, extraChildRecID.uuidString, 3000, Data("[]".utf8)])
        }
        let candidatesAAfter = try await upgraded.nextArchiveSyncCandidates(accountHash: hashA)
        XCTAssertFalse(candidatesAAfter.map(\.noteID).contains(extraChildNoteID))
    }

    // MARK: - Round 2 Regression: Rejected Lower-Revision Foreign Conflict Never Caches Tag (P1)

    /// After an `encryptedDataReset`, a local archive meeting retains `revision == 2` and returns to `.pending`.
    /// If another Mac already saved `revision == 1` with a foreign writer in the recreated zone, `importPackage`
    /// rejects it as stale (`.unchanged`). Neither `performFetch` nor conflict handling may cache the foreign
    /// `serverRecordArchive`, and subsequent retries must NEVER overwrite the foreign server record.
    func testRound2RejectedLowerRevisionForeignConflictAfterZoneResetNeverCachesTagOrOverwritesServer() async throws {
        let macA = try await makeMac("r2-stale-a")
        let macB = try await makeMac("r2-stale-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let accountHash = CloudSyncAccountIdentity.hash(recordName: "_acct-r2-stale")
        let accountState = CloudSyncAccountState.available(accountHash: accountHash)
        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "A", accountState: accountState, enforceConflicts: true)

        let (recID, noteID, _) = try await recordAndProcessTone(
            in: macA,
            title: "Local Archive Rev 2",
            startedAt: Date(timeIntervalSince1970: 1_760_200_000),
            durationSeconds: 3,
            syncEligible: false
        )
        let (_, otherNoteID, _) = try await recordAndProcessTone(
            in: macA,
            title: "Other Archive Meeting",
            startedAt: Date(timeIntervalSince1970: 1_760_190_000),
            durationSeconds: 3,
            syncEligible: false
        )

        // First migrate normally so Mac A has `archive = true, revision >= 2, writer = writerA`.
        let serviceA = CloudSyncService(
            database: macA.db, recordingStore: { macA.store },
            transportFactory: { transportA }, pollInterval: .seconds(3600)
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()
        let syncedA = try XCTUnwrap(try macA.db.syncMeeting(noteID))
        XCTAssertEqual(syncedA.stage, .synced)
        XCTAssertTrue(syncedA.archive)
        XCTAssertGreaterThanOrEqual(syncedA.revision, 2)
        let writerA = syncedA.writer
        await serviceA.setEnabled(false)

        // Simulate encryptedDataReset on Mac A (`revision` stays >= 2, `stage = .pending`, `server_record` deleted).
        _ = try await macA.db.requeueOwnSyncMeetingsAfterKeyReset(accountHash: accountHash, now: Date())
        XCTAssertNil(try macA.db.syncStateValue(forKey: "server_record:\(noteID.uuidString)"))
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .pending)
        XCTAssertGreaterThanOrEqual(try macA.db.syncMeeting(noteID)?.revision ?? 0, 2)

        // Recreate server zone with Mac B's lower-revision (`revision = 1`) foreign record for the same noteID.
        let foreignServer = ArchiveFakeCloudServer()
        let foreignTransportA = ArchiveFakeCloudTransport(
            server: foreignServer, clientID: "A2", accountState: accountState, enforceConflicts: true
        )
        _ = try await recordAndProcessTone(
            in: macB,
            recordingID: recID,
            title: "Foreign Mac B Rev 1",
            startedAt: Date(timeIntervalSince1970: 1_760_200_000),
            durationSeconds: 3,
            syncEligible: false
        )
        let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store)
        let foreignPkg = try await transferB.exportPackage(
            noteID: noteID,
            writer: "foreign-writer-B",
            revision: 1,
            baseRevision: nil,
            baseWriter: nil,
            audio: []
        )
        await foreignServer.put(CloudSyncIncomingRecord(
            recordName: noteID.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName,
            metadata: foreignPkg.metadata,
            compressedContent: foreignPkg.compressedContent,
            serverRecordArchive: Data("foreign-tag-B-1".utf8)
        ))

        // Run TWO passes on Mac A (performFetch + performArchiveMigration) against the recreated server.
        let serviceA2 = CloudSyncService(
            database: macA.db, recordingStore: { macA.store },
            transportFactory: { foreignTransportA }, pollInterval: .seconds(3600)
        )
        await serviceA2.setEnabled(true)
        await serviceA2.waitForIdle()
        await serviceA2.syncNow()
        await serviceA2.waitForIdle()

        // Foreign server record MUST NOT have been overwritten, and its change tag MUST NOT be cached.
        let storedOnServer = await foreignServer.record(named: noteID.uuidString)
        XCTAssertEqual(storedOnServer?.metadata?.writer, "foreign-writer-B")
        XCTAssertEqual(storedOnServer?.metadata?.revision, 1)
        XCTAssertNotEqual(storedOnServer?.metadata?.writer, writerA)
        XCTAssertNil(try macA.db.syncStateValue(forKey: "server_record:\(noteID.uuidString)"))
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .pending)

        // The other archive meeting behind it must still have migrated cleanly.
        XCTAssertEqual(try macA.db.syncMeeting(otherNoteID)?.stage, .synced)
        await serviceA2.setEnabled(false)
    }

    // MARK: - Round 2 Regression: zoneNotFound Retry After Concurrent Trim (P2)

    /// While the audio revision of a packed archive meeting is being saved, a concurrent trim completes and the
    /// first `saveMeeting` fails with `.zoneNotFound`. On retry, `uploadOneMeeting` must keep the verified
    /// audio's `expectedPartsDigest`, refuse to publish stale audio refs with the trimmed text/digest, and let
    /// the next pass repack and upload the trimmed audio cleanly.
    func testRound2ZoneNotFoundRetryAfterConcurrentTrimNeverPublishesStaleAudioOrNewDigest() async throws {
        let macA = try await makeMac("r2-trim-znf-a")
        let macB = try await makeMac("r2-trim-znf-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let accountHash = CloudSyncAccountIdentity.hash(recordName: "_acct-r2-trim-znf")
        let accountState = CloudSyncAccountState.available(accountHash: accountHash)
        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "A", accountState: accountState, enforceConflicts: true)
        let transportB = ArchiveFakeCloudTransport(server: server, clientID: "B", accountState: accountState)

        let sec: Int64 = 1_000_000
        let (recID, noteID, _) = try await recordAndProcessTone(
            in: macA,
            title: "ZoneNotFound Trim Race",
            startedAt: Date(timeIntervalSince1970: 1_760_300_000),
            durationSeconds: 6,
            syncEligible: false,
            lines: [
                (nil, 0, 1, "Intro"),
                (1, 2, 4, "Body"),
                (nil, 4, 5, "Outro")
            ]
        )

        let preTrimSig = try await macA.store.partsSignature(for: recID)
        let didTriggerRace = ArchiveLockedBox(false)
        let preTrimAudioRefs = ArchiveLockedBox<[SyncAudioRef]>([])

        let cutAt = 3 * sec
        await transportA.setSaveMeetingHook { outgoing in
            guard outgoing.metadata.noteID == noteID,
                  !outgoing.metadata.audio.isEmpty,
                  !didTriggerRace.value else { return }
            didTriggerRace.mutate { $0 = true }
            preTrimAudioRefs.mutate { $0 = outgoing.metadata.audio }
            // Simulate a concurrent trim completing right as the first audio `saveMeeting` hits `zoneNotFound`.
            let trim = try await macA.store.trimRecording(recID, .after, at: cutAt, operation: UUID())
            try await macA.store.finishSplit(trim.operation, appCommitted: true)
            throw CloudSyncTransportError(domain: "ck", code: CKError.zoneNotFound.rawValue, category: .zoneNotFound)
        }

        let serviceA = CloudSyncService(
            database: macA.db, recordingStore: { macA.store },
            transportFactory: { transportA }, pollInterval: .seconds(3600)
        )
        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        XCTAssertTrue(didTriggerRace.value, "Race hook must have fired on first audio saveMeeting")
        let postTrimSig = try await macA.store.partsSignature(for: recID)
        XCTAssertNotEqual(postTrimSig, preTrimSig)

        // First pass aborted instead of publishing stale pre-trim audio refs with post-trim text/digest.
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .audioPending)
        XCTAssertTrue(m4aFiles(in: macA, for: recID).isEmpty, "Stale pre-trim m4a must be evicted")
        let serverAfterAbort = await server.record(named: noteID.uuidString)
        XCTAssertEqual(serverAfterAbort?.metadata?.audio ?? [], [], "Stale pre-trim audio refs must never be saved after zoneNotFound + trim")

        // Next pass repacks the trimmed audio and publishes matching trimmed text + trimmed audio cleanly.
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let finalSync = try XCTUnwrap(try macA.db.syncMeeting(noteID))
        XCTAssertEqual(finalSync.stage, .synced)
        XCTAssertFalse(finalSync.audioRefs.isEmpty)
        XCTAssertNotEqual(
            Set(finalSync.audioRefs.map(\.sha256)),
            Set(preTrimAudioRefs.value.map(\.sha256)),
            "Published audio must be freshly packed post-trim audio, not stale pre-trim audio"
        )
        XCTAssertTrue(m4aFiles(in: macA, for: recID).isEmpty)

        // Receiver gets the trimmed audio (matching post-trim frame count).
        let serviceB = CloudSyncService(
            database: macB.db, recordingStore: { macB.store },
            transportFactory: { transportB }, pollInterval: .seconds(3600)
        )
        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        let expectedFrames = try await macA.store.trackFrameCount(for: recID, channel: .remote)
        XCTAssertEqual(finalSync.audioRefs.first(where: { $0.channel == "remote" })?.frames, expectedFrames)
        let importedFrames = try await macB.store.trackFrameCount(for: recID, channel: .remote)
        XCTAssertEqual(importedFrames, expectedFrames)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - Late Edits on Migrated Archive Meetings

    /// Verifies late edits on an already-migrated archive meeting:
    /// 1. Text/title edits coalesce via the 1-minute debounce and re-upload WITHOUT re-compressing or
    ///    re-uploading audio even though the local `.m4a` copy was already evicted (`packedAudio.state == .remote`).
    /// 2. Audio edits (trim) re-pack and publish new audio in a single revision, then evict the local `.m4a` again.
    /// 3. Local late edits on an archive meeting whose foreign server version was adopted NEVER overwrite the server.
    func testLateEditsOnMigratedArchiveMeetingReuploadTextWithoutRecompressingAndEvictM4AOnAudioEdit() async throws {
        let macA = try await makeMac("archive-late-edit-a")
        let macB = try await makeMac("archive-late-edit-b")
        defer { Task { try? await macA.close(); try? await macB.close() } }

        let accountHash = CloudSyncAccountIdentity.hash(recordName: "_acct-archive-late-edit")
        let accountState = CloudSyncAccountState.available(accountHash: accountHash)
        let server = ArchiveFakeCloudServer()
        let transportA = ArchiveFakeCloudTransport(server: server, clientID: "A", accountState: accountState, enforceConflicts: true)
        let transportB = ArchiveFakeCloudTransport(server: server, clientID: "B", accountState: accountState)

        let clock = ArchiveLockedBox(Date())

        let (recID, noteID, _) = try await recordAndProcessTone(
            in: macA,
            title: "Migrated Archive Original",
            startedAt: Date(timeIntervalSince1970: 1_760_350_000),
            durationSeconds: 6,
            syncEligible: false,
            lines: [
                (nil, 0, 1, "Opening"),
                (1, 2, 4, "Discussion"),
                (nil, 4, 5, "Wrap up")
            ]
        )

        // Foreign-adopted archive meeting (U9) for Part C.
        let (foreignRecID, foreignNoteID, _) = try await recordAndProcessTone(
            in: macA,
            title: "Local Before Foreign Adoption",
            startedAt: Date(timeIntervalSince1970: 1_760_340_000),
            durationSeconds: 3,
            syncEligible: false
        )
        _ = try await recordAndProcessTone(
            in: macB,
            recordingID: foreignRecID,
            title: "Foreign Server Authoritative",
            startedAt: Date(timeIntervalSince1970: 1_760_340_000),
            durationSeconds: 3,
            syncEligible: false
        )
        let transferB = SyncMeetingTransfer(database: macB.db, store: macB.store)
        let foreignPkg = try await transferB.exportPackage(
            noteID: foreignNoteID,
            writer: "foreign-writer-B",
            revision: 3,
            baseRevision: nil,
            baseWriter: nil,
            audio: []
        )
        await server.put(CloudSyncIncomingRecord(
            recordName: foreignNoteID.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName,
            metadata: foreignPkg.metadata,
            compressedContent: foreignPkg.compressedContent,
            serverRecordArchive: Data("foreign-tag-3".utf8)
        ))

        let serviceA = CloudSyncService(
            database: macA.db,
            recordingStore: { macA.store },
            transportFactory: { transportA },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 60,
            now: { clock.value }
        )
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { macB.store },
            transportFactory: { transportB },
            pollInterval: .seconds(3600)
        )

        await serviceA.setEnabled(true)
        await serviceA.waitForIdle()

        // Confirm initial migration completed with `.m4a` evicted on Mac A.
        let migrated = try XCTUnwrap(try macA.db.syncMeeting(noteID))
        XCTAssertEqual(migrated.stage, .synced)
        XCTAssertTrue(migrated.archive)
        XCTAssertFalse(migrated.audioRefs.isEmpty)
        XCTAssertTrue(m4aFiles(in: macA, for: recID).isEmpty)
        let initialAudioRefs = migrated.audioRefs
        let audioUploadsAfterMigration = await transportA.saveAudioCalls.count
        XCTAssertEqual(audioUploadsAfterMigration, 2)

        // Confirm foreign archive meeting was adopted without overwriting server.
        let adoptedForeign = try XCTUnwrap(try macA.db.syncMeeting(foreignNoteID))
        XCTAssertEqual(adoptedForeign.stage, .synced)
        XCTAssertEqual(adoptedForeign.writer, "foreign-writer-B")

        // Part A: Late text/title edit on the migrated archive meeting (audio unchanged).
        // `rename` triggers the database dirty-marking hook automatically.
        let editTime = Date()
        clock.mutate { $0 = editTime }
        try macA.db.rename(noteID, to: "Renamed Migrated Archive")
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.stage, .pending)

        // Before the 1-minute debounce elapses, neither performUploads nor performArchiveMigration may upload it.
        clock.mutate { $0 = editTime.addingTimeInterval(20) }
        await serviceA.syncNow()
        await serviceA.waitForIdle()
        XCTAssertEqual(try macA.db.syncMeeting(noteID)?.revision, migrated.revision)

        // After the 1-minute debounce elapses, text uploads WITHOUT re-compressing or re-uploading audio.
        clock.mutate { $0 = editTime.addingTimeInterval(65) }
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let afterTextEdit = try XCTUnwrap(try macA.db.syncMeeting(noteID))
        XCTAssertEqual(afterTextEdit.stage, .synced)
        XCTAssertTrue(afterTextEdit.archive)
        XCTAssertEqual(afterTextEdit.revision, migrated.revision + 1)
        XCTAssertEqual(afterTextEdit.audioRefs, initialAudioRefs)
        XCTAssertNil(afterTextEdit.dirtyAt)
        let audioUploadsAfterTextEdit = await transportA.saveAudioCalls.count
        XCTAssertEqual(audioUploadsAfterTextEdit, audioUploadsAfterMigration, "Text-only late edit must NOT re-compress or re-upload audio")
        XCTAssertTrue(m4aFiles(in: macA, for: recID).isEmpty, "No local m4a may be created on text-only late edit")

        await serviceB.setEnabled(true)
        await serviceB.waitForIdle()
        let receivedSummaryB = try XCTUnwrap(try macB.db.noteSummaries().first(where: { $0.id == noteID }))
        XCTAssertEqual(receivedSummaryB.manualTitle, "Renamed Migrated Archive")

        // Part B: Late AUDIO edit (trim) on the migrated archive meeting -> uploads new audio and evicts m4a again.
        let trimTime = clock.value
        let cutAt = 3 * sec
        let trim = try await macA.store.trimRecording(recID, .after, at: cutAt, operation: UUID())
        try await macA.store.finishSplit(trim.operation, appCommitted: true)
        _ = try await macA.db.markOwnSyncMeetingDirty(noteID, at: trimTime)

        clock.mutate { $0 = trimTime.addingTimeInterval(65) }
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let afterAudioEdit = try XCTUnwrap(try macA.db.syncMeeting(noteID))
        XCTAssertEqual(afterAudioEdit.stage, .synced)
        XCTAssertTrue(afterAudioEdit.archive)
        XCTAssertEqual(afterAudioEdit.revision, afterTextEdit.revision + 1)
        XCTAssertNotEqual(Set(afterAudioEdit.audioRefs.map(\.sha256)), Set(initialAudioRefs.map(\.sha256)))
        let expectedFrames = try await macA.store.trackFrameCount(for: recID, channel: .remote)
        XCTAssertEqual(afterAudioEdit.audioRefs.first(where: { $0.channel == "remote" })?.frames, expectedFrames)
        XCTAssertTrue(m4aFiles(in: macA, for: recID).isEmpty, "Edited archive meeting must evict local m4a again after upload")
        let packedRemote = try await macA.store.packedAudio(for: recID, channel: .remote)
        XCTAssertEqual(packedRemote?.state, .remote)
        XCTAssertNotNil(packedRemote?.verifiedAt)

        // Mac B receives the trimmed audio.
        await serviceB.syncNow()
        await serviceB.waitForIdle()
        let importedFramesB = try await macB.store.trackFrameCount(for: recID, channel: .remote)
        XCTAssertEqual(importedFramesB, expectedFrames)

        // Part C: Local late edit on a foreign-adopted archive meeting must NEVER overwrite the foreign server record.
        let foreignEditTime = clock.value
        try macA.db.rename(foreignNoteID, to: "Local Edit On Adopted Foreign")
        _ = try await macA.db.markOwnSyncMeetingDirty(foreignNoteID, at: foreignEditTime)
        clock.mutate { $0 = foreignEditTime.addingTimeInterval(65) }
        await serviceA.syncNow()
        await serviceA.waitForIdle()

        let foreignOnServer = await server.record(named: foreignNoteID.uuidString)
        XCTAssertEqual(foreignOnServer?.metadata?.writer, "foreign-writer-B")
        XCTAssertEqual(foreignOnServer?.metadata?.revision, 3)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testStartupSweepEvictsArchiveM4ALeftAfterCrashBetweenDatabaseUpdateAndFileDeletion() async throws {
        let mac = try await makeMac("archive-crash-remote-m4a")
        defer { Task { try? await mac.close() } }

        let server = ArchiveFakeCloudServer()
        let transport1 = ArchiveFakeCloudTransport(server: server, clientID: "mac-1")

        // 1. Archive meeting A: synced with `packedAudio.state == .remote`.
        let (recA, noteA, _) = try await recordAndProcessTone(
            in: mac,
            title: "Archived Crash Remote Row",
            startedAt: Date(timeIntervalSince1970: 1_798_500_000),
            syncEligible: false
        )
        // 2. Archive meeting B: synced with `packedAudio` row absent (e.g. crash after DELETE before unlink).
        let (recB, noteB, _) = try await recordAndProcessTone(
            in: mac,
            title: "Archived Crash Missing Row",
            startedAt: Date(timeIntervalSince1970: 1_798_490_000),
            syncEligible: false
        )
        // 3. New non-archive meeting C: synced with local `.ready` `.m4a` that MUST NOT be deleted.
        let (recC, noteC, _) = try await recordAndProcessTone(
            in: mac,
            title: "New Meeting Keep M4A",
            startedAt: Date(timeIntervalSince1970: 1_798_510_000),
            syncEligible: true
        )

        let service1 = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transport1 },
            pollInterval: .seconds(3600)
        )
        await service1.setEnabled(true, trigger: .startup)
        await service1.waitForIdle()
        await service1.setEnabled(false)

        XCTAssertEqual(try mac.db.syncMeeting(noteA)?.stage, .synced)
        XCTAssertEqual(try mac.db.syncMeeting(noteA)?.archive, true)
        XCTAssertEqual(try mac.db.syncMeeting(noteB)?.stage, .synced)
        XCTAssertEqual(try mac.db.syncMeeting(noteB)?.archive, true)
        XCTAssertEqual(try mac.db.syncMeeting(noteC)?.stage, .synced)
        XCTAssertEqual(try mac.db.syncMeeting(noteC)?.archive, false)
        XCTAssertTrue(m4aFiles(in: mac, for: recA).isEmpty)
        XCTAssertTrue(m4aFiles(in: mac, for: recB).isEmpty)
        XCTAssertEqual(m4aFiles(in: mac, for: recC).count, 2)

        // Record original WAV digests for A and B to prove originals are untouched.
        func wavDigests(for recID: UUID) async throws -> [String: String] {
            let recording = try await mac.store.recording(recID)
            var out: [String: String] = [:]
            for part in recording.tracks.flatMap(\.parts) {
                out[part.file.path] = try CloudSyncSchema.fileDigestAndSize(at: part.file).sha256
            }
            return out
        }
        let wavsABefore = try await wavDigests(for: recA)
        let wavsBBefore = try await wavDigests(for: recB)
        XCTAssertFalse(wavsABefore.isEmpty)
        XCTAssertFalse(wavsBBefore.isEmpty)

        // Simulate crash between DB update (`packedAudio.state = 'remote'`) and file unlink on recA:
        // write leftover `mic.m4a`, `remote.m4a`, and a stale `.mic-<UUID>.tmp.m4a`.
        let dirA = mac.store.storageRoot.appending(path: "Meetings/\(recA.uuidString)")
        let orphanMicA = dirA.appending(path: "mic.m4a")
        let orphanRemoteA = dirA.appending(path: "remote.m4a")
        let orphanTmpA = dirA.appending(path: ".mic-\(UUID().uuidString).tmp.m4a")
        try Data("leftover-mic".utf8).write(to: orphanMicA)
        try Data("leftover-remote".utf8).write(to: orphanRemoteA)
        try Data("leftover-tmp".utf8).write(to: orphanTmpA)
        let preStateMicA = try await mac.store.packedAudio(for: recA, channel: .mic)?.state
        let preStateRemoteA = try await mac.store.packedAudio(for: recA, channel: .remote)?.state
        XCTAssertEqual(preStateMicA, .remote)
        XCTAssertEqual(preStateRemoteA, .remote)

        // Simulate crash on recB where `packedAudio` rows were removed before file unlink:
        // remove recB's `packedAudio` rows via `evictArchivePackedAudio(markRemote: false)` after repacking,
        // then write a leftover `mic.m4a` on disk with no DB row.
        _ = try await mac.store.packMeeting(recB)
        try await mac.store.evictArchivePackedAudio(recB, channels: [.mic, .remote], markRemote: false)
        let preRowMicB = try await mac.store.packedAudio(for: recB, channel: .mic)
        XCTAssertNil(preRowMicB)
        let dirB = mac.store.storageRoot.appending(path: "Meetings/\(recB.uuidString)")
        let orphanMicB = dirB.appending(path: "mic.m4a")
        try Data("leftover-missing-row".utf8).write(to: orphanMicB)

        // Next launch: fresh CloudSyncService runs startup sweep (even if archive migration has nothing left to migrate).
        let transport2 = ArchiveFakeCloudTransport(server: server, clientID: "mac-2")
        await transport2.seedCursorToLatest()
        let service2 = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transport2 },
            pollInterval: .seconds(3600)
        )
        await service2.setEnabled(true, trigger: .startup)
        await service2.waitForIdle()

        // AC6: Both archive meetings' leftover m4a/tmp files are removed, originals are 100% intact.
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanMicA.path),
                       "Orphan mic.m4a with state=remote must be swept on startup")
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanRemoteA.path),
                       "Orphan remote.m4a with state=remote must be swept on startup")
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanTmpA.path),
                       "Stale tmp m4a in archive meeting folder must be swept on startup")
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanMicB.path),
                       "Orphan mic.m4a on synced archive meeting must be swept on startup")
        let postPackedMicA = try await mac.store.packedAudio(for: recA, channel: .mic)
        XCTAssertEqual(postPackedMicA?.state, .remote)
        XCTAssertNotNil(postPackedMicA?.verifiedAt)

        let wavsAAfter = try await wavDigests(for: recA)
        let wavsBAfter = try await wavDigests(for: recB)
        XCTAssertEqual(wavsAAfter, wavsABefore, "Original WAV files must never be modified or deleted")
        XCTAssertEqual(wavsBAfter, wavsBBefore, "Original WAV files must never be modified or deleted")

        // Non-archive meeting C keeps its local m4a intact.
        XCTAssertEqual(m4aFiles(in: mac, for: recC).count, 2, "Non-archive meeting m4a files must be untouched")
        let savesOnRestart = await transport2.saveCalls.count
        XCTAssertEqual(savesOnRestart, 0, "Startup sweep must not trigger unnecessary uploads")

        await service2.setEnabled(false)
    }

    func testUnchangedSyncedMeetingsNeverDownloadOrUploadAndStillDetectLocalPartsEdit() async throws {
        let mac = try await makeMac("unchanged-mixed")
        defer { Task { try? await mac.close() } }

        let server = ArchiveFakeCloudServer()
        let transport = ArchiveFakeCloudTransport(server: server, clientID: "mac-a")

        var archiveIDs: [(rec: UUID, note: UUID)] = []
        var ownIDs: [(rec: UUID, note: UUID)] = []
        let baseDate = Date(timeIntervalSince1970: 1_798_500_000)
        for i in 0..<4 {
            let (rec, note, _) = try await recordAndProcessTone(
                in: mac,
                title: "Archived Call \(i)",
                startedAt: baseDate.addingTimeInterval(Double(i * 120)),
                durationSeconds: 2,
                syncEligible: false
            )
            archiveIDs.append((rec, note))
        }
        for i in 0..<4 {
            let (rec, note, _) = try await recordAndProcessTone(
                in: mac,
                title: "Own Call \(i)",
                startedAt: baseDate.addingTimeInterval(Double((i + 10) * 120)),
                durationSeconds: 2,
                syncEligible: true
            )
            ownIDs.append((rec, note))
        }

        let service = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transport },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0
        )
        await service.setEnabled(true)
        await service.waitForIdle()

        for entry in archiveIDs {
            XCTAssertEqual(try mac.db.syncMeeting(entry.note)?.stage, .synced)
            XCTAssertTrue(m4aFiles(in: mac, for: entry.rec).isEmpty)
        }
        for entry in ownIDs {
            XCTAssertEqual(try mac.db.syncMeeting(entry.note)?.stage, .synced)
            XCTAssertEqual(m4aFiles(in: mac, for: entry.rec).count, 2)
        }

        // Simulate a WAV-less packed-only archive meeting (e.g. downloaded on demand after WAV removal)
        // alongside regular WAV-backed archive meetings: startup sweep must preserve its `.m4a`.
        let packedOnlyArch = archiveIDs[0]
        for ch in [Channel.mic, .remote] {
            try FileManager.default.removeItem(at: mac.store.storageRoot.appending(path: "Meetings/\(packedOnlyArch.rec.uuidString)/\(ch.rawValue)"))
        }
        try await service.downloadAudioOnDemand(recordingID: packedOnlyArch.rec, channel: .mic)
        try await service.downloadAudioOnDemand(recordingID: packedOnlyArch.rec, channel: .remote)
        XCTAssertEqual(m4aFiles(in: mac, for: packedOnlyArch.rec).count, 2)
        await service.setEnabled(false)

        // Fresh launch + repeated unchanged passes must upload/download ZERO audio and preserve packed-only archive.
        let transport2 = ArchiveFakeCloudTransport(server: server, clientID: "mac-a-2")
        await transport2.seedCursorToLatest()
        let service2 = CloudSyncService(
            database: mac.db,
            recordingStore: { mac.store },
            transportFactory: { transport2 },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0
        )
        await service2.setEnabled(true, trigger: .startup)
        for entry in archiveIDs + ownIDs {
            await service2.recordingBecameReady(noteID: entry.note)
        }
        await service2.waitForIdle()
        for _ in 0..<3 {
            await service2.syncNow()
            await service2.waitForIdle()
        }

        let saves = await transport2.saveCalls.count
        let audioSaves = await transport2.saveAudioCalls.count
        let audioFetches = await transport2.fetchAudioCalls.count
        XCTAssertEqual(saves, 0)
        XCTAssertEqual(audioSaves, 0)
        XCTAssertEqual(audioFetches, 0)
        XCTAssertEqual(m4aFiles(in: mac, for: packedOnlyArch.rec).count, 2,
                       "Startup sweep must not evict .m4a when archive original WAVs are absent")
        for entry in archiveIDs.dropFirst() {
            XCTAssertTrue(m4aFiles(in: mac, for: entry.rec).isEmpty)
        }

        // Fast path must still detect a genuine local audio timeline edit on a synced own meeting.
        let target = ownIDs[0]
        let pendingTrim = try await mac.store.trimRecording(target.rec, .after, at: 1 * sec, operation: UUID())
        try await mac.store.finishSplit(pendingTrim.operation, appCommitted: true)
        await service2.syncNow()
        await service2.waitForIdle()

        let savesAfterTrim = await transport2.saveCalls.count
        let audioSavesAfterTrim = await transport2.saveAudioCalls.count
        XCTAssertGreaterThan(savesAfterTrim, 0, "Trimming a synced meeting must still be detected and uploaded")
        XCTAssertGreaterThan(audioSavesAfterTrim, 0, "Trimming a synced meeting must upload updated audio")
        XCTAssertEqual(try mac.db.syncMeeting(target.note)?.stage, .synced)

        await service2.setEnabled(false)
    }
}

// MARK: - Test Support (Conflict-Enforcing Fake CloudKit Server & Transport)

final class ArchiveLockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ initial: T) { storage = initial }
    var value: T { lock.withLock { storage } }
    func mutate(_ block: (inout T) -> Void) { lock.withLock { block(&storage) } }
}

actor ArchiveFakeCloudServer {
    private struct Entry {
        let changeNumber: Int
        let tag: Data
        let record: CloudSyncIncomingRecord
    }

    struct StoredAudio: Equatable, Sendable {
        let recordName: String
        let metadata: CloudSyncAudioMetadata
        let data: Data
    }

    private var nextChange = 1
    private var entriesByKey: [String: Entry] = [:]
    private var audioByRecordName: [String: StoredAudio] = [:]

    func put(_ record: CloudSyncIncomingRecord) {
        let key = "\(record.zoneName):\(record.recordType):\(record.recordName)"
        let tag = record.serverRecordArchive ?? Data("tag-\(nextChange)".utf8)
        let tagged = CloudSyncIncomingRecord(
            recordName: record.recordName,
            recordType: record.recordType,
            zoneName: record.zoneName,
            metadata: record.metadata,
            compressedContent: record.compressedContent,
            serverRecordArchive: tag
        )
        entriesByKey[key] = Entry(changeNumber: nextChange, tag: tag, record: tagged)
        nextChange += 1
    }

    /// Saves atomically with CloudKit-style `ifServerRecordUnchanged` change-tag enforcement.
    func conditionalPut(_ outgoing: CloudSyncOutgoingMeeting) -> (saved: Data?, conflict: CloudSyncIncomingRecord?) {
        let key = "\(CloudSyncZones.contentZoneName):\(CloudSyncSchema.meetingRecordType):\(outgoing.metadata.noteID.uuidString)"
        if let existing = entriesByKey[key] {
            guard let supplied = outgoing.serverRecordArchive, supplied == existing.tag else {
                return (nil, existing.record)
            }
        }
        let newTag = Data("tag-\(nextChange)".utf8)
        let record = CloudSyncIncomingRecord(
            recordName: outgoing.metadata.noteID.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName,
            metadata: outgoing.metadata,
            compressedContent: outgoing.compressedContent,
            serverRecordArchive: newTag
        )
        entriesByKey[key] = Entry(changeNumber: nextChange, tag: newTag, record: record)
        nextChange += 1
        return (newTag, nil)
    }

    func fetch(since cursor: Int) -> (records: [CloudSyncIncomingRecord], nextCursor: Int) {
        let changed = entriesByKey.values
            .filter { $0.changeNumber > cursor }
            .sorted { $0.changeNumber < $1.changeNumber }
            .map(\.record)
        return (changed, nextChange - 1)
    }

    func latestCursor() -> Int { nextChange - 1 }
    func recordCount() -> Int { entriesByKey.count }
    func record(named name: String) -> CloudSyncIncomingRecord? {
        entriesByKey["\(CloudSyncZones.contentZoneName):\(CloudSyncSchema.meetingRecordType):\(name)"]?.record
    }

    func putAudio(recordName: String, metadata: CloudSyncAudioMetadata, data: Data) {
        audioByRecordName[recordName] = StoredAudio(recordName: recordName, metadata: metadata, data: data)
    }

    func getAudio(recordName: String) -> StoredAudio? { audioByRecordName[recordName] }
    func deleteAudio(recordName: String) { audioByRecordName.removeValue(forKey: recordName) }
    func audioRecordNames() -> Set<String> { Set(audioByRecordName.keys) }
}

actor ArchiveFakeCloudTransport: CloudSyncTransport {
    static let defaultAccountHash = CloudSyncAccountIdentity.hash(recordName: "_archive-default-acct")

    private var server: ArchiveFakeCloudServer
    private let clientID: String
    private let enforceConflicts: Bool
    private let omitContentOnConflict: Bool
    private var accountState: CloudSyncAccountState
    private var accountEventHandler: (@Sendable (CloudSyncAccountEvent) -> Void)?
    private var committedCursor = 0
    private var engineCursor = 0
    private var hasUncommittedFetch = false
    private var queuedSaveAudioErrors: [CloudSyncTransportError] = []
    private var corruptNextAudioFetch: (@Sendable (Data) -> Data)?
    private var saveMeetingHook: (@Sendable (CloudSyncOutgoingMeeting) async throws -> Void)?
    private var saveAudioHook: (@Sendable (String) async throws -> Void)?

    private(set) var saveCalls: [CloudSyncOutgoingMeeting] = []
    private(set) var saveAudioCalls: [String] = []
    private(set) var fetchAudioCalls: [String] = []
    private(set) var commitCalls = 0

    init(
        server: ArchiveFakeCloudServer,
        clientID: String,
        accountState: CloudSyncAccountState = .available(accountHash: ArchiveFakeCloudTransport.defaultAccountHash),
        enforceConflicts: Bool = false,
        omitContentOnConflict: Bool = false
    ) {
        self.server = server
        self.clientID = clientID
        self.accountState = accountState
        self.enforceConflicts = enforceConflicts
        self.omitContentOnConflict = omitContentOnConflict
    }

    func setAccountState(_ newState: CloudSyncAccountState, server newServer: ArchiveFakeCloudServer? = nil) {
        accountState = newState
        if let newServer { server = newServer }
    }

    func emitAccountEvent(_ event: CloudSyncAccountEvent) { accountEventHandler?(event) }
    func seedCursorToLatest() async {
        let latest = await server.latestCursor()
        committedCursor = latest
        engineCursor = latest
    }
    func queueSaveAudioErrors(_ errors: [CloudSyncTransportError]) { queuedSaveAudioErrors.append(contentsOf: errors) }
    func setCorruptNextAudioFetch(_ transform: (@Sendable (Data) -> Data)?) { corruptNextAudioFetch = transform }
    func setSaveMeetingHook(_ hook: (@Sendable (CloudSyncOutgoingMeeting) async throws -> Void)?) { saveMeetingHook = hook }
    func setSaveAudioHook(_ hook: (@Sendable (String) async throws -> Void)?) { saveAudioHook = hook }

    func currentAccount() async throws -> CloudSyncAccountState {
        try Task.checkCancellation()
        return accountState
    }

    func setAccountEventHandler(_ handler: (@Sendable (CloudSyncAccountEvent) -> Void)?) async {
        accountEventHandler = handler
    }

    func ensureZones() async throws { try Task.checkCancellation() }

    func fetchChanges(resetState: Bool) async throws -> CloudSyncFetchBatch {
        try Task.checkCancellation()
        if hasUncommittedFetch { await rollbackFetchState() }
        if resetState { engineCursor = 0 }
        let result = await server.fetch(since: engineCursor)
        engineCursor = result.nextCursor
        hasUncommittedFetch = true
        return CloudSyncFetchBatch(records: result.records, stateSerialization: Data("cursor:\(clientID):\(engineCursor)".utf8))
    }

    func commitFetchState(_ stateSerialization: Data?) async {
        commitCalls += 1
        hasUncommittedFetch = false
        committedCursor = engineCursor
    }

    func rollbackFetchState() async {
        hasUncommittedFetch = false
        engineCursor = committedCursor
    }

    func saveMeeting(_ outgoing: CloudSyncOutgoingMeeting) async throws -> CloudSyncSaveResult {
        try Task.checkCancellation()
        saveCalls.append(outgoing)
        if let hook = saveMeetingHook { try await hook(outgoing) }
        if enforceConflicts {
            let outcome = await server.conditionalPut(outgoing)
            if let conflict = outcome.conflict {
                let returned = omitContentOnConflict
                    ? CloudSyncIncomingRecord(
                        recordName: conflict.recordName,
                        recordType: conflict.recordType,
                        zoneName: conflict.zoneName,
                        metadata: conflict.metadata,
                        compressedContent: nil,
                        serverRecordArchive: conflict.serverRecordArchive
                    )
                    : conflict
                return .conflict(serverRecord: returned, stateSerialization: Data("cursor:\(clientID):\(committedCursor)".utf8))
            }
            return .saved(serverRecordArchive: outcome.saved, stateSerialization: Data("cursor:\(clientID):\(committedCursor)".utf8))
        }
        let incoming = CloudSyncIncomingRecord(
            recordName: outgoing.metadata.noteID.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName,
            metadata: outgoing.metadata,
            compressedContent: outgoing.compressedContent,
            serverRecordArchive: outgoing.serverRecordArchive
        )
        await server.put(incoming)
        return .saved(serverRecordArchive: outgoing.serverRecordArchive, stateSerialization: Data("cursor:\(clientID):\(committedCursor)".utf8))
    }

    func saveItem(_ outgoing: CloudSyncOutgoingItem) async throws -> CloudSyncSaveResult {
        try Task.checkCancellation()
        return .saved(serverRecordArchive: outgoing.serverRecordArchive, stateSerialization: Data("cursor:\(clientID):\(committedCursor)".utf8))
    }

    func fetchItem(recordName: String) async throws -> CloudSyncIncomingRecord? {
        try Task.checkCancellation()
        return nil
    }

    func saveAudio(recordName: String, metadata: CloudSyncAudioMetadata, fileURL: URL) async throws {
        try Task.checkCancellation()
        saveAudioCalls.append(recordName)
        if let hook = saveAudioHook { try await hook(recordName) }
        if !queuedSaveAudioErrors.isEmpty { throw queuedSaveAudioErrors.removeFirst() }
        let data = try Data(contentsOf: fileURL)
        await server.putAudio(recordName: recordName, metadata: metadata, data: data)
    }

    func fetchAudio(recordName: String) async throws -> CloudSyncDownloadedAudio {
        try Task.checkCancellation()
        fetchAudioCalls.append(recordName)
        guard let stored = await server.getAudio(recordName: recordName) else {
            throw CloudSyncTransportError(domain: "ck", code: CKError.unknownItem.rawValue, category: .unknownItem)
        }
        var payload = stored.data
        if let transform = corruptNextAudioFetch {
            corruptNextAudioFetch = nil
            payload = transform(payload)
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appending(path: ".archive-fake-audio-\(UUID().uuidString).tmp.m4a")
        try payload.write(to: tempURL, options: .atomic)
        return CloudSyncDownloadedAudio(metadata: stored.metadata, fileURL: tempURL)
    }

    func deleteAudio(recordName: String) async throws {
        try Task.checkCancellation()
        await server.deleteAudio(recordName: recordName)
    }

    func resetState() async {
        hasUncommittedFetch = false
        committedCursor = 0
        engineCursor = 0
    }
}
