import AppKit
import Foundation
import GRDB
import SwiftUI
import XCTest
import WhisprCore
@testable import WhisprMeetings
@testable import MeetKit

/// Promise, proof, and mention quote sources, migration, split/trim/restore/erasure,
/// pre-commit verification, MCP `quoteState`, and cut-quote rendering.
@MainActor final class PromiseQuoteSourcesTests: XCTestCase {
    nonisolated static let baseStart = Date(timeIntervalSince1970: 1_760_000_000)
    nonisolated static let clock = Date(timeIntervalSince1970: 2_000_000_000)

    struct SyntheticWord {
        let channel: Channel
        let text: String
        let startUS: Int64
        let endUS: Int64
        let speaker: Int? // remote voice group (nil for mic)
        let newTurn: Bool

        init(_ text: String, atUS startUS: Int64, durationUS: Int64 = 300_000,
             channel: Channel = .remote, speaker: Int? = 7, newTurn: Bool = false) {
            self.channel = channel
            self.text = text
            self.startUS = startUS
            self.endUS = startUS + durationUS
            self.speaker = channel == .mic ? nil : speaker
            self.newTurn = newTurn
        }
    }

    struct Rig {
        let root: URL
        let dbFile: URL
        let db: MeetDatabase
        let store: MeetingStore
        let controller: MeetingRecording
        let agent: MeetMCPServer
        let recordingID: UUID
        var cardID: UUID { RecordingNote.id(recordingID) }

        func close() async throws {
            try await store.close()
            try db.writer.close()
        }
    }

    /// Writes synthetic audio in valid 1-second buffers (up to 60 s directly; longer recordings extend tracks).
    func writeSyntheticAudio(to recorder: MeetingRecorder, durationUS: Int64, in store: MeetingStore, id: UUID) async throws {
        if durationUS <= 60_000_000 {
            let chunk = Array(repeating: Int16(40), count: 24_000)
            let remoteChunk = Array(repeating: Int16(-40), count: 24_000)
            var t: Int64 = 0
            while t < durationUS {
                let remaining = min(Int64(1_000_000), durationUS - t)
                let count = max(1, Int((remaining * 24_000) / 1_000_000))
                _ = try await recorder.accept(count == 24_000 ? chunk : Array(chunk.prefix(count)), channel: .mic, startUS: t)
                _ = await recorder.checkpoint(.mic)
                _ = try await recorder.accept(count == 24_000 ? remoteChunk : Array(remoteChunk.prefix(count)), channel: .remote, startUS: t)
                _ = await recorder.checkpoint(.remote)
                t += remaining
            }
            _ = try await recorder.close(endUS: durationUS)
        } else {
            for ch in [Channel.mic, .remote] {
                _ = try await recorder.accept(Array(repeating: ch == .mic ? 40 : -40, count: 24_000),
                                              channel: ch, startUS: 0)
            }
            _ = try await recorder.close(endUS: 1_000_000)
            try await store.disk.db.write { db in
                try db.execute(sql: "UPDATE tracks SET confirmed=? WHERE meeting=?", arguments: [durationUS, id.uuidString])
                try db.execute(sql: "DELETE FROM gaps WHERE meeting=?", arguments: [id.uuidString])
            }
        }
    }

    /// Creates a synthetic Whispr recording with exact timed words + Meet database + MCP server.
    func makeRig(words: [SyntheticWord], durationUS: Int64, title: String = "Weekly Sync",
                         start: Date = baseStart, voiceNames: [Int: String] = [7: "Blue Finch"]) async throws -> Rig {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "w269-" + UUID().uuidString)
        addTeardownBlock { try? fm.removeItem(at: root) }
        let whisprDir = root.appending(path: "Whispr")
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: whisprDir))
        let recorder = try await store.createRecording()
        let id = recorder.id
        try await writeSyntheticAudio(to: recorder, durationUS: durationUS, in: store, id: id)
        try populateWords(words, durationUS: durationUS, voiceNames: voiceNames, in: store, meetingID: id)

        let dbFile = root.appending(path: "meet.sqlite")
        let db = try MeetDatabase(url: dbFile)
        try await db.beginRecording(id, for: nil, at: start)
        try await db.attachRecording(id)
        let key = try await store.analysisRun(for: id).key
        let transcript = try await RecordingTranscript(review: store.review(key), names: [:]).text()
        try await db.updateRecording(id, status: .ready, seconds: Int(durationUS / 1_000_000), text: transcript)
        try db.updateCard(RecordingNote.id(id), title: title)

        let settings = RecordingSettings(root: whisprDir,
                                         preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                                         models: SpeechModels(inspect: { [] }, prepare: { _ in }))
        let controller = MeetingRecording(database: db, settings: settings)
        let agent = MeetMCPServer(url: dbFile, socketDirectory: root)
        return Rig(root: root, dbFile: dbFile, db: db, store: store, controller: controller, agent: agent, recordingID: id)
    }

    /// Adds a second independent synthetic recording into an existing Rig's store & database.
    func addRecording(to rig: Rig, words: [SyntheticWord], durationUS: Int64, title: String,
                              start: Date, voiceNames: [Int: String] = [7: "Cedar Lark"]) async throws -> UUID {
        let recorder = try await rig.store.createRecording()
        let id = recorder.id
        try await writeSyntheticAudio(to: recorder, durationUS: durationUS, in: rig.store, id: id)
        try populateWords(words, durationUS: durationUS, voiceNames: voiceNames, in: rig.store, meetingID: id)
        try await rig.db.beginRecording(id, for: nil, at: start)
        try await rig.db.attachRecording(id)
        let key = try await rig.store.analysisRun(for: id).key
        let transcript = try await RecordingTranscript(review: rig.store.review(key), names: [:]).text()
        try await rig.db.updateRecording(id, status: .ready, seconds: Int(durationUS / 1_000_000), text: transcript)
        try rig.db.updateCard(RecordingNote.id(id), title: title)
        return id
    }

    func populateWords(_ words: [SyntheticWord], durationUS: Int64, voiceNames: [Int: String],
                               in store: MeetingStore, meetingID: UUID) throws {
        let runRow = try store.disk.db.read { db in
            try Row.fetchOne(db, sql: "SELECT id FROM visibleRuns WHERE meeting=?", arguments: [meetingID.uuidString])
        }
        let run = try XCTUnwrap(runRow?["id"] as String?)
        let runUUID = try XCTUnwrap(UUID(uuidString: run))
        let groups = Set(words.compactMap(\.speaker))
        try store.disk.db.write { db in
            try db.execute(sql: "UPDATE runs SET status='complete', nextStep=5 WHERE id=?", arguments: [run])
            for group in groups.sorted() {
                try db.execute(sql: "INSERT OR IGNORE INTO voiceGroups VALUES (?, ?)", arguments: [run, group])
                try db.execute(sql: "INSERT INTO activity VALUES (?, ?, 0, ?)", arguments: [run, group, durationUS])
            }
            for channel in [Channel.mic, .remote] {
                let channelWords = words.filter { $0.channel == channel }
                guard !channelWords.isEmpty else { continue }
                var turnWords: [(Int, SyntheticWord)] = []
                func flushTurn() throws {
                    guard let first = turnWords.first, let last = turnWords.last else { return }
                    let text = turnWords.map(\.1.text).joined(separator: " ")
                    // Only Mac speech carries a guessed author.
                    try db.execute(sql: "INSERT INTO turns VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?)",
                                   arguments: [run, "\(channel.rawValue)-\(first.0)", channel.rawValue,
                                               first.1.startUS, last.1.endUS, first.1.speaker, text, channel == .remote ? 1 : nil])
                    turnWords.removeAll()
                }
                for (ordinal, word) in channelWords.enumerated() {
                    try db.execute(sql: "INSERT INTO words VALUES (?, ?, ?, ?, ?, ?)",
                                   arguments: [run, channel.rawValue, ordinal, word.text, word.startUS, word.endUS])
                    if !turnWords.isEmpty && (word.newTurn || word.speaker != turnWords.last?.1.speaker) {
                        try flushTurn()
                    }
                    turnWords.append((ordinal, word))
                }
                try flushTurn()
            }
        }
        let key = ReviewKey(meetingID: meetingID, runID: runUUID)
        for (group, name) in voiceNames where groups.contains(group) {
            try store.disk.db.write { db in
                let personID = UUID().uuidString
                try db.execute(sql: "INSERT INTO people(id, meeting, name) VALUES (?, ?, ?)",
                               arguments: [personID, meetingID.uuidString, name])
                try db.execute(sql: "INSERT INTO assignments(id, run, voice, person) VALUES (\(MeetingStore.nextAssignment), ?, ?, ?)",
                               arguments: [run, group, personID])
            }
        }
        _ = key
    }

    func phrase(_ text: String, startingAtUS start: Int64, stepUS: Int64 = 400_000,
                        channel: Channel = .remote, speaker: Int? = 7, newTurn: Bool = true) -> [SyntheticWord] {
        text.split(separator: " ").enumerated().map { idx, token in
            SyntheticWord(String(token), atUS: start + Int64(idx) * stepUS,
                          durationUS: max(10_000, min(stepUS - 10_000, 300_000)),
                          channel: channel, speaker: speaker, newTurn: newTurn && idx == 0)
        }
    }

    func launch(_ rig: Rig) async throws -> Task<Void, Never> {
        let task = Task { await rig.controller.run(store: rig.store) }
        try await RecordingEditTests.wait { rig.controller.canStart || rig.controller.libraryUnavailable }
        XCTAssertTrue(rig.controller.canStart, rig.controller.problem ?? "")
        return task
    }

    // MARK: - Split transfer

    func testSplitMovesSecondPartPromiseTo1239AndKeepsFirstPartItems() async throws {
        // 85-minute call: first line of part 2 at 42:21 (2541 s); promises at 30:10 (1810 s) and 55:00 (3300 s).
        let cutUS: Int64 = 2541 * 1_000_000
        let durationUS: Int64 = 85 * 60 * 1_000_000
        let words = phrase("Good morning everyone", startingAtUS: 5_000_000, speaker: 7)
            + phrase("I will send the budget sheet", startingAtUS: 1810 * 1_000_000, speaker: 7)
            + phrase("Thanks goodbye for now", startingAtUS: 2530 * 1_000_000, speaker: 7)
            + phrase("Hello Morgan starting our design sync", startingAtUS: cutUS, speaker: 8)
            + phrase("I will share the prototype link tomorrow", startingAtUS: 3300 * 1_000_000, speaker: 8)
            + phrase("Wrapping up the call", startingAtUS: 5000 * 1_000_000, speaker: 8)

        let rig = try await makeRig(words: words, durationUS: durationUS, title: "Combined Call",
                                    voiceNames: [7: "Iris Lane", 8: "Morgan Reid"])
        let task = try await launch(rig)
        defer { task.cancel() }

        let card1 = rig.cardID
        try rig.db.notesModel.setBody("Note one\nNote two\nNote three", for: card1)
        try await rig.db.addLink(meeting: card1.uuidString, url: "https://example.invalid/spec", title: "Spec")
        try await rig.db.setSummary(id: card1, markdown: "Old combined summary")

        let p1 = try rig.db.createPromise(.init(title: "Send budget sheet", direction: .owe, personName: "Iris Lane",
                                                cardID: card1, quote: "I will send the budget sheet", quoteAt: 1810)).promise
        let p2 = try rig.db.createPromise(.init(title: "Share prototype link", direction: .owe, personName: "Morgan Reid",
                                                cardID: card1, quote: "I will share the prototype link tomorrow", quoteAt: 3300)).promise
        let pNoQuote = try rig.db.createPromise(.init(title: "Unquoted follow-up", direction: .owe, personName: "Iris Lane",
                                                      cardID: card1)).promise

        let secondID = try await rig.controller.editRecording(rig.recordingID, .split(at: cutUS))
        let card2 = RecordingNote.id(secondID)

        // Feed has two cards, no original copy; summaries hidden in both.
        XCTAssertEqual(try rig.db.notes().count, 2)
        XCTAssertNil(try rig.db.summary(card1))
        XCTAssertNil(try rig.db.summary(card2))
        XCTAssertEqual(try rig.db.note(card1)?.durationSeconds, 2541)
        XCTAssertEqual(try rig.db.note(card2)?.date, Self.baseStart.addingTimeInterval(2541))
        XCTAssertEqual(try rig.db.notesModel.body(for: card1), "Note one\nNote two\nNote three")
        XCTAssertEqual(try rig.db.links(for: card1).count, 1)
        XCTAssertEqual(try rig.db.links(for: card2).count, 0)

        // Part 1 keeps p1 (at 30:10) and unquoted promise.
        let got1 = try XCTUnwrap(try rig.db.promise(p1.id))
        XCTAssertEqual(got1.promise.cardID, card1)
        XCTAssertEqual(got1.promise.quoteAt, 1810)
        XCTAssertEqual(got1.promise.quoteState, .visible)
        XCTAssertEqual(try rig.db.promise(pNoQuote.id)?.promise.cardID, card1)

        // Part 2 gets p2 at 12:39 (759 s) with valid anchor and MCP quoteState = visible.
        let got2 = try XCTUnwrap(try rig.db.promise(p2.id))
        XCTAssertEqual(got2.promise.cardID, card2)
        XCTAssertEqual(got2.promise.quoteAt, 759)
        XCTAssertEqual(got2.promise.quoteState, .visible)

        let mcp2 = try rig.agent.call("get_promise", ["id": p2.id.uuidString])
        XCTAssertEqual((mcp2["meeting"] as? [String: Any])?["id"] as? String, card2.uuidString)
        XCTAssertEqual(mcp2["at"] as? Int, 759)
        XCTAssertEqual(mcp2["timecode"] as? String, "12:39")
        XCTAssertEqual(mcp2["quoteState"] as? String, "visible")
        XCTAssertEqual(mcp2["quote"] as? String, "I will share the prototype link tomorrow")
        let anchor2 = try XCTUnwrap(mcp2["anchor"] as? [String: Any])
        XCTAssertEqual(anchor2["timecode"] as? String, "12:39")
        XCTAssertEqual(anchor2["quoteFound"] as? Bool, true)
    }

    // MARK: - Head trim, cross-meeting quotes, deletion, expiry and backup scrubbing

    func testHeadTrimHidesQuotePreservesEditsAndRestoresEverywhere() async throws {
        // 5 min of other talk with promise at 2:10 (130 s), then owner's meeting at 5:00 (300 s).
        let words = phrase("Chatter before the call", startingAtUS: 10_000_000)
            + phrase("I will send the contract today", startingAtUS: 130 * 1_000_000)
            + phrase("Now starting our real meeting", startingAtUS: 300 * 1_000_000)
            + phrase("Second promise in our meeting", startingAtUS: 360 * 1_000_000)
        let rig = try await makeRig(words: words, durationUS: 400 * 1_000_000, title: "Client Kickoff")
        let task = try await launch(rig)
        defer { task.cancel() }

        let pCut = try rig.db.createPromise(.init(title: "Send contract", direction: .owe, personName: "Nora Park",
                                                  cardID: rig.cardID, quote: "I will send the contract today", quoteAt: 130)).promise
        let pKept = try rig.db.createPromise(.init(title: "Kept promise", direction: .owe, personName: "Nora Park",
                                                   cardID: rig.cardID, quote: "Second promise in our meeting", quoteAt: 360)).promise

        let pieceID = try await rig.controller.editRecording(rig.recordingID, .trim(.before, at: 300 * 1_000_000), now: Self.clock)
        let expectedExpiry = Self.clock.addingTimeInterval(30 * 86_400)

        // Promise remains intact; kept quote shifted from 360 s -> 60 s.
        let keptAfter = try XCTUnwrap(try rig.db.promise(pKept.id))
        XCTAssertEqual(keptAfter.promise.quoteState, .visible)
        XCTAssertEqual(keptAfter.promise.quoteAt, 60)

        // Cut quote is hidden in DB, UI model, and MCP get_promise without leaking text.
        let cutAfter = try XCTUnwrap(try rig.db.promise(pCut.id))
        XCTAssertEqual(cutAfter.promise.title, "Send contract")
        XCTAssertEqual(cutAfter.promise.quote, "")
        XCTAssertNil(cutAfter.promise.quoteAt)
        XCTAssertEqual(cutAfter.promise.quoteState.rawState, "cut")
        XCTAssertEqual(cutAfter.promise.quoteState.sourceMeetingTitle, "Client Kickoff")

        let mcpCut = try rig.agent.call("get_promise", ["id": pCut.id.uuidString])
        XCTAssertEqual(mcpCut["quoteState"] as? String, "cut")
        XCTAssertEqual(mcpCut["restoreUntil"] as? String, MeetDatabase.timestamp(expectedExpiry))
        XCTAssertNil(mcpCut["quote"])
        XCTAssertNil(mcpCut["quoteSpeaker"])
        XCTAssertNil(mcpCut["at"])
        XCTAssertNil(mcpCut["timecode"])
        XCTAssertNil(mcpCut["anchor"])
        let eventsCut = try XCTUnwrap(mcpCut["events"] as? [[String: Any]])
        let createdEvent = try XCTUnwrap(eventsCut.first { $0["kind"] as? String == "created" })
        XCTAssertEqual(createdEvent["quoteState"] as? String, "cut")
        XCTAssertNil(createdEvent["quote"])
        let wireCut = try MCPJSON.string(mcpCut)
        XCTAssertFalse(wireCut.contains("send the contract"), "Cut quote text must never appear in agent JSON")

        // UI model renders Screen 12 copy.
        let uiModel = PromisesModel(store: DatabasePromisesStore(database: rig.db, now: { Self.clock }),
                                    timeZone: .gmt, now: { Self.clock })
        try await RecordingEditTests.wait { uiModel.isLoaded }
        let uiQuoteCut = try XCTUnwrap(uiModel.quote(try XCTUnwrap(uiModel.store.promise(id: pCut.id))))
        XCTAssertEqual(uiQuoteCut.cutHeadline, "Fragment cut in “Client Kickoff”")
        XCTAssertTrue(uiQuoteCut.cutDetail?.hasPrefix("Restore until ") == true)

        // Owner edits due date and adds a meeting note while the piece is cut.
        try rig.db.updatePromise(pCut.id, PromiseChanges(dueDate: "2026-12-30"))
        try rig.db.notesModel.setBody("Owner note added while cut", for: rig.cardID)

        // One week later, restore the cut piece.
        let weekLater = Self.clock.addingTimeInterval(7 * 86_400)
        try await rig.controller.editRecording(rig.recordingID, .restore(pieceID), now: weekLater)

        let restored = try XCTUnwrap(try rig.db.promise(pCut.id))
        XCTAssertEqual(restored.promise.quoteState, .visible)
        XCTAssertEqual(restored.promise.quote, "I will send the contract today")
        XCTAssertEqual(restored.promise.quoteAt, 130)
        XCTAssertEqual(restored.promise.dueDate, "2026-12-30")
        XCTAssertEqual(try rig.db.notesModel.body(for: rig.cardID), "Owner note added while cut")
        XCTAssertEqual(try rig.db.promise(pKept.id)?.promise.quoteAt, 360)

        let mcpRestored = try rig.agent.call("get_promise", ["id": pCut.id.uuidString])
        XCTAssertEqual(mcpRestored["quoteState"] as? String, "visible")
        XCTAssertEqual(mcpRestored["quote"] as? String, "I will send the contract today")
        XCTAssertEqual(mcpRestored["at"] as? Int, 130)
        XCTAssertEqual(mcpRestored["timecode"] as? String, "2:10")
        XCTAssertEqual((mcpRestored["anchor"] as? [String: Any])?["quoteFound"] as? Bool, true)
    }

    func testCrossMeetingProofAndMentionFromCutPieceAndWithoutTimestamp() async throws {
        // Meeting A has the promise; Meeting B has both a proof quote and a mention quote (one without timestamp).
        let wordsA = phrase("Let us deliver the quarterly report", startingAtUS: 10 * 1_000_000)
        let rig = try await makeRig(words: wordsA, durationUS: 30 * 1_000_000, title: "Meeting Alpha")
        let task = try await launch(rig)
        defer { task.cancel() }

        let wordsB = phrase("Yes I uploaded the quarterly report yesterday", startingAtUS: 10 * 1_000_000)
            + phrase("Mentioned the quarterly report again here", startingAtUS: 15 * 1_000_000)
            + phrase("Unrelated ending of meeting beta", startingAtUS: 30 * 1_000_000)
        let recB = try await addRecording(to: rig, words: wordsB, durationUS: 40 * 1_000_000,
                                          title: "Meeting Beta", start: Self.baseStart.addingTimeInterval(3600))
        let cardA = rig.cardID, cardB = RecordingNote.id(recB)

        let p = try rig.db.createPromise(.init(title: "Deliver quarterly report", direction: .owe, personName: "Owen Gray",
                                               cardID: cardA, quote: "Let us deliver the quarterly report", quoteAt: 10)).promise
        // Mention without timestamp (quoteAt == nil) on Meeting B!
        _ = try rig.db.mentionPromise(p.id, cardID: cardB, quote: "Mentioned the quarterly report again here", at: nil, by: .agent("Dot"))
        // Proof on Meeting B closing Meeting A's promise!
        _ = try rig.db.setPromiseStatus(p.id, .done,
                                        proof: PromiseProof(cardID: cardB, quote: "Yes I uploaded the quarterly report yesterday", at: 10),
                                        by: .agent("Dot"))

        // Trim the first 25 s of Meeting B (cuts both proof and untimestamped mention).
        let pieceB = try await rig.controller.editRecording(recB, .trim(.before, at: 25 * 1_000_000), now: Self.clock)

        let mcpCut = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        // Promise A itself, its status, and its own quote from A are untouched!
        XCTAssertEqual(mcpCut["status"] as? String, "Done")
        XCTAssertEqual(mcpCut["quoteState"] as? String, "visible")
        XCTAssertEqual(mcpCut["quote"] as? String, "Let us deliver the quarterly report")

        // Proof in closure is cut with no text!
        let closure = try XCTUnwrap(mcpCut["closure"] as? [String: Any])
        let proof = try XCTUnwrap(closure["proof"] as? [String: Any])
        XCTAssertEqual(proof["quoteState"] as? String, "cut")
        XCTAssertNotNil(proof["restoreUntil"])
        XCTAssertNil(proof["quote"])
        XCTAssertNil(proof["speaker"])

        // Both mention (without timestamp) and proof events are cut with no text!
        let events = try XCTUnwrap(mcpCut["events"] as? [[String: Any]])
        let mentionEvt = try XCTUnwrap(events.first { $0["kind"] as? String == "mention" })
        let proofEvt = try XCTUnwrap(events.first { $0["kind"] as? String == "proof" })
        XCTAssertEqual(mentionEvt["quoteState"] as? String, "cut")
        XCTAssertNil(mentionEvt["quote"])
        XCTAssertEqual(proofEvt["quoteState"] as? String, "cut")
        XCTAssertNil(proofEvt["quote"])
        let wire = try MCPJSON.string(mcpCut)
        XCTAssertFalse(wire.contains("uploaded the quarterly"))
        XCTAssertFalse(wire.contains("Mentioned the quarterly"))

        // UI model shows cut placeholder in both closure card and Activity!
        let uiModel = PromisesModel(store: DatabasePromisesStore(database: rig.db, now: { Self.clock }),
                                    timeZone: .gmt, now: { Self.clock })
        try await RecordingEditTests.wait { uiModel.isLoaded }
        let uiPromise = try XCTUnwrap(uiModel.store.promise(id: p.id))
        XCTAssertEqual(uiModel.quote(uiPromise)?.state, .visible)
        XCTAssertEqual(uiModel.closure(uiPromise)?.proof?.cutHeadline, "Fragment cut in “Meeting Beta”")
        let mentionActivity = try XCTUnwrap(uiModel.activity(uiPromise).first { $0.quote != nil })
        XCTAssertEqual(mentionActivity.quote?.cutHeadline, "Fragment cut in “Meeting Beta”")

        // Restore piece B -> proof and mention quotes return everywhere.
        try await rig.controller.editRecording(recB, .restore(pieceB), now: Self.clock.addingTimeInterval(3600))
        let mcpBack = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        let proofBack = try XCTUnwrap((mcpBack["closure"] as? [String: Any])?["proof"] as? [String: Any])
        XCTAssertEqual(proofBack["quoteState"] as? String, "visible")
        XCTAssertEqual(proofBack["quote"] as? String, "Yes I uploaded the quarterly report yesterday")
        let eventsBack = try XCTUnwrap(mcpBack["events"] as? [[String: Any]])
        let mentionBack = try XCTUnwrap(eventsBack.first { $0["kind"] as? String == "mention" })
        XCTAssertEqual(mentionBack["quoteState"] as? String, "visible")
        XCTAssertEqual(mentionBack["quote"] as? String, "Mentioned the quarterly report again here")
    }

    func testExpiredPiecePermanentlyMarksDeletedAndScrubsBackups() async throws {
        let secretPhrase = "UniqueTopazSecretQuote"
        let words = phrase(secretPhrase, startingAtUS: 2_000_000) + phrase("Kept tail words", startingAtUS: 10_000_000)
        let rig = try await makeRig(words: words, durationUS: 15_000_000, title: "Quarterly Review")
        let task = try await launch(rig)
        defer { task.cancel() }

        let p = try rig.db.createPromise(.init(title: "Keep promise", direction: .owe, personName: "Clara Bell",
                                               cardID: rig.cardID, quote: secretPhrase, quoteAt: 2)).promise

        // Make a standalone backup BEFORE trimming (simulating a pre-migration copy that still has the quote in `promises`).
        let preTrimBackup = rig.root.appending(path: "meet.sqlite.before-v26-promise-quote-sources-" + UUID().uuidString)
        let copy1 = try DatabaseQueue(path: preTrimBackup.path)
        try rig.db.writer.backup(to: copy1)
        try copy1.close()

        _ = try await rig.controller.editRecording(rig.recordingID, .trim(.before, at: 6_000_000), now: Self.clock)

        // Make a second backup WHILE cut (quote sits inside `recordingCutQuotes`).
        let whileCutBackup = rig.root.appending(path: "meet.sqlite.before-v26-promise-quote-sources-" + UUID().uuidString)
        let copy2 = try DatabaseQueue(path: whileCutBackup.path)
        try rig.db.writer.backup(to: copy2)
        try copy2.close()

        // Expire after 30 days.
        let expiry = Self.clock.addingTimeInterval(30 * 86_400 + 1)
        try await rig.controller.expireRecordingPieces(in: rig.store, now: expiry)

        let mcp = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(mcp["quoteState"] as? String, "deleted")
        XCTAssertEqual(mcp["deletedAt"] as? String, MeetDatabase.timestamp(expiry))
        XCTAssertNil(mcp["restoreUntil"])
        XCTAssertNil(mcp["quote"])
        XCTAssertFalse(try MCPJSON.string(mcp).contains(secretPhrase))

        let uiModel = PromisesModel(store: DatabasePromisesStore(database: rig.db, now: { expiry }),
                                    timeZone: .gmt, now: { expiry })
        try await RecordingEditTests.wait { uiModel.isLoaded }
        let uiQuote = try XCTUnwrap(uiModel.quote(try XCTUnwrap(uiModel.store.promise(id: p.id))))
        XCTAssertEqual(uiQuote.cutHeadline, "Fragment cut in “Quarterly Review”")
        XCTAssertTrue(uiQuote.cutDetail?.hasPrefix("Deleted ") == true)

        // Raw bytes of live DB + WAL + BOTH standalone backups must not contain the erased quote text!
        for file in [rig.dbFile, preTrimBackup, whileCutBackup] {
            let bytes = try Data(contentsOf: file)
            XCTAssertNil(bytes.range(of: Data(secretPhrase.utf8)), "Erased quote leaked in \(file.lastPathComponent)")
        }
    }

    func testDeletingSourceMeetingMarksCutQuotesDeleted() async throws {
        let wordsA = phrase("Promise made in meeting one", startingAtUS: 2_000_000)
        let rig = try await makeRig(words: wordsA, durationUS: 10_000_000, title: "Meeting One")
        let task = try await launch(rig)
        defer { task.cancel() }

        let wordsB = phrase("Proof said in meeting two", startingAtUS: 2_000_000)
            + phrase("Later words in meeting two", startingAtUS: 10_000_000)
        let recB = try await addRecording(to: rig, words: wordsB, durationUS: 15_000_000,
                                          title: "Meeting Two", start: Self.baseStart.addingTimeInterval(600))
        let p = try rig.db.createPromise(.init(title: "Cross-meeting delete", direction: .owe, personName: "Sam Vale",
                                               cardID: rig.cardID, quote: "Promise made in meeting one", quoteAt: 2)).promise
        _ = try rig.db.setPromiseStatus(p.id, .done,
                                        proof: PromiseProof(cardID: recB.cardID, quote: "Proof said in meeting two", at: 2),
                                        by: .agent("Dot"))

        _ = try await rig.controller.editRecording(recB, .trim(.before, at: 6_000_000), now: Self.clock)
        let deleteTime = Self.clock.addingTimeInterval(5 * 86_400)
        try await rig.controller.delete(recB, at: deleteTime)

        let mcp = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        let proof = try XCTUnwrap((mcp["closure"] as? [String: Any])?["proof"] as? [String: Any])
        XCTAssertEqual(proof["quoteState"] as? String, "deleted")
        XCTAssertEqual(proof["sourceMeeting"] as? String, "Meeting Two")
        XCTAssertEqual(proof["deletedAt"] as? String, MeetDatabase.timestamp(deleteTime))
        XCTAssertNil(proof["quote"])
    }

    // MARK: - Boundary, Far-From-Line-Start, Unmatched, Multiple Matches, Card Change

    func testQuoteCrossingBoundaryAndFarFromLineStart() async throws {
        // Long single line starting at 10 s: filler words until 32 s, then quote "deliver the final blueprint" at 32 s.
        // Plus a quote "alpha beta gamma delta" crossing a split boundary at 50 s!
        var words: [SyntheticWord] = []
        words.append(SyntheticWord("Opening", atUS: 10_000_000, newTurn: true))
        words.append(SyntheticWord("monologue", atUS: 15_000_000, newTurn: false))
        words.append(SyntheticWord("continues", atUS: 20_000_000, newTurn: false))
        words.append(SyntheticWord("deliver", atUS: 32_000_000, newTurn: false))
        words.append(SyntheticWord("the", atUS: 32_400_000, newTurn: false))
        words.append(SyntheticWord("final", atUS: 32_800_000, newTurn: false))
        words.append(SyntheticWord("blueprint", atUS: 33_200_000, newTurn: false))
        // Second turn crossing 50 s
        words.append(SyntheticWord("alpha", atUS: 49_000_000, newTurn: true))
        words.append(SyntheticWord("beta", atUS: 49_500_000, newTurn: false))
        words.append(SyntheticWord("gamma", atUS: 50_500_000, newTurn: false))
        words.append(SyntheticWord("delta", atUS: 51_000_000, newTurn: false))

        let rig = try await makeRig(words: words, durationUS: 60_000_000, title: "Long Line Call")
        let task = try await launch(rig)
        defer { task.cancel() }

        // Promise far from line start: quoteAt is 10 (the line heading!), while words start at 32 s.
        let pFar = try rig.db.createPromise(.init(title: "Far quote", direction: .owe, personName: "Jude Fox",
                                                  cardID: rig.cardID, quote: "deliver the final blueprint", quoteAt: 10)).promise
        // Split at 25 s (inside the line, BEFORE the quoted words at 32 s!).
        let part2 = try await rig.controller.editRecording(rig.recordingID, .split(at: 25_000_000))
        let card2 = RecordingNote.id(part2)
        // Promise MUST move to Part 2 (word start 32 s >= 25 s), proving line start 10 s is not the basis!
        let farAfter = try XCTUnwrap(try rig.db.promise(pFar.id))
        XCTAssertEqual(farAfter.promise.cardID, card2)
        XCTAssertEqual(farAfter.promise.quoteAt, 7) // Line in Part 2 starts at 32 - 25 = 7 s

        // Now create a promise in Part 2 whose quote crosses the next split at 25 s (50 s original: alpha/beta < 25 s, gamma/delta >= 25 s).
        let pCross = try rig.db.createPromise(.init(title: "Cross quote", direction: .owe, personName: "Jude Fox",
                                                    cardID: card2, quote: "alpha beta gamma delta", quoteAt: 24)).promise
        let part3 = try await rig.controller.editRecording(part2, .split(at: 25_000_000))
        XCTAssertNotEqual(part3, part2)
        // Cross-boundary quote starts at 24 s (< 25 s) -> stays in Part 2 and split succeeds!
        XCTAssertEqual(try rig.db.promise(pCross.id)?.promise.cardID, card2)
        // A later trim on Part 2 still succeeds (verifies surviving prefix "alpha beta").
        let cutCross = try await rig.controller.editRecording(part2, .trim(.after, at: 20_000_000), now: Self.clock)
        XCTAssertEqual(try rig.db.promise(pCross.id)?.promise.quoteState.rawState, "cut")
        try await rig.controller.editRecording(part2, .restore(cutCross), now: Self.clock.addingTimeInterval(60))
        XCTAssertEqual(try rig.db.promise(pCross.id)?.promise.quoteState, .visible)
    }

    func testUnmatchedQuoteMultipleMatchesWindowAndCardChange() async throws {
        // Two occurrences of "ship the build" at 10 s and 40 s; one unique "unique phrase" at 45 s.
        let words = phrase("Opening line", startingAtUS: 2_000_000)
            + phrase("ship the build", startingAtUS: 10_000_000)
            + phrase("Middle discussion", startingAtUS: 20_000_000)
            + phrase("ship the build", startingAtUS: 40_000_000)
            + phrase("unique phrase here", startingAtUS: 45_000_000)
        let rig = try await makeRig(words: words, durationUS: 50_000_000, title: "Release Call")
        let task = try await launch(rig)
        defer { task.cancel() }

        let otherRec = try await addRecording(to: rig, words: phrase("Other meeting", startingAtUS: 2_000_000),
                                              durationUS: 10_000_000, title: "Other Meeting",
                                              start: Self.baseStart.addingTimeInterval(7200))
        let otherCard = RecordingNote.id(otherRec)

        // 1. Unmatched quote (text not in recording)
        let pMissing = try rig.db.createPromise(.init(title: "Not in transcript", direction: .owe, personName: "Max Reed",
                                                      cardID: rig.cardID, quote: "words never spoken here", quoteAt: 40)).promise
        // 2. Multiple matches, quoteAt = 41 (within 2 s of second match at 40 s!) -> unambiguous, moves to Part 2!
        let pWithin2s = try rig.db.createPromise(.init(title: "Within 2s", direction: .owe, personName: "Max Reed",
                                                       cardID: rig.cardID, quote: "ship the build", quoteAt: 41)).promise
        // 3. Multiple matches, quoteAt = 30 (outside 2 s of both 10 s and 40 s; closest is 40 s) -> ambiguous, stays in Part 1!
        let pOutside2s = try rig.db.createPromise(.init(title: "Outside 2s", direction: .owe, personName: "Max Reed",
                                                        cardID: rig.cardID, quote: "ship the build", quoteAt: 30)).promise
        // 4. Card changed before split: source remains Release Call, card stays Other Meeting!
        let pMoved = try rig.db.createPromise(.init(title: "Moved card", direction: .owe, personName: "Max Reed",
                                                    cardID: rig.cardID, quote: "unique phrase here", quoteAt: 45)).promise
        try await rig.db.migratePromiseQuoteSources(using: rig.store)
        try rig.db.updatePromise(pMoved.id, PromiseChanges(meeting: .set(otherCard)))

        // Split at 25 s: Match 1 (10 s) in Part 1, Match 2 (40 s -> 15 s) and unique (45 s -> 20 s) in Part 2.
        let part2 = try await rig.controller.editRecording(rig.recordingID, .split(at: 25_000_000))
        let card2 = RecordingNote.id(part2)

        XCTAssertEqual(try rig.db.promise(pMissing.id)?.promise.cardID, rig.cardID)
        XCTAssertEqual(try rig.db.promise(pMissing.id)?.promise.quoteAt, 40)
        XCTAssertEqual(try rig.db.promise(pWithin2s.id)?.promise.cardID, card2)
        XCTAssertEqual(try rig.db.promise(pWithin2s.id)?.promise.quoteAt, 15)
        XCTAssertEqual(try rig.db.promise(pOutside2s.id)?.promise.cardID, rig.cardID, "Ambiguous quote outside 2s stays in Part 1")
        XCTAssertEqual(try rig.db.promise(pMoved.id)?.promise.cardID, otherCard, "Changed card is never overwritten by split")

        // Trimming Part 2 where "unique phrase here" lives hides pMoved's quote even though pMoved's card is Other Meeting!
        _ = try await rig.controller.editRecording(part2, .trim(.after, at: 18_000_000), now: Self.clock)
        XCTAssertEqual(try rig.db.promise(pMoved.id)?.promise.quoteState.rawState, "cut")
        XCTAssertEqual(try rig.db.promise(pMoved.id)?.promise.cardID, otherCard)
    }

    // MARK: - MCP Ambiguous Quote Checks

    func testMCPAmbiguousQuoteWithoutTimestampOnlyHidesOnChosenOccurrence() async throws {
        let words = phrase("send the invoice", startingAtUS: 5_000_000)
            + phrase("Middle talk stays here", startingAtUS: 15_000_000)
            + phrase("send the invoice", startingAtUS: 25_000_000)
        let rig = try await makeRig(words: words, durationUS: 35_000_000, title: "Billing Sync")
        let task = try await launch(rig)
        defer { task.cancel() }

        let p = try rig.db.createPromise(.init(title: "Invoice", direction: .owe, personName: "Tess Ward",
                                               cardID: rig.cardID, quote: "send the invoice", quoteAt: nil)).promise

        // Trim the OTHER occurrence (second match at 25 s) -> must NOT hide quote!
        _ = try await rig.controller.editRecording(rig.recordingID, .trim(.after, at: 20_000_000), now: Self.clock)
        let afterOther = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(afterOther["quoteState"] as? String, "visible")
        XCTAssertEqual(afterOther["quote"] as? String, "send the invoice")

        // Trim the CHOSEN occurrence (first match at 5 s) -> hides quote!
        let chosenPiece = try await rig.controller.editRecording(rig.recordingID, .trim(.before, at: 10_000_000), now: Self.clock)
        let afterChosen = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(afterChosen["quoteState"] as? String, "cut")
        XCTAssertNotNil(afterChosen["restoreUntil"])
        XCTAssertNil(afterChosen["quote"])
        XCTAssertFalse(try MCPJSON.string(afterChosen).contains("send the invoice"))

        // Restore chosen piece -> visible again!
        try await rig.controller.editRecording(rig.recordingID, .restore(chosenPiece), now: Self.clock.addingTimeInterval(60))
        let afterRestore = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(afterRestore["quoteState"] as? String, "visible")
        XCTAssertEqual(afterRestore["quote"] as? String, "send the invoice")

        // Cut again and expire -> deleted without text!
        _ = try await rig.controller.editRecording(rig.recordingID, .trim(.before, at: 10_000_000), now: Self.clock)
        try await rig.controller.expireRecordingPieces(in: rig.store, now: Self.clock.addingTimeInterval(31 * 86_400))
        let afterErase = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(afterErase["quoteState"] as? String, "deleted")
        XCTAssertNil(afterErase["quote"])
        XCTAssertNil(afterErase["restoreUntil"])
    }

    func testMCPAmbiguousQuoteBothMatchesInSecondPartPromiseStaysInFirst() async throws {
        // Part 1 (0..8s) has NO match; BOTH matches of "confirm the schedule" are in Part 2 (12s and 30s).
        let words = phrase("Part one intro speech", startingAtUS: 2_000_000)
            + phrase("confirm the schedule", startingAtUS: 12_000_000)
            + phrase("Part two middle speech", startingAtUS: 20_000_000)
            + phrase("confirm the schedule", startingAtUS: 30_000_000)
        let rig = try await makeRig(words: words, durationUS: 38_000_000, title: "Planning Call")
        let task = try await launch(rig)
        defer { task.cancel() }

        let p = try rig.db.createPromise(.init(title: "Schedule", direction: .owe, personName: "Eli Moss",
                                               cardID: rig.cardID, quote: "confirm the schedule", quoteAt: nil)).promise

        // Split at 8 s: promise stays in Part 1, source becomes first match on original timeline (now at 4 s in Part 2).
        let part2 = try await rig.controller.editRecording(rig.recordingID, .split(at: 8_000_000))
        let afterSplit = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual((afterSplit["meeting"] as? [String: Any])?["id"] as? String, rig.cardID.uuidString)
        XCTAssertEqual(afterSplit["quoteState"] as? String, "visible")
        XCTAssertEqual(afterSplit["quote"] as? String, "confirm the schedule")

        // Trim the SECOND (non-chosen) match in Part 2 (at 22 s in Part 2) -> does NOT hide!
        _ = try await rig.controller.editRecording(part2, .trim(.after, at: 18_000_000), now: Self.clock)
        let afterOther = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(afterOther["quoteState"] as? String, "visible")
        XCTAssertEqual(afterOther["quote"] as? String, "confirm the schedule")

        // Trim the FIRST (chosen) match in Part 2 (at 4 s in Part 2) -> HIDES!
        let chosenPiece = try await rig.controller.editRecording(part2, .trim(.before, at: 8_000_000), now: Self.clock)
        let afterChosen = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(afterChosen["quoteState"] as? String, "cut")
        XCTAssertNotNil(afterChosen["restoreUntil"])
        XCTAssertNil(afterChosen["quote"])
        XCTAssertFalse(try MCPJSON.string(afterChosen).contains("confirm the schedule"))

        // Restore chosen piece -> visible again!
        try await rig.controller.editRecording(part2, .restore(chosenPiece), now: Self.clock.addingTimeInterval(120))
        let afterRestore = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(afterRestore["quoteState"] as? String, "visible")
        XCTAssertEqual(afterRestore["quote"] as? String, "confirm the schedule")

        // Cut chosen piece again and expire -> deleted permanently!
        _ = try await rig.controller.editRecording(part2, .trim(.before, at: 8_000_000), now: Self.clock)
        try await rig.controller.expireRecordingPieces(in: rig.store, now: Self.clock.addingTimeInterval(31 * 86_400))
        let afterDelete = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(afterDelete["quoteState"] as? String, "deleted")
        XCTAssertNil(afterDelete["quote"])
    }

    // MARK: - Pre-Commit Rejection

    func testQuoteTransferFailureRejectsSplitAndTrimWithoutChangingMeeting() async throws {
        let words = phrase("First part hello", startingAtUS: 2_000_000)
            + phrase("Second part promise quote", startingAtUS: 12_000_000)
        let rig = try await makeRig(words: words, durationUS: 20_000_000, title: "Atomic Check")
        let task = try await launch(rig)
        defer { task.cancel() }

        try await rig.db.setSummary(id: rig.cardID, markdown: "Must stay intact")
        let p = try rig.db.createPromise(.init(title: "Verify transfer", direction: .owe, personName: "Dana Cole",
                                               cardID: rig.cardID, quote: "Second part promise quote", quoteAt: 12)).promise
        try await rig.db.migratePromiseQuoteSources(using: rig.store)

        // Corrupt the stored quote source startUS so the quote cannot be verified in the resulting part's scale.
        try await rig.db.writer.write { db in
            try db.execute(sql: "UPDATE promiseQuoteSources SET startUS = 15000000 WHERE ownerKind = 'promise' AND ownerID = ?",
                           arguments: [p.id.uuidString])
        }

        // Split must fail and roll back both Meet and the engine.
        do {
            _ = try await rig.controller.editRecording(rig.recordingID, .split(at: 8_000_000))
            XCTFail("Split must reject untransferable quote")
        } catch {
            XCTAssertEqual(rig.controller.problem, MeetingRecording.rejectedEdit)
        }
        XCTAssertEqual(try rig.db.notes().count, 1)
        XCTAssertEqual(try rig.db.summary(rig.cardID)?.body, "Must stay intact")
        XCTAssertEqual(try rig.db.promise(p.id)?.promise.cardID, rig.cardID)
        XCTAssertEqual(try rig.db.promise(p.id)?.promise.quote, "Second part promise quote")
        XCTAssertFalse(try rig.db.editLocked(rig.cardID))
        let pendingAfterSplit = try await rig.store.pendingSplit()
        XCTAssertNil(pendingAfterSplit)

        // Trim must also fail and roll back both Meet and the engine.
        do {
            _ = try await rig.controller.editRecording(rig.recordingID, .trim(.after, at: 8_000_000), now: Self.clock)
            XCTFail("Trim must reject untransferable quote")
        } catch {
            XCTAssertEqual(rig.controller.problem, MeetingRecording.rejectedEdit)
        }
        XCTAssertEqual(try rig.db.notes().count, 1)
        XCTAssertEqual(try rig.db.summary(rig.cardID)?.body, "Must stay intact")
        XCTAssertEqual(try rig.db.promise(p.id)?.promise.quoteState, .visible)
        let remainingPieces = try await rig.store.cutPieces(rig.recordingID)
        XCTAssertEqual(remainingPieces.count, 0)
    }

    // MARK: - Migration from v25

    func testMigrationFromV25PreservesAllPromisesAndNeverMovesCards() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "w269-mig-" + UUID().uuidString)
        addTeardownBlock { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let whisprDir = root.appending(path: "Whispr")
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: whisprDir))
        let recorder = try await store.createRecording()
        let recID = recorder.id
        for ch in [Channel.mic, .remote] {
            _ = try await recorder.accept(Array(repeating: 20, count: 24_000), channel: ch, startUS: 0)
        }
        _ = try await recorder.close(endUS: 1_000_000)
        try populateWords(phrase("We will send the draft", startingAtUS: 100_000, stepUS: 80_000)
                          + phrase("repeat text", startingAtUS: 600_000, stepUS: 60_000)
                          + phrase("repeat text", startingAtUS: 800_000, stepUS: 60_000),
                          durationUS: 1_000_000, voiceNames: [7: "Robin Dale"], in: store, meetingID: recID)

        let dbFile = root.appending(path: "meet.sqlite")
        let oldPool = try DatabasePool(path: dbFile.path)
        try MeetDatabase.migrator.migrate(oldPool, upTo: "v25-recording-edits")
        let noteID = RecordingNote.id(recID)
        let plaudID = MeetDatabase.noteID(for: "plaud-legacy-1")
        let pMatched = UUID(), pAmbig = UUID(), pMissing = UUID(), pPlaud = UUID(), pNoQuote = UUID()
        let stamp = MeetDatabase.timestamp(Self.baseStart)
        try await oldPool.write { db in
            try db.execute(sql: "INSERT INTO notes(id, plaudID, title, start, durationSeconds, transcriptStatus, transcript) VALUES (?, ?, 'Whispr Call', ?, 1, 'ready', 'text')",
                           arguments: [noteID.uuidString, RecordingNote.source(recID), stamp])
            try db.execute(sql: "INSERT INTO notes(id, plaudID, title, start, durationSeconds, transcriptStatus, transcript) VALUES (?, 'plaud-legacy-1', 'Plaud Call', ?, 10, 'ready', 'text')",
                           arguments: [plaudID.uuidString, stamp])
            for (pid, title, card, quote, at) in [
                (pMatched, "Matched", noteID, "We will send the draft", 0 as Int?),
                (pAmbig, "Ambiguous", noteID, "repeat text", nil as Int?),
                (pMissing, "Not found", noteID, "absent quote text", 0 as Int?),
                (pPlaud, "Plaud quote", plaudID, "We will send the draft", 0 as Int?),
                (pNoQuote, "No quote", noteID, "", nil as Int?),
            ] {
                try db.execute(sql: """
                    INSERT INTO promises(id, title, description, status, direction, personID, personName, dueDate, dueText,
                                         cardID, quote, quoteAt, quoteSpeaker, closedAt, createdAt, updatedAt)
                    VALUES (?, ?, '', 'todo', 'owe', NULL, 'Robin Dale', '', '', ?, ?, ?, '', NULL, ?, ?)
                    """, arguments: [pid.uuidString, title, card.uuidString, quote, at, stamp, stamp])
                try db.execute(sql: """
                    INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                    VALUES (?, 'created', '', '', '', 'todo', ?, ?, ?, '', '', '', ?)
                    """, arguments: [pid.uuidString, card.uuidString, quote, at, stamp])
            }
        }
        try oldPool.close()

        // Open with v26 migrator and run backfill migration.
        let db = try MeetDatabase(url: dbFile)
        try await db.migratePromiseQuoteSources(using: store)

        let all = try db.promises()
        XCTAssertEqual(Set(all.map(\.id)), [pMatched, pAmbig, pMissing, pPlaud, pNoQuote])
        XCTAssertEqual(try db.promise(pMatched)?.promise.cardID, noteID)
        XCTAssertEqual(try db.promise(pAmbig)?.promise.cardID, noteID)
        XCTAssertEqual(try db.promise(pMissing)?.promise.cardID, noteID)
        XCTAssertEqual(try db.promise(pPlaud)?.promise.cardID, plaudID)
        XCTAssertEqual(try db.promise(pNoQuote)?.promise.cardID, noteID)

        // Verify resolved source rows.
        try await db.writer.read { db in
            let matchedRow = try XCTUnwrap(try Row.fetchOne(db, sql: "SELECT * FROM promiseQuoteSources WHERE ownerKind='promise' AND ownerID=?", arguments: [pMatched.uuidString]))
            XCTAssertEqual(matchedRow["recordingID"] as String?, recID.uuidString)
            XCTAssertEqual(matchedRow["startUS"] as Int64?, 100_000)
            XCTAssertEqual(matchedRow["ambiguous"] as Bool?, false)

            let ambigRow = try XCTUnwrap(try Row.fetchOne(db, sql: "SELECT * FROM promiseQuoteSources WHERE ownerKind='promise' AND ownerID=?", arguments: [pAmbig.uuidString]))
            XCTAssertEqual(ambigRow["recordingID"] as String?, recID.uuidString)
            XCTAssertEqual(ambigRow["startUS"] as Int64?, 600_000)
            XCTAssertEqual(ambigRow["ambiguous"] as Bool?, true)

            let missingRow = try XCTUnwrap(try Row.fetchOne(db, sql: "SELECT * FROM promiseQuoteSources WHERE ownerKind='promise' AND ownerID=?", arguments: [pMissing.uuidString]))
            XCTAssertNil(missingRow["recordingID"] as String?)

            XCTAssertNil(try Row.fetchOne(db, sql: "SELECT * FROM promiseQuoteSources WHERE ownerKind='promise' AND ownerID=?", arguments: [pPlaud.uuidString]))
        }
        try await store.close()
        try db.writer.close()
    }

    // MARK: - Screens 12 & 13

    func testScreens12And13QuotesAndRendering() throws {
        let storedModel = PromisesPreview.cutFragmentModel(deleted: false)
        let storedPromise = try XCTUnwrap(storedModel.selectedPromise)
        let storedQuote = try XCTUnwrap(storedModel.quote(storedPromise))
        XCTAssertEqual(storedQuote.cutHeadline, "Fragment cut in “12-17 Рабочая встреча: Обзор проекта Quarry”")
        XCTAssertEqual(storedQuote.cutDetail, "Restore until Jan 17")

        let deletedModel = PromisesPreview.cutFragmentModel(deleted: true)
        let deletedPromise = try XCTUnwrap(deletedModel.selectedPromise)
        let deletedQuote = try XCTUnwrap(deletedModel.quote(deletedPromise))
        XCTAssertEqual(deletedQuote.cutHeadline, "Fragment cut in “12-17 Рабочая встреча: Обзор проекта Quarry”")
        XCTAssertEqual(deletedQuote.cutDetail, "Deleted Jan 17")

        // Render both promise pages in a real NSHostingView to verify layout & typography visually.
        let dumpDir = ProcessInfo.processInfo.environment["W269_SCREEN_OUT"]
        for (name, model, promise) in [("12-rendered.png", storedModel, storedPromise),
                                       ("13-rendered.png", deletedModel, deletedPromise)] {
            let view = PromisePageScreen(promises: model, promise: promise)
                .frame(width: 1224, height: 900)
                .background(MeetColor.bgMain.color)
                .environment(\.colorScheme, .light)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: .aqua)
            host.frame = NSRect(x: 0, y: 0, width: 1224, height: 900)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            MeetUITestHelpers.drain(0.05)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            window.close()
            if let dumpDir, let png = rep.representation(using: .png, properties: [:]) {
                try png.write(to: URL(fileURLWithPath: dumpDir).appending(path: name))
            }
        }
    }

    // MARK: - Additional edge cases

    /// An open promise page refreshes its history when only another meeting's proof or mention changes.
    func testOpenPromisePageRefreshesCutProofAndMentionWithoutReopening() async throws {
        let rig = try await makeRig(words: phrase("Let us deliver the quarterly report", startingAtUS: 10 * 1_000_000),
                                    durationUS: 30 * 1_000_000, title: "Meeting Alpha")
        let task = try await launch(rig)
        defer { task.cancel() }
        let wordsB = phrase("Yes I uploaded the quarterly report yesterday", startingAtUS: 10 * 1_000_000)
            + phrase("Mentioned the quarterly report again here", startingAtUS: 15 * 1_000_000)
            + phrase("Unrelated ending of meeting beta", startingAtUS: 30 * 1_000_000)
        let recB = try await addRecording(to: rig, words: wordsB, durationUS: 40 * 1_000_000,
                                          title: "Meeting Beta", start: Self.baseStart.addingTimeInterval(3600))
        let p = try rig.db.createPromise(.init(title: "Deliver quarterly report", direction: .owe, personName: "Owen Gray",
                                               cardID: rig.cardID, quote: "Let us deliver the quarterly report", quoteAt: 10)).promise
        _ = try rig.db.mentionPromise(p.id, cardID: recB.cardID, quote: "Mentioned the quarterly report again here", at: 15, by: .agent("Dot"))
        _ = try rig.db.setPromiseStatus(p.id, .done,
                                        proof: PromiseProof(cardID: recB.cardID, quote: "Yes I uploaded the quarterly report yesterday", at: 10),
                                        by: .agent("Dot"))

        // The page is open (history cached) before the trim.
        let ui = PromisesModel(store: DatabasePromisesStore(database: rig.db, now: { Self.clock }), timeZone: .gmt, now: { Self.clock })
        try await RecordingEditTests.wait { ui.isLoaded }
        func proof() -> PromiseQuote? { ui.store.promise(id: p.id).flatMap { ui.closure($0)?.proof } }
        func mention() -> PromiseQuote? { ui.store.promise(id: p.id).flatMap { promise in ui.activity(promise).first { $0.quote != nil }?.quote } }
        XCTAssertEqual(proof()?.state, .visible)
        XCTAssertEqual(mention()?.state, .visible)

        let piece = try await rig.controller.editRecording(recB, .trim(.before, at: 25 * 1_000_000), now: Self.clock)
        try await RecordingEditTests.wait { proof()?.state.rawState == "cut" && mention()?.state.rawState == "cut" }
        XCTAssertEqual(proof()?.text, "")
        XCTAssertEqual(mention()?.cutHeadline, "Fragment cut in “Meeting Beta”")

        try await rig.controller.editRecording(recB, .restore(piece), now: Self.clock.addingTimeInterval(60))
        try await RecordingEditTests.wait { proof()?.state == .visible && mention()?.state == .visible }
        XCTAssertEqual(proof()?.text, "Yes I uploaded the quarterly report yesterday")
        XCTAssertEqual(mention()?.text, "Mentioned the quarterly report again here")

        _ = try await rig.controller.editRecording(recB, .trim(.before, at: 25 * 1_000_000), now: Self.clock)
        try await rig.controller.expireRecordingPieces(in: rig.store, now: Self.clock.addingTimeInterval(31 * 86_400))
        try await RecordingEditTests.wait { proof()?.state.rawState == "deleted" && mention()?.state.rawState == "deleted" }
    }

    /// A quote copied from a shown line whose words surround another voice's hidden short reply.
    func testQuoteAroundHiddenInterjectionIsTrackedAndCut() async throws {
        let words = [
            SyntheticWord("строим", atUS: 10_000_000, durationUS: 400_000, speaker: 7, newTurn: true),
            SyntheticWord("угу", atUS: 10_450_000, durationUS: 130_000, speaker: 8, newTurn: true),
            SyntheticWord("синий", atUS: 10_600_000, durationUS: 220_000, speaker: 7, newTurn: true),
            SyntheticWord("мост", atUS: 10_900_000, durationUS: 200_000, speaker: 7),
        ] + phrase("Later words stay here", startingAtUS: 20_000_000, speaker: 7)
        let rig = try await makeRig(words: words, durationUS: 30_000_000, title: "Bridge Sync", voiceNames: [7: "Iris Lane", 8: "Morgan Reid"])
        let task = try await launch(rig)
        defer { task.cancel() }

        // The agent may save it: the shown line reads «строим синий мост».
        let p = try rig.db.createPromise(.init(title: "Build the bridge", direction: .owe, personName: "Iris Lane",
                                               cardID: rig.cardID, quote: "строим синий мост", quoteAt: 10), by: .agent("Dot")).promise
        try await rig.db.migratePromiseQuoteSources(using: rig.store)
        try await rig.db.writer.read { db in
            let row = try XCTUnwrap(try Row.fetchOne(db, sql: "SELECT * FROM promiseQuoteSources WHERE ownerKind='promise' AND ownerID=?",
                                                     arguments: [p.id.uuidString]))
            XCTAssertEqual(row["recordingID"] as String?, rig.recordingID.uuidString)
            XCTAssertEqual(row["startUS"] as Int64?, 10_000_000)
            XCTAssertEqual(row["wordCount"] as Int?, 3)
        }

        let piece = try await rig.controller.editRecording(rig.recordingID, .trim(.before, at: 15_000_000), now: Self.clock)
        let cut = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(cut["quoteState"] as? String, "cut")
        XCTAssertNil(cut["quote"])
        XCTAssertFalse(try MCPJSON.string(cut).contains("синий"))

        try await rig.controller.editRecording(rig.recordingID, .restore(piece), now: Self.clock.addingTimeInterval(60))
        let back = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(back["quoteState"] as? String, "visible")
        XCTAssertEqual(back["quote"] as? String, "строим синий мост")
        XCTAssertEqual(back["at"] as? Int, 10)
    }

    /// Another voice's visible «да» splits the shown line, so a quote of either part keeps its source.
    func testQuoteNextToAVisibleAnswerIsTrackedAndCut() async throws {
        let words = [
            SyntheticWord("строим", atUS: 10_000_000, durationUS: 400_000, speaker: 7, newTurn: true),
            SyntheticWord("да", atUS: 10_450_000, durationUS: 130_000, speaker: 8, newTurn: true),
            SyntheticWord("синий", atUS: 10_600_000, durationUS: 220_000, speaker: 7, newTurn: true),
            SyntheticWord("мост", atUS: 10_900_000, durationUS: 200_000, speaker: 7),
        ] + phrase("Later words stay here", startingAtUS: 20_000_000, speaker: 7)
        let rig = try await makeRig(words: words, durationUS: 30_000_000, title: "Bridge Sync", voiceNames: [7: "Iris Lane", 8: "Morgan Reid"])
        let task = try await launch(rig)
        defer { task.cancel() }

        let transcript = try await rig.controller.transcript(for: rig.recordingID)
        XCTAssertEqual(Array(transcript.lines.map(\.turn.text).prefix(3)), ["строим", "да", "синий мост"])
        let p = try rig.db.createPromise(.init(title: "Build the bridge", direction: .owe, personName: "Iris Lane",
                                               cardID: rig.cardID, quote: "синий мост", quoteAt: 10), by: .agent("Dot")).promise
        try await rig.db.migratePromiseQuoteSources(using: rig.store)
        try await rig.db.writer.read { db in
            let row = try XCTUnwrap(try Row.fetchOne(db, sql: "SELECT * FROM promiseQuoteSources WHERE ownerKind='promise' AND ownerID=?",
                                                     arguments: [p.id.uuidString]))
            XCTAssertEqual(row["recordingID"] as String?, rig.recordingID.uuidString)
            XCTAssertEqual(row["startUS"] as Int64?, 10_600_000)
            XCTAssertEqual(row["wordCount"] as Int?, 2)
        }

        _ = try await rig.controller.editRecording(rig.recordingID, .trim(.before, at: 15_000_000), now: Self.clock)
        let cut = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(cut["quoteState"] as? String, "cut")
        XCTAssertFalse(try MCPJSON.string(cut).contains("синий"))
    }

    /// A piece trimmed before quote sources existed: its quote is still in the promise row.
    func testLegacyPieceTrimmedBeforeQuoteSourcesHidesRestoresAndErasesQuote() async throws {
        let secret = "UniqueGarnetLegacyQuote"
        let rig = try await makeRig(words: phrase(secret + " words", startingAtUS: 10_000_000)
                                    + phrase("Kept tail words", startingAtUS: 25_000_000),
                                    durationUS: 30_000_000, title: "Legacy Trim")
        let task = try await launch(rig)
        defer { task.cancel() }
        let p = try rig.db.createPromise(.init(title: "Legacy promise", direction: .owe, personName: "Clara Bell",
                                               cardID: rig.cardID, quote: secret + " words", quoteAt: 10)).promise
        let piece = try await rig.controller.editRecording(rig.recordingID, .trim(.before, at: 20_000_000), now: Self.clock)

        // Back to the v25 shape: text in the promise and its history, no source or cut rows.
        try await rig.db.writer.write { db in
            try db.execute(sql: "DELETE FROM recordingCutQuotes")
            try db.execute(sql: "DELETE FROM promiseQuoteSources")
            try db.execute(sql: "UPDATE promises SET quote=?, quoteAt=10 WHERE id=?", arguments: [secret + " words", p.id.uuidString])
            try db.execute(sql: "UPDATE promiseEvents SET quote=?, quoteAt=10 WHERE promiseID=? AND kind='created'",
                           arguments: [secret + " words", p.id.uuidString])
        }
        XCTAssertEqual(try rig.agent.call("get_promise", ["id": p.id.uuidString])["quoteState"] as? String, "visible")

        try await rig.db.migratePromiseQuoteSources(using: rig.store)
        let cut = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(cut["quoteState"] as? String, "cut")
        XCTAssertEqual(cut["restoreUntil"] as? String, MeetDatabase.timestamp(Self.clock.addingTimeInterval(30 * 86_400)))
        XCTAssertFalse(try MCPJSON.string(cut).contains(secret))
        XCTAssertEqual(try rig.db.promise(p.id)?.promise.cardID, rig.cardID)

        try await rig.controller.editRecording(rig.recordingID, .restore(piece), now: Self.clock.addingTimeInterval(60))
        let back = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(back["quoteState"] as? String, "visible")
        XCTAssertEqual(back["quote"] as? String, secret + " words")
        XCTAssertEqual(back["at"] as? Int, 10)

        _ = try await rig.controller.editRecording(rig.recordingID, .trim(.before, at: 20_000_000), now: Self.clock)
        try await rig.controller.expireRecordingPieces(in: rig.store, now: Self.clock.addingTimeInterval(31 * 86_400))
        let erased = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(erased["quoteState"] as? String, "deleted")
        XCTAssertFalse(try MCPJSON.string(erased).contains(secret))
    }

    /// Deleting a promise while its quote is cut still scrubs that quote from standalone copies when the piece is erased.
    func testDeletedPromiseQuoteIsScrubbedFromBackupWhenPieceErased() async throws {
        let secret = "UniqueOnyxDeletedPromiseQuote"
        let rig = try await makeRig(words: phrase(secret, startingAtUS: 2_000_000) + phrase("Kept tail words", startingAtUS: 10_000_000),
                                    durationUS: 15_000_000, title: "Deleted Promise Call")
        let task = try await launch(rig)
        defer { task.cancel() }
        let p = try rig.db.createPromise(.init(title: "Soon deleted", direction: .owe, personName: "Clara Bell",
                                               cardID: rig.cardID, quote: secret, quoteAt: 2)).promise
        let backup = rig.root.appending(path: "meet.sqlite.before-v26-promise-quote-sources-" + UUID().uuidString)
        let copy = try DatabaseQueue(path: backup.path)
        try rig.db.writer.backup(to: copy)
        try copy.close()

        _ = try await rig.controller.editRecording(rig.recordingID, .trim(.before, at: 6_000_000), now: Self.clock)
        try rig.db.deletePromise(p.id)
        try await rig.controller.expireRecordingPieces(in: rig.store, now: Self.clock.addingTimeInterval(30 * 86_400 + 1))

        for file in [rig.dbFile, backup] {
            let bytes = try Data(contentsOf: file)
            XCTAssertNil(bytes.range(of: Data(secret.utf8)), "Deleted promise quote leaked in \(file.lastPathComponent)")
        }
    }

    /// A quote whose meeting was deleted never binds to another meeting that says the same words.
    func testQuoteOfDeletedMeetingNeverRebindsToItsNewCard() async throws {
        let rig = try await makeRig(words: phrase("I will send it tomorrow", startingAtUS: 2_000_000), durationUS: 10_000_000, title: "Meeting A")
        let task = try await launch(rig)
        defer { task.cancel() }
        let recB = try await addRecording(to: rig, words: phrase("I will send it tomorrow", startingAtUS: 2_000_000)
                                          + phrase("Later words in meeting b", startingAtUS: 10_000_000),
                                          durationUS: 15_000_000, title: "Meeting B", start: Self.baseStart.addingTimeInterval(600))
        // With a stored source, and without one (created and moved before any pass).
        let resolved = try rig.db.createPromise(.init(title: "Resolved first", direction: .owe, personName: "Sam Vale",
                                                      cardID: rig.cardID, quote: "I will send it tomorrow", quoteAt: 2)).promise
        try await rig.db.migratePromiseQuoteSources(using: rig.store)
        let unresolved = try rig.db.createPromise(.init(title: "Never resolved", direction: .owe, personName: "Sam Vale",
                                                        cardID: rig.cardID, quote: "I will send it tomorrow", quoteAt: 2)).promise
        for id in [resolved.id, unresolved.id] { try rig.db.updatePromise(id, PromiseChanges(meeting: .set(recB.cardID))) }
        try await rig.controller.delete(rig.recordingID, at: Self.clock)

        _ = try await rig.controller.editRecording(recB, .trim(.before, at: 6_000_000), now: Self.clock)
        try await rig.controller.expireRecordingPieces(in: rig.store, now: Self.clock.addingTimeInterval(31 * 86_400))
        for id in [resolved.id, unresolved.id] {
            let got = try rig.agent.call("get_promise", ["id": id.uuidString])
            XCTAssertEqual(got["quoteState"] as? String, "visible")
            XCTAssertEqual(got["quote"] as? String, "I will send it tomorrow")
            XCTAssertEqual((got["meeting"] as? [String: Any])?["id"] as? String, recB.cardID.uuidString)
        }
    }

    /// Replaying the same mention while its quote is cut adds nothing.
    func testReplayedMentionWhileCutAddsNoVisibleCopy() async throws {
        let rig = try await makeRig(words: phrase("Promise said in meeting one", startingAtUS: 2_000_000), durationUS: 10_000_000, title: "Meeting One")
        let task = try await launch(rig)
        defer { task.cancel() }
        let recB = try await addRecording(to: rig, words: phrase("Mentioned again in meeting two", startingAtUS: 2_000_000)
                                          + phrase("Later words in meeting two", startingAtUS: 10_000_000),
                                          durationUS: 15_000_000, title: "Meeting Two", start: Self.baseStart.addingTimeInterval(600))
        let p = try rig.db.createPromise(.init(title: "Replay", direction: .owe, personName: "Sam Vale",
                                               cardID: rig.cardID, quote: "Promise said in meeting one", quoteAt: 2)).promise
        _ = try rig.db.mentionPromise(p.id, cardID: recB.cardID, quote: "Mentioned again in meeting two", at: 2, by: .agent("Dot"))
        _ = try await rig.controller.editRecording(recB, .trim(.before, at: 6_000_000), now: Self.clock)
        _ = try rig.db.mentionPromise(p.id, cardID: recB.cardID, quote: "Mentioned again in meeting two", at: 2, by: .agent("Dot"))

        let events = try XCTUnwrap(try rig.agent.call("get_promise", ["id": p.id.uuidString])["events"] as? [[String: Any]])
        let mentions = events.filter { $0["kind"] as? String == "mention" }
        XCTAssertEqual(mentions.count, 1)
        XCTAssertEqual(mentions.first?["quoteState"] as? String, "cut")
    }

    /// Trimming exactly at a quote's first word and restoring keeps the second it was saved with.
    func testHeadTrimAtQuoteWordAndRestoreKeepsQuoteSecond() async throws {
        var words: [SyntheticWord] = [SyntheticWord("Opening", atUS: 10_000_000, newTurn: true),
                                      SyntheticWord("words", atUS: 11_000_000)]
        for (index, text) in ["deliver", "the", "final", "blueprint"].enumerated() {
            words.append(SyntheticWord(text, atUS: 12_000_000 + Int64(index) * 400_000))
        }
        words += phrase("Later talk", startingAtUS: 20_000_000)
        let rig = try await makeRig(words: words, durationUS: 30_000_000, title: "Word Time")
        let task = try await launch(rig)
        defer { task.cancel() }
        let p = try rig.db.createPromise(.init(title: "Word second", direction: .owe, personName: "Jude Fox",
                                               cardID: rig.cardID, quote: "deliver the final blueprint", quoteAt: 12)).promise
        let piece = try await rig.controller.editRecording(rig.recordingID, .trim(.before, at: 12_000_000), now: Self.clock)
        XCTAssertEqual(try rig.db.promise(p.id)?.promise.quoteAt, 0)
        try await rig.controller.editRecording(rig.recordingID, .restore(piece), now: Self.clock.addingTimeInterval(60))
        XCTAssertEqual(try rig.db.promise(p.id)?.promise.quoteAt, 12)
    }

    // MARK: - Additional regressions

    /// Puts a promise back in the v25 shape: text and second in the promise and its history, no source or cut rows.
    private func resetToV25(_ rig: Rig, promise: UUID, quote: String, quoteAt: Int) async throws {
        try await rig.db.writer.write { db in
            try db.execute(sql: "DELETE FROM recordingCutQuotes")
            try db.execute(sql: "DELETE FROM promiseQuoteSources")
            try db.execute(sql: "UPDATE promises SET quote=?, quoteAt=? WHERE id=?", arguments: [quote, quoteAt, promise.uuidString])
            try db.execute(sql: "UPDATE promiseEvents SET quote=?, quoteAt=? WHERE promiseID=? AND kind='created'",
                           arguments: [quote, quoteAt, promise.uuidString])
        }
    }

    /// v25 quote said at 10 s and again at 50 s, the first 20 s trimmed before the update: the quote is
    /// its own cut occurrence, not the live repeat, so it hides and is erased with the piece.
    func testLegacyQuoteRepeatedLaterIsCutWithItsOwnPiece() async throws {
        let quote = "pledge the garnet estimate"
        let rig = try await makeRig(words: phrase(quote, startingAtUS: 10_000_000)
                                    + phrase("Filler words here", startingAtUS: 30_000_000)
                                    + phrase(quote, startingAtUS: 50_000_000),
                                    durationUS: 60_000_000, title: "Repeat Call")
        let task = try await launch(rig)
        defer { task.cancel() }
        let p = try rig.db.createPromise(.init(title: "Repeat", direction: .owe, personName: "Clara Bell",
                                               cardID: rig.cardID, quote: quote, quoteAt: 10)).promise
        _ = try await rig.controller.editRecording(rig.recordingID, .trim(.before, at: 20_000_000), now: Self.clock)
        try await resetToV25(rig, promise: p.id, quote: quote, quoteAt: 10)

        try await rig.db.migratePromiseQuoteSources(using: rig.store)
        let cut = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(cut["quoteState"] as? String, "cut")
        XCTAssertFalse(try MCPJSON.string(cut).contains("garnet"))

        try await rig.controller.expireRecordingPieces(in: rig.store, now: Self.clock.addingTimeInterval(31 * 86_400))
        let erased = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(erased["quoteState"] as? String, "deleted")
        XCTAssertFalse(try MCPJSON.string(erased).contains("garnet"))
    }

    /// A v25 quote that starts before a head trim and ends after it belongs to its first word: cut, then restored whole.
    func testLegacyQuoteAcrossHeadTrimIsCutAndRestoredWhole() async throws {
        let quote = "UniqueCobaltBoundary quote crosses here"
        let rig = try await makeRig(words: phrase("Opening chat", startingAtUS: 2_000_000)
                                    + phrase(quote, startingAtUS: 18_800_000)
                                    + phrase("Kept tail words", startingAtUS: 25_000_000),
                                    durationUS: 30_000_000, title: "Boundary Call")
        let task = try await launch(rig)
        defer { task.cancel() }
        let p = try rig.db.createPromise(.init(title: "Boundary", direction: .owe, personName: "Clara Bell",
                                               cardID: rig.cardID, quote: quote, quoteAt: 18)).promise
        let piece = try await rig.controller.editRecording(rig.recordingID, .trim(.before, at: 20_000_000), now: Self.clock)
        try await resetToV25(rig, promise: p.id, quote: quote, quoteAt: 18)

        try await rig.db.migratePromiseQuoteSources(using: rig.store)
        let cut = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(cut["quoteState"] as? String, "cut")
        XCTAssertFalse(try MCPJSON.string(cut).contains("UniqueCobaltBoundary"))

        try await rig.controller.editRecording(rig.recordingID, .restore(piece), now: Self.clock.addingTimeInterval(60))
        let back = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(back["quoteState"] as? String, "visible")
        XCTAssertEqual(back["quote"] as? String, quote)
        XCTAssertEqual(back["at"] as? Int, 18)
    }

    /// A v25 quote whose tail was trimmed off stays visible on its live words and does not block the next edit.
    func testLegacyQuoteAcrossTailTrimStaysVisibleAndNextEditPasses() async throws {
        let quote = "UniqueAmberTail quote spans end"
        let rig = try await makeRig(words: phrase("Opening chat", startingAtUS: 2_000_000)
                                    + phrase(quote, startingAtUS: 18_800_000),
                                    durationUS: 25_000_000, title: "Tail Call")
        let task = try await launch(rig)
        defer { task.cancel() }
        let p = try rig.db.createPromise(.init(title: "Tail", direction: .owe, personName: "Clara Bell",
                                               cardID: rig.cardID, quote: quote, quoteAt: 18)).promise
        _ = try await rig.controller.editRecording(rig.recordingID, .trim(.after, at: 20_000_000), now: Self.clock)
        try await resetToV25(rig, promise: p.id, quote: quote, quoteAt: 18)

        try await rig.db.migratePromiseQuoteSources(using: rig.store)
        XCTAssertEqual(try rig.agent.call("get_promise", ["id": p.id.uuidString])["quoteState"] as? String, "visible")

        _ = try await rig.controller.editRecording(rig.recordingID, .trim(.before, at: 5_000_000), now: Self.clock)
        let after = try rig.agent.call("get_promise", ["id": p.id.uuidString])
        XCTAssertEqual(after["quoteState"] as? String, "visible")
        XCTAssertEqual(after["quote"] as? String, quote)
    }

    /// A quote saved on a word that opens its line keeps that word's second through a head trim at the word and restore.
    func testQuoteSavedAfterTrimOnLineOpeningWordKeepsWordSecondOnRestore() async throws {
        var words: [SyntheticWord] = [SyntheticWord("Opening", atUS: 10_000_000, newTurn: true),
                                      SyntheticWord("words", atUS: 11_000_000)]
        for (index, text) in ["deliver", "the", "final", "blueprint"].enumerated() {
            words.append(SyntheticWord(text, atUS: 12_000_000 + Int64(index) * 400_000))
        }
        words += phrase("Later talk", startingAtUS: 20_000_000)
        let rig = try await makeRig(words: words, durationUS: 30_000_000, title: "Tie Time")
        let task = try await launch(rig)
        defer { task.cancel() }
        let piece = try await rig.controller.editRecording(rig.recordingID, .trim(.before, at: 12_000_000), now: Self.clock)
        let p = try rig.db.createPromise(.init(title: "Tie second", direction: .owe, personName: "Jude Fox",
                                               cardID: rig.cardID, quote: "deliver the final blueprint", quoteAt: 0)).promise
        try await rig.controller.editRecording(rig.recordingID, .restore(piece), now: Self.clock.addingTimeInterval(60))
        XCTAssertEqual(try rig.db.promise(p.id)?.promise.quoteAt, 12)
    }
}

private extension UUID {
    var cardID: UUID { RecordingNote.id(self) }
}
