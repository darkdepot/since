import Darwin
import Foundation
import GRDB
import XCTest
import WhisprCore
@testable import WhisprMeetings
@testable import MeetKit

/// Undo split joins both parts into the first card with the owner's work from both.
extension PromiseQuoteSourcesTests {
    private func name(of text: String, in transcript: RecordingTranscript) -> String? {
        transcript.lines.first { $0.turn.text.contains(text) }?.name
    }

    func testUndoWithoutTrimReturnsSummaryAndJoinsCardsWithoutDuplicates() async throws {
        let words = phrase("Morning plan review", startingAtUS: 2_000_000, speaker: 7)
            + phrase("I will send the budget sheet", startingAtUS: 10_000_000, speaker: 7)
            + phrase("Second half starts here", startingAtUS: 30_000_000, speaker: 8)
            + phrase("I will share the prototype link", startingAtUS: 40_000_000, speaker: 8)
        let rig = try await makeRig(words: words, durationUS: 60_000_000, title: "Weekly Sync",
                                    voiceNames: [7: "Iris Lane", 8: "Morgan Reid"])
        let task = try await launch(rig)
        defer { task.cancel() }
        let db = rig.db, card = rig.cardID
        let first = CalendarEvent(calendarItemExternalID: "first-event", calendarID: "calendar", title: "Weekly Sync",
                                  start: Self.baseStart, end: Self.baseStart.addingTimeInterval(1800), attendees: [])
        let later = CalendarEvent(calendarItemExternalID: "later-event", calendarID: "calendar", title: "Design Review",
                                  start: Self.baseStart.addingTimeInterval(30), end: Self.baseStart.addingTimeInterval(1800),
                                  attendees: [])
        try await db.link(noteID: card, to: first)
        try db.notesModel.setBody("Note one", for: card)
        try await db.addLink(meeting: card.uuidString, url: "https://example.invalid/spec")
        let shared = try db.createDocument(meeting: card.uuidString, title: "Shared plan", body: "Plan")
        let green = try db.createSpace(name: "Green")
        _ = try db.assignSpace(green.id, toCard: card, by: .owner)
        try await db.setSummary(id: card, markdown: "Old summary")
        let budget = try db.createPromise(.init(title: "Send budget sheet", direction: .owe, personName: "Iris Lane",
                                                cardID: card, quote: "I will send the budget sheet", quoteAt: 10)).promise
        let prototype = try db.createPromise(.init(title: "Share prototype", direction: .owe, personName: "Morgan Reid",
                                                   cardID: card, quote: "I will share the prototype link", quoteAt: 40)).promise

        let second = try await rig.controller.editRecording(rig.recordingID, .split(at: 30_000_000))
        let other = RecordingNote.id(second)
        XCTAssertEqual(try db.promise(prototype.id)?.promise.cardID, other)
        XCTAssertEqual(try db.promise(prototype.id)?.promise.quoteAt, 10)
        try await db.link(noteID: other, to: later)
        try db.updateCard(other, title: "Second part title")
        try db.notesModel.setBody("Note two", for: other)
        try await db.addLink(meeting: other.uuidString, url: "https://example.invalid/spec")
        try await db.addLink(meeting: other.uuidString, url: "https://example.invalid/board")
        _ = try db.attachDocument(shared.id, toMeeting: other.uuidString)
        _ = try db.createDocument(meeting: other.uuidString, title: "Design notes", body: "Shapes")
        let blue = try db.createSpace(name: "Blue")
        _ = try db.assignSpace(blue.id, toCard: other, by: .owner)
        let followUp = try db.createPromise(.init(title: "Book the room", direction: .owe, personName: "Morgan Reid",
                                                  cardID: other)).promise

        try await rig.controller.editRecording(rig.recordingID, .undoSplit)

        XCTAssertEqual(try db.notes().map(\.id), [card])
        XCTAssertEqual(try db.note(card)?.title, "Weekly Sync")
        XCTAssertEqual(try db.note(card)?.durationSeconds, 60)
        XCTAssertEqual(try db.note(card)?.date, Self.baseStart)
        XCTAssertEqual(try db.summary(card)?.body, "Old summary")
        XCTAssertEqual(try db.notesModel.body(for: card), "Note one\n\nNote two")
        XCTAssertEqual(try db.links(for: card).map(\.url).sorted(),
                       ["https://example.invalid/board", "https://example.invalid/spec"])
        XCTAssertEqual(try db.documents(forCard: card).map(\.title), ["Shared plan", "Design notes"])
        XCTAssertEqual(try db.cardSpace(card)?.spaceID, green.id)
        for promise in [budget.id, prototype.id, followUp.id] {
            XCTAssertEqual(try db.promise(promise)?.promise.cardID, card)
            XCTAssertTrue(try db.promiseEvents(promise).allSatisfy { $0.cardID == nil || $0.cardID == card })
        }
        XCTAssertEqual(try db.promise(budget.id)?.promise.quoteAt, 10)
        XCTAssertEqual(try db.promise(prototype.id)?.promise.quoteAt, 40)
        XCTAssertEqual(try db.promise(prototype.id)?.promise.quoteState, .visible)
        // Only the second card's calendar link is gone; both events and the first link stay.
        let snapshot = try db.meetingSnapshot()
        XCTAssertEqual(snapshot.links.map(\.noteID), [card])
        XCTAssertEqual(snapshot.links.map(\.meetingID), [MeetMeeting(event: first).id])
        XCTAssertTrue(snapshot.meetings.contains { $0.id == MeetMeeting(event: later).id })
        let ids = try await rig.store.closedMeetingIDs()
        XCTAssertEqual(ids, [rig.recordingID])
        let text = try await rig.controller.transcript(for: rig.recordingID)
        XCTAssertEqual(name(of: "Second half", in: text), "Morgan Reid")
        XCTAssertEqual(name(of: "budget sheet", in: text), "Iris Lane")
        // A later reconciliation never resurrects the joined part.
        try await rig.controller.reconcile(second, in: rig.store)
        XCTAssertEqual(try db.notes().count, 1)
    }

    /// A split in the middle of a phrase, then Undo split: the phrase reads as one line again.
    func testUndoSplitInTheMiddleOfAPhraseKeepsItOneLine() async throws {
        let words = phrase("Opening words from Iris", startingAtUS: 2_000_000, speaker: 7)
            + phrase("The budget sheet goes out on Friday morning", startingAtUS: 10_000_000, speaker: 8)
            + phrase("Closing words from Iris", startingAtUS: 30_000_000, speaker: 7)
        let rig = try await makeRig(words: words, durationUS: 60_000_000, voiceNames: [7: "Iris Lane", 8: "Morgan Reid"])
        let task = try await launch(rig)
        defer { task.cancel() }
        let before = try await rig.controller.transcript(for: rig.recordingID).lines.map(\.turn.text)
        XCTAssertTrue(before.contains("The budget sheet goes out on Friday morning"))
        let second = try await rig.controller.editRecording(rig.recordingID, .split(at: 11_500_000))
        try await rig.controller.editRecording(second, .undoSplit)
        let after = try await rig.controller.transcript(for: rig.recordingID).lines.map(\.turn.text)
        XCTAssertEqual(after, before)
    }

    func testUndoGivesSecondPartNamesToItsLinesAndKeepsItsNewPeople() async throws {
        let words = phrase("Opening words from Iris", startingAtUS: 2_000_000, speaker: 7)
            + phrase("Background from the team", startingAtUS: 10_000_000, speaker: 8)
            + phrase("Second half opening words", startingAtUS: 30_000_000, speaker: 7)
            + phrase("Fresh voice in the second half", startingAtUS: 40_000_000, speaker: 9)
        let rig = try await makeRig(words: words, durationUS: 60_000_000, voiceNames: [7: "Iris Lane"])
        let task = try await launch(rig)
        defer { task.cancel() }
        let second = try await rig.controller.editRecording(rig.recordingID, .split(at: 30_000_000))
        // The same voice gets another name in the second part, and a new person appears there.
        let part = try await rig.controller.transcript(for: second)
        try await rig.controller.edit(.create("Cedar Lark", for: .group(7)), in: part)
        try await rig.controller.edit(.create("Sage Wren", for: .group(9)),
                                      in: try await rig.controller.transcript(for: second))
        try await rig.controller.editRecording(second, .undoSplit)
        let text = try await rig.controller.transcript(for: rig.recordingID)
        XCTAssertEqual(name(of: "Opening words from Iris", in: text), "Iris Lane")
        XCTAssertEqual(name(of: "Second half opening", in: text), "Cedar Lark")
        XCTAssertEqual(name(of: "Fresh voice", in: text), "Sage Wren")
        XCTAssertNotEqual(name(of: "Background", in: text), "Sage Wren")
        let review = text.review
        XCTAssertEqual(Set(review.meeting.people.map(\.name)), ["Iris Lane", "Cedar Lark", "Sage Wren"])
    }

    func testUndoRefusesWithReasonWhileALaterSplitOrItsPartIsGone() async throws {
        let words = phrase("Alpha words here", startingAtUS: 2_000_000, speaker: 7)
            + phrase("Bravo words here", startingAtUS: 22_000_000, speaker: 7)
            + phrase("Charlie words here", startingAtUS: 42_000_000, speaker: 7)
        for deleteLatest in [false, true] {
            let rig = try await makeRig(words: words, durationUS: 60_000_000)
            let task = try await launch(rig)
            let a = rig.recordingID
            let b = try await rig.controller.editRecording(a, .split(at: 20_000_000))
            let c = try await rig.controller.editRecording(b, .split(at: 20_000_000))
            // The first card's latest split is A/B, divided again later; B's own latest split is B/C.
            await assertRefused(rig, a, MeetDatabase.undoLaterSplitFirst)
            if deleteLatest {
                try await rig.controller.delete(c)
                await assertRefused(rig, b, MeetDatabase.splitPartDeleted)
                await assertRefused(rig, a, MeetDatabase.splitPartDeleted)
                XCTAssertEqual(try rig.db.notes().count, 2)
            } else {
                // The chain is undone from its end.
                try await rig.controller.editRecording(c, .undoSplit)
                try await rig.controller.editRecording(b, .undoSplit)
                XCTAssertEqual(try rig.db.notes().map(\.id), [rig.cardID])
                XCTAssertEqual(try rig.db.note(rig.cardID)?.durationSeconds, 60)
                let text = try await rig.controller.transcript(for: a)
                XCTAssertNotNil(name(of: "Charlie", in: text))
                await assertRefused(rig, a, nil)
            }
            task.cancel()
            await task.value
            try await rig.close()
        }
        let rig = try await makeRig(words: words, durationUS: 60_000_000)
        let task = try await launch(rig)
        defer { task.cancel() }
        let second = try await rig.controller.editRecording(rig.recordingID, .split(at: 20_000_000))
        try await rig.controller.delete(second)
        await assertRefused(rig, rig.recordingID, MeetDatabase.splitPartDeleted)
    }

    func testUndoGivesTheCreatedEventOfAMovedPromiseItsJoinedTime() async throws {
        let words = phrase("Opening words here", startingAtUS: 2_000_000, speaker: 7)
            + phrase("I will paint the fence", startingAtUS: 40_000_000, speaker: 7)
        let rig = try await makeRig(words: words, durationUS: 60_000_000, title: "Garden Call")
        let task = try await launch(rig)
        defer { task.cancel() }
        let other = try await addRecording(to: rig, words: phrase("Other meeting", startingAtUS: 2_000_000),
                                           durationUS: 10_000_000, title: "Other Meeting",
                                           start: Self.baseStart.addingTimeInterval(7200))
        let second = try await rig.controller.editRecording(rig.recordingID, .split(at: 30_000_000))
        // The quote at 10 s of the second part is created there, then the promise moves to another card.
        let fence = try rig.db.createPromise(.init(title: "Paint the fence", direction: .owe, personName: "Iris Lane",
                                                   cardID: RecordingNote.id(second), quote: "I will paint the fence",
                                                   quoteAt: 10)).promise
        try await rig.db.migratePromiseQuoteSources(using: rig.store)
        try rig.db.updatePromise(fence.id, PromiseChanges(meeting: .set(RecordingNote.id(other))))
        try await rig.controller.editRecording(rig.recordingID, .undoSplit)
        let detail = try XCTUnwrap(rig.db.promise(fence.id)?.promise)
        XCTAssertEqual(detail.cardID, RecordingNote.id(other))
        XCTAssertEqual(detail.quoteAt, 10)
        let created = try XCTUnwrap(rig.db.promiseEvents(fence.id).first { $0.kind == .created })
        XCTAssertEqual(created.cardID, rig.cardID)
        XCTAssertEqual(created.quoteAt, 40)
    }

    private func assertRefused(_ rig: Rig, _ id: UUID, _ reason: String?,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await rig.controller.editRecording(id, .undoSplit)
            XCTFail("Undo split was allowed", file: file, line: line)
        } catch MeetReadError.invalid(let message) {
            XCTAssertEqual(message, reason, file: file, line: line)
            XCTAssertEqual(rig.controller.problem, reason, file: file, line: line)
        } catch MeetReadError.notFound {
            XCTAssertNil(reason, file: file, line: line)
        } catch {
            XCTFail("\(error)", file: file, line: line)
        }
    }
}

extension RecordingEditTests {
    private func name(of word: String, in transcript: RecordingTranscript) -> String? {
        transcript.lines.first { $0.turn.text.split(separator: " ").contains { $0 == word } }?.name
    }

    /// An 85-minute recording from 10:00 with a summary, split at 42:21; in the second part the owner
    /// names a voice «Нора» and cuts the last 10 minutes; undo returns one 75-minute meeting.
    func testUndoAfterNamingAndTailTrimReturnsOneMeetingWithoutOldSummary() async throws {
        let f = try await fixture()
        let disk = f.store.disk, id = f.id
        let tenAM = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-03T10:00:00Z"))
        try await disk.db.write { db in
            try db.execute(sql: """
                DELETE FROM parts;
                UPDATE tracks SET confirmed=5100000000;
                UPDATE activity SET endUS=5100000000;
                DELETE FROM words;
                DELETE FROM turns;
                """)
            let run = try XCTUnwrap(String.fetchOne(db, sql: "SELECT id FROM runs"))
            try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,8)", arguments: [run])
            try db.execute(sql: "INSERT INTO activity VALUES (?,8,0,5100000000)", arguments: [run])
            let insert = try db.makeStatement(sql: "INSERT INTO parts VALUES (?,?,?,?,?,?)")
            for ch in [Channel.mic, .remote] {
                let folder = disk.folder(id, ch)
                try FileManager.default.removeItem(at: folder.appending(path: "\(ch.rawValue)-0-0.wav"))
                let part = try PartFile.seal(samples: Array(repeating: ch == .mic ? 80 : -80, count: 72_000),
                                             channel: ch, number: 0, start: 0, directory: folder, probe: { _, _ in })
                var template = part.file
                for n in 0..<1_700 {
                    let time = Int64(n) * 3_000_000
                    if n != 0 {
                        let path = folder.appending(path: "\(ch.rawValue)-\(n)-\(time).wav")
                        if n.isMultiple(of: 32) {
                            try FileManager.default.copyItem(at: part.file, to: path)
                            template = path
                        } else if Darwin.link(template.path, path.path) != 0 {
                            throw CocoaError(.fileWriteUnknown)
                        }
                    }
                    try insert.execute(arguments: [id.uuidString, ch.rawValue, n, time, part.sampleCount, part.sha256])
                }
            }
            let word = try db.makeStatement(sql: "INSERT INTO words VALUES (?,'remote',?,?,?,?)")
            let turn = try db.makeStatement(sql: "INSERT INTO turns VALUES (?,?,'remote',?,?,?,?,0,1)")
            for n in 0..<1_700 {
                let time = Int64(n) * 3_000_000
                // Voice 8 speaks for five minutes in each part.
                let voice = (300..<400).contains(n) || (900..<1_000).contains(n) ? 8 : 7
                try word.execute(arguments: [run, n, "Orchard\(n)", time, time + 500_000])
                try turn.execute(arguments: [run, "remote-\(n)", time, time + 500_000, voice, "Orchard\(n)"])
            }
        }
        try await f.db.writer.write { db in
            try db.execute(sql: "UPDATE notes SET start=? WHERE id=?", arguments: [MeetDatabase.timestamp(tenAM), f.card.uuidString])
        }
        try f.db.updateCard(f.card, title: "Planning Call")
        let old = try XCTUnwrap(f.db.summary(f.card))
        let task = try await f.launch()
        defer { task.cancel() }
        try await Self.wait { try f.db.note(f.card)?.durationSeconds == 5100 }
        let second = try await f.controller.editRecording(id, .split(at: 2_541_000_000))
        let part = try await f.controller.transcript(for: second)
        try await f.controller.edit(.create("Нора", for: .group(8)), in: part)
        let tail = try await f.controller.editRecording(second, .trim(.after, at: 1_959_000_000), now: Self.clock)
        let joined = try await f.controller.editRecording(second, .undoSplit)

        XCTAssertEqual(joined, id)
        XCTAssertEqual(try f.db.notes().map(\.id), [f.card])
        let note = try XCTUnwrap(f.db.note(f.card))
        XCTAssertEqual(note.date, tenAM)
        XCTAssertEqual(note.durationSeconds, 75 * 60)
        XCTAssertEqual(note.title, "Planning Call")
        XCTAssertNil(try f.db.summary(f.card))
        let transcript = try await f.controller.transcript(for: id)
        XCTAssertEqual(name(of: "Orchard350", in: transcript), "Нора")
        XCTAssertEqual(name(of: "Orchard950", in: transcript), "Нора")
        XCTAssertEqual(name(of: "Orchard100", in: transcript), "Blue Finch")
        XCTAssertEqual(name(of: "Orchard1400", in: transcript), "Blue Finch")
        XCTAssertNil(name(of: "Orchard1600", in: transcript))
        let ids = try await f.store.closedMeetingIDs()
        XCTAssertEqual(ids, [id])
        // The cut piece now belongs to the joined meeting; returning all speech brings the summary back.
        let pieces = try await f.store.cutPieces(id, now: .distantPast)
        XCTAssertEqual(pieces.map(\.id), [tail])
        try await f.controller.editRecording(id, .restore(tail), now: Self.clock)
        XCTAssertEqual(try f.db.note(f.card)?.durationSeconds, 85 * 60)
        let returned = try await f.controller.transcript(for: id)
        XCTAssertEqual(name(of: "Orchard1600", in: returned), "Blue Finch")
        XCTAssertEqual(try f.db.summary(f.card), old)
    }

    /// Splits the sample at 0.5 s, names the voice differently in the second part, moves a quote
    /// there and trims its first word into a piece. Returns the second part and the promise.
    private func splitWithOwnerWork(_ f: Fixture) async throws -> (second: UUID, promise: UUID, piece: UUID) {
        let promise = try f.db.createPromise(.init(title: "Bring the shore map", direction: .owe, personName: "Blue Finch",
                                                   cardID: f.card, quote: "RubyShore", quoteAt: 0)).promise.id
        let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
        let part = try await f.controller.transcript(for: second)
        try await f.controller.edit(.create("Coral Heron", for: .group(7)), in: part)
        let piece = try await f.controller.editRecording(second, .trim(.before, at: 100_000), now: Self.clock)
        return (second, promise, piece)
    }

    private func assertBothParts(_ f: Fixture, _ second: UUID, promise: UUID, piece: UUID,
                                 file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertEqual(try f.db.notes().count, 2, file: file, line: line)
        let ids = try await f.store.closedMeetingIDs()
        XCTAssertEqual(Set(ids), [f.id, second], file: file, line: line)
        let first = try await f.store.samples(f.id, channel: .remote, range: Span(0, 500_000)!)
        XCTAssertEqual(first, Array(repeating: -80, count: 12_000), file: file, line: line)
        let rest = try await f.store.samples(second, channel: .remote, range: Span(0, 400_000)!)
        XCTAssertEqual(rest, Array(repeating: -80, count: 9_600), file: file, line: line)
        let names = try await f.controller.transcript(for: second).lines.map(\.name)
        XCTAssertEqual(names, ["Coral Heron"], file: file, line: line)
        let firstLines = try await f.controller.transcript(for: f.id).lines
        XCTAssertEqual(firstLines.first?.name, "Blue Finch", file: file, line: line)
        let pieces = try await f.store.cutPieces(second, now: .distantPast)
        XCTAssertEqual(pieces.map(\.id), [piece], file: file, line: line)
        let owner = try await f.db.writer.read {
            try String.fetchOne($0, sql: "SELECT recordingID FROM recordingPieces WHERE piece=?", arguments: [piece.uuidString])
        }
        XCTAssertEqual(owner, second.uuidString, file: file, line: line)
        let detail = try XCTUnwrap(f.db.promise(promise)?.promise, file: file, line: line)
        XCTAssertEqual(detail.cardID, RecordingNote.id(second), file: file, line: line)
        XCTAssertEqual(detail.quote, "RubyShore", file: file, line: line)
        XCTAssertFalse(try f.db.editLocked(f.card), file: file, line: line)
    }

    private func assertJoined(_ f: Fixture, _ second: UUID, promise: UUID, piece: UUID,
                              file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertEqual(try f.db.notes().map(\.id), [f.card], file: file, line: line)
        let ids = try await f.store.closedMeetingIDs()
        XCTAssertEqual(ids, [f.id], file: file, line: line)
        let audio = try await f.store.samples(f.id, channel: .remote, range: Span(0, 900_000)!)
        XCTAssertEqual(audio, Array(repeating: -80, count: 21_600), file: file, line: line)
        let lines = try await f.controller.transcript(for: f.id).lines
        XCTAssertEqual(lines.map(\.name), ["Blue Finch", "Coral Heron"], file: file, line: line)
        XCTAssertTrue(lines.last?.turn.text.contains("RubyShore") == true, file: file, line: line)
        let pieces = try await f.store.cutPieces(f.id, now: .distantPast)
        XCTAssertEqual(pieces.map(\.id), [piece], file: file, line: line)
        let detail = try XCTUnwrap(f.db.promise(promise)?.promise, file: file, line: line)
        XCTAssertEqual(detail.cardID, f.card, file: file, line: line)
        XCTAssertEqual(detail.quote, "RubyShore", file: file, line: line)
        XCTAssertEqual(detail.quoteState, .visible, file: file, line: line)
        // The returned piece lands between the parts on the source clock.
        try await f.controller.editRecording(f.id, .restore(piece), now: Self.clock)
        XCTAssertTrue(try f.read(1).contains("TealForest"), file: file, line: line)
        let restored = try await f.controller.transcript(for: f.id)
        XCTAssertEqual(name(of: "TealForest", in: restored), "Coral Heron", file: file, line: line)
        XCTAssertEqual(try f.db.note(f.card)?.durationSeconds, 1, file: file, line: line)
    }

    func testFailedEngineStepOfUndoKeepsBothPartsAndAllowsRetry() async throws {
        for point in [WritePoint.splitPrepared, .splitStaged] {
            let f = try await fixture()
            let task = try await f.launch()
            let (second, promise, piece) = try await splitWithOwnerWork(f)
            task.cancel()
            await task.value
            try await f.close()
            let failing = try await Fixture(root: f.root, id: f.id, failAt: point)
            let retry = try await failing.launch()
            do {
                try await failing.controller.editRecording(second, .undoSplit)
                XCTFail("Expected the engine step to fail")
            } catch { XCTAssertEqual(failing.controller.problem, MeetingRecording.rejectedEdit) }
            try await assertBothParts(failing, second, promise: promise, piece: piece)
            retry.cancel()
            await retry.value
            try await failing.close()
            let fresh = try await Fixture(root: f.root, id: f.id)
            let resumed = try await fresh.launch()
            try await fresh.controller.editRecording(second, .undoSplit)
            try await assertJoined(fresh, second, promise: promise, piece: piece)
            resumed.cancel()
            await resumed.value
            try await fresh.close()
        }
    }

    func testMeetRejectionRollsBackUndoAndRetrySucceeds() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        let (second, promise, piece) = try await splitWithOwnerWork(f)
        try await f.db.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_merge BEFORE DELETE ON notes
                BEGIN SELECT RAISE(ABORT, 'Fixture card kept'); END
                """)
        }
        do {
            try await f.controller.editRecording(f.id, .undoSplit)
            XCTFail("The merge was refused")
        } catch { XCTAssertEqual(f.controller.problem, MeetingRecording.rejectedEdit) }
        try await assertBothParts(f, second, promise: promise, piece: piece)
        let pending = try await f.store.pendingSplit()
        XCTAssertNil(pending)
        try await f.db.writer.write { try $0.execute(sql: "DROP TRIGGER refuse_merge") }
        try await f.controller.editRecording(f.id, .undoSplit)
        try await assertJoined(f, second, promise: promise, piece: piece)
    }

    func testRestartAfterEngineStepOrDuringCleanupFinishesUndoOnce() async throws {
        for interruptCleanup in [false, true] {
            let f = try await fixture()
            let task = try await f.launch()
            let (second, promise, piece) = try await splitWithOwnerWork(f)
            task.cancel()
            await task.value
            try await f.close()
            let staged = try await Fixture(root: f.root, id: f.id, failAt: interruptCleanup ? .splitCleanup : nil)
            let op = UUID()
            if interruptCleanup {
                let running = try await staged.launch()
                try await staged.controller.editRecording(f.id, .undoSplit)
                XCTAssertEqual(staged.controller.problem, "The edit was saved. Reopen Since to finish cleaning up the recording.")
                XCTAssertEqual(try staged.db.notes().count, 1)
                running.cancel()
                await running.value
            } else {
                // The engine committed; Meet never heard back before the app quit.
                let state = try await staged.db.splitUndo(for: f.id)
                guard case .available(let first, let other, let people) = state else { return XCTFail("\(state)") }
                try await staged.db.markRecordingMerge(op, first: first, second: other, startUS: 0)
                _ = try await staged.store.mergeRecording(first, other, people: people, operation: op)
                XCTAssertEqual(try staged.db.notes().count, 2)
                XCTAssertTrue(try staged.db.editLocked(RecordingNote.id(second)))
            }
            try await staged.close()
            let fresh = try await Fixture(root: f.root, id: f.id)
            let resumed = try await fresh.launch()
            try await assertJoined(fresh, second, promise: promise, piece: piece)
            let edits = try await fresh.db.writer.read {
                try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingEdits WHERE kind='merge'")
            }
            XCTAssertEqual(edits, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.store.disk.folder(second).path))
            resumed.cancel()
            await resumed.value
            try await fresh.close()
        }
    }

    func testTextTypedDuringUndoStaysOnTheJoinedCard() async throws {
        for typeInSecond in [true, false] {
            let f = try await fixture()
            retainedDatabases.append(f.db)
            let task = try await f.launch()
            let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
            let other = RecordingNote.id(second)
            try f.db.notesModel.setBody("Note one", for: f.card)
            try f.db.notesModel.setBody("Note two", for: other)
            let (window, editor) = try await mountSplitEditor(f.db.notesModel, id: typeInSecond ? other : f.card)
            let state = try await f.db.splitUndo(for: f.id)
            guard case .available(let first, let part, let people) = state else { return XCTFail("\(state)") }
            let op = UUID()
            try await f.db.markRecordingMerge(op, first: first, second: part, startUS: 0)
            let edit = try await f.store.mergeRecording(first, part, people: people, operation: op)
            // The owner keeps typing while the engine joins the audio.
            editor.insertText(" typed", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
            XCTAssertTrue(f.db.notesModel.isDirty)
            try await f.db.applyRecordingEdit(edit, in: f.store)
            try await f.store.finishSplit(op, meetCommitted: true)
            XCTAssertEqual(try f.db.notes().map(\.id), [f.card])
            XCTAssertEqual(try f.db.notesModel.body(for: f.card),
                           typeInSecond ? "Note one\n\nNote two typed" : "Note one typed\n\nNote two")
            XCTAssertNil(f.db.notesModel.error)
            try f.db.notesModel.closeEditor()
            window.contentView = nil
            window.close()
            task.cancel()
            await task.value
            try await f.close()
        }
    }

    func testAutosaveDuringTheUndoTransactionKeepsTheSecondPartsNotes() async throws {
        let f = try await fixture()
        retainedDatabases.append(f.db)
        let task = try await f.launch()
        let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
        try f.db.notesModel.setBody("Note one", for: f.card)
        try f.db.notesModel.setBody("Note two", for: RecordingNote.id(second))
        let (window, editor) = try await mountSplitEditor(f.db.notesModel, id: f.card)
        let state = try await f.db.splitUndo(for: f.id)
        guard case .available(let first, let part, let people) = state else { return XCTFail("\(state)") }
        let op = UUID()
        try await f.db.markRecordingMerge(op, first: first, second: part, startUS: 0)
        let edit = try await f.store.mergeRecording(first, part, people: people, operation: op)
        // A slow commit gives the editor's autosave timers (0.5 s and 1 s) time to fire inside it.
        try await f.db.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER slow_merge AFTER INSERT ON recordingEdits BEGIN
                    SELECT count(*) FROM (WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM c WHERE x<30000000)
                                          SELECT x FROM c);
                END
                """)
        }
        editor.insertText(" typed", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        let started = ContinuousClock.now
        try await f.db.applyRecordingEdit(edit, in: f.store)
        XCTAssertGreaterThan(started.duration(to: .now), .milliseconds(1_200))
        try await f.store.finishSplit(op, meetCommitted: true)
        try await f.db.writer.write { try $0.execute(sql: "DROP TRIGGER slow_merge") }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(try f.db.notesModel.body(for: f.card), "Note one typed\n\nNote two")
        XCTAssertNil(f.db.notesModel.error)
        try f.db.notesModel.closeEditor()
        window.contentView = nil
        window.close()
        task.cancel()
        await task.value
    }

    func testSummaryTheSecondPartHidReturnsWithItsSpeechAndGoesWithTheMeeting() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
        try await f.db.setSummary(id: RecordingNote.id(second), markdown: "SecondPartSummary")
        let piece = try await f.controller.editRecording(second, .trim(.before, at: 100_000), now: Self.clock)
        XCTAssertNil(try f.db.summary(RecordingNote.id(second)))
        try await f.controller.editRecording(second, .undoSplit)
        XCTAssertNil(try f.db.summary(f.card))
        try await f.controller.editRecording(f.id, .restore(piece), now: Self.clock)
        XCTAssertEqual(try f.db.summary(f.card)?.body, "SecondPartSummary")
        try await f.controller.delete(f.id)
        let saved = try await f.db.writer.read {
            try String.fetchAll($0, sql: "SELECT body FROM recordingSummaries")
        }
        XCTAssertFalse(saved.contains("SecondPartSummary"))
    }

    private func assertUndoRefused(_ f: Fixture, _ id: UUID, _ reason: String,
                                   file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await f.controller.editRecording(id, .undoSplit)
            XCTFail("Undo split was allowed", file: file, line: line)
        } catch MeetReadError.invalid(let message) {
            XCTAssertEqual(message, reason, file: file, line: line)
        } catch {
            XCTFail("\(error)", file: file, line: line)
        }
    }

    func testUndoWaitsForAContinuationAndAContinuationWaitsForTheUndo() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
        let extra = UUID()
        let link = RecordingContinuation(id: extra, original: second, offsetUS: 400_000, gapUS: 0)
        try await f.db.beginRecording(extra, for: nil, at: Self.start.addingTimeInterval(60), continuation: link)
        await assertUndoRefused(f, f.id, MeetingRecording.processingReason)
        XCTAssertEqual(try f.db.notes().count, 2)
        try await f.db.cancelRecordingIntent(extra)
        // While an undo holds both cards, a new continuation of either part cannot start.
        let state = try await f.db.splitUndo(for: f.id)
        guard case .available(let first, let part, _) = state else { return XCTFail("\(state)") }
        let op = UUID()
        try await f.db.markRecordingMerge(op, first: first, second: part, startUS: 0)
        do {
            try await f.db.beginRecording(extra, for: nil, at: Self.start.addingTimeInterval(60), continuation: link)
            XCTFail("A continuation started during the undo")
        } catch MeetReadError.invalid(let message) { XCTAssertEqual(message, MeetDatabase.editInProgress) }
        try await f.db.clearRecordingEdit(op)
        try await f.controller.editRecording(f.id, .undoSplit)
        XCTAssertEqual(try f.db.notes().map(\.id), [f.card])
    }

    func testUndoRefusesWithReasonAfterAPartWasProcessedAgain() async throws {
        let f = try await fixture()
        let task = try await f.launch()
        defer { task.cancel() }
        let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
        _ = try await f.store.createTrial(for: second, mode: .offline)
        try await f.store.disk.db.write { db in
            try db.execute(sql: "UPDATE runs SET status='complete' WHERE meeting=?", arguments: [second.uuidString])
        }
        await assertUndoRefused(f, f.id, MeetDatabase.splitPartProcessedAgain)
        XCTAssertEqual(f.controller.problem, MeetDatabase.splitPartProcessedAgain)
        XCTAssertEqual(try f.db.notes().count, 2)
        XCTAssertFalse(try f.db.editLocked(f.card))
    }
}

/// Undo split loses nothing the owner did in either part.
extension PromiseQuoteSourcesTests {
    /// A short reply hidden inside another voice's line becomes its own line in the second part,
    /// gets a name there and a promise quotes it. After undo the quote opens that same reply.
    func testQuoteFromAHiddenShortReplyNamedInTheSecondPartOpensTheSameReplyAfterUndo() async throws {
        for byGroup in [true, false] {
            let words = phrase("Opening words here", startingAtUS: 2_000_000, speaker: 7) + [
                SyntheticWord("строим", atUS: 19_200_000, durationUS: 400_000, speaker: 7, newTurn: true),
                SyntheticWord("синий", atUS: 19_700_000, durationUS: 250_000, speaker: 7),
                SyntheticWord("ну", atUS: 20_100_000, durationUS: 150_000, speaker: 8, newTurn: true),
                SyntheticWord("конечно", atUS: 20_300_000, durationUS: 200_000, speaker: 8),
                SyntheticWord("мост", atUS: 20_600_000, durationUS: 250_000, speaker: 7, newTurn: true),
                SyntheticWord("сегодня", atUS: 21_000_000, durationUS: 300_000, speaker: 7),
            ]
            let rig = try await makeRig(words: words, durationUS: 40_000_000, title: "Bridge Sync", voiceNames: [7: "Iris Lane"])
            let task = try await launch(rig)
            func reply(in transcript: RecordingTranscript) -> RecordingTranscript.Line? {
                transcript.lines.first { $0.turn.text.hasPrefix("ну конечно") }
            }
            let original = try await rig.controller.transcript(for: rig.recordingID)
            XCTAssertNil(reply(in: original), "Hidden before the split")
            let second = try await rig.controller.editRecording(rig.recordingID, .split(at: 20_000_000))
            let part = try await rig.controller.transcript(for: second)
            let shown = try XCTUnwrap(reply(in: part), "\(part.lines.map(\.turn.text))")
            let target = try XCTUnwrap(shown.target(onlyLine: !byGroup))
            try await rig.controller.edit(.create("Sage Wren", for: target), in: part)
            let promise = try rig.db.createPromise(.init(title: "Confirm the bridge", direction: .owe, personName: "Sage Wren",
                                                         cardID: RecordingNote.id(second), quote: "ну конечно", quoteAt: 0)).promise
            try await rig.db.migratePromiseQuoteSources(using: rig.store)

            try await rig.controller.editRecording(second, .undoSplit)

            let joined = try await rig.controller.transcript(for: rig.recordingID)
            let line = try XCTUnwrap(reply(in: joined), "byGroup \(byGroup): \(joined.lines.map(\.turn.text))")
            XCTAssertEqual(line.name, "Sage Wren")
            let detail = try XCTUnwrap(rig.db.promise(promise.id)?.promise)
            XCTAssertEqual(detail.cardID, rig.cardID)
            XCTAssertEqual(detail.quote, "ну конечно")
            XCTAssertEqual(detail.quoteState, .visible)
            XCTAssertEqual(detail.quoteAt, Int(line.turn.span.startUS / 1_000_000), "byGroup \(byGroup)")
            let start = try await rig.db.writer.read { db in
                try Int64.fetchOne(db, sql: "SELECT startUS FROM promiseQuoteSources WHERE ownerKind='promise' AND ownerID=?",
                                   arguments: [promise.id.uuidString])
            }
            XCTAssertEqual(start, 20_100_000)
            task.cancel()
            await task.value
            try await rig.close()
        }
    }

    /// A copy made after the split keeps a promise quoting the second part. The quote is cut, the promise deleted,
    /// the split undone and the joined meeting deleted: the copy loses the quote.
    func testDeletedQuoteOfTheSecondPartLeavesTheBackupAfterUndoAndMeetingDeletion() async throws {
        let secret = "UniqueGarnetSecondPartQuote"
        let rig = try await makeRig(words: phrase("Opening words here", startingAtUS: 2_000_000)
                                    + phrase(secret, startingAtUS: 10_000_000) + phrase("Kept tail words", startingAtUS: 20_000_000),
                                    durationUS: 25_000_000, title: "Garnet Sync")
        let task = try await launch(rig)
        defer { task.cancel() }
        let second = try await rig.controller.editRecording(rig.recordingID, .split(at: 8_000_000))
        let p = try rig.db.createPromise(.init(title: "Soon deleted", direction: .owe, personName: "Clara Bell",
                                               cardID: RecordingNote.id(second), quote: secret, quoteAt: 2)).promise
        let backup = rig.root.appending(path: "meet.sqlite.before-v26-promise-quote-sources-" + UUID().uuidString)
        let copy = try DatabaseQueue(path: backup.path)
        try rig.db.writer.backup(to: copy)
        try copy.close()

        _ = try await rig.controller.editRecording(second, .trim(.before, at: 6_000_000), now: Self.clock)
        try rig.db.deletePromise(p.id)
        try await rig.controller.editRecording(second, .undoSplit)
        try await rig.controller.delete(rig.recordingID, at: Self.clock.addingTimeInterval(3600))

        let bytes = try Data(contentsOf: backup)
        XCTAssertNil(bytes.range(of: Data(secret.utf8)), "Deleted promise quote leaked in the backup")
    }
}

extension RecordingEditTests {
    /// The owner switches to another app while undo joins the parts. The save on resigning active
    /// neither erases nor overwrites the notes of either part, during the join or right after it.
    func testSwitchingAppsDuringUndoKeepsTheNotesOfBothParts() async throws {
        for (typeInSecond, during) in [(true, true), (false, true), (true, false), (false, false)] {
            let f = try await fixture()
            retainedDatabases.append(f.db)
            let task = try await f.launch()
            let second = try await f.controller.editRecording(f.id, .split(at: 500_000))
            let other = RecordingNote.id(second)
            try f.db.notesModel.setBody("Note one", for: f.card)
            try f.db.notesModel.setBody("Note two", for: other)
            let (window, editor) = try await mountSplitEditor(f.db.notesModel, id: typeInSecond ? other : f.card)
            let state = try await f.db.splitUndo(for: f.id)
            guard case .available(let first, let part, let people) = state else { return XCTFail("\(state)") }
            let op = UUID()
            try await f.db.markRecordingMerge(op, first: first, second: part, startUS: 0)
            let edit = try await f.store.mergeRecording(first, part, people: people, operation: op)
            // A slow commit leaves room for the app to resign active inside the join.
            try await f.db.writer.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER slow_merge AFTER INSERT ON recordingEdits BEGIN
                        SELECT count(*) FROM (WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM c WHERE x<10000000)
                                              SELECT x FROM c);
                    END
                    """)
            }
            editor.insertText(" typed", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
            let resign = { NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp) }
            let switching = Task { @MainActor in
                while during && !Task.isCancelled {
                    resign()
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            try await f.db.applyRecordingEdit(edit, in: f.store)
            switching.cancel()
            if !during { resign() }
            try await f.store.finishSplit(op, meetCommitted: true)
            try await f.db.writer.write { try $0.execute(sql: "DROP TRIGGER slow_merge") }
            try await Task.sleep(for: .milliseconds(300))
            resign()
            let label = "typeInSecond \(typeInSecond), during \(during)"
            XCTAssertEqual(try f.db.notes().map(\.id), [f.card], label)
            XCTAssertEqual(try f.db.notesModel.body(for: f.card),
                           typeInSecond ? "Note one\n\nNote two typed" : "Note one typed\n\nNote two", label)
            let orphans = try await f.db.writer.read {
                try Int.fetchOne($0, sql: "SELECT count(*) FROM noteBodies WHERE id=?", arguments: [other.uuidString])
            }
            XCTAssertEqual(orphans, 0, label)
            XCTAssertNil(f.db.notesModel.error, label)
            try f.db.notesModel.closeEditor()
            window.contentView = nil
            window.close()
            task.cancel()
            await task.value
            try await f.close()
        }
    }
}
