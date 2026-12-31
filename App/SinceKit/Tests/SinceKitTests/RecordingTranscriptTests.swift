import AVFoundation
import GRDB
import XCTest
import WhisprCore
@testable import WhisprAnalysis
@testable import WhisprMeetings
@testable import MeetKit

@MainActor final class RecordingTranscriptTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func controller(_ db: MeetDatabase) -> MeetingRecording {
        let preferences = RecordingPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        return MeetingRecording(database: db, settings: RecordingSettings(root: root, preferences: preferences,
            models: SpeechModels(inspect: { [] }, prepare: { _ in })))
    }

    private func waitFor(_ check: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while try !check(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(try check())
    }

    private func call(in store: MeetingStore) async throws -> ReviewKey {
        let recorder = try await store.createRecording()
        for (offset, channel, value) in [(0, Channel.remote, 700), (2, .mic, 800), (4, .remote, 900)] {
            _ = try await recorder.accept(Array(repeating: Int16(value), count: 24_000), channel: channel,
                                          startUS: Int64(offset) * 1_000_000)
            _ = await recorder.checkpoint(channel)
        }
        _ = try await recorder.close(endUS: 5_000_000)
        let queue = ProcessingQueue(store: store, transcribe: { track, _ in
            if track.channel == .mic { return ([TimedWord(text: "Orchid", span: Span(2_000_000, 2_500_000)!)], 0) }
            return ([TimedWord(text: "Lagoon", span: Span(0, 500_000)!),
                     TimedWord(text: "Harbor", span: Span(4_000_000, 4_500_000)!)], 0)
        }, diarize: { _, _, _ in [Activity(group: 2, span: Span(0, 5_000_000)!)] })
        try await queue.process(meeting: recorder.id)
        return try await store.analysisRun(for: recorder.id).key
    }

    func testRenameUpdatesLinkedRecordingsAndSearchWithoutMatchingAnImportedName() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let person = try db.savePerson(email: "maple@isle.test", PersonChanges(name: "Maple")).person
        let first = try await call(in: store)
        let second = try await call(in: store)
        let old = try await call(in: store)
        for key in [first, second, old] {
            try await store.assign(.new("Maple"), to: .group(2), in: key, externalID: key == old ? nil : person.id.uuidString)
        }
        let session = controller(db)
        let task = Task { await session.run(store: store) }
        defer { task.cancel() }
        try await waitFor { try db.search("Maple").count == 3 }
        try db.updatePerson(person.id, PersonChanges(name: "Cypress"))
        try await waitFor { try db.search("Cypress").count == 2 }
        XCTAssertEqual(Set(try db.appSearch("Cypress").map(\.id)), Set([first, second].map { RecordingNote.id($0.meetingID) }))
        XCTAssertEqual(try db.search("Maple").map(\.id), [RecordingNote.id(old.meetingID)])
        for key in [first, second] {
            let note = try XCTUnwrap(db.note(RecordingNote.id(key.meetingID)))
            XCTAssertTrue(note.transcript.contains("**Cypress** · 00:04\nHarbor"))
            XCTAssertEqual(note.transcriptSHA256, MeetDatabase.hash(note.transcript))
        }
        task.cancel()
        await task.value
        try await store.close()
    }
}

extension RecordingTranscriptTests {
    func testBothDeletionPathsForgetHistoryAndRestorePreviousAssignmentAcrossRestart() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let key = try await call(in: store)
        let noteID = RecordingNote.id(key.meetingID)
        let previous = try db.savePerson(email: "kelp@bay.test", PersonChanges(name: "Kelp")).person
        let last = try db.createSpeaker(named: "Pine")
        for person in [previous, last] {
            try await store.assign(.new(person.name), to: .group(2), in: key, externalID: person.id.uuidString)
        }
        let first = controller(db)
        let worker = Task { await first.run(store: store) }
        defer { worker.cancel() }
        try await waitFor { try db.search("Pine").count == 1 }
        try db.deletePerson(last.id)
        try await waitFor { try db.search("Kelp").count == 1 }
        let restored = try await store.review(key)
        XCTAssertEqual(restored.groupNames[2]?.externalID, previous.id.uuidString)
        XCTAssertFalse(restored.meeting.people.contains { $0.externalID == last.id.uuidString })
        XCTAssertTrue(try db.search("Pine").isEmpty)
        worker.cancel()
        await worker.value

        // Calendar cleanup while the recording controller is offline.
        let event = peopleEvent("owner", Date(), participants: [], owner: [previous.email])
        try await db.writer.write { try MeetDatabase.reconcilePeople([event], enabledIDs: ["a"], in: $0) }
        XCTAssertNil(try db.person(previous.id))
        let second = controller(db)
        let resumed = Task { await second.run(store: store) }
        defer { resumed.cancel() }
        try await waitFor { try db.note(noteID)?.transcript.contains("**Speaker 2**") == true }
        let review = try await store.review(key)
        XCTAssertTrue(review.meeting.people.isEmpty)
        XCTAssertFalse(review.canUndo)
        let note = try XCTUnwrap(db.note(noteID))
        XCTAssertEqual(note.transcriptSHA256, MeetDatabase.hash(note.transcript))
        XCTAssertTrue(try db.search("Kelp").isEmpty)
        resumed.cancel()
        await resumed.value
        try await store.close()
    }
}

extension RecordingTranscriptTests {
    func testRecreatedAddressWaitsForOldAssignmentsToBeForgotten() async throws {
        let db = try MeetDatabase(url: nil)
        let person = try db.savePerson(email: "stream@lake.test", PersonChanges(name: "Brook")).person
        try db.deletePerson(person.id)
        let recreated = try db.savePerson(email: person.email, PersonChanges(name: "Grove")).person
        XCTAssertEqual(person.id, recreated.id)
        do {
            _ = try await db.recordingPerson(recreated.id)
            XCTFail("An assignment must not race an outstanding deletion.")
        } catch PersonError.notFound {}
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let session = controller(db)
        let worker = Task { await session.run(store: store) }
        defer { worker.cancel() }
        try await waitFor {
            try db.writer.read { try !MeetDatabase.hasMarker(MeetDatabase.forgetPrefix + person.id.uuidString, in: $0) }
        }
        let ready = try await db.recordingPerson(recreated.id)
        XCTAssertEqual(ready, recreated)
        worker.cancel()
        await worker.value
        try await store.close()
    }

    func testGroupLineAndUndoUseMeetIDsAndRefreshTheSameIndexedText() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let key = try await call(in: store)
        let note = RecordingNote.id(key.meetingID)
        let guest = try db.savePerson(email: "mist@reef.test", PersonChanges(name: "Mist")).person
        let session = controller(db)
        let worker = Task { await session.run(store: store) }
        defer { worker.cancel() }
        try await waitFor { try db.note(note)?.transcriptStatus == .ready }
        let start = try await session.transcript(for: key.meetingID)
        XCTAssertEqual(start.lines.map(\.name), ["Speaker 2", "Me", "Speaker 2"])
        XCTAssertEqual(start.lines.map { $0.turn.span.timestamp }, ["00:00", "00:02", "00:04"])
        guard start.lines.count == 3 else { return }
        XCTAssertNil(start.lines[1].target(onlyLine: true))
        XCTAssertNil(start.lines[1].target(onlyLine: false))
        do {
            try await session.edit(.create("Ghost", for: .turn(start.lines[1].id)), in: start)
            XCTFail("A microphone turn must reject a new person.")
        } catch MeetingAudioError.invalidAssignment {}
        XCTAssertEqual(try db.people().map(\.person), [guest])
        let group = try XCTUnwrap(start.lines[0].target(onlyLine: false))
        try await session.edit(.assign(guest.id, to: group), in: start)
        try await waitFor { try db.search("Mist").count == 1 }
        let named = try await session.transcript(for: key.meetingID)
        XCTAssertEqual(named.lines.map(\.speaker), [.person(guest.id), .owner, .person(guest.id)])
        XCTAssertEqual(named.talks.map(\.durationUS), [1_000_000, 500_000])
        let before = try XCTUnwrap(db.note(note))
        let line = try XCTUnwrap(named.lines.last?.target(onlyLine: true))
        try await session.edit(.create("Delta", for: line), in: named)
        try await waitFor { try db.search("Delta").count == 1 }
        let delta = try XCTUnwrap(db.people().first { $0.person.name == "Delta" }?.person)
        XCTAssertTrue(delta.email.hasSuffix(".invalid"))
        XCTAssertNil(delta.contactEmail)
        let corrected = try await session.transcript(for: key.meetingID)
        XCTAssertEqual(corrected.lines.map(\.speaker), [.person(guest.id), .owner, .person(delta.id)])
        XCTAssertEqual(corrected.talks.map(\.durationUS), [500_000, 500_000, 500_000])
        XCTAssertEqual(corrected.review.groupNames[2]?.externalID, guest.id.uuidString)
        XCTAssertEqual(corrected.review.authors[corrected.lines.last!.id]?.externalID, delta.id.uuidString)
        XCTAssertEqual(try db.note(note)?.transcript, "**Mist** · 00:00\nLagoon\n\n**Me** · 00:02\nOrchid\n\n**Delta** · 00:04\nHarbor\n")
        try await session.edit(.undo, in: corrected)
        try await waitFor { try db.note(note)?.transcriptSHA256 == before.transcriptSHA256 }
        XCTAssertEqual(try db.note(note)?.transcript, before.transcript)
        XCTAssertTrue(try db.search("Delta").isEmpty)
        XCTAssertNotNil(try db.person(delta.id))
        let version = session.transcriptVersions[key.meetingID, default: 0]
        try db.updatePerson(delta.id, PersonChanges(name: guest.displayName))
        try await session.edit(.assign(delta.id, to: line), in: named)
        try await waitFor { session.transcriptVersions[key.meetingID, default: 0] > version }
        let reopened = try await session.transcript(for: key.meetingID)
        XCTAssertEqual(reopened.lines.map(\.name), ["Mist", "Me", "Mist"])
        XCTAssertEqual(reopened.lines.map(\.speaker), [.person(guest.id), .owner, .person(delta.id)])
        XCTAssertEqual(reopened.talks.count, 3)
        try db.deletePerson(delta.id)
        try await waitFor {
            try db.writer.read { try !MeetDatabase.hasMarker(MeetDatabase.forgetPrefix + delta.id.uuidString, in: $0) }
        }
        let remaining = try await session.transcript(for: key.meetingID)
        XCTAssertEqual(remaining.lines.map(\.speaker), named.lines.map(\.speaker))
        worker.cancel()
        await worker.value
        try await store.close()
    }
}

extension RecordingTranscriptTests {
    /// A line still playing stops quietly when the «Trim or split» window plays «5 s before» or «5 s after».
    func testTrimWindowExcerptStopsALineStillPlaying() async throws {
        let output = HoldingOutput()
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root), outputs: PlaybackOutputs { _ in output }, turnLeadUS: 0)
        let key = try await call(in: store)
        let db = try MeetDatabase(url: nil)
        let session = controller(db)
        let worker = Task { await session.run(store: store) }
        defer { worker.cancel() }
        try await waitFor { try db.note(RecordingNote.id(key.meetingID))?.transcriptStatus == .ready }
        let page = try await session.transcript(for: key.meetingID)
        let devices = RecordingDevices(microphones: [], outputs: [], microphoneAccess: .denied, macAccess: nil)
        let line = RecordingPlayback(), window = RecordingPlayback()
        let row = try XCTUnwrap(page.lines.last)
        line.toggle(row, in: page, controller: session) { devices }
        try await waitFor { output.ranges.first.map { $0.samples > 0 } == true }
        XCTAssertEqual(line.playing, row.id, "The line is still playing")
        window.toggle("after", meeting: key.meetingID, controller: session, failure: "Couldn’t play this part.") { store, output in
            try await store.playMix(key.meetingID, range: Span(0, 1_000_000)!, outputDeviceID: output)
        }
        try await waitFor { window.playing == nil && line.playing == nil }
        XCTAssertNil(line.playing, "Only the excerpt is heard")
        XCTAssertNil(line.error, "The stopped line shows no error")
        XCTAssertNil(window.error)
        XCTAssertEqual(output.ranges.count, 2)
        XCTAssertTrue(output.ranges[0].closed)
        XCTAssertEqual(output.ranges[1].samples, 24_000)
        line.close()
        window.close()
        worker.cancel()
        await worker.value
        try await store.close()
    }

    func testLineClickPlaysOnlyTheRequestedRangeAndReleasesTheChosenDevice() async throws {
        let output = TranscriptOutput()
        let outputs = PlaybackOutputs { id in
            guard id == 74 else { throw MeetingAudioError.unavailable }
            return output
        }
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root), outputs: outputs, turnLeadUS: 0)
        let key = try await call(in: store)
        let db = try MeetDatabase(url: nil)
        let session = controller(db)
        let worker = Task { await session.run(store: store) }
        defer { worker.cancel() }
        try await waitFor { try db.note(RecordingNote.id(key.meetingID))?.transcriptStatus == .ready }
        let page = try await session.transcript(for: key.meetingID)
        let player = RecordingPlayback()
        let row = try XCTUnwrap(page.lines.last)
        session.settings.preferences.outputUID = "headphones"
        var devices = RecordingDevices(microphones: [], outputs: [.init(id: 74, uid: "headphones", name: "Reef")],
                                       microphoneAccess: .denied, macAccess: nil)
        player.toggle(row, in: page, controller: session) { devices }
        try await waitFor { player.playing == nil }
        XCTAssertNil(player.error)
        XCTAssertTrue(output.running)
        XCTAssertEqual(output.samples.count, 12_000)
        XCTAssertTrue(output.samples.allSatisfy { $0 == Float(900) / 32768 })
        devices.outputs = []
        player.toggle(row, in: page, controller: session) { devices }
        try await waitFor { player.playing == nil }
        XCTAssertNotNil(player.error)
        XCTAssertEqual(output.samples.count, 12_000)
        XCTAssertFalse(output.running)
        player.close()
        worker.cancel()
        await worker.value
        try await store.close()
    }
}

/// No audio reaches the Mac. The real engine renders into this device.
/// The first range (a transcript line) never finishes playing; later ranges (the window's excerpts) play at once.
private final class HoldingOutput: PlaybackDevice, @unchecked Sendable {
    final class Range: PlaybackRange, @unchecked Sendable {
        private let engine = AVAudioEngine()
        lazy var completions = PlaybackCompletions(engine: engine)
        let holds: Bool
        var samples = 0
        var closed = false
        init(holds: Bool) { self.holds = holds }
        func schedule(_ buffer: AVAudioPCMBuffer) {
            samples += Int(buffer.frameLength)
            if !holds { completions.played() }
        }
        func play() {}
        func close() { closed = true; completions.stop() }
    }
    var ranges: [Range] = []
    var running = false
    func start() { running = true }
    func stop() { running = false }
    func observeRoute(_ changed: @escaping @Sendable () -> Void) {}
    func makeRange() throws -> any PlaybackRange {
        let range = Range(holds: ranges.isEmpty)
        ranges.append(range)
        return range
    }
}

private final class TranscriptOutput: PlaybackDevice, PlaybackRange, @unchecked Sendable {
    private let engine = AVAudioEngine()
    lazy var completions = PlaybackCompletions(engine: engine)
    var samples = [Float]()
    var running = false
    func start() { running = true }
    func stop() { running = false }
    func observeRoute(_ changed: @escaping @Sendable () -> Void) {}
    func makeRange() throws -> any PlaybackRange { self }
    func schedule(_ buffer: AVAudioPCMBuffer) {
        samples.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        completions.played()
    }
    func play() {}
    func close() { completions.stop() }
}

extension RecordingTranscriptTests {
    func testPickerPrioritizesInviteesKeepsNamesakesAndExcludesInternalAddresses() throws {
        let guest = Person(email: "reis@isle.test", name: "Reis Cove")
        let other = Person(email: "record@voice.invalid", name: "Reis Cove")
        let first = Person(email: "bay@isle.test", name: "Azure")
        let all = [other, first, guest]
        XCTAssertEqual(SpeakerMenu.choices(participants: [guest], people: all, query: ""), [guest, first, other])
        XCTAssertEqual(SpeakerMenu.choices(participants: [guest], people: all, query: "Cove"), [guest, other])
        XCTAssertTrue(SpeakerMenu.choices(participants: [], people: all, query: "invalid").isEmpty)
        XCTAssertEqual(MeetNoteSidebar.duration(960_000_000), "16 min")
        XCTAssertEqual(MeetNoteSidebar.duration(180_000_000), "3 min")
        XCTAssertEqual(MeetNoteSidebar.duration(16_000_000), "16 sec")
        XCTAssertEqual(MeetNoteSidebar.duration(12_500_000), "12 sec")
        XCTAssertEqual(MeetNoteSidebar.duration(0), "—")
    }

    func testRefusedDeletionLeavesTheSpeakerLinkedAndPlaudSearchUnchanged() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let event = peopleEvent("Harbor", Date(), participants: [person("fin@ocean.test", "Finch")])
        let recording = try syntheticRecord(UUID().uuidString, "2026-11-03T08:00:00", title: "Cloud")
        let plaud = try XCTUnwrap(db.save(recording: recording, transcript: "**Finch** · 01:24\nClouds"))
        let key = try await call(in: store)
        try await db.beginRecording(key.meetingID, for: MeetMeeting(event: event), at: event.start)
        let guest = try XCTUnwrap(db.person(email: "fin@ocean.test"))
        try await store.assign(.new("Finch"), to: .group(2), in: key, externalID: guest.id.uuidString)
        let session = controller(db)
        let worker = Task { await session.run(store: store) }
        defer { worker.cancel() }
        try await waitFor { try db.search("Finch").count == 2 }
        XCTAssertThrowsError(try db.deletePerson(guest.id)) { XCTAssertEqual($0 as? PersonError, .hasMeetings(1)) }
        try db.savePerson(email: guest.email, PersonChanges(name: "Dune"))
        try await waitFor { try db.search("Dune").count == 1 }
        let review = try await store.review(key)
        XCTAssertEqual(review.groupNames[2]?.externalID, guest.id.uuidString)
        XCTAssertEqual(try db.search("Finch").map(\.id), [plaud.id])
        XCTAssertEqual(try db.note(plaud.id), plaud)
        worker.cancel()
        await worker.value
        try await store.close()
    }
}
