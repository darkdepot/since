import XCTest
import GRDB
@testable import MeetKit

/// Meet Spaces data layer and MCP.
/// Neutral fixtures only: example.test addresses, no real names.
@MainActor final class SpacesTests: XCTestCase {
    private let now = calendarDate("2026-11-21T12:00:00Z")
    private let ownerEmail = "owner@example.test"
    private func context() -> ReconcileContext {
        .init(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-90 * 86_400), lastReconcile: nil, startup: false, disabledIDs: [])
    }
    private func reconcile(_ db: MeetDatabase, _ events: [CalendarEvent]) async throws {
        _ = try await MeetingReconciler(source: MeetingTestSource(events), database: db).reconcile(context())
    }
    private func event(_ id: String, daysAgo: Double, calendar: String = "a", people: [String] = [], declined: Set<String> = [], occurrence: Bool = false) -> CalendarEvent {
        let start = now.addingTimeInterval(-daysAgo * 86_400)
        return CalendarEvent(calendarItemExternalID: id, occurrenceStart: occurrence ? start : nil, calendarID: calendar, calendarTitle: "Work",
                             title: id, start: start, end: start.addingTimeInterval(1800), hasRecurrenceRules: occurrence,
                             attendees: people, participants: people.map { person($0, declined: declined.contains($0)) }, ownerEmails: [ownerEmail])
    }
    private func card(_ db: MeetDatabase, _ event: CalendarEvent) throws -> UUID {
        try db.writer.read { try MeetingCardResolver.resolve(MeetMeeting(event: event).id, in: $0).id }
    }
    private func spaceOf(_ db: MeetDatabase, _ card: UUID) throws -> UUID? { try db.cardSpace(card)?.spaceID }
    private func recording(_ db: MeetDatabase, _ key: String, at start: Date) throws -> UUID {
        try XCTUnwrap(db.save(recording: PlaudRecording(id: key, name: key, start: start, duration: 600), transcript: "text \(key)")).id
    }
    private func personID(_ email: String) -> UUID { MeetDatabase.personID(for: email) }
    private func assertCode(_ code: String, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Any) async {
        do { _ = try await body(); XCTFail("Expected \(code)", file: file, line: line) }
        catch { XCTAssertEqual(AgentChannel.failure(error)["code"] as? String, code, error.localizedDescription, file: file, line: line) }
    }

    // MARK: Migration

    func testMigrationCreatesPersonalAndLeavesEveryExistingCardInTheInbox() throws {
        let queue = try DatabaseQueue()
        try MeetDatabase.migrator.migrate(queue, upTo: "v19-note-bodies-search")
        let stamp = MeetDatabase.timestamp(now.addingTimeInterval(-3600))
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO notes(id, plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256)
                VALUES (?, 'old-recording', 'Old', ?, 60, 'ready', 't', '')
                """, arguments: [MeetDatabase.noteID(for: "old-recording").uuidString, stamp])
        }
        try MeetDatabase.migrator.migrate(queue)
        try queue.write { db in
            for table in ["spaces", "spaceResources", "cardSpaces", "cardSpaceProposals", "calendarSpaces", "personSpaces"] {
                XCTAssertTrue(try db.tableExists(table), table)
            }
            let spaces = try MeetDatabase.allSpaces(in: db)
            XCTAssertEqual(spaces.map(\.name), ["Personal"])
            XCTAssertEqual(spaces.first?.id, MeetDatabase.personalSpaceID)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM cardSpaces"), 0)
            let inbox = try MeetDatabase.inbox(in: db, feed: PersonFeedSettings(), now: now, timeZone: .gmt)
            XCTAssertEqual(inbox.cards.map(\.id), [MeetDatabase.noteID(for: "old-recording")])
            XCTAssertEqual(SpaceInbox.reason(for: inbox.cards[0]), "Recording")
            // personSpaces is one space per person for now (UNIQUE personID).
            try db.execute(sql: "INSERT INTO personSpaces(personID, spaceID) VALUES ('p', 'a')")
            XCTAssertThrowsError(try db.execute(sql: "INSERT INTO personSpaces(personID, spaceID) VALUES ('p', 'b')"))
            XCTAssertThrowsError(try db.execute(sql: "INSERT INTO cardSpaces(cardID, spaceID, source, updatedAt) VALUES ('c', 'a', 'robot', '')"))
        }
        XCTAssertEqual(MeetDatabase.latestMigration, expectedLatestMeetMigrationID)
    }

    // MARK: Automatic placement rules

    func testRuleOneExistingChoiceIsNeverOverwrittenByRules() async throws {
        let db = try MeetDatabase(url: nil)
        let work = try db.createSpace(name: "Work"), personal = MeetDatabase.personalSpaceID
        try db.setCalendarSpace(work.id, calendarID: "a")
        let meeting = event("standup", daysAgo: 1)
        let note = try recording(db, "standup-recording", at: meeting.start)
        try db.assignSpace(personal, toCard: note, by: .owner)
        try await reconcile(db, [meeting])
        XCTAssertEqual(try card(db, meeting), note, "the recording linked automatically")
        let row = try XCTUnwrap(db.cardSpace(note))
        XCTAssertEqual(row.spaceID, personal)
        XCTAssertEqual(row.source, .owner)
        let result = try await db.writer.read { try SpacePlacement.resolve(MeetMeeting(event: meeting), card: note, in: $0) }
        XCTAssertEqual(result?.rule, .existing)
    }

    func testRuleTwoPreviousOccurrenceThroughItsLinkedRecording() async throws {
        let db = try MeetDatabase(url: nil)
        let app = try db.createSpace(name: "App"), other = try db.createSpace(name: "Other")
        try db.setCalendarSpace(other.id, calendarID: "a")
        let first = event("sync-series", daysAgo: 14, people: ["a@example.test"], occurrence: true)
        let note = try recording(db, "sync-1", at: first.start)
        try await reconcile(db, [first])
        XCTAssertEqual(try card(db, first), note)
        try db.assignSpace(app.id, toCard: note, by: .owner)
        // The participant's explicit space would say Other: the series wins.
        try db.setPersonSpace(other.id, person: personID("a@example.test"))
        let second = event("sync-series", daysAgo: 7, people: ["a@example.test"], occurrence: true)
        try await reconcile(db, [first, second])
        let secondCard = try card(db, second)
        XCTAssertNotEqual(secondCard, note)
        XCTAssertEqual(try db.cardSpace(secondCard)?.spaceID, app.id)
        XCTAssertEqual(try db.cardSpace(secondCard)?.source, .rule)
    }

    func testRuleThreeParticipantsStrictLeaderAndSilenceOnATie() async throws {
        let db = try MeetDatabase(url: nil)
        let product = try db.createSpace(name: "Product"), marketing = try db.createSpace(name: "Marketing")
        for email in ["p1@example.test", "p2@example.test"] { _ = try db.savePerson(email: email, PersonChanges(space: .id(product.id))) }
        _ = try db.savePerson(email: "m1@example.test", PersonChanges(space: .id(marketing.id)))
        let leader = event("leader", daysAgo: 2, people: ["p1@example.test", "p2@example.test", "m1@example.test", "nobody@example.test"])
        _ = try db.savePerson(email: "m2@example.test", PersonChanges(space: .named("Marketing")))
        let tie = event("tie", daysAgo: 1, people: ["p1@example.test", "p2@example.test", "m1@example.test", "m2@example.test"])
        try await reconcile(db, [leader, tie])
        XCTAssertEqual(try spaceOf(db, card(db, leader)), product.id)
        XCTAssertEqual(try db.cardSpace(card(db, leader))?.source, .rule)
        XCTAssertNil(try spaceOf(db, card(db, tie)), "two against two: the rule stays silent, no calendar space, Inbox")
    }

    func testRuleFourCalendarAndOtherwiseInbox() async throws {
        let db = try MeetDatabase(url: nil)
        let team = try db.createSpace(name: "Team")
        try db.setCalendarSpace(team.id, calendarID: "b")
        let onB = event("on-b", daysAgo: 1, calendar: "b"), onA = event("on-a", daysAgo: 1, calendar: "a")
        try await reconcile(db, [onA, onB])
        XCTAssertEqual(try spaceOf(db, card(db, onB)), team.id)
        XCTAssertNil(try spaceOf(db, card(db, onA)))
        let inbox = try db.inbox(feed: PersonFeedSettings(), now: now, timeZone: .gmt)
        XCTAssertEqual(inbox.cards.map(\.id), [try card(db, onA)])
        XCTAssertEqual(SpaceInbox.reason(for: inbox.cards[0]), "Calendar")
    }

    // MARK: Placement from every path and the history pass

    func testPlacementRunsOnEveryPathThatStoresAMeeting() async throws {
        let db = try MeetDatabase(url: nil)
        let app = try db.createSpace(name: "App")
        let first = event("weekly", daysAgo: 12, occurrence: true)
        try await reconcile(db, [first])
        try db.assignSpace(app.id, toCard: try card(db, first), by: .owner)
        // Opened from Coming up (or written by the agent on a live event) before any reconcile.
        let opened = try db.openMeeting(event("weekly", daysAgo: 9, occurrence: true))
        XCTAssertEqual(try db.cardSpace(opened)?.spaceID, app.id)
        XCTAssertEqual(try db.cardSpace(opened)?.source, .rule)
        // A recording linked by hand to an occurrence Meet did not store yet.
        let linked = event("weekly", daysAgo: 6, occurrence: true)
        let note = try recording(db, "weekly-linked", at: linked.start)
        try await db.link(noteID: note, to: linked)
        XCTAssertEqual(try spaceOf(db, note), app.id)
        // A Plaud import matched to its event before the calendar pass.
        let auto = event("weekly", daysAgo: 3, occurrence: true)
        let imported = try recording(db, "weekly-auto", at: auto.start.addingTimeInterval(120))
        try await db.autoLinkImported(noteID: imported, events: [auto], enabledIDs: ["a"])
        XCTAssertEqual(try card(db, auto), imported)
        XCTAssertEqual(try spaceOf(db, imported), app.id)
    }

    func testAMeetingThatGainsParticipantsIsPlacedAndAPlacedOneStays() async throws {
        let db = try MeetDatabase(url: nil)
        let product = try db.createSpace(name: "Product")
        _ = try db.savePerson(email: "lead@example.test", PersonChanges(space: .id(product.id)))
        try await reconcile(db, [event("kickoff", daysAgo: 2)])
        let cardID = try card(db, event("kickoff", daysAgo: 2))
        XCTAssertNil(try spaceOf(db, cardID))
        try await reconcile(db, [event("kickoff", daysAgo: 2, people: ["lead@example.test"])])
        XCTAssertEqual(try spaceOf(db, cardID), product.id, "the invitees arrived: R4 runs again")
        try db.assignSpace(MeetDatabase.personalSpaceID, toCard: cardID, by: .owner)
        try await reconcile(db, [event("kickoff", daysAgo: 2, people: ["lead@example.test", "guest@example.test"])])
        XCTAssertEqual(try db.cardSpace(cardID)?.spaceID, MeetDatabase.personalSpaceID, "the owner's choice is final")
    }

    func testHistoryPassPlacesStoredMeetingsOnceAndLeavesTheRest() async throws {
        let db = try MeetDatabase(url: nil)
        let app = try db.createSpace(name: "App"), team = try db.createSpace(name: "Team")
        let series = [10.0, 7, 4].map { event("series", daysAgo: $0, occurrence: true) }
        let onTeam = event("on-team", daysAgo: 5, calendar: "b"), kept = event("kept", daysAgo: 3, calendar: "b")
        let lone = event("lone", daysAgo: 2)
        let note = try recording(db, "series-rec", at: series[2].start)
        try await reconcile(db, series + [onTeam, kept, lone])
        XCTAssertEqual(try card(db, series[2]), note)
        // As after v20: every card in the Inbox; then the owner files one meeting and sets a calendar space.
        try await db.writer.write { try $0.execute(sql: "DELETE FROM cardSpaces") }
        try db.assignSpace(app.id, toCard: try card(db, series[0]), by: .owner)
        try db.setCalendarSpace(team.id, calendarID: "b")
        try db.assignSpace(MeetDatabase.personalSpaceID, toCard: try card(db, kept), by: .owner)
        let placed = try await db.placeUnplacedMeetings(at: now, chunk: 2)
        XCTAssertEqual(placed, 3, "two later occurrences (one through its recording) and the Team calendar meeting")
        XCTAssertEqual(try spaceOf(db, card(db, series[1])), app.id)
        XCTAssertEqual(try db.cardSpace(note), CardSpace(cardID: note, spaceID: app.id, source: .rule, updatedAt: MeetDatabase.timestamp(now)))
        XCTAssertEqual(try spaceOf(db, card(db, onTeam)), team.id)
        XCTAssertEqual(try db.cardSpace(card(db, kept))?.source, .owner, "an owner row is never touched")
        XCTAssertEqual(try spaceOf(db, card(db, kept)), MeetDatabase.personalSpaceID)
        XCTAssertNil(try spaceOf(db, card(db, lone)), "no rule: it stays in the Inbox")
        let again = try await db.placeUnplacedMeetings(at: now)
        XCTAssertEqual(again, 0, "idempotent")
    }

    /// `N5`: the pass is recorded in the database, not the app defaults. A database with
    /// history and no marker (restored, replaced, or older) gets the pass once; a new one
    /// starts with it done.
    func testHistoryPassMarkerLivesInTheDatabase() async throws {
        let fresh = try MeetDatabase(url: nil)
        let none = try await fresh.placeHistoryOnce(at: now)
        XCTAssertNil(none, "a new database has no history to place")

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("n5-\(UUID().uuidString).sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        // An older database with history (at v20, every card in the Inbox), then opened by this build.
        do {
            let db = try MeetDatabase(url: nil)
            let team = try db.createSpace(name: "Team")
            try db.setCalendarSpace(team.id, calendarID: "b")
            try await reconcile(db, [event("old", daysAgo: 6, calendar: "b"), event("lone", daysAgo: 4)])
            try await db.writer.write {
                try $0.execute(sql: "DELETE FROM cardSpaces; DROP TABLE databaseMarkers; DROP TABLE recordingContinuations; DROP TABLE recordingIntents; ALTER TABLE notes DROP COLUMN callApp; DELETE FROM grdb_migrations WHERE identifier IN ('v22-recording-intents', 'v23-call-notes', 'v24-recording-continuations')")
            }
            let file = try DatabaseQueue(path: url.path)
            try db.writer.backup(to: file)
            try file.close()
        }
        let restored = try MeetDatabase(url: url)
        let markedBefore = try await restored.writer.read { try MeetDatabase.hasMarker(MeetDatabase.spacesHistoryMarker, in: $0) }
        XCTAssertFalse(markedBefore, "a database with history starts without the marker")
        let placed = try await restored.placeHistoryOnce(at: now)
        XCTAssertEqual(placed, 1, "the Team calendar meeting; the lone one stays in the Inbox")
        let markedAfter = try await restored.writer.read { try MeetDatabase.hasMarker(MeetDatabase.spacesHistoryMarker, in: $0) }
        XCTAssertTrue(markedAfter)
        // The owner moves the placed card; the pass never runs again on this database.
        let cardText = try await restored.writer.read { try String.fetchOne($0, sql: "SELECT cardID FROM cardSpaces") }
        let card = try XCTUnwrap(cardText.flatMap { UUID(uuidString: $0) })
        try restored.assignSpace(MeetDatabase.personalSpaceID, toCard: card, by: .owner)
        let again = try await restored.placeHistoryOnce(at: now)
        XCTAssertNil(again)
        XCTAssertEqual(try restored.cardSpace(card)?.spaceID, MeetDatabase.personalSpaceID)
    }

    /// The person page Space reads an observed value that follows new attendance.
    func testDerivedPersonSpaceIsObserved() async throws {
        let db = try MeetDatabase(url: nil)
        let product = try db.createSpace(name: "Product")
        try await reconcile(db, [event("retro", daysAgo: 3)])
        try db.assignSpace(product.id, toCard: try card(db, event("retro", daysAgo: 3)), by: .owner)
        let model = SpacesModel(store: DatabaseSpacesStore(database: db))
        let late = personID("late@example.test")
        XCTAssertNil(model.personSpace(late))
        try await reconcile(db, [event("retro", daysAgo: 3, people: ["late@example.test"])])
        await fulfillment(of: [expectation(description: "derived space arrives", until: { model.personSpace(late)?.space.id == product.id })], timeout: 5)
        XCTAssertEqual(model.personSpace(late)?.source, .derived)
    }

    func testRulesRunOnceForNewMeetingsOnly() async throws {
        let db = try MeetDatabase(url: nil)
        let meeting = event("once", daysAgo: 1)
        try await reconcile(db, [meeting])
        XCTAssertNil(try spaceOf(db, card(db, meeting)))
        // A calendar space set later does not re-sort a meeting Meet already knew.
        let team = try db.createSpace(name: "Team")
        try db.setCalendarSpace(team.id, calendarID: "a")
        try await reconcile(db, [meeting])
        XCTAssertNil(try spaceOf(db, card(db, meeting)))
    }

    // MARK: Person space

    func testPersonSpaceIsExplicitElseStrictLeaderOfLatestTenElseNoneOnTie() async throws {
        let db = try MeetDatabase(url: nil)
        let a = try db.createSpace(name: "A"), b = try db.createSpace(name: "B")
        let email = "guest@example.test"
        let meetings = (1...3).map { event("m\($0)", daysAgo: Double(10 - $0), people: [email]) }
        try await reconcile(db, meetings)
        try db.assignSpace(a.id, toCard: try card(db, meetings[0]), by: .owner)
        try db.setPersonSpace(nil, person: personID(email)) // drop what the move taught
        try db.assignSpace(b.id, toCard: try card(db, meetings[1]), by: .owner)
        try db.setPersonSpace(nil, person: personID(email))
        XCTAssertNil(try db.personSpace(personID(email)), "one A and one B: a tie gives none")
        try db.assignSpace(a.id, toCard: try card(db, meetings[2]), by: .owner)
        try db.setPersonSpace(nil, person: personID(email))
        XCTAssertEqual(try db.personSpace(personID(email)), PersonSpace(spaceID: a.id, source: .derived))
        try db.setPersonSpace(b.id, person: personID(email))
        XCTAssertEqual(try db.personSpace(personID(email)), PersonSpace(spaceID: b.id, source: .explicit))
    }

    // MARK: Assign: owner lock and derived learning

    func testOwnerChoiceLocksOutTheAgentAndAgentMayChangeItsOwn() async throws {
        let db = try MeetDatabase(url: nil)
        let x = try db.createSpace(name: "X"), y = try db.createSpace(name: "Y")
        let note = try recording(db, "solo", at: now.addingTimeInterval(-3600))
        try db.assignSpace(x.id, toCard: note, by: .agent("Agent"))
        try db.assignSpace(y.id, toCard: note, by: .agent("Agent"))
        XCTAssertEqual(try db.cardSpace(note)?.spaceID, y.id)
        try db.assignSpace(x.id, toCard: note, by: .owner)
        await assertCode("space_locked") { try db.assignSpace(y.id, toCard: note, by: .agent("Agent")) as Any }
        await assertCode("space_locked") { try db.assignSpace(nil, toCard: note, by: .agent("Agent")) as Any }
        await assertCode("space_locked") { try db.proposeSpace(y.id, forCard: note, reason: "work", agent: "Agent") }
        XCTAssertEqual(try db.cardSpace(note), CardSpace(cardID: note, spaceID: x.id, source: .owner, updatedAt: try db.cardSpace(note)!.updatedAt))
        try db.assignSpace(y.id, toCard: note, by: .owner)
        XCTAssertEqual(try db.cardSpace(note)?.spaceID, y.id, "the owner changes the owner's choice")
    }

    /// A move teaches through derived placement, never as an explicit row, so the next
    /// move counts again; declined guests learn nothing; the space page and list_spaces count them.
    func testMoveTeachesParticipantsThroughTheirDerivedSpace() async throws {
        let db = try MeetDatabase(url: nil)
        let product = try db.createSpace(name: "Product"), other = try db.createSpace(name: "Other")
        _ = try db.savePerson(email: "keeps@example.test", PersonChanges(space: .id(other.id)))
        let meeting = event("review", daysAgo: 1, people: ["learns@example.test", "keeps@example.test", "declined@example.test"],
                            declined: ["declined@example.test"])
        try await reconcile(db, [meeting])
        let cardID = try card(db, meeting)
        try db.assignSpace(product.id, toCard: cardID, by: .owner)
        XCTAssertEqual(try db.personSpace(personID("learns@example.test")), PersonSpace(spaceID: product.id, source: .derived))
        XCTAssertEqual(try db.personSpace(personID("keeps@example.test")), PersonSpace(spaceID: other.id, source: .explicit))
        XCTAssertNil(try db.personSpace(personID("declined@example.test")), "a declined guest was not at the meeting")
        XCTAssertEqual(try db.spaceDirectory().personSpaces, [personID("keeps@example.test"): other.id], "no explicit row is written")
        try db.assignSpace(other.id, toCard: cardID, by: .owner)
        XCTAssertEqual(try db.personSpace(personID("learns@example.test")), PersonSpace(spaceID: other.id, source: .derived), "the next move counts again")
        let ids = ["learns@example.test", "keeps@example.test", "declined@example.test"].map(personID)
        try await db.writer.read { db in
            let derived = try MeetDatabase.derivedPersonSpaces(in: db)
            XCTAssertEqual(derived, [ids[0]: other.id])
            for id in ids {
                XCTAssertEqual(derived[id], try MeetDatabase.personSpace(id, in: db).flatMap { $0.source == .derived ? $0.spaceID : nil })
            }
        }
        let page = try XCTUnwrap(db.spacePage(other.id, feed: PersonFeedSettings(), now: now, timeZone: .gmt))
        XCTAssertEqual(Set(page.people.map(\.person.email)), ["learns@example.test", "keeps@example.test"], "explicit and derived members")
        let rig = try rig(db); defer { rig.stop() }
        let spacesList = try await call(rig, "list_spaces")
        let rows = try XCTUnwrap(spacesList["spaces"] as? [[String: Any]])
        XCTAssertEqual(rows.first { $0["name"] as? String == "Other" }?["peopleCount"] as? Int, 2)
    }

    // MARK: The row follows the card

    func testSpaceFollowsTheCardWhenARecordingLinksAndASecondRecordingInherits() async throws {
        let db = try MeetDatabase(url: nil)
        let space = try db.createSpace(name: "Ops")
        let meeting = event("planning", daysAgo: 1)
        try await reconcile(db, [meeting])
        let meetingID = MeetMeeting(event: meeting).id
        try db.assignSpace(space.id, toCard: meetingID, by: .owner)
        let first = try recording(db, "planning-a", at: meeting.start)
        try await db.link(noteID: first, to: meeting)
        XCTAssertEqual(try db.cardSpace(first)?.spaceID, space.id)
        XCTAssertEqual(try db.cardSpace(first)?.source, .owner)
        XCTAssertNil(try db.cardSpace(meetingID), "the row moved, it was not copied")
        let second = try recording(db, "planning-b", at: meeting.start.addingTimeInterval(900))
        try await db.attach(noteID: second, to: meetingID)
        XCTAssertEqual(try db.cardSpace(second)?.spaceID, space.id, "a second recording of the meeting inherits the first one's space")
        let inbox = try db.inbox(feed: PersonFeedSettings(), now: now, timeZone: .gmt)
        XCTAssertFalse(inbox.cards.contains { [first, second].contains($0.id) })
    }

    func testStrongerRowWinsWhenBothCardsHaveOne() async throws {
        let db = try MeetDatabase(url: nil)
        let byRule = try db.createSpace(name: "ByRule"), byOwner = try db.createSpace(name: "ByOwner")
        try db.setCalendarSpace(byRule.id, calendarID: "a")
        let meeting = event("merge", daysAgo: 1)
        try await reconcile(db, [meeting])
        let meetingID = MeetMeeting(event: meeting).id
        XCTAssertEqual(try db.cardSpace(meetingID)?.source, .rule)
        let note = try recording(db, "merge-rec", at: meeting.start)
        try db.assignSpace(byOwner.id, toCard: note, by: .owner)
        try await db.link(noteID: note, to: meeting)
        XCTAssertEqual(try db.cardSpace(note)?.spaceID, byOwner.id)
        XCTAssertNil(try db.cardSpace(meetingID))
    }

    // MARK: Delete

    func testDeleteSendsCardsToInboxAndClearsPeopleCalendarsAndResources() async throws {
        let db = try MeetDatabase(url: nil)
        let space = try db.createSpace(name: "Temp", context: "notes", resources: [SpaceResourceInput(url: "linear.app/team", title: "Linear")])
        try db.setCalendarSpace(space.id, calendarID: "a")
        let meeting = event("doomed", daysAgo: 1, people: ["member@example.test"])
        try await reconcile(db, [meeting])
        let cardID = try card(db, meeting)
        XCTAssertEqual(try spaceOf(db, cardID), space.id)
        try db.setPersonSpace(space.id, person: personID("member@example.test"))
        let promise = try db.createPromise(PromiseDraft(title: "Send deck", direction: .owe, personName: "Member", cardID: cardID)).promise
        try db.deleteSpace(space.id)
        try await db.writer.read { db in
            for table in ["cardSpaces", "personSpaces", "calendarSpaces", "spaceResources", "cardSpaceProposals"] {
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table) WHERE spaceID = ?", arguments: [space.id.uuidString]), 0, table)
            }
        }
        XCTAssertNil(try db.space(space.id))
        XCTAssertNotNil(try db.person(email: "member@example.test"), "people stay")
        XCTAssertNotNil(try db.promise(promise.id), "promises stay")
        XCTAssertTrue(try db.inbox(feed: PersonFeedSettings(), now: now, timeZone: .gmt).cards.contains { $0.id == cardID })
        await assertCode("space_not_found") { try db.deleteSpace(space.id) }
    }

    func testSpaceFieldsValidateAndResourcesKeepIdsByAddress() async throws {
        let db = try MeetDatabase(url: nil)
        await assertCode("space_name_taken") { try db.createSpace(name: "personal") }
        await assertCode("invalid_request") { try db.createSpace(name: String(repeating: "x", count: 61)) }
        await assertCode("invalid_request") { try db.createSpace(name: "Emoji", icon: "🙂", color: "green") }
        let space = try db.createSpace(name: "Design", description: "UI work", icon: "palette", color: "purple",
                                       resources: [SpaceResourceInput(url: "figma.com/file/1", title: "Figma"), SpaceResourceInput(url: "https://figma.com/file/1")])
        XCTAssertEqual(space.resources.map(\.url), ["https://figma.com/file/1"])
        XCTAssertEqual(space.cardIcon, .lucide("palette", color: NoteIconColor(rawValue: "purple")))
        let updated = try db.updateSpace(space.id, SpaceChanges(color: "#12AB34", resources: [.add(SpaceResourceInput(url: "notion.so/x")), .add(SpaceResourceInput(url: "figma.com/file/1", title: "Board"))]))
        XCTAssertEqual(updated.color, "#12ab34")
        XCTAssertEqual(updated.resources.map(\.title), ["Board", ""], "an address already there keeps its place and takes the title")
        XCTAssertEqual(updated.resources[0].id, space.resources[0].id)
        let emoji = try db.updateSpace(space.id, SpaceChanges(icon: "🎨"))
        XCTAssertEqual(emoji.icon, "🎨"); XCTAssertEqual(emoji.color, "")
    }

    // MARK: End-to-end placement scenarios

    func testParticipantTieFallsToTheCalendarSpace() async throws {
        let db = try MeetDatabase(url: nil)
        let product = try db.createSpace(name: "Product"), marketing = try db.createSpace(name: "Marketing"), company = try db.createSpace(name: "Company")
        for email in ["p1@example.test", "p2@example.test"] { _ = try db.savePerson(email: email, PersonChanges(space: .id(product.id))) }
        for email in ["m1@example.test", "m2@example.test"] { _ = try db.savePerson(email: email, PersonChanges(space: .id(marketing.id))) }
        try db.setCalendarSpace(company.id, calendarID: "a")
        let meeting = event("all-hands", daysAgo: 1, people: ["p1@example.test", "p2@example.test", "m1@example.test", "m2@example.test"])
        try await reconcile(db, [meeting])
        XCTAssertEqual(try spaceOf(db, card(db, meeting)), company.id)
    }

    func testOwnerChoiceSurvivesTheAgentOverMCP() async throws {
        let db = try MeetDatabase(url: nil)
        _ = try db.createSpace(name: "Work")
        let note = try recording(db, "private-talk", at: now.addingTimeInterval(-7200))
        try db.assignSpace(MeetDatabase.personalSpaceID, toCard: note, by: .owner)
        let rig = try rig(db); defer { rig.stop() }
        do { _ = try await call(rig, "update_meeting", ["meeting": note.uuidString, "space": "Work"]); XCTFail("Expected space_locked") }
        catch {
            let failure = AgentChannel.failure(error)
            XCTAssertEqual(failure["code"] as? String, "space_locked")
            XCTAssertEqual((failure["space"] as? [String: String])?["name"], "Personal", "the agent learns the owner's space")
        }
        let meeting = try await call(rig, "get_meeting", ["meeting": note.uuidString])
        XCTAssertEqual((meeting["space"] as? [String: Any])?["name"] as? String, "Personal")
        XCTAssertEqual((meeting["space"] as? [String: Any])?["source"] as? String, "owner")
    }

    func testMoveTeachesTheNextMeetingWithThatPerson() async throws {
        let db = try MeetDatabase(url: nil)
        let product = try db.createSpace(name: "Product")
        let first = event("intro", daysAgo: 5, people: ["new@example.test"])
        try await reconcile(db, [first])
        XCTAssertNil(try spaceOf(db, card(db, first)))
        try db.assignSpace(product.id, toCard: try card(db, first), by: .owner)
        let next = event("follow-up", daysAgo: 1, people: ["new@example.test"])
        try await reconcile(db, [first, next])
        XCTAssertEqual(try spaceOf(db, card(db, next)), product.id)
    }

    func testRecordingWithoutMeetingIsInboxUntilTheAgentPlacesIt() async throws {
        let db = try MeetDatabase(url: nil)
        let devops = try db.createSpace(name: "DevOps")
        let note = try recording(db, "lone-recording", at: now.addingTimeInterval(-7200))
        try await reconcile(db, [])
        let promise = try db.createPromise(PromiseDraft(title: "Check pipeline", direction: .owed, personName: "Lead", cardID: note), by: .agent("Agent")).promise
        var inbox = try db.inbox(feed: PersonFeedSettings(), now: now, timeZone: .gmt)
        XCTAssertEqual(inbox.cards.map(\.id), [note])
        XCTAssertEqual(inbox.promises.map(\.id), [promise.id], "triage promises are in the Inbox wherever their meeting is")
        XCTAssertEqual(inbox.count, 2)
        let rig = try rig(db); defer { rig.stop() }
        let saved = try await call(rig, "update_meeting", ["meeting": note.uuidString, "space": "DevOps"])
        XCTAssertEqual((saved["space"] as? [String: Any])?["id"] as? String, devops.id.uuidString)
        XCTAssertEqual((saved["space"] as? [String: Any])?["source"] as? String, "agent")
        inbox = try db.inbox(feed: PersonFeedSettings(), now: now, timeZone: .gmt)
        XCTAssertTrue(inbox.cards.isEmpty)
        XCTAssertEqual(try db.inboxCount(feed: PersonFeedSettings(), now: now, timeZone: .gmt), 1)
    }

    // MARK: MCP

    private struct Rig {
        let db: MeetDatabase
        let server: MeetMCPServer
        let socket: AgentSocketServer
        let directory: URL
        func stop() { socket.stop(); try? FileManager.default.removeItem(at: directory) }
    }
    private func rig(_ db: MeetDatabase) throws -> Rig {
        let app = AgentMeetingService(database: db, calendars: CalendarModel(source: MeetingTestSource([]),
            preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now)))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sp-" + UUID().uuidString.prefix(8))
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { try await app.respond($0) }
        return Rig(db: db, server: MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, socketDirectory: directory, agentName: "Tester"),
                   socket: socket, directory: directory)
    }
    private func call(_ rig: Rig, _ name: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        let server = rig.server
        return try await Task.detached { try server.call(name, args) }.value
    }

    func testMCPListSpacesFollowsTheOwnersOrder() async throws {
        let db = try MeetDatabase(url: nil)
        let work = try db.createSpace(name: "Work").id
        let garden = try db.createSpace(name: "Garden").id
        let rig = try rig(db); defer { rig.stop() }
        var list = try await call(rig, "list_spaces")
        var rows = try XCTUnwrap(list["spaces"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["name"] as? String }, ["Personal", "Work", "Garden"])
        // A drag in the sidebar or Settings › Spaces writes `reorderSpaces`.
        try db.reorderSpaces([garden, MeetDatabase.personalSpaceID, work])
        list = try await call(rig, "list_spaces")
        rows = try XCTUnwrap(list["spaces"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["name"] as? String }, ["Garden", "Personal", "Work"], "sidebar order, Personal included")
    }

    func testMCPReadAndWriteSpaces() async throws {
        let db = try MeetDatabase(url: nil)
        let rig = try rig(db); defer { rig.stop() }
        let created = try await call(rig, "save_space", ["name": "Garden", "description": "House and land", "icon": "house", "iconColor": "green",
                                                         "context": "Plot purchase and the bank loan.",
                                                         "addResources": [["url": "notion.so/garden", "title": "Plan"], ["url": "https://example.test/map"]]])
        XCTAssertEqual(created["created"] as? Bool, true)
        let id = try XCTUnwrap(created["id"] as? String)
        await assertCode("space_name_taken") { try await self.call(rig, "save_space", ["name": "garden"]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_space", ["id": id]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_space", ["id": id, "context": "No base"]) }
        let changed = try await call(rig, "save_space", ["id": id, "context": "Updated context", "contextBase": "Plot purchase and the bank loan."])
        XCTAssertEqual(changed["created"] as? Bool, false)
        XCTAssertEqual(changed["context"] as? String, "Updated context")

        let list = try await call(rig, "list_spaces")
        let rows = try XCTUnwrap(list["spaces"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["name"] as? String }, ["Personal", "Garden"])
        XCTAssertEqual(rows[1]["resourcesCount"] as? Int, 2)
        XCTAssertEqual(rows[1]["hasContext"] as? Bool, true)

        let note = try recording(db, "loan-talk", at: now.addingTimeInterval(-7200))
        let inboxRead = try await call(rig, "get_meeting", ["meeting": note.uuidString])
        XCTAssertTrue(inboxRead["space"] is NSNull, "null is the Inbox")
        var listed = try await call(rig, "list_meetings", ["space": "none"])
        XCTAssertEqual((listed["meetings"] as? [[String: Any]])?.map { $0["id"] as? String }, [note.uuidString])

        let proposed = try await call(rig, "update_meeting", ["meeting": note.uuidString, "proposeSpace": "Garden", "proposeReason": "Talks about the plot"])
        XCTAssertTrue(proposed["space"] is NSNull)
        XCTAssertEqual(((proposed["spaceProposal"] as? [String: Any])?["space"] as? [String: Any])?["name"] as? String, "Garden")
        XCTAssertEqual((proposed["spaceProposal"] as? [String: Any])?["agent"] as? String, "Tester")
        listed = try await call(rig, "list_meetings", ["space": "none"])
        XCTAssertEqual((listed["meetings"] as? [[String: Any]])?.count, 1, "a proposal keeps the card in the Inbox")
        let proposedRow = try XCTUnwrap((listed["meetings"] as? [[String: Any]])?.first)
        XCTAssertEqual(((proposedRow["spaceProposal"] as? [String: Any])?["space"] as? [String: Any])?["name"] as? String, "Garden", "MCP-21")
        XCTAssertEqual((proposedRow["spaceProposal"] as? [String: Any])?["reason"] as? String, "Talks about the plot")

        _ = try await call(rig, "update_meeting", ["meeting": note.uuidString, "space": id])
        let read = try await call(rig, "get_meeting", ["meeting": note.uuidString])
        let space = try XCTUnwrap(read["space"] as? [String: Any])
        XCTAssertEqual(space["name"] as? String, "Garden")
        XCTAssertEqual(space["context"] as? String, "Updated context")
        XCTAssertEqual((space["resources"] as? [[String: Any]])?.map { $0["url"] as? String }, ["https://notion.so/garden", "https://example.test/map"])
        XCTAssertEqual((space["resources"] as? [[String: Any]])?.first?["title"] as? String, "Plan")
        XCTAssertNil(read["spaceProposal"], "placing clears the proposal")
        XCTAssertEqual(try db.spaceDirectory().proposals.count, 0)
        listed = try await call(rig, "list_meetings", ["space": "Garden"])
        XCTAssertEqual((listed["meetings"] as? [[String: Any]])?.first?["space"] as? [String: String], ["id": id, "name": "Garden"])
        listed = try await call(rig, "list_meetings", ["space": "none"])
        XCTAssertEqual((listed["meetings"] as? [[String: Any]])?.count, 0)
        await assertCode("space_not_found") { try await self.call(rig, "list_meetings", ["space": "Nope"]) }

        let page = try await call(rig, "get_space", ["space": "garden"])
        XCTAssertEqual(page["meetingsCount"] as? Int, 1)
        XCTAssertEqual((page["meetings"] as? [[String: Any]])?.first?["id"] as? String, note.uuidString)

        let person = try await call(rig, "save_person", ["email": "neighbor@example.test", "space": "Garden"])
        XCTAssertEqual((person["space"] as? [String: Any])?["source"] as? String, "explicit")
        let read2 = try await call(rig, "get_person", ["person": "neighbor@example.test"])
        XCTAssertEqual((read2["space"] as? [String: Any])?["name"] as? String, "Garden")
        _ = try await call(rig, "save_person", ["email": "neighbor@example.test", "space": ""])
        XCTAssertNil(try db.personSpace(personID("neighbor@example.test")))
        await assertCode("space_not_found") { try await self.call(rig, "save_person", ["email": "neighbor@example.test", "space": "Nope"]) }
        await assertCode("invalid_request") { try await self.call(rig, "update_meeting", ["meeting": note.uuidString, "space": "Garden", "proposeSpace": "Garden", "proposeReason": "x"]) }
        await assertCode("invalid_request") { try await self.call(rig, "update_meeting", ["meeting": note.uuidString, "proposeSpace": "Garden"]) }

        let tools = Set(MeetMCPServer.tools.compactMap { $0["name"] as? String })
        XCTAssertTrue(tools.isSuperset(of: ["list_spaces", "get_space", "save_space"]))
        XCTAssertFalse(tools.contains("delete_space"), "agents never delete spaces")
    }

    func testProtocolAndInstructionsLimit() {
        XCTAssertEqual(AgentChannel.version, 6)
        let instructions = MeetMCPServer.instructions
        XCTAssertTrue(instructions.contains("Spaces: read get_meeting space first."))
        XCTAssertLessThanOrEqual(instructions.unicodeScalars.count, 4096 - 300, "keep the 300-character headroom")
        XCTAssertLessThanOrEqual("Spaces: read get_meeting space first.".count, 45)
        let descriptions = MeetMCPServer.tools.filter { ["list_spaces", "update_meeting"].contains($0["name"] as? String) }
            .compactMap { $0["description"] as? String }.joined()
        for rule in ["space_locked", "proposeSpace", "Inbox"] { XCTAssertTrue(descriptions.contains(rule), rule) }
    }

    // MARK: Observation (SpacesModel, MeetModel)

    func testSpacesModelFollowsTheDatabaseAndMeetModelCountsTheInbox() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try recording(db, "observed", at: now.addingTimeInterval(-3600))
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now.addingTimeInterval(-30 * 86400)), timeZone: .gmt, now: { self.now })
        model.refreshFeed(now: now, timeZone: .gmt)
        try await waitUntil { model.inboxCount == 1 && model.spaces.spaces.map(\.name) == ["Personal"] }
        XCTAssertEqual(model.inboxCards.map(\.id), [note])
        let id = try XCTUnwrap(model.spaces.createSpace(name: "Observed", icon: "star"))
        model.spaces.move(card: note, to: id)
        try await waitUntil { model.inboxCount == 0 && model.spaces.space(forCard: note)?.id == id }
        XCTAssertEqual(model.spaces.source(forCard: note), .owner)
        // An agent write made elsewhere reaches the model too.
        try db.assignSpace(nil, toCard: note, by: .owner)
        try await waitUntil { model.inboxCount == 1 }
        model.spaces.selectedSpaceID = id
        model.spaces.move(card: note, to: id)
        try await waitUntil { model.spaces.page?.cards.map(\.id) == [note] }
        model.spaces.delete(id)
        try await waitUntil { model.spaces.spaces.count == 1 && model.inboxCount == 1 && model.spaces.selectedSpaceID == nil }
        model.spaces.createSpace(name: "personal")
        XCTAssertEqual(model.spaces.editError, "A space named “Personal” already exists.")
    }

    private func waitUntil(timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { XCTFail("condition not met in time", file: file, line: line); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
