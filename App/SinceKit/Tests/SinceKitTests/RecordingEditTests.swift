import Darwin
import Foundation
import GRDB
import os
import XCTest
import SinceCore
@testable import SinceMeetings
@testable import SinceAnalysis
@testable import SinceKit

@MainActor final class RecordingEditTests: XCTestCase {
    var retainedDatabases: [AppDatabase] = []
    func testMarkerKeepsTheOldCardReadableAndRejectsOwnerAndAgentWrites() async throws {
        let db = try AppDatabase(url: nil)
        let source = UUID(), target = UUID(), op = UUID()
        let card = RecordingNote.id(source)
        try await db.beginRecording(source, for: nil, at: Date())
        try await db.attachRecording(source)
        try await db.updateRecording(source, status: .ready, seconds: 8, text: "original")
        let promise = try db.createPromise(.init(title: "Sketch", direction: .owe, personName: "Blue Finch", cardID: card)).promise.id
        try await db.markRecordingEdit(op, source: source, second: target)
        try await db.attachRecording(target, recoveredStart: Date())
        try await db.updateRecording(source, status: .ready, seconds: 4, text: "partial")
        XCTAssertNil(try db.note(RecordingNote.id(target)))
        XCTAssertEqual(try db.note(card)?.transcript, "original")
        XCTAssertThrowsError(try db.updateCard(card, title: "Changed"))
        XCTAssertThrowsError(try db.notesModel.setBody("Changed", for: card))
        XCTAssertThrowsError(try db.addPromiseComment(promise, body: "Changed", by: .agent("Dot"))) {
            XCTAssertTrue($0.localizedDescription.contains("Try again"))
        }
        do {
            try await db.setSummary(id: card, markdown: "Edited by agent")
            XCTFail("Summary changed during split")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Try again")) }
        try await db.clearRecordingEdit(op)
        XCTAssertEqual(try db.addPromiseComment(promise, body: "After").body, "After")
        try await db.setSummary(id: card, markdown: "After")
        XCTAssertEqual(try db.summary(card)?.body, "After")
    }
}

extension RecordingEditTests {
    static let start = Date(timeIntervalSince1970: 1_760_000_000)
    static let clock = Date(timeIntervalSince1970: 2_000_000_000)
    private static let marker = "OldCobaltSummary"
    private static let sample = Task { () throws -> (UUID, [String: Data]) in
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let directory = root.appending(path: "Recordings")
        let store = try await MeetingStore.open(in: EngineDirectory(root: directory))
        let recorder = try await store.createRecording()
        let id = recorder.id
        for ch in [Channel.mic, .remote] {
            _ = try await recorder.accept(Array(repeating: ch == .mic ? 80 : -80, count: 24_000), channel: ch, startUS: 0)
        }
        _ = try await recorder.close(endUS: 1_000_000)
        let key = try await store.analysisRun(for: id).key
        let run = key.runID.uuidString
        try store.disk.db.write { db in
            try db.execute(sql: "UPDATE runs SET status='complete',nextStep=5 WHERE id=?", arguments: [run])
            try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,7)", arguments: [run])
            try db.execute(sql: "INSERT INTO activity VALUES (?,7,0,1000000)", arguments: [run])
            for (n, word) in ["AmberPine", "MangoHill", "TealForest", "RubyShore"].enumerated() {
                let time = 100_000 + 200_000 * n
                try db.execute(sql: "INSERT INTO words VALUES (?,'remote',?,?,?,?)",
                               arguments: [run, n, word, time, time + 80_000])
                try db.execute(sql: "INSERT INTO turns VALUES (?,?,'remote',?,?,7,?,0,1)",
                               arguments: [run, "remote-\(n)", time, time + 80_000, word])
            }
        }
        try await store.assign(.new("Blue Finch"), to: .group(7), in: key)
        let db = try AppDatabase(url: root.appending(path: "since.sqlite"))
        try await db.beginRecording(id, for: nil, at: start)
        try await db.attachRecording(id)
        let text = try await RecordingTranscript(review: store.review(key), names: [:]).text()
        try await db.updateRecording(id, status: .ready, seconds: 1, text: text)
        try await db.setSummary(id: RecordingNote.id(id), markdown: marker)
        try db.writer.close()
        try await store.close()
        var files = [String: Data]()
        for path in try fm.subpathsOfDirectory(atPath: root.path) where path.hasSuffix(".sqlite") || path.hasSuffix(".wav") {
            files[path] = try Data(contentsOf: root.appending(path: path))
        }
        return (id, files)
    }

    struct Fixture {
        let root: URL
        let id: UUID
        let db: AppDatabase
        let store: MeetingStore
        let controller: MeetingRecording
        let agent: MCPServer
        var card: UUID { RecordingNote.id(id) }

        @MainActor init(root: URL, id: UUID, failAt: WritePoint? = nil, probe: WriteProbe? = nil) async throws {
            self.root = root
            self.id = id
            let file = root.appending(path: "since.sqlite")
            db = try AppDatabase(url: file)
            let effectiveProbe: WriteProbe = probe ?? { _, event in
                if event == failAt { throw MeetingAudioError.unavailable }
            }
            store = try await MeetingStore.open(in: EngineDirectory(root: root.appending(path: "Recordings")),
                                                 outputs: PlaybackOutputs(), probe: effectiveProbe)
            let settings = RecordingSettings(root: root.appending(path: "Recordings"),
                                             preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                                             models: SpeechModels(inspect: { [] }, prepare: { _ in }))
            controller = MeetingRecording(database: db, settings: settings)
            agent = MCPServer(url: file, socketDirectory: root)
        }

        @MainActor func launch(queue: ProcessingQueue? = nil) async throws -> Task<Void, Never> {
            let task = Task { await controller.run(store: store, queue: queue) }
            try await RecordingEditTests.wait { controller.canStart || controller.libraryUnavailable }
            XCTAssertTrue(controller.canStart, controller.problem ?? "")
            return task
        }

        func close() async throws {
            try await store.close()
            try db.writer.close()
        }

        func read(_ count: Int) throws -> String {
            let cards = try XCTUnwrap(agent.call("list_meetings", [:])["meetings"] as? [[String: Any]])
            XCTAssertEqual(cards.count, count)
            return try cards.map { row in
                let reference = try XCTUnwrap(row["id"] as? String)
                let result = try agent.call("get_transcript", ["meeting": reference])
                return try MCPJSON.string(result)
            }.joined()
        }
    }

    func fixture(failAt: WritePoint? = nil) async throws -> Fixture {
        let (id, files) = try await Self.sample.value
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? fm.removeItem(at: root) }
        for (name, bytes) in files {
            let file = root.appending(path: name)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: file)
        }
        return try await Fixture(root: root, id: id, failAt: failAt)
    }

    static func wait(_ event: String = "state", maxPolls: Int = 3_000, _ condition: () throws -> Bool) async throws {
        for _ in 0..<maxPolls {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard try condition() else { throw CardReadError.invalid("Timeout waiting for \(event)") }
    }

    func testSplitPersistsPeopleAndLeavesAllUnquotedContentOnOriginalCard() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        let card = f.card, db = f.db
        try db.updateCard(card, title: "First call")
        try db.notesModel.setBody("One\nTwo\nThree", for: card)
        try await db.addLink(meeting: card.uuidString, url: "https://example.invalid/forest")
        try db.createDocument(meeting: card.uuidString, title: "Sketch", body: "Green")
        _ = try db.createPromise(.init(title: "Prepare a sketch", direction: .owe, personName: "Blue Finch", cardID: card))
        let space = try db.createSpace(name: "Green")
        _ = try db.assignSpace(space.id, toCard: card, by: .owner)
        let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
        let next = RecordingNote.id(second)
        XCTAssertEqual(try db.notes().count, 2)
        XCTAssertEqual(try db.notesModel.body(for: card), "One\nTwo\nThree")
        XCTAssertEqual(try db.links(for: card).count, 1)
        XCTAssertEqual(try db.links(for: next).count, 0)
        XCTAssertEqual(try db.cardSpace(card)?.spaceID, space.id)
        XCTAssertNil(try db.cardSpace(next))
        XCTAssertTrue(try db.meetingSnapshot().links.isEmpty)
        XCTAssertEqual(try db.note(next)?.title, "Call")
        XCTAssertEqual(try db.note(next)?.date, Self.start.addingTimeInterval(0.5))
        XCTAssertTrue(try db.summaries().isEmpty)
        let detail = try MCPJSON.string(f.agent.call("get_meeting", ["meeting": card.uuidString]))
        XCTAssertTrue(detail.contains("First call") && detail.contains("Sketch") && detail.contains("Prepare a sketch"))
        let text = try f.read(2)
        XCTAssertTrue(text.contains("Blue Finch"))
        XCTAssertFalse(text.contains(".wav") || text.contains("recordings.sqlite"))
        XCTAssertEqual(try db.search("TealForest").map(\.id), [next])
        let firstRun = try await f.store.analysisRun(for: f.id)
        let secondRun = try await f.store.analysisRun(for: second)
        let before = try await f.store.review(firstRun.key), after = try await f.store.review(secondRun.key)
        let old = try XCTUnwrap(before.groupNames[7]), new = try XCTUnwrap(after.groupNames[7])
        let map = try await db.writer.read { try Data.fetchOne($0, sql: "SELECT people FROM recordingEdits") }
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(map)), [old.id: new.id])
        let third = try await f.controller.editRecording(second, .split(at: 200_000))
        XCTAssertEqual(try db.search("RubyShore").map(\.id), [RecordingNote.id(third)])
        XCTAssertTrue(try f.read(3).contains("AmberPine"))
    }
}

extension RecordingEditTests {
    func testSilentTrimAndLastSpeechReturnPreserveTheRightSummaryAndAnchors() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        let db = f.db, controller = f.controller
        let old = try XCTUnwrap(db.summary(f.card))
        let silence = try await controller.editRecording(f.id, .trim(.after, at: 900_000), now: Self.clock)
        XCTAssertEqual(try db.summary(f.card), old)
        let first = try await controller.editRecording(f.id, .trim(.before, at: 300_000), now: Self.clock)
        let last = try await controller.editRecording(f.id, .trim(.after, at: 400_000), now: Self.clock)
        XCTAssertNil(try db.summary(f.card))
        let note = try XCTUnwrap(db.note(f.card))
        XCTAssertEqual(note.date, Self.start.addingTimeInterval(0.3))
        XCTAssertEqual(PromiseTranscriptIndex(transcript: note.transcript)?.locate(at: 0, quote: "MangoHill")?.quoteFound, true)
        XCTAssertTrue(try db.appSearch("AmberPine").isEmpty)
        XCTAssertTrue(try db.search("RubyShore").isEmpty)
        let active = try f.read(1)
        XCTAssertTrue(active.contains("MangoHill"))
        XCTAssertFalse(active.contains("AmberPine") || active.contains("RubyShore"))
        XCTAssertFalse(try MCPJSON.string(f.agent.call("get_meeting", ["meeting": f.card.uuidString])).contains(Self.marker))
        let results = try f.agent.call("list_meetings", ["query": "AmberPine"])
        XCTAssertEqual((results["meetings"] as? [[String: Any]])?.count, 0)
        try await controller.editRecording(f.id, .restore(first), now: Self.clock)
        XCTAssertNil(try db.summary(f.card))
        XCTAssertEqual(try db.note(f.card)?.date, Self.start)
        try await controller.editRecording(f.id, .restore(last), now: Self.clock)
        XCTAssertEqual(try db.summary(f.card), old)
        try await controller.editRecording(f.id, .restore(silence), now: Self.clock)
        XCTAssertEqual(try db.summary(f.card), old)
        XCTAssertTrue(try f.read(1).contains("RubyShore"))
        let again = try await controller.editRecording(f.id, .trim(.before, at: 300_000), now: Self.clock)
        let updated = try await db.setSummary(id: f.card, markdown: "Fresh")
        try await controller.editRecording(f.id, .restore(again), now: Self.clock)
        XCTAssertEqual(try db.summary(f.card), updated)
    }

    func testReprocessingAndSplitWithoutSpeechLeaveEverythingUnchanged() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        let before = try f.read(1)
        do {
            try await f.controller.editRecording(f.id, .split(at: 50_000))
            XCTFail("No words before this point")
        } catch { XCTAssertEqual(f.controller.problem, MeetingRecording.rejectedEdit) }
        _ = try await f.store.createTrial(for: f.id, mode: .offline)
        for action in [MeetingRecording.RecordingEdit.split(at: 500_000), .trim(.before, at: 300_000), .restore(UUID())] {
            do {
                try await f.controller.editRecording(f.id, action)
                XCTFail("Queued trial was ignored")
            } catch { XCTAssertEqual(error.localizedDescription, MeetingRecording.processingReason) }
        }
        XCTAssertEqual(try f.read(1), before)
        XCTAssertEqual(try f.db.summary(f.card)?.body, Self.marker)
        XCTAssertFalse(try f.db.editLocked(f.card))
    }

    func testAgentHasNoAudioOrEditTool() {
        let names = MCPServer.tools.compactMap { $0["name"] as? String }
        XCTAssertTrue(names.contains("get_transcript"))
        XCTAssertFalse(names.contains { name in ["split", "trim", "restore", "audio", "piece"].contains { name.contains($0) } })
    }
}

extension RecordingEditTests {
    func testSplitAfterHeadTrimUsesTheRebasedWordTime() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        try await f.controller.editRecording(f.id, .trim(.before, at: 300_000), now: Self.clock)
        let run = try await f.store.analysisRun(for: f.id)
        let turns = try await f.store.sourceTurns(run.key)
        let cut = try XCTUnwrap(turns.first { $0.text == "TealForest" }).span.startUS
        XCTAssertEqual(cut, 200_000)
        let second = try await f.controller.editRecording(f.id, .split(at: cut))
        let origin = try await f.store.recordingEditPosition(second)
        XCTAssertEqual(origin.startUS, 500_000)
        XCTAssertEqual(try f.db.note(f.card)?.date, Self.start.addingTimeInterval(0.3))
        let note = try XCTUnwrap(f.db.note(RecordingNote.id(second)))
        XCTAssertEqual(note.date, Self.start.addingTimeInterval(0.5))
        XCTAssertTrue(note.transcript.contains("TealForest"))
    }

    func testUnavailableLibraryShowsCommittedFeedAndKeepsMarkerUntilRecovery() async throws {
        let f = try await fixture()
        let other = try XCTUnwrap(f.db.save(recording: syntheticRecord("independent", "2026-11-03T08:00:00"),
                                            transcript: "Other meeting"))
        let next = UUID()
        try await f.db.markRecordingEdit(UUID(), source: f.id, second: next)
        let model = AppModel(source: ImportSource([[]]), databaseResult: .success(f.db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: f.controller)
        XCTAssertFalse(model.feedLoaded)
        // The fixture already holds the catalog lease, so the first attempt fails.
        await f.controller.run()
        XCTAssertTrue(f.controller.libraryUnavailable)
        try await Self.wait { model.feedLoaded }
        XCTAssertEqual(Set(model.feedItems.map(\.id)), [f.card, other.id])
        XCTAssertThrowsError(try f.db.updateCard(f.card, title: "Blocked"))
        try f.db.updateCard(other.id, title: "Available")
        let retry = Task { await f.controller.run(store: f.store) }
        defer { retry.cancel() }
        try await Self.wait { f.controller.canStart }
        XCTAssertFalse(try f.db.editLocked(f.card))
        XCTAssertFalse(try f.db.editLocked(RecordingNote.id(next)))
        try f.db.updateCard(f.card, title: "After recovery")
    }

    func testRestartBeforeEngineCommitReleasesBothCards() async throws {
        for point: WritePoint? in [nil, .splitPrepared] {
            let f = try await fixture(failAt: point)
            let op = UUID(), second = UUID()
            let before = try f.read(1)
            try await f.db.markRecordingEdit(op, source: f.id, second: second)
            XCTAssertEqual(try f.read(1), before)
            if point != nil {
                do {
                    _ = try await f.store.splitRecording(f.id, at: 500_000, into: second, operation: op)
                    XCTFail("Expected an interrupted preparation")
                } catch { XCTAssertEqual(error as? MeetingAudioError, .unavailable) }
                XCTAssertEqual(try f.read(1), before)
            }
            try await f.close()
            let fresh = try await Fixture(root: f.root, id: f.id)
            let task = try await fresh.launch()
            XCTAssertEqual(try fresh.read(1), before)
            XCTAssertFalse(try fresh.db.editLocked(f.card))
            XCTAssertFalse(try fresh.db.editLocked(RecordingNote.id(second)))
            task.cancel()
            await task.value
            try await fresh.close()
        }
    }

    func testPendingAppAndInterruptedCleanupNeverPublishHalfASplit() async throws {
        for stage in 0...2 {
            let f = try await fixture(failAt: stage == 2 ? .splitCleanup : nil)
            let before = try f.read(1)
            let second = UUID(), op = UUID()
            try await f.db.markRecordingEdit(op, source: f.id, second: second)
            let edit = try await f.store.splitRecording(f.id, at: 500_000, into: second, operation: op)
            try await f.controller.reconcile(second, in: f.store)
            try await f.controller.reconcile(f.id, in: f.store)
            XCTAssertEqual(try f.read(1), before)
            XCTAssertNil(try f.db.note(RecordingNote.id(second)))
            XCTAssertThrowsError(try f.db.updateCard(f.card, title: "Changed"))
            do {
                _ = try await f.db.notesModel.appendNotes(f.card, text: "Agent edit")
                XCTFail("Unexpected write")
            } catch { XCTAssertTrue(error.localizedDescription.contains("Try again")) }
            if stage > 0 {
                try await f.db.applyRecordingEdit(edit, in: f.store)
                // A reconciliation started before the marker may arrive after it is gone.
                try await f.db.updateRecording(f.id, status: .ready, seconds: 1, text: "Stale", revision: 0)
                XCTAssertTrue(try XCTUnwrap(f.db.note(f.card)).transcript.contains("AmberPine"))
                XCTAssertTrue(try f.read(2).contains("TealForest"))
                try await f.db.applyRecordingEdit(edit, in: f.store)
            }
            if stage == 2 {
                do {
                    try await f.store.finishSplit(op, appCommitted: true)
                    XCTFail("Expected interrupted cleanup")
                } catch { XCTAssertEqual(error as? MeetingAudioError, .unavailable) }
                XCTAssertTrue(try f.read(2).contains("AmberPine"))
            }
            try await f.close()
            let fresh = try await Fixture(root: f.root, id: f.id)
            let model = AppModel(source: ImportSource([[]]), databaseResult: .success(fresh.db),
                                  preferences: MemoryFeedPreferences(.distantPast), recordings: fresh.controller)
            let task = try await fresh.launch()
            try await Self.wait { model.feedLoaded }
            XCTAssertEqual(Set(model.feedItems.map(\.id)), [f.card, RecordingNote.id(second)])
            XCTAssertTrue(try fresh.read(2).contains("TealForest"))
            let pending = try await fresh.store.pendingSplit()
            XCTAssertNil(pending)
            let mapping = try await fresh.db.writer.read { try Data.fetchAll($0, sql: "SELECT people FROM recordingEdits") }
            XCTAssertEqual(mapping.count, 1)
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(mapping.first)), edit.people)
            task.cancel()
            await task.value
            try await fresh.close()
        }
    }

    func testReopenFinishesPendingTrimAndRestoreExactlyOnce() async throws {
        let f = try await fixture()
        let cut = UUID(), restore = UUID()
        try await f.db.markRecordingEdit(cut, source: f.id, second: nil)
        let edit = try await f.store.trimRecording(f.id, .before, at: 300_000, operation: cut, now: Self.clock)
        XCTAssertTrue(try f.read(1).contains("AmberPine"))
        try await f.close()

        let trimmed = try await Fixture(root: f.root, id: f.id)
        let task = try await trimmed.launch()
        XCTAssertFalse(try trimmed.read(1).contains("AmberPine"))
        XCTAssertEqual(try trimmed.db.note(f.card)?.date, Self.start.addingTimeInterval(0.3))
        XCTAssertNil(try trimmed.db.summary(f.card))
        task.cancel()
        await task.value
        try await trimmed.db.markRecordingEdit(restore, source: f.id, second: nil, startUS: 300_000)
        _ = try await trimmed.store.restorePiece(edit.meetingID, to: f.id, operation: restore, now: Self.clock)
        XCTAssertFalse(try trimmed.read(1).contains("AmberPine"))
        try await trimmed.close()

        let restored = try await Fixture(root: f.root, id: f.id)
        let resumed = try await restored.launch()
        defer { resumed.cancel() }
        XCTAssertTrue(try restored.read(1).contains("AmberPine"))
        XCTAssertEqual(try restored.db.note(f.card)?.date, Self.start)
        XCTAssertEqual(try restored.db.summary(f.card)?.body, Self.marker)
    }

    /// A full disk stops Since after the engine saved the split; the edit says it finishes later, and it does on reopen.
    func testFullDiskAfterTheEngineSavedASplitFinishesItOnReopen() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        // The second card needs a megabyte Since's database can't grow by, as on a full disk.
        try await f.db.writer.writeWithoutTransaction { db in
            try db.execute(sql: """
                CREATE TABLE fixturePad(bytes BLOB);
                CREATE TRIGGER fixture_full AFTER INSERT ON notes BEGIN INSERT INTO fixturePad VALUES (zeroblob(1000000)); END;
                """)
            let pages = try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 0
            try db.execute(sql: "PRAGMA max_page_count = \(pages + 50)")
        }
        do {
            try await f.controller.editRecording(f.id, .split(at: 500_000))
            XCTFail("The full disk stops the split in Since")
        } catch is MeetingRecording.EditFinishesLater {}
        XCTAssertEqual(f.controller.problem, MeetingRecording.editFinishesLater)
        XCTAssertEqual(try f.db.notes().count, 1)
        try await f.db.writer.writeWithoutTransaction { try $0.execute(sql: "DROP TRIGGER fixture_full") }
        task.cancel()
        await task.value
        try await f.close()

        let reopened = try await Fixture(root: f.root, id: f.id)
        let resumed = try await reopened.launch()
        defer { resumed.cancel() }
        XCTAssertEqual(try reopened.db.notes().count, 2, "Reopening Since finishes the saved split")
    }

    func testActualAppConstraintRollsBackEngineAndAllowsRetry() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        let before = try f.read(1)
        try await f.db.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_card BEFORE INSERT ON notes
                BEGIN SELECT RAISE(ABORT, 'Fixture card rejected'); END
                """)
        }
        do {
            try await f.controller.editRecording(f.id, .split(at: 500_000))
            XCTFail("The second card was refused")
        } catch { XCTAssertEqual(f.controller.problem, MeetingRecording.rejectedEdit) }
        XCTAssertEqual(try f.read(1), before)
        XCTAssertEqual(try f.db.summary(f.card)?.body, Self.marker)
        XCTAssertFalse(try f.db.editLocked(f.card))
        let ids = try await f.store.closedMeetingIDs()
        XCTAssertEqual(ids, [f.id])
        let audio = try await f.store.samples(f.id, channel: .remote, range: Span(0, 1_000_000)!)
        XCTAssertEqual(audio, Array(repeating: -80, count: 24_000))
        try await f.db.writer.write { try $0.execute(sql: "DROP TRIGGER refuse_card") }
        try await f.controller.editRecording(f.id, .split(at: 500_000))
        XCTAssertTrue(try f.read(2).contains("Blue Finch"))
    }
}

extension RecordingEditTests {
    private func backup(_ f: Fixture) throws -> URL {
        let url = f.root.appending(path: "since.sqlite.before-v25-recording-edits-" + UUID().uuidString)
        let copy = try DatabaseQueue(path: url.path)
        try f.db.writer.backup(to: copy)
        try copy.close()
        return url
    }

    private func assertErased(_ words: [String], in files: [URL]) throws {
        for file in files {
            for path in [file.path, file.path + "-wal"] where FileManager.default.fileExists(atPath: path) {
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                for word in words {
                    XCTAssertNil(data.range(of: Data(word.utf8)), "Retained \(word) in \(file.lastPathComponent)")
                    XCTAssertNil(data.range(of: Data(word.lowercased().utf8)), "Retained FTS entry for \(word)")
                }
            }
        }
    }

    func testExpiryScrubsOldIDsWithoutRevivingSummaryOnLastReturn() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        let before = try backup(f)
        let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
        let card = RecordingNote.id(second)
        try await f.db.setSummary(id: card, markdown: "OldHarborSummary")
        let after = try backup(f)
        let removed = try await f.controller.editRecording(second, .trim(.after, at: 200_000), now: Self.clock)
        let later = Self.clock.addingTimeInterval(100)
        let kept = try await f.controller.editRecording(second, .trim(.before, at: 100_000), now: later)
        let trimmed = try backup(f)
        let deadline = Self.clock.addingTimeInterval(30 * 86_400)
        try await f.controller.expireRecordingPieces(in: f.store, now: deadline)
        let pieces = try await f.store.cutPieces(second, now: deadline)
        XCTAssertEqual(pieces.map(\.id), [kept])
        XCTAssertNotEqual(removed, kept)
        for copyURL in [before, after] {
            let copy = try DatabaseQueue(path: copyURL.path)
            let transcripts = try await copy.read { try String.fetchAll($0, sql: "SELECT transcript FROM notes") }.joined(separator: "\n")
            XCTAssertTrue(transcripts.contains("TealForest"), "Live piece erased prematurely from \(copyURL.lastPathComponent)")
            try copy.close()
        }
        try assertErased(["TealForest", "RubyShore"], in: [trimmed])
        try await f.controller.editRecording(second, .restore(kept), now: deadline)
        XCTAssertNil(try f.db.summary(card))
        let text = try f.read(2)
        XCTAssertTrue(text.contains("TealForest") && text.contains("AmberPine"))
        XCTAssertFalse(text.contains("RubyShore"))
        try assertErased(["RubyShore", "OldHarborSummary", Self.marker],
                         in: [before, after, trimmed, XCTUnwrap(f.db.fileURL)])
    }

    /// Copies from before a split that was later undone, and from between the split and the undo,
    /// lose exactly what the owner deleted afterwards and keep the rest.
    func testBackupCleanupAfterAnUndoneSplitErasesTheDeletedAndKeepsTheRest() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        let before = try backup(f)
        let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
        let between = try backup(f)
        try await f.controller.editRecording(second, .undoSplit)
        // The cut ends the recording inside the former second part.
        _ = try await f.controller.editRecording(f.id, .trim(.after, at: 600_000), now: Self.clock)
        try await f.controller.expireRecordingPieces(in: f.store, now: Self.clock.addingTimeInterval(30 * 86_400))
        try assertErased(["RubyShore"], in: [before, between, XCTUnwrap(f.db.fileURL)])
        for url in [before, between] {
            let copy = try DatabaseQueue(path: url.path)
            let kept = try await copy.read { try String.fetchAll($0, sql: "SELECT transcript FROM notes") }.joined()
            try copy.close()
            for word in ["AmberPine", "MangoHill", "TealForest"] {
                XCTAssertTrue(kept.contains(word), "Lost \(word) from \(url.lastPathComponent): \(kept)")
            }
        }
        try await f.controller.delete(f.id)
        try assertErased(["AmberPine", "MangoHill", "TealForest", Self.marker], in: [before, between, XCTUnwrap(f.db.fileURL)])
    }

    func testExpiringOnePiecePreservesOtherLivePieceInBackupUntilItsOwnExpiry() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        let before = try backup(f)
        _ = try await f.controller.editRecording(f.id, .trim(.before, at: 300_000), now: Self.clock)
        let later = Self.clock.addingTimeInterval(100)
        _ = try await f.controller.editRecording(f.id, .trim(.after, at: 400_000), now: later)
        let firstDeadline = Self.clock.addingTimeInterval(30 * 86_400)
        try await f.controller.expireRecordingPieces(in: f.store, now: firstDeadline)
        try assertErased(["AmberPine", Self.marker], in: [before, XCTUnwrap(f.db.fileURL)])
        let midCopy = try DatabaseQueue(path: before.path)
        let midText = try await midCopy.read { try String.fetchOne($0, sql: "SELECT transcript FROM notes") }
        XCTAssertTrue(try XCTUnwrap(midText).contains("RubyShore"))
        XCTAssertTrue(try XCTUnwrap(midText).contains("MangoHill"))
        try midCopy.close()
        let secondDeadline = later.addingTimeInterval(30 * 86_400)
        try await f.controller.expireRecordingPieces(in: f.store, now: secondDeadline)
        try assertErased(["AmberPine", "RubyShore", Self.marker], in: [before, XCTUnwrap(f.db.fileURL)])
        let finalCopy = try DatabaseQueue(path: before.path)
        let finalText = try await finalCopy.read { try String.fetchOne($0, sql: "SELECT transcript FROM notes") }
        XCTAssertTrue(try XCTUnwrap(finalText).contains("MangoHill"))
        try finalCopy.close()
    }

    func testNewSummaryReturnsAfterLaterTrimEvenWhenEarlierSpeechExpired() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        _ = try await f.controller.editRecording(f.id, .trim(.before, at: 300_000), now: Self.clock)
        let deadline = Self.clock.addingTimeInterval(30 * 86_400)
        try await f.controller.expireRecordingPieces(in: f.store, now: deadline)
        let freshSummary = try await f.db.setSummary(id: f.card, markdown: "PostExpirySummary")
        let secondPiece = try await f.controller.editRecording(f.id, .trim(.after, at: 400_000), now: deadline)
        XCTAssertNil(try f.db.summary(f.card))
        try await f.controller.editRecording(f.id, .restore(secondPiece), now: deadline)
        XCTAssertEqual(try f.db.summary(f.card), freshSummary)
    }

    func testSplitAfterPartialRestoreUsesSourceTimelineStart() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        let first = try await f.controller.editRecording(f.id, .trim(.before, at: 200_000), now: Self.clock)
        _ = try await f.controller.editRecording(f.id, .trim(.before, at: 200_000), now: Self.clock)
        try await f.controller.editRecording(f.id, .restore(first), now: Self.clock)
        // Remaining source intervals are [0, 200ms] and [400ms, 1000ms].
        // Cutting at 300ms of current audio splits at 500ms on the original timeline.
        XCTAssertEqual(try f.db.note(f.card)?.date, Self.start)
        let second = try await f.controller.editRecording(f.id, .split(at: 300_000))
        let note = try XCTUnwrap(f.db.note(RecordingNote.id(second)))
        XCTAssertEqual(note.date, Self.start.addingTimeInterval(0.5))
        XCTAssertTrue(note.transcript.contains("TealForest"))
    }

    func testPendingAppEditHidesUncommittedReviewFromTranscriptLoader() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        let op = UUID()
        try await f.db.markRecordingEdit(op, source: f.id, second: nil)
        let edit = try await f.store.trimRecording(f.id, .before, at: 300_000, operation: op, now: Self.clock)
        do {
            _ = try await f.controller.transcript(for: f.id)
            XCTFail("Uncommitted engine review should not be returned while Since lock is held")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Try again")) }
        try await f.db.applyRecordingEdit(edit, in: f.store)
        try await f.store.finishSplit(op, appCommitted: true)
        let loaded = try await f.controller.transcript(for: f.id)
        let text = loaded.lines.map(\.turn.text).joined(separator: " ")
        XCTAssertFalse(text.contains("AmberPine"))
        XCTAssertTrue(text.contains("MangoHill"))
    }

    func testStaleTranscriptCannotAssignNameAfterHeadTrim() async throws {
        let f = try await fixture()
        try await f.store.disk.db.write { db in
            let run = try XCTUnwrap(String.fetchOne(db, sql: "SELECT id FROM runs"))
            try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,8)", arguments: [run])
            try db.execute(sql: "UPDATE turns SET speaker=8 WHERE run=? AND id!='remote-0'", arguments: [run])
        }
        let task = try await f.launch()
        defer { task.cancel() }
        let stale = try await f.controller.transcript(for: f.id)
        XCTAssertEqual(stale.lines.count, 2)
        XCTAssertEqual(stale.lines[0].turn.id, "remote-0")
        XCTAssertEqual(stale.lines[0].turn.text, "AmberPine")
        XCTAssertEqual(stale.lines[1].turn.id, "remote-1")
        XCTAssertTrue(stale.lines[1].turn.text.hasPrefix("MangoHill"))
        let person = try f.db.createSpeaker(named: "Cedar Wren")
        _ = try await f.controller.editRecording(f.id, .trim(.before, at: 300_000), now: Self.clock)
        do {
            try await f.controller.edit(.assign(person.id, to: .turn("remote-0")), in: stale)
            XCTFail("Stale transcript must not assign a speaker to the shifted turn")
        } catch { XCTAssertEqual(error as? MeetingAudioError, .invalidAssignment) }
        let fresh = try await f.controller.transcript(for: f.id)
        XCTAssertEqual(fresh.lines.count, 1)
        XCTAssertEqual(fresh.lines[0].turn.id, "remote-0")
        XCTAssertTrue(fresh.lines[0].turn.text.hasPrefix("MangoHill"))
        XCTAssertEqual(fresh.lines[0].name, "Speaker 8")
        try await f.controller.edit(.assign(person.id, to: .turn("remote-0")), in: fresh)
        let updated = try await f.controller.transcript(for: f.id)
        XCTAssertEqual(updated.lines[0].name, "Cedar Wren")
    }

    func testContinuationIsDeferredWhileTrimCleanupIsPending() async throws {
        let f = try await fixture(failAt: .splitCleanup)
        let task = try await f.launch()
        _ = try await f.controller.editRecording(f.id, .trim(.before, at: 300_000), now: Self.clock)
        XCTAssertEqual(f.controller.problem, "The edit was saved. Reopen Since to finish cleaning up the recording.")
        let continuation = try await f.store.createRecording()
        let part = continuation.id
        for ch in [Channel.mic, .remote] {
            _ = try await continuation.accept(Array(repeating: ch == .mic ? 123 : -123, count: 24_000), channel: ch, startUS: 0)
        }
        _ = try await continuation.close(endUS: 1_000_000)
        do {
            try await f.store.appendRecording(part, to: f.id, at: 700_000)
            XCTFail("Continuation must wait while trim cleanup is still pending")
        } catch { XCTAssertEqual(error as? MeetingAudioError, .busy) }
        let beforeReopenIDs = try await f.store.closedMeetingIDs()
        XCTAssertTrue(beforeReopenIDs.contains(part))
        task.cancel()
        await task.value
        try await f.close()

        let fresh = try await Fixture(root: f.root, id: f.id)
        let resumed = try await fresh.launch()
        resumed.cancel()
        await resumed.value
        try await fresh.store.appendRecording(part, to: f.id, at: 700_000)
        let head = try await fresh.store.samples(f.id, channel: .remote, range: Span(0, 700_000)!)
        let tail = try await fresh.store.samples(f.id, channel: .remote, range: Span(700_000, 1_700_000)!)
        XCTAssertEqual(head, Array(repeating: -80, count: 16_800))
        XCTAssertEqual(tail, Array(repeating: -123, count: 24_000))
    }

    func testBackupPreservesSpeakerAttributionAndOrderWhenHeadPieceOutlivesTail() async throws {
        let f = try await fixture()
        try await f.store.disk.db.write { db in
            let run = try XCTUnwrap(String.fetchOne(db, sql: "SELECT id FROM runs"))
            try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,8),(?,9)", arguments: [run, run])
            try db.execute(sql: "UPDATE turns SET speaker=8 WHERE run=? AND id='remote-1'", arguments: [run])
            try db.execute(sql: "UPDATE turns SET speaker=9 WHERE run=? AND id IN ('remote-2','remote-3')", arguments: [run])
        }
        let key = try await f.store.analysisRun(for: f.id).key
        try await f.store.assign(.new("Alice Birch"), to: .group(7), in: key)
        try await f.store.assign(.new("Bob Cedar"), to: .group(8), in: key)
        try await f.store.assign(.new("Carol Dune"), to: .group(9), in: key)
        let task = try await f.launch()
        defer { task.cancel() }
        let before = try backup(f)
        _ = try await f.controller.editRecording(f.id, .trim(.after, at: 400_000), now: Self.clock)
        let later = Self.clock.addingTimeInterval(100)
        _ = try await f.controller.editRecording(f.id, .trim(.before, at: 200_000), now: later)
        let deadline = Self.clock.addingTimeInterval(30 * 86_400)
        try await f.controller.expireRecordingPieces(in: f.store, now: deadline)
        try assertErased(["TealForest", "RubyShore", Self.marker], in: [before, XCTUnwrap(f.db.fileURL)])
        let copy = try DatabaseQueue(path: before.path)
        let rawTranscript = try await copy.read { try String.fetchOne($0, sql: "SELECT transcript FROM notes") }
        let transcript = try XCTUnwrap(rawTranscript)
        try copy.close()
        let utterances = try XCTUnwrap(TranscriptUtterance.parse(transcript))
        XCTAssertEqual(utterances.map(\.speaker), ["Alice Birch", "Bob Cedar"])
        XCTAssertEqual(utterances.map(\.content), ["AmberPine", "MangoHill"])
    }

    func testDeletingFirstPartWhileSplitCleanupPendingDefersBackupErasureUntilReopen() async throws {
        let f = try await fixture()
        let firstLaunch = try await f.launch()
        let before = try backup(f)
        _ = try await f.controller.editRecording(f.id, .trim(.after, at: 600_000), now: Self.clock)
        firstLaunch.cancel()
        await firstLaunch.value
        try await f.close()

        let failing = try await Fixture(root: f.root, id: f.id, failAt: .splitCleanup)
        let secondLaunch = try await failing.launch()
        let second = try await failing.controller.editRecording(f.id, .split(at: 400_000))
        XCTAssertEqual(failing.controller.problem, "The edit was saved. Reopen Since to finish cleaning up the recording.")
        do {
            try await failing.controller.delete(f.id)
            XCTFail("Deletion should stay pending while split cleanup has not finished")
        } catch MeetingRecording.DeletionError.cleanupPending {}
        let pendingErasures = try await failing.db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingErasures") }
        XCTAssertEqual(pendingErasures, 1)
        secondLaunch.cancel()
        await secondLaunch.value
        try await failing.close()

        let recovered = try await Fixture(root: f.root, id: f.id)
        let thirdLaunch = try await recovered.launch()
        defer { thirdLaunch.cancel() }
        try assertErased(["AmberPine", "MangoHill", Self.marker], in: [before, XCTUnwrap(recovered.db.fileURL)])
        let copy = try DatabaseQueue(path: before.path)
        let rawTranscript = try await copy.read { try String.fetchOne($0, sql: "SELECT transcript FROM notes") }
        let transcript = try XCTUnwrap(rawTranscript)
        try copy.close()
        XCTAssertTrue(transcript.contains("TealForest"))
        XCTAssertTrue(transcript.contains("RubyShore"), "Live hidden piece of second part must survive in backup")
        let pieces = try await recovered.store.cutPieces(second, now: Self.clock)
        XCTAssertEqual(pieces.count, 1)
    }

    func testPendingEditOnOneRecordingDoesNotBlockTranscriptForAnother() async throws {
        let f = try await fixture()
        let recorder = try await f.store.createRecording()
        let other = recorder.id
        for ch in [Channel.mic, .remote] {
            _ = try await recorder.accept(Array(repeating: ch == .mic ? 40 : -40, count: 24_000), channel: ch, startUS: 0)
        }
        _ = try await recorder.close(endUS: 1_000_000)
        let otherKey = try await f.store.analysisRun(for: other).key
        try await f.store.disk.db.write { db in
            let run = otherKey.runID.uuidString
            try db.execute(sql: "UPDATE runs SET status='complete',nextStep=5 WHERE id=?", arguments: [run])
            try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,1)", arguments: [run])
            try db.execute(sql: "INSERT INTO activity VALUES (?,1,0,1000000)", arguments: [run])
            try db.execute(sql: "INSERT INTO words VALUES (?,'remote',0,'PineValley',100000,180000)", arguments: [run])
            try db.execute(sql: "INSERT INTO turns VALUES (?,'remote-0','remote',100000,180000,1,'PineValley',0,1)", arguments: [run])
        }
        try await f.db.beginRecording(other, for: nil, at: Self.start.addingTimeInterval(60))
        try await f.db.attachRecording(other)
        let task = try await f.launch()
        defer { task.cancel() }
        let op = UUID()
        try await f.db.markRecordingEdit(op, source: f.id, second: nil)
        _ = try await f.store.trimRecording(f.id, .before, at: 300_000, operation: op, now: Self.clock)
        do {
            _ = try await f.controller.transcript(for: f.id)
            XCTFail("Locked recording should reject transcript loading")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Try again")) }
        let unrelated = try await f.controller.transcript(for: other)
        XCTAssertEqual(unrelated.lines.first?.turn.text, "PineValley")
    }

    func testUnavailableCopyDoesNotBlockErasureAndIsCleanedOnReopen() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        let blocked = try backup(f), healthy = try backup(f)
        let alias = f.root.appending(path: "link")
        try FileManager.default.linkItem(at: blocked, to: alias)
        do {
            try await f.controller.delete(f.id)
            XCTFail("The copy has a second link")
        } catch MeetingRecording.DeletionError.cleanupPending {}
        try assertErased(["AmberPine", Self.marker], in: [healthy, XCTUnwrap(f.db.fileURL)])
        let jobs = try await f.db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingErasures") }
        XCTAssertEqual(jobs, 1)
        task.cancel()
        await task.value
        try await f.close()
        try FileManager.default.removeItem(at: alias)
        let fresh = try await Fixture(root: f.root, id: f.id)
        let resumed = try await fresh.launch()
        defer { resumed.cancel() }
        try assertErased(["AmberPine", Self.marker], in: [blocked])
        let pending = try await fresh.db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingErasures") }
        XCTAssertEqual(pending, 0)
    }

    func testDeletePartWithHiddenSpeechErasesCopiesAndKeepsSibling() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        let before = try backup(f)
        let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
        let after = try backup(f)
        try await f.controller.editRecording(second, .trim(.after, at: 200_000), now: Self.clock)
        try await f.db.setSummary(id: RecordingNote.id(second), markdown: "NewCoveSummary")
        let trimmed = try backup(f)
        try await f.controller.delete(second)
        try assertErased(["TealForest", "RubyShore", Self.marker, "NewCoveSummary"],
                         in: [before, after, trimmed, XCTUnwrap(f.db.fileURL)])
        XCTAssertTrue(try f.read(1).contains("AmberPine"))
        let copy = try AppDatabase(readOnlyAt: before)
        XCTAssertTrue(try XCTUnwrap(copy.note(f.card)).transcript.contains("AmberPine"))
        let ids = try await f.store.closedMeetingIDs()
        XCTAssertEqual(ids, [f.id])
    }
}

extension RecordingEditTests {
    private nonisolated static func wavPhysicalOffset(_ url: URL) throws -> Int64 {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        var info = log2phys(l2p_flags: 0, l2p_contigbytes: 4_096, l2p_devoffset: 0)
        guard fcntl(fd, F_LOG2PHYS_EXT, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return info.l2p_devoffset
    }

    private struct DatabaseTraceTimeoutError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { self.errorDescription = message }
    }

    private final class ReaderTraceBarrier: @unchecked Sendable {
        private let condition = NSCondition()
        private let target: Int
        private var acquired = 0
        private var failed = 0
        private var finished = 0
        private var released = false

        init(target: Int) { self.target = target }

        func markAcquiredAndWait() {
            condition.lock()
            acquired += 1
            if acquired + failed >= target { condition.broadcast() }
            while !released { condition.wait() }
            condition.unlock()
        }

        func markFailedBeforeAcquire() {
            condition.lock()
            failed += 1
            if acquired + failed >= target { condition.broadcast() }
            condition.unlock()
        }

        func markFinished() {
            condition.lock()
            finished += 1
            if finished >= target { condition.broadcast() }
            condition.unlock()
        }

        func waitForAllAcquired(timeout: TimeInterval) -> (completed: Bool, acquired: Int) {
            let deadline = Date().addingTimeInterval(timeout)
            condition.lock()
            defer { condition.unlock() }
            while acquired + failed < target {
                if !condition.wait(until: deadline) { break }
            }
            return (acquired + failed >= target, acquired)
        }

        func releaseAll() {
            condition.lock()
            released = true
            condition.broadcast()
            condition.unlock()
        }

        func waitForAllFinished(timeout: TimeInterval) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            condition.lock()
            defer { condition.unlock() }
            while finished < target {
                if !condition.wait(until: deadline) { break }
            }
            return finished >= target
        }
    }

    private nonisolated static func setAppDatabaseTrace(
        on writer: any DatabaseWriter,
        handler: (@Sendable (Database.TraceEvent) -> Void)?,
        timeout: TimeInterval = 30
    ) throws {
        writer.writeWithoutTransaction { db in db.trace(handler) }
        guard let pool = writer as? DatabasePool else { return }
        let maxReaders = pool.configuration.maximumReaderCount
        let barrier = ReaderTraceBarrier(target: maxReaders)
        let failure = OSAllocatedUnfairLock<Error?>(initialState: nil)
        let queue = DispatchQueue(label: "test.recording-edit.trace-readers", attributes: .concurrent)
        for _ in 0..<maxReaders {
            queue.async {
                var didAcquire = false
                defer {
                    if !didAcquire { barrier.markFailedBeforeAcquire() }
                    barrier.markFinished()
                }
                do {
                    try pool.read { db in
                        db.trace(handler)
                        didAcquire = true
                        barrier.markAcquiredAndWait()
                    }
                } catch {
                    failure.withLock { if $0 == nil { $0 = error } }
                }
            }
        }
        let result = barrier.waitForAllAcquired(timeout: timeout)
        barrier.releaseAll()
        let allReleased = barrier.waitForAllFinished(timeout: result.completed ? timeout : 5)
        if !result.completed {
            throw DatabaseTraceTimeoutError(
                "Timed out after \(Int(timeout))s acquiring all \(maxReaders) DatabasePool reader connections for SQL tracing (\(result.acquired)/\(maxReaders) acquired)"
            )
        }
        if !allReleased {
            throw DatabaseTraceTimeoutError(
                "Timed out after \(Int(timeout))s releasing \(maxReaders) DatabasePool reader connections after SQL tracing"
            )
        }
        if let error = failure.withLock({ $0 }) { throw error }
    }

    func testEightyFiveMinutesReachBothFeedCardsWithBoundedWork() async throws {
        let base = try await fixture()
        try await base.close()
        let cleanupEntered = expectation(description: "finishSplit reached .splitCleanup")
        let cleanupReached = OSAllocatedUnfairLock(initialState: false)
        let releaseCleanup = DispatchSemaphore(value: 0)
        defer { releaseCleanup.signal() }
        let holdCleanup = OSAllocatedUnfairLock(initialState: false)
        let f = try await Fixture(root: base.root, id: base.id) { _, point in
            guard point == .splitCleanup, holdCleanup.withLock({ $0 }) else { return }
            let first = cleanupReached.withLock { reached -> Bool in
                guard !reached else { return false }
                reached = true
                return true
            }
            if first { cleanupEntered.fulfill() }
            releaseCleanup.wait()
        }
        let disk = f.store.disk, id = f.id
        // Keep all 3,400 real paths and checks. Share one sealed WAV per small batch
        // so two inodes don't carry thousands of links as the files move between folders.
        struct RightPartOrigin: Sendable {
            let channel: Channel
            let rightNumber: Int
            let inode: UInt64
            let devOffset: Int64
            let sha256: String
        }
        let (leftInodes, rightOrigins): ([(url: URL, inode: UInt64)], [RightPartOrigin]) = try await disk.db.write { db in
            var left: [(url: URL, inode: UInt64)] = []
            var right: [RightPartOrigin] = []
            try db.execute(sql: """
                DELETE FROM parts;
                UPDATE tracks SET confirmed=5100000000;
                UPDATE activity SET endUS=5100000000;
                DELETE FROM words;
                DELETE FROM turns;
                """)
            let run = try XCTUnwrap(String.fetchOne(db, sql: "SELECT id FROM runs"))
            let insert = try db.makeStatement(sql: "INSERT INTO parts VALUES (?,?,?,?,?,?)")
            for ch in [Channel.mic, .remote] {
                let folder = disk.folder(id, ch)
                try FileManager.default.removeItem(at: folder.appending(path: "\(ch.rawValue)-0-0.wav"))
                let part = try PartFile.seal(samples: Array(repeating: ch == .mic ? 80 : -80, count: 72_000),
                                             channel: ch, number: 0, start: 0, directory: folder, probe: { _, _ in })
                var template = part.file
                for n in 0..<1_700 {
                    let time = Int64(n) * 3_000_000
                    let path = n == 0 ? part.file : folder.appending(path: "\(ch.rawValue)-\(n)-\(time).wav")
                    if n != 0 {
                        if n.isMultiple(of: 32) {
                            try FileManager.default.copyItem(at: part.file, to: path)
                            template = path
                        } else if Darwin.link(template.path, path.path) != 0 {
                            throw CocoaError(.fileWriteUnknown)
                        }
                    }
                    let inode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path.path)[.systemFileNumber] as? UInt64)
                    if n < 847 {
                        left.append((path, inode))
                    } else {
                        let offset = try Self.wavPhysicalOffset(path)
                        right.append(RightPartOrigin(channel: ch, rightNumber: n - 847, inode: inode, devOffset: offset, sha256: part.sha256))
                    }
                    try insert.execute(arguments: [id.uuidString, ch.rawValue, n, time, part.sampleCount, part.sha256])
                }
            }
            let word = try db.makeStatement(sql: "INSERT INTO words VALUES (?,'remote',?,?,?,?)")
            let turn = try db.makeStatement(sql: "INSERT INTO turns VALUES (?,?,'remote',?,?,7,?,0,1)")
            for n in 0..<1_700 {
                let time = Int64(n) * 3_000_000
                let text = n == 847 ? "BoundaryMeadow" : "Orchard\(n)"
                try word.execute(arguments: [run, n, text, time, time + 500_000])
                try turn.execute(arguments: [run, "remote-\(n)", time, time + 500_000, text])
            }
            return (left, right)
        }
        let model = AppModel(source: ImportSource([[]]), databaseResult: .success(f.db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: f.controller)
        let task = try await f.launch()
        defer { task.cancel() }
        let initialCard = observedExpectation("85-minute recording card in feed") {
            model.feedItems.count == 1 && model.feedItems.first?.recording?.durationSeconds == 5100
        }
        await fulfillment(of: [initialCard], timeout: 30)

        let tracingActive = OSAllocatedUnfairLock(initialState: false)
        let appTopLevelSQL = OSAllocatedUnfairLock(initialState: 0)
        let engineSQL = OSAllocatedUnfairLock(initialState: (partInserts: 0, selects: 0, total: 0))
        try Self.setAppDatabaseTrace(on: f.db.writer) { event in
            guard tracingActive.withLock({ $0 }) else { return }
            let sql = event.description.trimmingCharacters(in: .whitespacesAndNewlines)
            // SQLite prefixes internal virtual-table (FTS5) and trigger sub-statements with "-- ".
            guard !sql.hasPrefix("--") else { return }
            appTopLevelSQL.withLock { $0 += 1 }
        }
        defer {
            tracingActive.withLock { $0 = false }
            try? Self.setAppDatabaseTrace(on: f.db.writer, handler: nil, timeout: 5)
        }
        try Self.setAppDatabaseTrace(on: disk.db) { event in
            guard tracingActive.withLock({ $0 }) else { return }
            let upper = event.description.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard !upper.hasPrefix("--") else { return }
            engineSQL.withLock { counts in
                counts.total += 1
                if upper.hasPrefix("SELECT") { counts.selects += 1 }
                if upper.hasPrefix("INSERT INTO PARTS") { counts.partInserts += 1 }
            }
        }
        defer {
            tracingActive.withLock { $0 = false }
            try? Self.setAppDatabaseTrace(on: disk.db, handler: nil, timeout: 5)
        }
        var wavReadToken: UUID? = PartFile.beginWAVReadTracking(under: f.root)
        defer {
            if let token = wavReadToken {
                _ = PartFile.endWAVReadTracking(token)
                wavReadToken = nil
            }
        }
        tracingActive.withLock { $0 = true }

        holdCleanup.withLock { $0 = true }
        let bothCards = observedExpectation("both feed cards after 85-minute split") {
            model.feedItems.count == 2
        }
        let splitFinished = expectation(description: "split recording finished after cleanup release")
        let splitResult = OSAllocatedUnfairLock<Result<UUID, Error>?>(initialState: nil)
        let split = Task {
            let result: Result<UUID, Error>
            do { result = .success(try await f.controller.editRecording(id, .split(at: 2_541_000_000))) }
            catch { result = .failure(error) }
            splitResult.withLock { $0 = result }
            splitFinished.fulfill()
        }
        defer {
            split.cancel()
            releaseCleanup.signal()
        }
        // Both feed cards must appear once Since commits, without waiting for engine cleanup of 1,706 old WAVs.
        await fulfillment(of: [bothCards], timeout: 60)
        await fulfillment(of: [cleanupEntered], timeout: 60)
        XCTAssertTrue(cleanupReached.withLock { $0 }, "finishSplit did not reach .splitCleanup")
        releaseCleanup.signal()
        await fulfillment(of: [splitFinished], timeout: 60)
        let next = try XCTUnwrap(splitResult.withLock { $0 }, "split recording task did not produce a result").get()

        tracingActive.withLock { $0 = false }
        let wavReads = wavReadToken.map { token -> Int in
            wavReadToken = nil
            return PartFile.endWAVReadTracking(token)
        } ?? 0
        let appStatements = appTopLevelSQL.withLock { $0 }
        let engineCounts = engineSQL.withLock { $0 }

        XCTAssertLessThan(appStatements, 250, "App split SQL work (writer + readers) must stay O(1) instead of per-turn/per-part queries (\(appStatements) statements)")
        XCTAssertEqual(engineCounts.partInserts, 1_706, "Engine split must insert only the 1,706 right-side parts without rewriting the left side")
        XCTAssertLessThan(engineCounts.selects, 150, "Engine split must avoid per-part/per-turn SELECTs (\(engineCounts.selects) SELECTs)")
        XCTAssertLessThan(engineCounts.total, 4_000, "Engine split SQL work must stay linear in parts and turns (\(engineCounts.total) total statements)")
        XCTAssertLessThanOrEqual(wavReads, 3_400, "Whole-part split must read each WAV at most once for inspection, not slice/reseal (\(wavReads) WAV reads)")

        for entry in leftInodes {
            let after = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: entry.url.path)[.systemFileNumber] as? UInt64)
            XCTAssertEqual(after, entry.inode, "Left-side WAV part must stay untouched in place without rewriting")
        }
        let rightRecording = try await f.store.recording(next)
        var originsByKey: [String: RightPartOrigin] = [:]
        for origin in rightOrigins { originsByKey["\(origin.channel.rawValue)-\(origin.rightNumber)"] = origin }
        for track in rightRecording.tracks {
            XCTAssertEqual(track.parts.count, 853)
            for part in track.parts {
                let origin = try XCTUnwrap(originsByKey["\(track.channel.rawValue)-\(part.number)"])
                let afterInode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: part.file.path)[.systemFileNumber] as? UInt64)
                let afterOffset = try Self.wavPhysicalOffset(part.file)
                XCTAssertTrue(afterOffset == origin.devOffset || afterInode == origin.inode,
                              "Right-side WAV \(part.file.lastPathComponent) must be cloned/linked to original blocks, not rewritten")
                XCTAssertEqual(part.sha256, origin.sha256)
                XCTAssertEqual(part.sampleCount, 72_000)
            }
        }

        XCTAssertEqual(try f.db.note(f.card)?.durationSeconds, 2541)
        let second = try XCTUnwrap(f.db.note(RecordingNote.id(next)))
        XCTAssertEqual(second.date, Self.start.addingTimeInterval(2541))
        XCTAssertEqual(second.durationSeconds, 2559)
        XCTAssertEqual(PromiseTranscriptIndex(transcript: second.transcript)?.locate(at: 0, quote: "BoundaryMeadow")?.seconds, 0)
    }
}

extension RecordingEditTests {
    func testDeletingFirstPartCleansV24CopyAndRetainsTheSecondPart() async throws {
        let f = try await fixture()
        let legacy = f.root.appending(path: "since.sqlite.before-v25-recording-edits-" + UUID().uuidString)
        let copy = try DatabaseQueue(path: legacy.path)
        try AppDatabase.migrator.migrate(copy, upTo: "v24-recording-continuations")
        let original = try XCTUnwrap(f.db.note(f.card))
        let oldSummary = try XCTUnwrap(f.db.summary(f.card))
        try await copy.write { db in
            try db.execute(sql: "INSERT INTO notes(id,plaudID,title,start,transcript) VALUES (?,?,?,?,?)",
                           arguments: [original.id.uuidString, original.plaudID, original.title, original.start, original.transcript])
            try AppDatabase.store(oldSummary, in: db)
        }
        try copy.close()
        let task = try await f.launch()
        defer { task.cancel() }
        let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
        let recent = try backup(f)
        try await f.controller.delete(f.id)
        try assertErased(["AmberPine", "MangoHill", Self.marker], in: [legacy, recent, XCTUnwrap(f.db.fileURL)])
        XCTAssertTrue(try f.read(1).contains("RubyShore"))
        XCTAssertEqual(try f.db.search("TealForest").map(\.id), [RecordingNote.id(second)])
        let previous = try DatabaseQueue(path: legacy.path)
        let text = try await previous.read { try String.fetchOne($0, sql: "SELECT transcript FROM notes") }
        XCTAssertTrue(try XCTUnwrap(text).contains("RubyShore"))
        try previous.close()
    }

    func testFailedExpiryOfOnePieceStillErasesOtherPieceInAppAndRetriesAutomatically() async throws {
        let base = try await fixture()
        try await base.close()
        struct ProbeState {
            var folderBPath: String?
            var pieceBDone = false
            var holdPieceA = true
            var extraFailsAfterRelease = 1
        }
        let probeState = OSAllocatedUnfairLock(initialState: ProbeState())
        let f = try await Fixture(root: base.root, id: base.id) { _, point in
            guard point == .splitFileRemoved else { return }
            let shouldFail = probeState.withLock { state -> Bool in
                guard let folderBPath = state.folderBPath else { return false }
                if FileManager.default.fileExists(atPath: folderBPath) {
                    // PieceA reached .splitFileRemoved while pieceB's folder is still on disk: fail pieceA.
                    return true
                }
                if !state.pieceBDone {
                    // PieceB just removed its own folder: let pieceB finish cleanly.
                    state.pieceBDone = true
                    return false
                }
                if state.holdPieceA { return true }
                if state.extraFailsAfterRelease > 0 {
                    // Fail pieceA one more time in the live schedulePieceExpiry retry loop to prove it keeps retrying.
                    state.extraFailsAfterRelease -= 1
                    return true
                }
                return false
            }
            if shouldFail { throw MeetingAudioError.unavailable }
        }
        f.controller.expiryRetryDelay = .milliseconds(50)

        // Add a second recording with its own speech and summary in Since.
        let recorder = try await f.store.createRecording()
        let secondID = recorder.id
        for ch in [Channel.mic, .remote] {
            _ = try await recorder.accept(Array(repeating: ch == .mic ? 50 : -50, count: 24_000), channel: ch, startUS: 0)
        }
        _ = try await recorder.close(endUS: 1_000_000)
        let secondKey = try await f.store.analysisRun(for: secondID).key
        try await f.store.disk.db.write { db in
            let run = secondKey.runID.uuidString
            try db.execute(sql: "UPDATE runs SET status='complete',nextStep=5 WHERE id=?", arguments: [run])
            try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,7)", arguments: [run])
            try db.execute(sql: "INSERT INTO activity VALUES (?,7,0,1000000)", arguments: [run])
            for (n, word) in ["SilverBrook", "CopperRidge"].enumerated() {
                let time = 100_000 + 400_000 * n
                try db.execute(sql: "INSERT INTO words VALUES (?,'remote',?,?,?,?)",
                               arguments: [run, n, word, time, time + 80_000])
                try db.execute(sql: "INSERT INTO turns VALUES (?,?,'remote',?,?,7,?,0,1)",
                               arguments: [run, "remote-\(n)", time, time + 80_000, word])
            }
        }
        try await f.db.beginRecording(secondID, for: nil, at: Self.start.addingTimeInterval(600))
        try await f.db.attachRecording(secondID)
        let secondText = try await RecordingTranscript(review: f.store.review(secondKey), names: [:]).text()
        try await f.db.updateRecording(secondID, status: .ready, seconds: 1, text: secondText)
        let secondSummary = "SecondCobaltSummary"
        try await f.db.setSummary(id: RecordingNote.id(secondID), markdown: secondSummary)

        let before = try backup(f)
        let task = try await f.launch()
        defer { task.cancel() }

        // Trim both pieces with the full retention window, arm the probe, then move both deadlines into the past
        // so expiry is driven solely by schedulePieceExpiry regardless of how long the trims took.
        let pieceA = try await f.controller.editRecording(f.id, .trim(.before, at: 200_000), now: Date())
        let pieceB = try await f.controller.editRecording(secondID, .trim(.before, at: 300_000), now: Date())
        let folderB = f.store.disk.pieceFolder(secondID, pieceB).path
        probeState.withLock { $0.folderBPath = folderB }
        let past = Date().timeIntervalSince1970 - 10
        try await setPieceExpiries([(pieceA, past - 1), (pieceB, past)], in: f)
        f.controller.schedulePieceExpiry(in: f.store)

        // First, pieceB must finish erasing in Since (and backups) while pieceA is still held failing.
        try await Self.wait {
            try f.db.writer.read { db in
                let stateB = try String.fetchOne(db, sql: "SELECT state FROM recordingPieces WHERE piece=?",
                                                 arguments: [pieceB.uuidString])
                let pendingB = try Int.fetchOne(db, sql: "SELECT 1 FROM recordingErasures WHERE piece=?",
                                                arguments: [pieceB.uuidString])
                return stateB == "erased" && pendingB == nil
            }
        }
        try assertErased(["SilverBrook", secondSummary], in: [before, XCTUnwrap(f.db.fileURL)])
        let stateAWhileHeld = try await f.db.writer.read {
            try String.fetchOne($0, sql: "SELECT state FROM recordingPieces WHERE piece=?", arguments: [pieceA.uuidString])
        }
        XCTAssertEqual(stateAWhileHeld, "hidden")
        let pendingWhileHeld = try await f.store.pendingExpiredPieces()
        XCTAssertEqual(pendingWhileHeld, [pieceA])

        // Release pieceA; without reopening or triggering any new edit, schedulePieceExpiry must survive one more failure and finish pieceA in both DBs.
        probeState.withLock { $0.holdPieceA = false }
        try await Self.wait {
            let engineEmpty = try f.store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM splitJournal") == 0 }
            let appDone = try f.db.writer.read { db in
                let pieceState = try String.fetchOne(db, sql: "SELECT state FROM recordingPieces WHERE piece=?",
                                                     arguments: [pieceA.uuidString])
                let erasures = try Int.fetchOne(db, sql: "SELECT count(*) FROM recordingErasures")
                return pieceState == "erased" && erasures == 0
            }
            return engineEmpty && appDone
        }
        let finalProbe = probeState.withLock { ($0.pieceBDone, $0.extraFailsAfterRelease) }
        XCTAssertTrue(finalProbe.0)
        XCTAssertEqual(finalProbe.1, 0)
        try assertErased(["AmberPine", Self.marker, "SilverBrook", secondSummary], in: [before, XCTUnwrap(f.db.fileURL)])
        try await f.close()
    }

    func testFailedExpiryOnSameMeetingDoesNotBlockBackupErasureOfSiblingOrOtherMeeting() async throws {
        let base = try await fixture()
        try await base.close()
        struct ProbeState {
            var failFirst = false
        }
        let probeState = OSAllocatedUnfairLock(initialState: ProbeState())
        let f = try await Fixture(root: base.root, id: base.id) { _, point in
            guard point == .splitFileRemoved else { return }
            let shouldFail = probeState.withLock { state -> Bool in
                guard state.failFirst else { return false }
                state.failFirst = false
                return true
            }
            if shouldFail { throw MeetingAudioError.unavailable }
        }

        // Second meeting with its own speech and summary.
        let recorder = try await f.store.createRecording()
        let secondID = recorder.id
        for ch in [Channel.mic, .remote] {
            _ = try await recorder.accept(Array(repeating: ch == .mic ? 50 : -50, count: 24_000), channel: ch, startUS: 0)
        }
        _ = try await recorder.close(endUS: 1_000_000)
        let secondKey = try await f.store.analysisRun(for: secondID).key
        try await f.store.disk.db.write { db in
            let run = secondKey.runID.uuidString
            try db.execute(sql: "UPDATE runs SET status='complete',nextStep=5 WHERE id=?", arguments: [run])
            try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,7)", arguments: [run])
            try db.execute(sql: "INSERT INTO activity VALUES (?,7,0,1000000)", arguments: [run])
            for (n, word) in ["IvoryCreek", "GraniteBay"].enumerated() {
                let time = 100_000 + 400_000 * n
                try db.execute(sql: "INSERT INTO words VALUES (?,'remote',?,?,?,?)",
                               arguments: [run, n, word, time, time + 80_000])
                try db.execute(sql: "INSERT INTO turns VALUES (?,?,'remote',?,?,7,?,0,1)",
                               arguments: [run, "remote-\(n)", time, time + 80_000, word])
            }
        }
        try await f.db.beginRecording(secondID, for: nil, at: Self.start.addingTimeInterval(600))
        try await f.db.attachRecording(secondID)
        let secondText = try await RecordingTranscript(review: f.store.review(secondKey), names: [:]).text()
        try await f.db.updateRecording(secondID, status: .ready, seconds: 1, text: secondText)
        let secondSummary = "OtherMeetingSummary"
        try await f.db.setSummary(id: RecordingNote.id(secondID), markdown: secondSummary)

        let before = try backup(f)
        let task = try await f.launch()
        defer { task.cancel() }

        // Meeting 1 gets two speech pieces A ("AmberPine") and B ("RubyShore"), plus a later live piece D ("TealForest")?
        // First test the exact two-expired-siblings case (A fails, B succeeds on same meeting) + C on second meeting.
        let pieceA = try await f.controller.editRecording(f.id, .trim(.before, at: 200_000), now: Self.clock)
        let pieceB = try await f.controller.editRecording(f.id, .trim(.after, at: 400_000), now: Self.clock.addingTimeInterval(10))
        let pieceC = try await f.controller.editRecording(secondID, .trim(.before, at: 300_000), now: Self.clock.addingTimeInterval(20))

        // First sweep: pieceA fails, sibling pieceB on the same meeting succeeds -> pieceB must be erased from Since DB, WAL, and backup immediately.
        let deadlineAB = Self.clock.addingTimeInterval(30 * 86_400 + 10)
        probeState.withLock { $0.failFirst = true }
        do {
            try await f.controller.expireRecordingPieces(in: f.store, now: deadlineAB)
            XCTFail("Expected pieceA failure")
        } catch {
            XCTAssertEqual(error as? MeetingAudioError, .unavailable)
        }
        try assertErased(["RubyShore", Self.marker], in: [before, XCTUnwrap(f.db.fileURL)])
        let erasuresAfterAB = try await f.db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingErasures") }
        XCTAssertEqual(erasuresAfterAB, 0)
        let statesAfterAB = try await f.db.writer.read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT piece,state FROM recordingPieces").map {
                ($0["piece"] as String, $0["state"] as String)
            })
        }
        XCTAssertEqual(statesAfterAB[pieceA.uuidString], "hidden")
        XCTAssertEqual(statesAfterAB[pieceB.uuidString], "erased")

        // Second sweep: pieceA still fails while meeting 1 ALSO has a live hidden piece D ("MangoHill" stays active, wait: trim a live piece on meeting 2? No, trim pieceC expires now).
        // Add a live hidden piece on meeting 1 is blocked (meeting 1 has pending expire), so test pieceC expiring while pieceA keeps failing.
        let deadlineC = Self.clock.addingTimeInterval(30 * 86_400 + 20)
        probeState.withLock { $0.failFirst = true }
        do {
            try await f.controller.expireRecordingPieces(in: f.store, now: deadlineC)
            XCTFail("Expected pieceA failure")
        } catch {
            XCTAssertEqual(error as? MeetingAudioError, .unavailable)
        }
        try assertErased(["IvoryCreek", secondSummary, "RubyShore", Self.marker], in: [before, XCTUnwrap(f.db.fileURL)])
        let stateCAfter = try await f.db.writer.read {
            try String.fetchOne($0, sql: "SELECT state FROM recordingPieces WHERE piece=?", arguments: [pieceC.uuidString])
        }
        XCTAssertEqual(stateCAfter, "erased")

        // Clear fault: pieceA finishes cleanly in both DBs and backups.
        try await f.controller.expireRecordingPieces(in: f.store, now: deadlineC)
        try assertErased(["AmberPine", "RubyShore", Self.marker, "IvoryCreek", secondSummary], in: [before, XCTUnwrap(f.db.fileURL)])
        let finalJournal = try await f.store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM splitJournal") }
        XCTAssertEqual(finalJournal, 0)
        try await f.close()
    }

    func testFailedExpiryOnMeetingWithLivePieceErasesSiblingAndOtherMeetingBackupsAndRetriesAutomatically() async throws {
        let base = try await fixture()
        try await base.close()
        struct ProbeState {
            var folderBPath: String?
            var folderCPath: String?
            var pieceAFailed = false
            var pieceBDone = false
            var pieceCDone = false
            var holdPieceA = true
        }
        let probeState = OSAllocatedUnfairLock(initialState: ProbeState())
        let f = try await Fixture(root: base.root, id: base.id) { _, point in
            guard point == .splitFileRemoved else { return }
            let shouldFail = probeState.withLock { state -> Bool in
                guard let folderBPath = state.folderBPath, let folderCPath = state.folderCPath else { return false }
                if !state.pieceBDone, !FileManager.default.fileExists(atPath: folderBPath) {
                    state.pieceBDone = true
                    return false
                }
                if !state.pieceCDone, !FileManager.default.fileExists(atPath: folderCPath) {
                    state.pieceCDone = true
                    return false
                }
                if state.holdPieceA {
                    state.pieceAFailed = true
                    return true
                }
                return false
            }
            if shouldFail { throw MeetingAudioError.unavailable }
        }
        f.controller.expiryRetryDelay = .milliseconds(50)

        let recorder = try await f.store.createRecording()
        let secondID = recorder.id
        for ch in [Channel.mic, .remote] {
            _ = try await recorder.accept(Array(repeating: ch == .mic ? 50 : -50, count: 24_000), channel: ch, startUS: 0)
        }
        _ = try await recorder.close(endUS: 1_000_000)
        let secondKey = try await f.store.analysisRun(for: secondID).key
        try await f.store.disk.db.write { db in
            let run = secondKey.runID.uuidString
            try db.execute(sql: "UPDATE runs SET status='complete',nextStep=5 WHERE id=?", arguments: [run])
            try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,7)", arguments: [run])
            try db.execute(sql: "INSERT INTO activity VALUES (?,7,0,1000000)", arguments: [run])
            for (n, word) in ["MapleGlade", "BirchHollow"].enumerated() {
                let time = 100_000 + 400_000 * n
                try db.execute(sql: "INSERT INTO words VALUES (?,'remote',?,?,?,?)",
                               arguments: [run, n, word, time, time + 80_000])
                try db.execute(sql: "INSERT INTO turns VALUES (?,?,'remote',?,?,7,?,0,1)",
                               arguments: [run, "remote-\(n)", time, time + 80_000, word])
            }
        }
        try await f.db.beginRecording(secondID, for: nil, at: Self.start.addingTimeInterval(600))
        try await f.db.attachRecording(secondID)
        let secondText = try await RecordingTranscript(review: f.store.review(secondKey), names: [:]).text()
        try await f.db.updateRecording(secondID, status: .ready, seconds: 1, text: secondText)
        let secondSummary = "SecondLiveSummary"
        try await f.db.setSummary(id: RecordingNote.id(secondID), markdown: secondSummary)

        let before = try backup(f)
        let task = try await f.launch()
        defer { task.cancel() }

        // Meeting 1 gets expired A ("AmberPine"), expired B ("RubyShore"), and LIVE piece D ("TealForest", expires in 30 days).
        // Meeting 2 gets expired C ("MapleGlade").
        // Perform all four trims with full retention first, then arm the probe and move A, B, C into the past
        // so the test does not depend on how fast the trims run under load.
        let pieceA = try await f.controller.editRecording(f.id, .trim(.before, at: 200_000), now: Date())
        let pieceB = try await f.controller.editRecording(f.id, .trim(.after, at: 450_000), now: Date())
        let pieceD = try await f.controller.editRecording(f.id, .trim(.after, at: 250_000), now: Date())
        let pieceC = try await f.controller.editRecording(secondID, .trim(.before, at: 300_000), now: Date())
        let folderB = f.store.disk.pieceFolder(f.id, pieceB).path
        let folderC = f.store.disk.pieceFolder(secondID, pieceC).path
        probeState.withLock {
            $0.folderBPath = folderB
            $0.folderCPath = folderC
        }
        let past = Date().timeIntervalSince1970 - 10
        try await setPieceExpiries([(pieceA, past - 2), (pieceB, past - 1), (pieceC, past)], in: f)
        f.controller.schedulePieceExpiry(in: f.store)

        // While pieceA keeps failing, BOTH sibling pieceB (on meeting 1 with live pieceD) AND pieceC (on meeting 2)
        // must be erased from live DB, WAL, and backups in the same pass with no leftover erasure jobs.
        try await Self.wait {
            try f.db.writer.read { db in
                let stateB = try String.fetchOne(db, sql: "SELECT state FROM recordingPieces WHERE piece=?",
                                                 arguments: [pieceB.uuidString])
                let stateC = try String.fetchOne(db, sql: "SELECT state FROM recordingPieces WHERE piece=?",
                                                 arguments: [pieceC.uuidString])
                let erasures = try Int.fetchOne(db, sql: "SELECT count(*) FROM recordingErasures")
                return stateB == "erased" && stateC == "erased" && erasures == 0
            }
        }

        try assertErased(["RubyShore", Self.marker, "MapleGlade", secondSummary], in: [before, XCTUnwrap(f.db.fileURL)])
        let statesWhileHeld = try await f.db.writer.read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT piece,state FROM recordingPieces").map {
                ($0["piece"] as String, $0["state"] as String)
            })
        }
        XCTAssertEqual(statesWhileHeld[pieceA.uuidString], "hidden")
        XCTAssertEqual(statesWhileHeld[pieceB.uuidString], "erased")
        XCTAssertEqual(statesWhileHeld[pieceD.uuidString], "hidden")
        XCTAssertEqual(statesWhileHeld[pieceC.uuidString], "erased")
        let pendingWhileHeld = try await f.store.pendingExpiredPieces()
        XCTAssertEqual(pendingWhileHeld, [pieceA])

        let copyWhileHeld = try DatabaseQueue(path: before.path)
        let backupWhileHeld = try await copyWhileHeld.read {
            try String.fetchOne($0, sql: "SELECT transcript FROM notes WHERE id=?", arguments: [f.card.uuidString])
        }
        try copyWhileHeld.close()
        let transcriptWhileHeld = try XCTUnwrap(backupWhileHeld)
        XCTAssertTrue(transcriptWhileHeld.contains("TealForest"), "Live piece D must remain in backup")
        XCTAssertTrue(transcriptWhileHeld.contains("MangoHill"), "Active transcript must remain in backup")
        XCTAssertFalse(transcriptWhileHeld.contains("AmberPine"), "Expired piece A must not be rebuilt into backup")
        XCTAssertFalse(transcriptWhileHeld.contains("RubyShore"), "Expired piece B must be erased from backup")

        // Release pieceA: automatic retry finishes pieceA without reopening, while live pieceD survives and restores cleanly.
        probeState.withLock { $0.holdPieceA = false }
        try await Self.wait {
            let engineEmpty = try f.store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM splitJournal") == 0 }
            let appDone = try f.db.writer.read { db in
                let stateA = try String.fetchOne(db, sql: "SELECT state FROM recordingPieces WHERE piece=?",
                                                 arguments: [pieceA.uuidString])
                let erasures = try Int.fetchOne(db, sql: "SELECT count(*) FROM recordingErasures")
                return stateA == "erased" && erasures == 0
            }
            return engineEmpty && appDone
        }

        let probeSummary = probeState.withLock { ($0.pieceAFailed, $0.pieceBDone, $0.pieceCDone) }
        XCTAssertTrue(probeSummary.0 && probeSummary.1 && probeSummary.2)

        try assertErased(["AmberPine", "RubyShore", Self.marker, "MapleGlade", secondSummary], in: [before, XCTUnwrap(f.db.fileURL)])
        let copy = try DatabaseQueue(path: before.path)
        let backupTranscript = try await copy.read {
            try String.fetchOne($0, sql: "SELECT transcript FROM notes WHERE id=?", arguments: [f.card.uuidString])
        }
        try copy.close()
        XCTAssertTrue(try XCTUnwrap(backupTranscript).contains("TealForest"), "Live piece D must survive in backup")
        let livePieces = try await f.store.cutPieces(f.id).map(\.id)
        XCTAssertEqual(livePieces, [pieceD])

        _ = try await f.controller.editRecording(f.id, .restore(pieceD))
        let restored = try await f.controller.transcript(for: f.id).lines.map(\.turn.text).joined(separator: " ")
        XCTAssertTrue(restored.contains("TealForest"))
        XCTAssertTrue(restored.contains("MangoHill"))
        XCTAssertFalse(restored.contains("AmberPine"))
        XCTAssertFalse(restored.contains("RubyShore"))
        try await f.close()
    }

    func testConfirmedSplitCleanupFailureRecoversInSameSessionWithoutReopen() async throws {
        let shouldFail = OSAllocatedUnfairLock(initialState: false)
        let (id, files) = try await Self.sample.value
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? fm.removeItem(at: root) }
        for (name, bytes) in files {
            let file = root.appending(path: name)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: file)
        }
        let f = try await Fixture(root: root, id: id) { _, point in
            if point == .splitCleanup, shouldFail.withLock({ $0 }) {
                throw MeetingAudioError.unavailable
            }
        }
        f.controller.expiryRetryDelay = .milliseconds(50)
        let task = try await f.launch()
        defer { task.cancel() }

        // Fail cleanup after Since commits the split; both transcripts remain readable and pendingSplit shows leftover.
        shouldFail.withLock { $0 = true }
        let second = try await f.controller.editRecording(f.id, .split(at: 400_000))
        let pending = try await f.store.pendingSplit()
        XCTAssertEqual(pending?.source, f.id)
        XCTAssertEqual(pending?.meetingID, second)
        XCTAssertEqual(pending?.appCommitted, true)
        let firstTranscript = try await f.controller.transcript(for: f.id)
        let secondTranscript = try await f.controller.transcript(for: second)
        XCTAssertTrue(firstTranscript.lines.map(\.turn.text).joined(separator: " ").contains("AmberPine"))
        XCTAssertTrue(secondTranscript.lines.map(\.turn.text).joined(separator: " ").contains("TealForest"))

        // Once the transient fault clears, Since's retry loop cleans up automatically without reopening.
        shouldFail.withLock { $0 = false }
        try await Self.wait {
            try f.store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM splitJournal") == 0 }
        }
        let cleared = try await f.store.pendingSplit()
        XCTAssertNil(cleared)

        // Next split also fails cleanup once; once cleared, immediate follow-up editRecording and delete recover inline.
        shouldFail.withLock { $0 = true }
        let secondChild = try await f.controller.editRecording(second, .split(at: 200_000))
        let pendingSecond = try await f.store.pendingSplit()
        XCTAssertEqual(pendingSecond?.appCommitted, true)

        shouldFail.withLock { $0 = false }
        let firstChild = try await f.controller.editRecording(f.id, .split(at: 200_000))
        let afterFollowUp = try await f.store.pendingSplit()
        XCTAssertNil(afterFollowUp)

        for meeting in [f.id, firstChild, second, secondChild] {
            try await f.controller.delete(meeting)
        }
        let finalJournal = try await f.store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM splitJournal") }
        XCTAssertEqual(finalJournal, 0)
        try await f.close()
    }

    func testDeferredDeletionDuringFailedSplitCleanupCompletesAutomaticallyAfterRetryWithoutReopen() async throws {
        let shouldFail = OSAllocatedUnfairLock(initialState: false)
        let (id, files) = try await Self.sample.value
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? fm.removeItem(at: root) }
        for (name, bytes) in files {
            let file = root.appending(path: name)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: file)
        }
        let f = try await Fixture(root: root, id: id) { _, point in
            if point == .splitCleanup, shouldFail.withLock({ $0 }) {
                throw MeetingAudioError.unavailable
            }
        }
        f.controller.expiryRetryDelay = .milliseconds(50)
        let before = try backup(f)
        let task = try await f.launch()
        defer { task.cancel() }

        // Split fails cleanup; user deletes first part while cleanup is still failing.
        shouldFail.withLock { $0 = true }
        let second = try await f.controller.editRecording(f.id, .split(at: 400_000))
        do {
            try await f.controller.delete(f.id)
            XCTFail("Deletion should stay pending while split cleanup is failing")
        } catch MeetingRecording.DeletionError.cleanupPending {}
        let closedBefore = try await f.store.closedMeetingIDs()
        XCTAssertTrue(closedBefore.contains(f.id))

        // Once the fault clears, the retry loop completes split cleanup, engine deletion, AND backup erasure without reopen.
        shouldFail.withLock { $0 = false }
        try await Self.wait {
            let journalEmpty = try f.store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM splitJournal") == 0 }
            let erasuresEmpty = try f.db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingErasures") == 0 }
            let engineGone = !fm.fileExists(atPath: f.store.disk.folder(f.id).path)
            return journalEmpty && erasuresEmpty && engineGone
        }
        let closedAfter = try await f.store.closedMeetingIDs()
        XCTAssertFalse(closedAfter.contains(f.id))
        XCTAssertTrue(closedAfter.contains(second))
        let pendingDeletes = try await f.store.pendingMeetingDeletions()
        XCTAssertTrue(pendingDeletes.isEmpty)
        try assertErased(["AmberPine", "MangoHill", Self.marker], in: [before, XCTUnwrap(f.db.fileURL)])
        let copy = try DatabaseQueue(path: before.path)
        let rawTranscript = try await copy.read { try String.fetchOne($0, sql: "SELECT transcript FROM notes") }
        try copy.close()
        XCTAssertTrue(try XCTUnwrap(rawTranscript).contains("TealForest"))
        try await f.close()
    }

    func testBackupPreservesManualSpeakerAcrossAllWordsOfCutPiece() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        let initial = try await f.controller.transcript(for: f.id)
        XCTAssertEqual(initial.lines.count, 1)
        XCTAssertEqual(initial.lines[0].turn.id, "remote-0")
        let coral = try f.db.createSpeaker(named: "Coral Reed")
        try await f.controller.edit(.assign(coral.id, to: .turn("remote-0")), in: initial)
        let before = try backup(f)
        let later = Self.clock.addingTimeInterval(100)
        _ = try await f.controller.editRecording(f.id, .trim(.after, at: 400_000), now: later)
        _ = try await f.controller.editRecording(f.id, .trim(.before, at: 200_000), now: Self.clock)
        let deadline = Self.clock.addingTimeInterval(30 * 86_400)
        try await f.controller.expireRecordingPieces(in: f.store, now: deadline)
        try assertErased(["AmberPine", Self.marker], in: [before, XCTUnwrap(f.db.fileURL)])
        let copy = try DatabaseQueue(path: before.path)
        let rawTranscript = try await copy.read { try String.fetchOne($0, sql: "SELECT transcript FROM notes") }
        try copy.close()
        let transcript = try XCTUnwrap(rawTranscript)
        let utterances = try XCTUnwrap(TranscriptUtterance.parse(transcript))
        XCTAssertFalse(utterances.isEmpty)
        let joined = utterances.map(\.content).joined(separator: " ")
        XCTAssertTrue(joined.contains("MangoHill") && joined.contains("TealForest") && joined.contains("RubyShore"), transcript)
        XCTAssertFalse(joined.contains("AmberPine"), transcript)
        for word in ["MangoHill", "TealForest", "RubyShore"] {
            let owner = utterances.first { $0.content.contains(word) }?.speaker
            XCTAssertEqual(owner, "Coral Reed", "Expected \(word) to be attributed to Coral Reed, got \(String(describing: owner)) in:\n\(transcript)")
        }
        XCTAssertFalse(utterances.contains { $0.speaker == "Blue Finch" }, transcript)
        try await f.close()
    }

    func testBackupKeepsManualSpeakerOnlyForAssignedWordsInCutPiece() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? fm.removeItem(at: root) }
        let store = try await MeetingStore.open(in: EngineDirectory(root: root.appending(path: "Recordings")))
        let recorder = try await store.createRecording()
        let id = recorder.id
        for ch in [Channel.mic, .remote] {
            for sec in 0..<4 {
                _ = try await recorder.accept(Array(repeating: ch == .mic ? 80 : -80, count: 24_000),
                                              channel: ch, startUS: Int64(sec) * 1_000_000)
            }
        }
        _ = try await recorder.close(endUS: 4_000_000)
        let key = try await store.analysisRun(for: id).key
        let run = key.runID.uuidString
        try await store.disk.db.write { db in
            try db.execute(sql: "UPDATE runs SET status='complete',nextStep=5 WHERE id=?", arguments: [run])
            try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,7)", arguments: [run])
            try db.execute(sql: "INSERT INTO activity VALUES (?,7,0,4000000)", arguments: [run])
            let words: [(Int, String, Int64, Int64)] = [
                (0, "AmberPine", 100_000, 180_000),
                (1, "MangoHill", 300_000, 380_000),
                (2, "TealForest", 500_000, 580_000),
                (3, "CobaltWave", 620_000, 700_000),
                (4, "RubyShore", 2_400_000, 2_480_000),
                (5, "IvoryPeak", 2_600_000, 2_680_000)
            ]
            for (ordinal, word, startUS, endUS) in words {
                try db.execute(sql: "INSERT INTO words VALUES (?,'remote',?,?,?,?)",
                               arguments: [run, ordinal, word, startUS, endUS])
            }
            // Source turn remote-2 spans a 1.7s pause: TranscriptLines splits it so TealForest/CobaltWave
            // join the first merged line while RubyShore/IvoryPeak form a second merged line.
            try db.execute(sql: "INSERT INTO turns VALUES (?,'remote-0','remote',100000,180000,7,'AmberPine',0,1)", arguments: [run])
            try db.execute(sql: "INSERT INTO turns VALUES (?,'remote-1','remote',300000,380000,7,'MangoHill',0,1)", arguments: [run])
            try db.execute(sql: "INSERT INTO turns VALUES (?,'remote-2','remote',500000,2480000,7,'TealForest CobaltWave RubyShore',0,1)", arguments: [run])
            try db.execute(sql: "INSERT INTO turns VALUES (?,'remote-5','remote',2600000,2680000,7,'IvoryPeak',0,1)", arguments: [run])
        }
        try await store.assign(.new("Blue Finch"), to: .group(7), in: key)
        let db = try AppDatabase(url: root.appending(path: "since.sqlite"))
        try await db.beginRecording(id, for: nil, at: Self.start)
        try await db.attachRecording(id)
        let text = try await RecordingTranscript(review: store.review(key), names: [:]).text()
        try await db.updateRecording(id, status: .ready, seconds: 4, text: text)
        try await db.setSummary(id: RecordingNote.id(id), markdown: Self.marker)
        try db.writer.close()
        try await store.close()

        let f = try await Fixture(root: root, id: id)
        let task = try await f.launch()
        defer { task.cancel() }
        let initial = try await f.controller.transcript(for: f.id)
        XCTAssertEqual(initial.lines.count, 2)
        XCTAssertEqual(initial.lines[0].turn.id, "remote-0")
        XCTAssertEqual(initial.lines[1].turn.id, "remote-4")
        let coral = try f.db.createSpeaker(named: "Coral Reed")
        try await f.controller.edit(.assign(coral.id, to: .turn("remote-0")), in: initial)
        let before = try backup(f)
        let later = Self.clock.addingTimeInterval(100)
        _ = try await f.controller.editRecording(f.id, .trim(.after, at: 400_000), now: later)
        _ = try await f.controller.editRecording(f.id, .trim(.before, at: 200_000), now: Self.clock)
        let deadline = Self.clock.addingTimeInterval(30 * 86_400)
        try await f.controller.expireRecordingPieces(in: f.store, now: deadline)
        try assertErased(["AmberPine", Self.marker], in: [before, XCTUnwrap(f.db.fileURL)])
        let copy = try DatabaseQueue(path: before.path)
        let rawTranscript = try await copy.read { try String.fetchOne($0, sql: "SELECT transcript FROM notes") }
        try copy.close()
        let transcript = try XCTUnwrap(rawTranscript)
        let utterances = try XCTUnwrap(TranscriptUtterance.parse(transcript))
        for word in ["MangoHill", "TealForest", "CobaltWave"] {
            let owner = utterances.first { $0.content.contains(word) }?.speaker
            XCTAssertEqual(owner, "Coral Reed", "Expected \(word) to keep manual speaker Coral Reed in:\n\(transcript)")
        }
        for word in ["RubyShore", "IvoryPeak"] {
            let owner = utterances.first { $0.content.contains(word) }?.speaker
            XCTAssertEqual(owner, "Blue Finch", "Expected \(word) to keep group speaker Blue Finch in:\n\(transcript)")
        }
        let positions = ["MangoHill", "TealForest", "CobaltWave", "RubyShore", "IvoryPeak"].compactMap {
            transcript.range(of: $0)?.lowerBound
        }
        XCTAssertEqual(positions.count, 5, transcript)
        XCTAssertEqual(positions, positions.sorted(), "Expected chronological word order in:\n\(transcript)")
        try await f.close()
    }

    private func setPieceExpiries(_ items: [(UUID, TimeInterval)], in f: Fixture) async throws {
        try await f.store.disk.db.write { db in
            for (piece, expiresAt) in items {
                try db.execute(sql: "UPDATE cutPieces SET expiresAt=? WHERE id=?",
                               arguments: [expiresAt, piece.uuidString])
            }
        }
        try await f.db.writer.write { db in
            for (piece, expiresAt) in items {
                try db.execute(sql: "UPDATE recordingPieces SET expiresAt=? WHERE piece=?",
                               arguments: [expiresAt, piece.uuidString])
            }
        }
    }

    private func verifyContinuationBackupDeferral(initialRunStatus: RunStatus) async throws {
        let base = try await fixture()
        try await base.close()
        struct ProbeState {
            var folderBPath: String?
            var pieceAFails = 0
            var pieceBDone = false
            var holdPieceA = true
        }
        let probeState = OSAllocatedUnfairLock(initialState: ProbeState())
        let f = try await Fixture(root: base.root, id: base.id) { _, point in
            guard point == .splitFileRemoved else { return }
            let shouldFail = probeState.withLock { state -> Bool in
                guard let folderBPath = state.folderBPath else { return false }
                if !state.pieceBDone, !FileManager.default.fileExists(atPath: folderBPath) {
                    state.pieceBDone = true
                    return false
                }
                if state.holdPieceA {
                    state.pieceAFails += 1
                    return true
                }
                return false
            }
            if shouldFail { throw MeetingAudioError.unavailable }
        }
        f.controller.expiryRetryDelay = .milliseconds(50)

        let queue = ProcessingQueue(store: f.store, transcribe: { track, _ in
            guard track.channel == .remote else { return ([], 0) }
            return ([
                TimedWord(text: "MangoHill", span: Span(100_000, 180_000)!),
                TimedWord(text: "PineCrest", span: Span(350_000, 430_000)!)
            ], 0)
        }, diarize: { _, _, _ in [] })

        let task = try await f.launch(queue: queue)
        defer { task.cancel() }

        // Trim A ("AmberPine"), then take the backup after A and before B and D.
        let pieceA = try await f.controller.editRecording(f.id, .trim(.before, at: 200_000), now: Date())
        let afterA = try backup(f)
        let pieceB = try await f.controller.editRecording(f.id, .trim(.after, at: 450_000), now: Date())
        let pieceD = try await f.controller.editRecording(f.id, .trim(.after, at: 250_000), now: Date())

        // Hold f.id via ProcessingScheduler instead of a synthetic blocker recording, then continue the meeting.
        let continuation = try await f.store.createRecording()
        let partID = continuation.id
        await f.controller.scheduler?.exclude(meeting: partID)
        await f.controller.scheduler?.exclude(meeting: f.id)
        for ch in [Channel.mic, .remote] {
            _ = try await continuation.accept(Array(repeating: ch == .mic ? 90 : -90, count: 12_000), channel: ch, startUS: 0)
        }
        _ = try await continuation.close(endUS: 500_000)
        try await f.store.appendRecording(partID, to: f.id, at: 250_000)
        let nextRun = try await f.store.analysisRun(for: f.id)
        XCTAssertEqual(nextRun.status, .queued)
        if initialRunStatus == .failed {
            try await f.store.disk.db.write { db in
                try db.execute(sql: "UPDATE runs SET status='failed' WHERE id=?", arguments: [nextRun.id.uuidString])
            }
        }

        let expectedStatus: TranscriptStatus = initialRunStatus == .failed ? .failed : .processing
        try await Self.wait {
            let note = try f.db.note(f.card)
            return note?.transcript == "" && note?.transcriptStatus == expectedStatus
        }

        // Arm the probe and move A and B into the past after reconciliation clears the live transcript; D stays live.
        let folderB = f.store.disk.pieceFolder(f.id, pieceB).path
        probeState.withLock { $0.folderBPath = folderB }
        let past = Date().timeIntervalSince1970 - 10
        try await setPieceExpiries([(pieceA, past - 1), (pieceB, past)], in: f)
        f.controller.schedulePieceExpiry(in: f.store)

        // Wait for at least two failed attempts on A so the first pass's finishRecordingErasures has definitely completed.
        try await Self.wait {
            let probeHit = probeState.withLock { $0.pieceAFails >= 2 && $0.pieceBDone }
            let appState = try f.db.writer.read { db -> Bool in
                let stateB = try String.fetchOne(db, sql: "SELECT state FROM recordingPieces WHERE piece=?",
                                                 arguments: [pieceB.uuidString])
                let stateD = try String.fetchOne(db, sql: "SELECT state FROM recordingPieces WHERE piece=?",
                                                 arguments: [pieceD.uuidString])
                return stateB == "erased" && stateD == "hidden"
            }
            return probeHit && appState
        }

        // Real audio deletion failure on A must still surface cleanupWarning even while B waits for transcript.
        XCTAssertEqual(f.controller.problem, MeetingRecording.cleanupWarning)

        // While the continuation run is incomplete, backup cleanup is deferred and live piece D stays in the backup.
        let statusBefore = try await f.store.analysisRun(for: f.id).status
        XCTAssertEqual(statusBefore, initialRunStatus)
        let pendingErasures = try await f.db.writer.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingErasures WHERE recordingID=? AND piece=?",
                             arguments: [f.id.uuidString, pieceB.uuidString])
        }
        XCTAssertEqual(pendingErasures, 1, "Backup erasure for piece B must wait while continuation run is \(initialRunStatus.rawValue)")
        let copyBeforeComplete = try DatabaseQueue(path: afterA.path)
        let backupBeforeComplete = try await copyBeforeComplete.read {
            try String.fetchOne($0, sql: "SELECT transcript FROM notes WHERE id=?", arguments: [f.card.uuidString])
        }
        try copyBeforeComplete.close()
        XCTAssertTrue(try XCTUnwrap(backupBeforeComplete).contains("TealForest"),
                      "Live piece D must remain in backup while continuation run is \(initialRunStatus.rawValue)")

        // Let the continuation run complete in the same session without restarting the app (even while A still fails).
        f.controller.scheduler?.include(meeting: f.id)
        if initialRunStatus == .failed {
            await f.controller.retry(f.id)
        }

        // Once the continuation run completes, automatic retry scrubs B from the backup while keeping live piece D.
        try await Self.wait {
            let runComplete = try f.store.disk.db.read {
                try String.fetchOne($0, sql: "SELECT status FROM visibleRuns WHERE meeting=?",
                                    arguments: [f.id.uuidString]) == "complete"
            }
            let erasuresEmpty = try f.db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingErasures") == 0 }
            return runComplete && erasuresEmpty
        }
        try assertErased(["RubyShore", Self.marker], in: [afterA, XCTUnwrap(f.db.fileURL)])
        let copyAfterComplete = try DatabaseQueue(path: afterA.path)
        let backupAfterComplete = try await copyAfterComplete.read {
            try String.fetchOne($0, sql: "SELECT transcript FROM notes WHERE id=?", arguments: [f.card.uuidString])
        }
        try copyAfterComplete.close()
        let rebuilt = try XCTUnwrap(backupAfterComplete)
        XCTAssertTrue(rebuilt.contains("TealForest"), "Live piece D must remain in backup after continuation completes")
        XCTAssertTrue(rebuilt.contains("MangoHill"), "Active transcript must remain in backup")
        XCTAssertFalse(rebuilt.contains("RubyShore"), "Expired piece B must be erased from backup")

        // Release piece A and wait until both engine cleanup and backup erasure finish before reading the backup.
        probeState.withLock { $0.holdPieceA = false }
        try await Self.wait {
            let engineEmpty = try f.store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM splitJournal") == 0 }
            let appDone = try f.db.writer.read { db in
                let stateA = try String.fetchOne(db, sql: "SELECT state FROM recordingPieces WHERE piece=?",
                                                 arguments: [pieceA.uuidString])
                let erasures = try Int.fetchOne(db, sql: "SELECT count(*) FROM recordingErasures")
                return stateA == "erased" && erasures == 0
            }
            return engineEmpty && appDone
        }
        try assertErased(["AmberPine", "RubyShore", Self.marker], in: [afterA, XCTUnwrap(f.db.fileURL)])
        let copyFinal = try DatabaseQueue(path: afterA.path)
        let finalBackup = try await copyFinal.read {
            try String.fetchOne($0, sql: "SELECT transcript FROM notes WHERE id=?", arguments: [f.card.uuidString])
        }
        try copyFinal.close()
        XCTAssertTrue(try XCTUnwrap(finalBackup).contains("TealForest"))
        task.cancel()
        await task.value
        try await f.close()
    }

    func testQueuedContinuationPreservesLivePieceInBackupUntilRunCompletes() async throws {
        try await verifyContinuationBackupDeferral(initialRunStatus: .queued)
    }

    func testFailedContinuationPreservesLivePieceInBackupUntilRunCompletes() async throws {
        try await verifyContinuationBackupDeferral(initialRunStatus: .failed)
    }

    func testFailedContinuationStillErasesBackupOnceLastLivePieceExpires() async throws {
        let f = try await fixture()
        f.controller.expiryRetryDelay = .milliseconds(50)
        let idleQueue = ProcessingQueue(store: f.store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let setupTask = try await f.launch(queue: idleQueue)
        let pieceA = try await f.controller.editRecording(f.id, .trim(.before, at: 200_000), now: Date())
        let afterA = try backup(f)
        let pieceB = try await f.controller.editRecording(f.id, .trim(.after, at: 450_000), now: Date())
        let pieceD = try await f.controller.editRecording(f.id, .trim(.after, at: 250_000), now: Date())
        setupTask.cancel()
        await setupTask.value

        let continuation = try await f.store.createRecording()
        for ch in [Channel.mic, .remote] {
            _ = try await continuation.accept(Array(repeating: ch == .mic ? 90 : -90, count: 12_000), channel: ch, startUS: 0)
        }
        _ = try await continuation.close(endUS: 500_000)
        try await f.store.appendRecording(continuation.id, to: f.id, at: 250_000)
        let nextRun = try await f.store.analysisRun(for: f.id)
        try await f.store.disk.db.write { db in
            try db.execute(sql: "UPDATE runs SET status='failed' WHERE id=?", arguments: [nextRun.id.uuidString])
        }

        // Expire A first while D is live and the continuation run remains failed:
        // backup cleanup waits silently without showing a deletion warning.
        let task = try await f.launch(queue: idleQueue)
        defer { task.cancel() }
        try await f.controller.reconcile(f.id, in: f.store)
        XCTAssertEqual(try f.db.note(f.card)?.transcript, "")
        let past = Date().timeIntervalSince1970 - 10
        try await setPieceExpiries([(pieceA, past)], in: f)
        f.controller.schedulePieceExpiry(in: f.store)

        try await Self.wait {
            try f.db.writer.read { db in
                let stateA = try String.fetchOne(db, sql: "SELECT state FROM recordingPieces WHERE piece=?",
                                                 arguments: [pieceA.uuidString])
                let erasures = try Int.fetchOne(db, sql: "SELECT count(*) FROM recordingErasures")
                return stateA == "erased" && erasures == 1
            }
        }
        XCTAssertNil(f.controller.problem, "Waiting for a failed continuation transcript must not warn on first pass")

        // Expire B without rescheduling so the automatic retry loop drives the next pass;
        // retries must also stay silent while backup cleanup waits for the transcript.
        try await setPieceExpiries([(pieceB, past)], in: f)
        try await Self.wait {
            try f.db.writer.read { db in
                let stateB = try String.fetchOne(db, sql: "SELECT state FROM recordingPieces WHERE piece=?",
                                                 arguments: [pieceB.uuidString])
                let erasures = try Int.fetchOne(db, sql: "SELECT count(*) FROM recordingErasures")
                return stateB == "erased" && erasures == 2
            }
        }
        XCTAssertNil(f.controller.problem, "Waiting for a failed continuation transcript must not warn on retries")
        let copyWhileLive = try DatabaseQueue(path: afterA.path)
        let backupWhileLive = try await copyWhileLive.read {
            try String.fetchOne($0, sql: "SELECT transcript FROM notes WHERE id=?", arguments: [f.card.uuidString])
        }
        try copyWhileLive.close()
        XCTAssertTrue(try XCTUnwrap(backupWhileLive).contains("TealForest"))

        // Once D also expires (still driven by automatic retry with the run failed),
        // backup cleanup finishes quietly instead of waiting forever.
        try await setPieceExpiries([(pieceD, past)], in: f)
        try await Self.wait {
            try f.db.writer.read { db in
                let stateD = try String.fetchOne(db, sql: "SELECT state FROM recordingPieces WHERE piece=?",
                                                 arguments: [pieceD.uuidString])
                let erasures = try Int.fetchOne(db, sql: "SELECT count(*) FROM recordingErasures")
                return stateD == "erased" && erasures == 0
            }
        }
        XCTAssertNil(f.controller.problem)
        try assertErased(["RubyShore", "TealForest", Self.marker], in: [afterA, XCTUnwrap(f.db.fileURL)])
        task.cancel()
        await task.value
        try await f.close()
    }

    func testRealAudioDeletionFailureShowsCleanupWarning() async throws {
        let base = try await fixture()
        try await base.close()
        let failDeletion = OSAllocatedUnfairLock(initialState: false)
        let f = try await Fixture(root: base.root, id: base.id) { _, point in
            if point == .splitFileRemoved, failDeletion.withLock({ $0 }) {
                throw MeetingAudioError.unavailable
            }
        }
        f.controller.expiryRetryDelay = .milliseconds(50)
        let before = try backup(f)
        let task = try await f.launch()
        defer { task.cancel() }

        let pieceA = try await f.controller.editRecording(f.id, .trim(.before, at: 200_000), now: Date())
        failDeletion.withLock { $0 = true }
        let past = Date().timeIntervalSince1970 - 10
        try await setPieceExpiries([(pieceA, past)], in: f)
        f.controller.schedulePieceExpiry(in: f.store)

        try await Self.wait { f.controller.problem == MeetingRecording.cleanupWarning }
        // Clearing the banner while the real audio deletion fault persists must warn again on retry.
        f.controller.problem = nil
        try await Self.wait { f.controller.problem == MeetingRecording.cleanupWarning }

        failDeletion.withLock { $0 = false }
        try await Self.wait {
            let engineEmpty = try f.store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM splitJournal") == 0 }
            let appDone = try f.db.writer.read { db in
                let stateA = try String.fetchOne(db, sql: "SELECT state FROM recordingPieces WHERE piece=?",
                                                 arguments: [pieceA.uuidString])
                let erasures = try Int.fetchOne(db, sql: "SELECT count(*) FROM recordingErasures")
                return stateA == "erased" && erasures == 0
            }
            return engineEmpty && appDone
        }
        try assertErased(["AmberPine", Self.marker], in: [before, XCTUnwrap(f.db.fileURL)])
        task.cancel()
        await task.value
        try await f.close()
    }
}
