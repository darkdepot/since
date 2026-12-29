import XCTest
import SwiftUI
import GRDB
@testable import MeetKit

@MainActor final class SecondaryRecordingTests: XCTestCase {
    private let now = calendarDate("2026-11-10T12:00:00Z")
    private var firstLaunch: Date { now.addingTimeInterval(-30 * 86_400) }
    private var feedSettings: PersonFeedSettings { PersonFeedSettings(disabledIDs: [], firstLaunch: firstLaunch) }

    private func calendarEvent(_ id: String, title: String, start: Date,
                               participants: [CalendarParticipant] = [CalendarParticipant(email: "mira@northwind.example", name: "Mira Cole")]) -> CalendarEvent {
        CalendarEvent(calendarItemExternalID: id, calendarID: "work", calendarTitle: "Work",
                      title: title, start: start, end: start.addingTimeInterval(3600),
                      attendees: participants.map(\.name), participants: participants,
                      ownerEmails: ["owner@studio.example"])
    }

    private func saveLocal(_ db: MeetDatabase, event: CalendarEvent?, start: Date, duration: Int,
                           title: String = "Local title", transcript: String = "Local transcript") async throws -> UUID {
        let recordingID = UUID()
        let noteID = RecordingNote.id(recordingID)
        let source = RecordingNote.source(recordingID)
        let stamp = MeetDatabase.timestamp(start)
        let meeting = event.map(MeetMeeting.init(event:))
        if let meeting {
            try await db.writer.write { raw in
                try MeetDatabase.store(meeting, in: raw, profileColor: .blue)
            }
        }
        try await db.writer.write { raw in
            try raw.execute(sql: """
                INSERT INTO notes (id, plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256)
                VALUES (?, ?, ?, ?, ?, 'ready', ?, ?)
                """, arguments: [noteID.uuidString, source, title, stamp, duration, transcript, MeetDatabase.hash(transcript)])
            try MeetDatabase.ensureProfile(noteID, color: .blue, in: raw)
        }
        if let event {
            try await db.link(noteID: noteID, to: event, kind: .manual)
        }
        return noteID
    }

    private func savePlaud(_ db: MeetDatabase, id: String, event: CalendarEvent?, start: Date, duration: Int,
                           title: String = "Plaud title", transcript: String = "Plaud transcript",
                           kind: MeetingLink = .auto) async throws -> UUID {
        let recording = try PlaudRecording(id: id, name: title, start: start, duration: TimeInterval(duration))
        let note = try XCTUnwrap(db.save(recording: recording, transcript: transcript))
        if let event {
            try await db.link(noteID: note.id, to: event, kind: kind)
        }
        return note.id
    }

    private func eventually(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<300 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition())
    }

    private func tableDump(_ db: MeetDatabase) throws -> [String: [[String]]] {
        try db.writer.read { raw in
            var dump: [String: [[String]]] = [:]
            for table in ["notes", "meetings", "noteMeetings", "cardSpaces", "promises", "people", "companies"] {
                let rows = try Row.fetchAll(raw, sql: "SELECT * FROM \(table) ORDER BY rowid")
                dump[table] = rows.map { row in row.columnNames.map { "\(row[$0] as DatabaseValue)" } }
            }
            return dump
        }
    }

    // MARK: AC1, AC2, AC3, AC6, AC8 — Arrival order, duration, every surface, cross-space, DB immutability

    func testBothArrivalOrdersAndDurationsProduceOneRowAcrossAllSurfacesAndLeaveDatabaseUnchanged() async throws {
        let cases: [(name: String, localFirst: Bool, localDuration: Int, plaudDuration: Int)] = [
            ("local-first-shorter", true, 900, 3600),
            ("local-first-longer", true, 4200, 1200),
            ("plaud-first-shorter", false, 900, 3600),
            ("plaud-first-longer", false, 4200, 1200),
            ("plaud-first-equal", false, 1800, 1800)
        ]

        for scenario in cases {
            let db = try MeetDatabase(url: nil)
            let spaceA = try db.createSpace(name: "Alpha Space")
            let spaceB = try db.createSpace(name: "Beta Space")
            let mira = CalendarParticipant(email: "mira@northwind.example", name: "Mira Cole")

            // 1. Shared calendar meeting with BOTH own recording and Plaud recording.
            let sharedEvent = calendarEvent("shared-call", title: "Weekly Sync", start: now.addingTimeInterval(-7200), participants: [mira])
            // 2. Plaud-only calendar meeting (AC6).
            let plaudOnlyEvent = calendarEvent("plaud-only", title: "Design Check", start: now.addingTimeInterval(-14_400), participants: [mira])
            // 3. Standalone Plaud recording without calendar event (AC6).
            let standalonePlaud = try await savePlaud(db, id: "standalone-plaud", event: nil,
                                                      start: now.addingTimeInterval(-10_800), duration: 600,
                                                      title: "Voice Memo", transcript: "Standalone memo")
            // 4. Standalone local recording without calendar event (AC6).
            let standaloneLocal = try await saveLocal(db, event: nil, start: now.addingTimeInterval(-9000), duration: 700,
                                                      title: "Ad-hoc Call", transcript: "Local ad-hoc")
            let plaudOnly = try await savePlaud(db, id: "only-plaud", event: plaudOnlyEvent,
                                                start: plaudOnlyEvent.start, duration: 1500,
                                                title: "Plaud Design", transcript: "Plaud only transcript")

            let ownID: UUID
            let plaudID: UUID
            if scenario.localFirst {
                ownID = try await saveLocal(db, event: sharedEvent, start: sharedEvent.start, duration: scenario.localDuration,
                                            title: "Local Sync", transcript: "Local spoke about quartz")
                plaudID = try await savePlaud(db, id: "shared-plaud", event: sharedEvent, start: sharedEvent.start.addingTimeInterval(60),
                                              duration: scenario.plaudDuration, title: "Plaud Sync", transcript: "Plaud captured obsidian")
            } else {
                plaudID = try await savePlaud(db, id: "shared-plaud", event: sharedEvent, start: sharedEvent.start.addingTimeInterval(60),
                                              duration: scenario.plaudDuration, title: "Plaud Sync", transcript: "Plaud captured obsidian")
                ownID = try await saveLocal(db, event: sharedEvent, start: sharedEvent.start, duration: scenario.localDuration,
                                            title: "Local Sync", transcript: "Local spoke about quartz")
            }

            // Put own recording in Space A and secondary Plaud recording in Space B (AC3).
            try db.assignSpace(spaceA.id, toCard: ownID, by: .owner)
            try db.assignSpace(spaceB.id, toCard: plaudID, by: .owner)
            try db.assignSpace(spaceA.id, toCard: plaudOnly, by: .owner)
            // Leave standaloneLocal and standalonePlaud in Inbox (no space row).

            let dumpBefore = try tableDump(db)
            let changesBefore = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT total_changes()") }

            // Meetings feed (AC1, AC2, AC6)
            let snapshot = try db.meetingSnapshot()
            let feed = MeetingRules.feed(snapshot, disabledIDs: [], firstLaunch: firstLaunch, now: now, timeZone: .gmt)
            XCTAssertEqual(feed.map(\.id), [ownID, standaloneLocal, standalonePlaud, plaudOnly], scenario.name)
            XCTAssertFalse(feed.contains { $0.id == plaudID }, scenario.name)
            XCTAssertEqual(NoteFeedItem.recordingDetails(feed), [:], "Single visible own recording gets no length detail: \(scenario.name)")

            // Partial card resolution sees sibling recording (AC3)
            let resolvedPlaud = try await db.writer.read { try MeetingCardResolver.card(plaudID, in: $0) }
            XCTAssertEqual(resolvedPlaud?.isSecondaryRecording, true, scenario.name)
            let resolvedBatch = try await db.writer.read { try MeetingCardResolver.cards([plaudID], in: $0) }
            XCTAssertEqual(resolvedBatch[plaudID]?.isSecondaryRecording, true, scenario.name)

            // Inbox (AC3): neither ownID (in Space A) nor plaudID (secondary) is in Inbox.
            let inbox = try db.inbox(feed: feedSettings, now: now, timeZone: .gmt)
            XCTAssertEqual(Set(inbox.cards.map(\.id)), [standaloneLocal, standalonePlaud], scenario.name)

            // Also verify when own is in Space A and secondary Plaud has NO space (Inbox): still excluded from Inbox!
            let resolvedAll = MeetingCardResolver(snapshot: snapshot).cards
            var placedWithoutPlaud = try db.spaceDirectory().cardSpaces
            placedWithoutPlaud[plaudID] = nil
            XCTAssertEqual(Set(SpaceInbox.cards(resolvedAll, placed: placedWithoutPlaud).map(\.id)),
                           [standaloneLocal, standalonePlaud], scenario.name)

            // Spaces (AC3): Space A has ownID + plaudOnly; Space B has NO cards (plaudID is secondary).
            let pageA = try XCTUnwrap(db.spacePage(spaceA.id, feed: feedSettings, now: now, timeZone: .gmt))
            let pageB = try XCTUnwrap(db.spacePage(spaceB.id, feed: feedSettings, now: now, timeZone: .gmt))
            XCTAssertEqual(pageA.cards.map(\.id), [ownID, plaudOnly], scenario.name)
            XCTAssertEqual(pageB.cards.map(\.id), [], scenario.name)

            // People (AC3): Mira attended sharedEvent + plaudOnlyEvent = 2 meetings, NOT 3.
            let people = try db.people(now: now, disabledIDs: [], firstLaunch: firstLaunch, timeZone: .gmt)
            let miraSummary = try XCTUnwrap(people.first { $0.person.email == "mira@northwind.example" })
            XCTAssertEqual(miraSummary.meetingsCount, 2, scenario.name)
            let miraCards = try db.personMeetings(miraSummary.person.id, now: now, disabledIDs: [], firstLaunch: firstLaunch, timeZone: .gmt)
            XCTAssertEqual(miraCards.map(\.id), [ownID, plaudOnly], scenario.name)
            // Person's derived space follows own recording (Space A), not secondary Plaud (Space B), regardless of arrival order.
            XCTAssertEqual(try db.personSpace(miraSummary.person.id)?.spaceID, spaceA.id, scenario.name)

            // Companies (AC3): Northwind has 2 meetings, NOT 3.
            let companies = try db.companySummaries(now: now, disabledIDs: [], firstLaunch: firstLaunch, timeZone: .gmt)
            let northwind = try XCTUnwrap(companies.first { $0.company.domains.contains("northwind.example") })
            XCTAssertEqual(northwind.meetingsCount, 2, scenario.name)
            let launch = firstLaunch
            let companyPage = try await db.writer.read {
                try MeetDatabase.companyPage(northwind.id, in: $0, now: now, disabledIDs: [], firstLaunch: launch, timeZone: .gmt)
            }
            XCTAssertEqual(companyPage?.cards.map(\.id), [ownID, plaudOnly], scenario.name)
            XCTAssertEqual(try db.companyMeetings(northwind.id, now: now, disabledIDs: [], firstLaunch: firstLaunch, timeZone: .gmt).map(\.id),
                           [ownID, plaudOnly], scenario.name)

            // Agent MCP lists & counts (AC3)
            let server = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, feed: { self.feedSettings })
            let allAgentMeetings = try XCTUnwrap(server.call("list_meetings", [:])["meetings"] as? [[String: Any]])
            XCTAssertEqual(allAgentMeetings.compactMap { $0["id"] as? String },
                           [ownID, standaloneLocal, standalonePlaud, plaudOnly].map(\.uuidString), scenario.name)
            let personAgentMeetings = try XCTUnwrap(server.call("list_meetings", ["person": "mira@northwind.example"])["meetings"] as? [[String: Any]])
            XCTAssertEqual(personAgentMeetings.compactMap { $0["id"] as? String }, [ownID, plaudOnly].map(\.uuidString), scenario.name)
            let companyAgentMeetings = try XCTUnwrap(server.call("list_meetings", ["company": "northwind.example"])["meetings"] as? [[String: Any]])
            XCTAssertEqual(companyAgentMeetings.compactMap { $0["id"] as? String }, [ownID, plaudOnly].map(\.uuidString), scenario.name)
            let spaceAAgentMeetings = try XCTUnwrap(server.call("list_meetings", ["space": "Alpha Space"])["meetings"] as? [[String: Any]])
            XCTAssertEqual(spaceAAgentMeetings.compactMap { $0["id"] as? String }, [ownID, plaudOnly].map(\.uuidString), scenario.name)
            let spaceBAgentMeetings = try XCTUnwrap(server.call("list_meetings", ["space": "Beta Space"])["meetings"] as? [[String: Any]])
            XCTAssertEqual(spaceBAgentMeetings.compactMap { $0["id"] as? String }, [], scenario.name)
            let inboxAgentMeetings = try XCTUnwrap(server.call("list_meetings", ["space": "none"])["meetings"] as? [[String: Any]])
            XCTAssertEqual(Set(inboxAgentMeetings.compactMap { $0["id"] as? String }),
                           Set([standaloneLocal, standalonePlaud].map(\.uuidString)), scenario.name)

            let agentSpaces = try XCTUnwrap(server.call("list_spaces", [:])["spaces"] as? [[String: Any]])
            XCTAssertEqual(agentSpaces.first { $0["name"] as? String == "Alpha Space" }?["meetingsCount"] as? Int, 2, scenario.name)
            XCTAssertEqual(agentSpaces.first { $0["name"] as? String == "Beta Space" }?["meetingsCount"] as? Int, 0, scenario.name)
            let agentSpaceB = try server.call("get_space", ["space": "Beta Space"])
            XCTAssertEqual(agentSpaceB["meetingsCount"] as? Int, 0, scenario.name)
            let agentPeople = try XCTUnwrap(server.call("list_people", [:])["people"] as? [[String: Any]])
            XCTAssertEqual(agentPeople.first { $0["email"] as? String == "mira@northwind.example" }?["meetingsCount"] as? Int, 2, scenario.name)
            let agentCompanies = try XCTUnwrap(server.call("list_companies", [:])["companies"] as? [[String: Any]])
            XCTAssertEqual(agentCompanies.first { ($0["domains"] as? [String])?.contains("northwind.example") == true }?["meetingsCount"] as? Int, 2, scenario.name)

            // Key contract: exact-id reads on Plaud still work, and calendar-id still returns ambiguous!
            let plaudDetails = try server.call("get_meeting", ["meeting": plaudID.uuidString])
            XCTAssertEqual(plaudDetails["id"] as? String, plaudID.uuidString, scenario.name)
            let plaudTranscript = try server.call("get_transcript", ["meeting": plaudID.uuidString])
            XCTAssertEqual(plaudTranscript["text"] as? String, "Plaud captured obsidian", scenario.name)
            XCTAssertThrowsError(try server.call("get_meeting", ["meeting": sharedEvent.meetingID.uuidString])) { error in
                guard case MeetReadError.ambiguous(let candidates) = error else { return XCTFail("Expected ambiguous, got \(error)") }
                XCTAssertEqual(Set(candidates.map(\.id)), [ownID, plaudID], scenario.name)
            }

            // AC8: DB contents and recording IDs completely unchanged after all reads.
            XCTAssertEqual(try tableDump(db), dumpBefore, scenario.name)
            let changesAfter = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT total_changes()") }
            XCTAssertEqual(changesAfter, changesBefore, scenario.name)
        }
    }

    // MARK: AC5 — Search finds both recordings; promises from secondary Plaud keep title and source navigation

    func testSearchFindsBothRecordingsAndSecondaryPlaudPromisesKeepTitleAndNavigation() async throws {
        let db = try MeetDatabase(url: nil)
        let spaceA = try db.createSpace(name: "Core")
        let spaceB = try db.createSpace(name: "Archive")
        let event = calendarEvent("budget-sync", title: "Quarterly Review", start: now.addingTimeInterval(-7200))
        let ownID = try await saveLocal(db, event: event, start: event.start, duration: 1200,
                                        title: "Local Quarterly", transcript: "**Speaker 1** · 0:10\nWe discussed amberstone targets.")
        let plaudID = try await savePlaud(db, id: "plaud-quarterly", event: event, start: event.start, duration: 1800,
                                          title: "Plaud Quarterly", transcript: "**Speaker 1** · 0:45\nI will send the cobaltite roadmap on Friday.")
        try db.assignSpace(spaceA.id, toCard: ownID, by: .owner)
        try db.assignSpace(spaceB.id, toCard: plaudID, by: .owner)

        // App search finds words from both recordings.
        XCTAssertEqual(try db.appSearch("amberstone").map(\.id), [ownID])
        XCTAssertEqual(try db.appSearch("cobaltite").map(\.id), [plaudID])
        XCTAssertEqual(try db.search("cobaltite").map(\.id), [plaudID])

        // Create a triage promise anchored to the secondary Plaud recording (like an agent would).
        let created = try db.createPromise(
            PromiseDraft(title: "Send cobaltite roadmap", direction: .owe, personName: "Mira Cole",
                         cardID: plaudID, quote: "send the cobaltite roadmap", quoteAt: 45),
            by: .agent("Dot")
        )
        XCTAssertEqual(created.promise.status.stage, .triage)

        // Inbox promise retains meeting title & date even though Plaud is hidden from Inbox cards.
        let inbox = try db.inbox(feed: feedSettings, now: now, timeZone: .gmt)
        XCTAssertTrue(inbox.cards.isEmpty)
        let inboxPromise = try XCTUnwrap(inbox.promises.first { $0.promise.id == created.promise.id })
        XCTAssertEqual(inboxPromise.meetingTitle, "Quarterly Review")
        XCTAssertEqual(inboxPromise.meetingDate, MeetMeeting(event: event).start)

        let observedInboxPromises = try await db.writer.read { try MeetDatabase.inboxPromiseItems(in: $0) }
        XCTAssertEqual(observedInboxPromises.first { $0.promise.id == created.promise.id }?.meetingTitle, "Quarterly Review")

        // Space B page hides the secondary Plaud card, but its promise still carries the meeting title!
        let spaceBPage = try XCTUnwrap(db.spacePage(spaceB.id, feed: feedSettings, now: now, timeZone: .gmt))
        XCTAssertTrue(spaceBPage.cards.isEmpty)
        let spacePromise = try XCTUnwrap(spaceBPage.promises.first { $0.promise.id == created.promise.id })
        XCTAssertEqual(spacePromise.meetingTitle, "Quarterly Review")
        XCTAssertEqual(spacePromise.meetingDate, MeetMeeting(event: event).start)

        // App PromisesStore resolves meeting chip and jumps to the Plaud recording's page & quote!
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(firstLaunch),
                              timeZone: .gmt, now: { self.now })
        await eventually { model.feedItems.map(\.id) == [ownID] }
        let store = DatabasePromisesStore(database: db, feed: { model.feedItems }, card: { model.storedCard($0) },
                                          feedItem: { model.feedItem($0) }, now: { self.now })
        let chip = try XCTUnwrap(store.meeting(cardID: plaudID))
        XCTAssertEqual(chip.id, plaudID)
        XCTAssertEqual(chip.title, "Quarterly Review")
        model.openMeeting(at: PromiseJump(cardID: plaudID, utterance: 0))
        XCTAssertEqual(model.selectedID, plaudID)
        XCTAssertEqual(model.selectedNote?.id, plaudID)
        XCTAssertEqual(model.selectedTab, .transcript)
    }

    // MARK: AC4 & AC9 — Bidirectional switching on meeting page; open Plaud page does not close when own recording appears

    func testMeetingRecordingsOrderSwitchingAndOpenPlaudSurvivesOwnRecordingArrival() async throws {
        let db = try MeetDatabase(url: nil)
        let event = calendarEvent("live-sync", title: "Architecture Sync", start: now.addingTimeInterval(-3600))
        let plaudID = try await savePlaud(db, id: "plaud-arch", event: event, start: event.start, duration: 2400,
                                          title: "Plaud Arch", transcript: "Plaud transcript")
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(firstLaunch),
                              timeZone: .gmt, now: { self.now })
        await eventually { model.feedItems.map(\.id) == [plaudID] }

        // Open the Plaud recording page first.
        model.selectedID = plaudID
        XCTAssertEqual(model.selectedNote?.id, plaudID)

        // Now an own recording appears for the same meeting!
        let ownID = try await saveLocal(db, event: event, start: event.start, duration: 1800,
                                        title: "Local Arch", transcript: "Local transcript")
        await eventually { model.feedItems.map(\.id) == [ownID] }

        // AC9: The open Plaud page MUST NOT close or jump away.
        XCTAssertEqual(model.selectedID, plaudID)
        let plaudNote = try XCTUnwrap(model.selectedNote)
        XCTAssertEqual(plaudNote.id, plaudID)
        XCTAssertTrue(plaudNote.isSecondaryRecording)

        // AC4: On the Plaud page, both recordings are listed, own FIRST.
        let fromPlaud = model.meetingRecordings(for: plaudNote)
        XCTAssertEqual(fromPlaud.map(\.id), [ownID, plaudID])

        // Switch from Plaud -> Own.
        model.selectedID = ownID
        let ownNote = try XCTUnwrap(model.selectedNote)
        XCTAssertEqual(ownNote.id, ownID)
        XCTAssertFalse(ownNote.isSecondaryRecording)

        // AC4: On the Own page, both recordings are listed, own FIRST.
        let fromOwn = model.meetingRecordings(for: ownNote)
        XCTAssertEqual(fromOwn.map(\.id), [ownID, plaudID])

        // Switch back from Own -> Plaud.
        model.selectedID = plaudID
        XCTAssertEqual(model.selectedNote?.id, plaudID)
    }

    // MARK: AC7 — Deleting or unlinking own recording brings Plaud back to all lists

    func testDeletingOrUnlinkingOwnRecordingRestoresPlaudInAllLists() async throws {
        for mode in ["delete", "relink"] {
            let db = try MeetDatabase(url: nil)
            let space = try db.createSpace(name: "Product")
            let mira = CalendarParticipant(email: "mira@northwind.example", name: "Mira Cole")
            let event = calendarEvent("restore-event", title: "Roadmap", start: now.addingTimeInterval(-7200), participants: [mira])
            let otherEvent = calendarEvent("other-event", title: "Other Call", start: now.addingTimeInterval(-3600), participants: [])
            let ownID = try await saveLocal(db, event: event, start: event.start, duration: 1200)
            let plaudID = try await savePlaud(db, id: "plaud-restore-\(mode)", event: event, start: event.start, duration: 1800)
            try db.assignSpace(space.id, toCard: ownID, by: .owner)
            try db.assignSpace(space.id, toCard: plaudID, by: .owner)

            let server = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, feed: { self.feedSettings })
            XCTAssertEqual(MeetingRules.feed(try db.meetingSnapshot(), disabledIDs: [], firstLaunch: firstLaunch, now: now, timeZone: .gmt).map(\.id), [ownID], mode)

            if mode == "delete" {
                let ownNote = try XCTUnwrap(db.note(ownID))
                try await db.commitNoteDeletion(ownNote, at: now)
            } else {
                try await db.link(noteID: ownID, to: otherEvent, kind: .manual)
            }

            let feed = MeetingRules.feed(try db.meetingSnapshot(), disabledIDs: [], firstLaunch: firstLaunch, now: now, timeZone: .gmt)
            XCTAssertTrue(feed.contains { $0.id == plaudID }, mode)
            XCTAssertEqual(try db.spacePage(space.id, feed: feedSettings, now: now, timeZone: .gmt)?.cards.contains { $0.id == plaudID }, true, mode)
            let person = try XCTUnwrap(db.people(now: now, disabledIDs: [], firstLaunch: firstLaunch, timeZone: .gmt).first { $0.person.email == "mira@northwind.example" })
            XCTAssertEqual(person.meetingsCount, 1, mode)
            XCTAssertEqual(try db.personMeetings(person.id, now: now, disabledIDs: [], firstLaunch: firstLaunch, timeZone: .gmt).map(\.id), [plaudID], mode)
            let company = try XCTUnwrap(db.companySummaries(now: now, disabledIDs: [], firstLaunch: firstLaunch, timeZone: .gmt).first { $0.company.domains.contains("northwind.example") })
            XCTAssertEqual(company.meetingsCount, 1, mode)
            let agentMeetings = try XCTUnwrap(server.call("list_meetings", [:])["meetings"] as? [[String: Any]])
            XCTAssertTrue(agentMeetings.contains { $0["id"] as? String == plaudID.uuidString }, mode)
        }
    }

    // MARK: AC6 — Two own recordings or two Plaud recordings without own keep recordingDetails

    func testTwoOwnRecordingsAndTwoPlaudWithoutOwnRemainVisibleWithDurationDetails() async throws {
        let db = try MeetDatabase(url: nil)
        let ownEvent = calendarEvent("two-own", title: "Two Local", start: now.addingTimeInterval(-7200))
        let plaudEvent = calendarEvent("two-plaud", title: "Two Plaud", start: now.addingTimeInterval(-14_400))

        let own1 = try await saveLocal(db, event: ownEvent, start: ownEvent.start, duration: 900)
        let own2 = try await saveLocal(db, event: ownEvent, start: ownEvent.start.addingTimeInterval(1000), duration: 3600)
        let plaud1 = try await savePlaud(db, id: "p1", event: plaudEvent, start: plaudEvent.start, duration: 1200)
        let plaud2 = try await savePlaud(db, id: "p2", event: plaudEvent, start: plaudEvent.start.addingTimeInterval(1300), duration: 2700)

        let feed = MeetingRules.feed(try db.meetingSnapshot(), disabledIDs: [], firstLaunch: firstLaunch, now: now, timeZone: .gmt)
        XCTAssertEqual(Set(feed.map(\.id)), [own1, own2, plaud1, plaud2])
        let details = NoteFeedItem.recordingDetails(feed)
        XCTAssertEqual(details[own1], "15 min")
        XCTAssertEqual(details[own2], "1 h")
        XCTAssertEqual(details[plaud1], "20 min")
        XCTAssertEqual(details[plaud2], "45 min")
    }

    // MARK: list_meetings finds Plaud-only words across filters and pagination

    func testListMeetingsFindsMeetingByWordOnlyInPlaudAcrossAllFilters() async throws {
        for localFirst in [true, false] {
            let db = try MeetDatabase(url: nil)
            let spaceA = try db.createSpace(name: "Alpha Space")
            let spaceB = try db.createSpace(name: "Beta Space")
            let mira = CalendarParticipant(email: "mira@northwind.example", name: "Mira Cole")
            let lena = CalendarParticipant(email: "lena@pinecrest.example", name: "Lena Park")

            let sharedEvent = calendarEvent("s427-shared", title: "Weekly Sync", start: now.addingTimeInterval(-7200), participants: [mira])
            let inboxEvent = calendarEvent("s427-inbox", title: "Inbox Review", start: now.addingTimeInterval(-10_800), participants: [mira])
            let otherEvent = calendarEvent("s427-other", title: "Vendor Check", start: now.addingTimeInterval(-14_400), participants: [lena])

            let ownID: UUID
            let plaudID: UUID
            if localFirst {
                ownID = try await saveLocal(db, event: sharedEvent, start: sharedEvent.start, duration: 1200,
                                            title: "Local Weekly", transcript: "Local team discussed amberstone milestones and shared quartz budget.")
                plaudID = try await savePlaud(db, id: "s427-plaud-shared", event: sharedEvent, start: sharedEvent.start.addingTimeInterval(30),
                                              duration: 1800, title: "Plaud Weekly", transcript: "Plaud recorded cobaltite details and shared quartz recap.")
            } else {
                plaudID = try await savePlaud(db, id: "s427-plaud-shared", event: sharedEvent, start: sharedEvent.start.addingTimeInterval(30),
                                              duration: 1800, title: "Plaud Weekly", transcript: "Plaud recorded cobaltite details and shared quartz recap.")
                ownID = try await saveLocal(db, event: sharedEvent, start: sharedEvent.start, duration: 1200,
                                            title: "Local Weekly", transcript: "Local team discussed amberstone milestones and shared quartz budget.")
            }
            let inboxOwnID = try await saveLocal(db, event: inboxEvent, start: inboxEvent.start, duration: 900,
                                                 title: "Local Inbox", transcript: "Local inbox transcript.")
            let inboxPlaudID = try await savePlaud(db, id: "s427-plaud-inbox", event: inboxEvent, start: inboxEvent.start,
                                                   duration: 1000, title: "Plaud Inbox", transcript: "Plaud captured malachite action item.")
            _ = try await savePlaud(db, id: "s427-plaud-other", event: otherEvent, start: otherEvent.start,
                                    duration: 600, title: "Vendor Notes", transcript: "Pinecrest vendor discussion.")

            try db.assignSpace(spaceA.id, toCard: ownID, by: .owner)
            try db.assignSpace(spaceB.id, toCard: plaudID, by: .owner)
            try db.assignSpace(spaceB.id, toCard: inboxPlaudID, by: .owner)

            let dumpBefore = try tableDump(db)
            let server = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, feed: { self.feedSettings })
            let label = localFirst ? "localFirst" : "plaudFirst"

            // AC1: general list_meetings finds Plaud-only word and returns own recording id + Plaud snippet.
            let general = try XCTUnwrap(server.call("list_meetings", ["query": "cobaltite"])["meetings"] as? [[String: Any]])
            XCTAssertEqual(general.compactMap { $0["id"] as? String }, [ownID.uuidString], label)
            XCTAssertTrue((general.first?["snippet"] as? String ?? "").localizedCaseInsensitiveContains("cobaltite"), "\(label): \(general)")

            // AC2: person filter
            let byPerson = try XCTUnwrap(server.call("list_meetings", ["query": "cobaltite", "person": "mira@northwind.example"])["meetings"] as? [[String: Any]])
            XCTAssertEqual(byPerson.compactMap { $0["id"] as? String }, [ownID.uuidString], label)
            XCTAssertTrue((byPerson.first?["snippet"] as? String ?? "").localizedCaseInsensitiveContains("cobaltite"), label)

            // AC2: company filter
            let byCompany = try XCTUnwrap(server.call("list_meetings", ["query": "cobaltite", "company": "northwind.example"])["meetings"] as? [[String: Any]])
            XCTAssertEqual(byCompany.compactMap { $0["id"] as? String }, [ownID.uuidString], label)
            XCTAssertTrue((byCompany.first?["snippet"] as? String ?? "").localizedCaseInsensitiveContains("cobaltite"), label)

            // AC2: space where own recording lives finds it; space where only secondary Plaud sits does not.
            let byOwnSpace = try XCTUnwrap(server.call("list_meetings", ["query": "cobaltite", "space": "Alpha Space"])["meetings"] as? [[String: Any]])
            XCTAssertEqual(byOwnSpace.compactMap { $0["id"] as? String }, [ownID.uuidString], label)
            XCTAssertTrue((byOwnSpace.first?["snippet"] as? String ?? "").localizedCaseInsensitiveContains("cobaltite"), label)

            let byPlaudSpace = try XCTUnwrap(server.call("list_meetings", ["query": "cobaltite", "space": "Beta Space"])["meetings"] as? [[String: Any]])
            XCTAssertEqual(byPlaudSpace.compactMap { $0["id"] as? String }, [], label)

            // Inbox space ("none") when own recording has no space and secondary Plaud is in Beta Space.
            let byInbox = try XCTUnwrap(server.call("list_meetings", ["query": "malachite", "space": "none"])["meetings"] as? [[String: Any]])
            XCTAssertEqual(byInbox.compactMap { $0["id"] as? String }, [inboxOwnID.uuidString], label)
            XCTAssertTrue((byInbox.first?["snippet"] as? String ?? "").localizedCaseInsensitiveContains("malachite"), label)

            // Combined words: calendar title + Plaud-only word, and own transcript word + Plaud-only word.
            let titlePlusPlaud = try XCTUnwrap(server.call("list_meetings", ["query": "Weekly cobaltite"])["meetings"] as? [[String: Any]])
            XCTAssertEqual(titlePlusPlaud.compactMap { $0["id"] as? String }, [ownID.uuidString], label)
            XCTAssertTrue((titlePlusPlaud.first?["snippet"] as? String ?? "").localizedCaseInsensitiveContains("cobaltite"), label)

            let ownPlusPlaud = try XCTUnwrap(server.call("list_meetings", ["query": "amberstone cobaltite"])["meetings"] as? [[String: Any]])
            XCTAssertEqual(ownPlusPlaud.compactMap { $0["id"] as? String }, [ownID.uuidString], label)

            // Word in BOTH recordings returns one row (own id) with snippet from own recording.
            let inBoth = try XCTUnwrap(server.call("list_meetings", ["query": "quartz"])["meetings"] as? [[String: Any]])
            XCTAssertEqual(inBoth.compactMap { $0["id"] as? String }, [ownID.uuidString], label)
            XCTAssertTrue((inBoth.first?["snippet"] as? String ?? "").contains("budget"), label)

            // App search and database remain untouched.
            XCTAssertEqual(try db.appSearch("cobaltite").map(\.id), [plaudID], label)
            XCTAssertEqual(try tableDump(db), dumpBefore, label)
        }
    }

    func testListMeetingsPaginationWithDualRecordingsHasNoDuplicatesOrDrops() async throws {
        let db = try MeetDatabase(url: nil)
        let mira = CalendarParticipant(email: "mira@northwind.example", name: "Mira Cole")

        // 1. Dual meeting: word ONLY in Plaud (newest)
        let e1 = calendarEvent("page-1", title: "Sync One", start: now.addingTimeInterval(-3600), participants: [mira])
        let own1 = try await saveLocal(db, event: e1, start: e1.start, duration: 900, transcript: "Own one text.")
        let plaud1 = try await savePlaud(db, id: "p-page-1", event: e1, start: e1.start, duration: 1200, transcript: "Plaud one mentions zirconium alpha.")

        // 2 & 3. Two meetings at the EXACT same start timestamp to exercise id tie-breaking across a page boundary.
        let tiedStart = now.addingTimeInterval(-7200)
        let e2 = calendarEvent("page-2", title: "Sync Two", start: tiedStart, participants: [mira])
        let own2 = try await saveLocal(db, event: e2, start: tiedStart, duration: 900, transcript: "Own two mentions zirconium beta.")
        let plaud2 = try await savePlaud(db, id: "p-page-2", event: e2, start: tiedStart, duration: 1200, transcript: "Plaud two mentions zirconium beta.")

        let e3 = calendarEvent("page-3", title: "Sync Three", start: tiedStart, participants: [mira])
        let own3 = try await saveLocal(db, event: e3, start: tiedStart, duration: 900, transcript: "Own three plain text.")
        let plaud3 = try await savePlaud(db, id: "p-page-3", event: e3, start: tiedStart, duration: 1200, transcript: "Plaud three mentions zirconium gamma.")

        // 4. Dual meeting with TWO own recordings + 1 Plaud recording where word is ONLY in Plaud.
        let e4 = calendarEvent("page-4", title: "Sync Four", start: now.addingTimeInterval(-10_800), participants: [mira])
        let own4a = try await saveLocal(db, event: e4, start: e4.start, duration: 600, transcript: "Own four A.")
        let own4b = try await saveLocal(db, event: e4, start: e4.start.addingTimeInterval(300), duration: 700, transcript: "Own four B.")
        let plaud4 = try await savePlaud(db, id: "p-page-4", event: e4, start: e4.start, duration: 1500, transcript: "Plaud four mentions zirconium delta.")

        // 5. Plaud-only calendar meeting with the word.
        let e5 = calendarEvent("page-5", title: "Sync Five", start: now.addingTimeInterval(-14_400), participants: [mira])
        let plaudOnly5 = try await savePlaud(db, id: "p-page-5", event: e5, start: e5.start, duration: 1200, transcript: "Plaud five mentions zirconium epsilon.")

        // 6. Dual meeting WITHOUT the word (must not appear in filtered search, appears in unfiltered).
        let e6 = calendarEvent("page-6", title: "Sync Six", start: now.addingTimeInterval(-18_000), participants: [mira])
        let own6 = try await saveLocal(db, event: e6, start: e6.start, duration: 900, transcript: "Own six unrelated.")
        let plaud6 = try await savePlaud(db, id: "p-page-6", event: e6, start: e6.start, duration: 1200, transcript: "Plaud six unrelated.")

        let secondaryIDs = Set([plaud1, plaud2, plaud3, plaud4, plaud6].map(\.uuidString))
        let server = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, feed: { self.feedSettings })

        func collectAllPages(query: String, limit: Int) throws -> (rows: [[String: Any]], pageCount: Int) {
            var all: [[String: Any]] = []
            var cursor: String?
            var pages = 0
            while true {
                var args: [String: Any] = ["limit": limit]
                if !query.isEmpty { args["query"] = query }
                if let cursor { args["cursor"] = cursor }
                let response = try server.call("list_meetings", args)
                let rows = try XCTUnwrap(response["meetings"] as? [[String: Any]])
                all.append(contentsOf: rows)
                pages += 1
                let hasNext = response["hasNextPage"] as? Bool ?? false
                if !hasNext {
                    XCTAssertNil(response["cursor"])
                    break
                }
                cursor = try XCTUnwrap(response["cursor"] as? String)
                XCTAssertLessThan(pages, 20, "Pagination loop did not terminate")
            }
            return (all, pages)
        }

        // Filtered query ("zirconium") across multiple page sizes.
        let singleFiltered = try collectAllPages(query: "zirconium", limit: 100).rows
        let expectedFourth = min(own4a.uuidString, own4b.uuidString)
        let tiedPair = [own2.uuidString, own3.uuidString].sorted()
        let expectedFilteredIDs = [own1.uuidString] + tiedPair + [expectedFourth, plaudOnly5.uuidString]
        XCTAssertEqual(singleFiltered.compactMap { $0["id"] as? String }, expectedFilteredIDs)

        for limit in [2, 3] {
            let paged = try collectAllPages(query: "zirconium", limit: limit)
            XCTAssertGreaterThanOrEqual(paged.pageCount, 2, "Must traverse at least two pages (limit=\(limit))")
            let ids = paged.rows.compactMap { $0["id"] as? String }
            XCTAssertEqual(ids, expectedFilteredIDs, "Mismatch for limit=\(limit)")
            XCTAssertEqual(Set(ids).count, ids.count, "Duplicate meeting across pages (limit=\(limit))")
            XCTAssertTrue(Set(ids).isDisjoint(with: secondaryIDs), "Secondary Plaud id leaked (limit=\(limit))")
            for row in paged.rows {
                XCTAssertTrue((row["snippet"] as? String ?? "").localizedCaseInsensitiveContains("zirconium"),
                              "Missing snippet on \(row)")
            }
        }

        // Unfiltered listing also keeps exact count/order across pages (includes both own4a & own4b, plus own6).
        let singleAll = try collectAllPages(query: "", limit: 100).rows
        let pagedAll = try collectAllPages(query: "", limit: 2)
        XCTAssertGreaterThanOrEqual(pagedAll.pageCount, 2)
        XCTAssertEqual(pagedAll.rows.compactMap { $0["id"] as? String }, singleAll.compactMap { $0["id"] as? String })
        XCTAssertTrue(singleAll.contains { $0["id"] as? String == own6.uuidString })
        XCTAssertTrue(Set(singleAll.compactMap { $0["id"] as? String }).isDisjoint(with: secondaryIDs))
    }

    // MARK: Two own recordings with direct match & transcript-backed snippets

    func testListMeetingsWithTwoOwnRecordingsAndDirectMatchReturnsOneRowWithLimitOne() async throws {
        let db = try MeetDatabase(url: nil)
        let mira = CalendarParticipant(email: "mira@northwind.example", name: "Mira Cole")

        // Ensure the non-matching own recording sorts BEFORE the matching own recording in cards order (smaller uuidString).
        func makeOrderedPair() -> (smaller: UUID, larger: UUID) {
            let a = UUID(), b = UUID()
            let idA = RecordingNote.id(a), idB = RecordingNote.id(b)
            return idA.uuidString < idB.uuidString ? (a, b) : (b, a)
        }
        func saveLocalWithID(_ recordingID: UUID, event: CalendarEvent, start: Date, duration: Int,
                             title: String, transcript: String) async throws -> UUID {
            let noteID = RecordingNote.id(recordingID)
            let source = RecordingNote.source(recordingID)
            let stamp = MeetDatabase.timestamp(start)
            try await db.writer.write { raw in
                try MeetDatabase.store(MeetMeeting(event: event), in: raw, profileColor: .blue)
                try raw.execute(sql: """
                    INSERT INTO notes (id, plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256)
                    VALUES (?, ?, ?, ?, ?, 'ready', ?, ?)
                    """, arguments: [noteID.uuidString, source, title, stamp, duration, transcript, MeetDatabase.hash(transcript)])
                try MeetDatabase.ensureProfile(noteID, color: .blue, in: raw)
            }
            try await db.link(noteID: noteID, to: event, kind: .manual)
            return noteID
        }

        // Case 1: Single word present in one of two own recordings (the second in card order) and in Plaud.
        let singleEvent = calendarEvent("s429-single", title: "Weekly Sync", start: now.addingTimeInterval(-3600), participants: [mira])
        let singlePair = makeOrderedPair()
        _ = try await saveLocalWithID(singlePair.smaller, event: singleEvent, start: singleEvent.start, duration: 600,
                                      title: "Local First", transcript: "Own first recording without keyword.")
        let singleMatchOwn = try await saveLocalWithID(singlePair.larger, event: singleEvent, start: singleEvent.start.addingTimeInterval(120), duration: 900,
                                                       title: "Local Second", transcript: "Own second recording mentions alabaster milestone.")
        _ = try await savePlaud(db, id: "s429-plaud-single", event: singleEvent, start: singleEvent.start, duration: 1200,
                                title: "Plaud Weekly", transcript: "Plaud also mentions alabaster milestone.")
        let olderSingleEvent = calendarEvent("s429-single-older", title: "Older Sync", start: now.addingTimeInterval(-7200), participants: [mira])
        let olderSingleOwn = try await saveLocal(db, event: olderSingleEvent, start: olderSingleEvent.start, duration: 600,
                                                 title: "Older Local", transcript: "Older meeting mentions alabaster too.")

        // Case 2: Calendar title word + transcript word in one of two own recordings, while Plaud matches the whole query.
        let titleEvent = calendarEvent("s429-title", title: "Quarterly Review", start: now.addingTimeInterval(-10_800), participants: [mira])
        let titlePair = makeOrderedPair()
        _ = try await saveLocalWithID(titlePair.smaller, event: titleEvent, start: titleEvent.start, duration: 600,
                                      title: "Local One", transcript: "Own first recording is unrelated.")
        let titleMatchOwn = try await saveLocalWithID(titlePair.larger, event: titleEvent, start: titleEvent.start.addingTimeInterval(120), duration: 900,
                                                      title: "Local Two", transcript: "Own second recording covers malachite rollout.")
        _ = try await savePlaud(db, id: "s429-plaud-title", event: titleEvent, start: titleEvent.start, duration: 1200,
                                title: "Quarterly Plaud", transcript: "Plaud covers malachite rollout.")
        let olderTitleEvent = calendarEvent("s429-title-older", title: "Quarterly Check", start: now.addingTimeInterval(-14_400), participants: [mira])
        let olderTitleOwn = try await saveLocal(db, event: olderTitleEvent, start: olderTitleEvent.start, duration: 600,
                                                title: "Older Quarterly", transcript: "Older quarterly malachite check.")

        let server = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, feed: { self.feedSettings })
        func collectAll(query: String, limit: Int) throws -> [[String: Any]] {
            var rows: [[String: Any]] = []
            var cursor: String?
            var pages = 0
            while true {
                var args: [String: Any] = ["query": query, "limit": limit]
                if let cursor { args["cursor"] = cursor }
                let response = try server.call("list_meetings", args)
                rows.append(contentsOf: try XCTUnwrap(response["meetings"] as? [[String: Any]]))
                pages += 1
                if response["hasNextPage"] as? Bool != true {
                    XCTAssertNil(response["cursor"])
                    break
                }
                cursor = try XCTUnwrap(response["cursor"] as? String)
                XCTAssertLessThan(pages, 10)
            }
            return rows
        }

        let singleRows = try collectAll(query: "alabaster", limit: 1)
        XCTAssertEqual(singleRows.compactMap { $0["id"] as? String }, [singleMatchOwn.uuidString, olderSingleOwn.uuidString])
        let singleSnippet = try XCTUnwrap(singleRows.first?["snippet"] as? String)
        XCTAssertTrue(singleSnippet.localizedCaseInsensitiveContains("alabaster"), singleSnippet)
        XCTAssertTrue(singleSnippet.contains("Own second"), singleSnippet)

        let titleRows = try collectAll(query: "Quarterly malachite", limit: 1)
        XCTAssertEqual(titleRows.compactMap { $0["id"] as? String }, [titleMatchOwn.uuidString, olderTitleOwn.uuidString])
        let titleSnippet = try XCTUnwrap(titleRows.first?["snippet"] as? String)
        XCTAssertTrue(titleSnippet.localizedCaseInsensitiveContains("malachite"), titleSnippet)
        XCTAssertTrue(titleSnippet.contains("Own second"), titleSnippet)
    }

    func testListMeetingsSnippetComesFromTranscriptMatchingQueryWord() async throws {
        let db = try MeetDatabase(url: nil)
        let mira = CalendarParticipant(email: "mira@northwind.example", name: "Mira Cole")

        // Case 1: Two words — first only in raw own recording title, second only in Plaud transcript.
        let e1 = calendarEvent("s429-snippet-1", title: "Weekly Sync", start: now.addingTimeInterval(-3600), participants: [mira])
        let own1 = try await saveLocal(db, event: e1, start: e1.start, duration: 900,
                                       title: "Local Obsidian", transcript: "Own recording covered ordinary sprint status.")
        _ = try await savePlaud(db, id: "s429-plaud-snippet-1", event: e1, start: e1.start, duration: 1200,
                                title: "Plaud Sync", transcript: "Plaud captured cobaltite launch plan.")

        // Case 2: Single word — only in raw own recording title, while Plaud transcript actually contains it.
        let e2 = calendarEvent("s429-snippet-2", title: "Design Sync", start: now.addingTimeInterval(-7200), participants: [mira])
        let own2 = try await saveLocal(db, event: e2, start: e2.start, duration: 900,
                                       title: "Local Topaz", transcript: "Own transcript without the search term.")
        _ = try await savePlaud(db, id: "s429-plaud-snippet-2", event: e2, start: e2.start, duration: 1200,
                                title: "Plaud Design", transcript: "Plaud discussed topaz prototype milestones.")

        // Case 3: Calendar title + own raw title + own transcript (no Plaud), with > 30 words before the transcript match.
        let e3 = calendarEvent("s429-snippet-3", title: "Sprint Review", start: now.addingTimeInterval(-10_800), participants: [mira])
        let padding = Array(repeating: "agenda", count: 35).joined(separator: " ")
        let own3 = try await saveLocal(db, event: e3, start: e3.start, duration: 900,
                                       title: "Local Garnet", transcript: "\(padding) and then we reviewed peridot metrics in detail.")

        let server = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, feed: { self.feedSettings })

        for query in ["Obsidian cobaltite", "cobaltite Obsidian"] {
            let rows = try XCTUnwrap(server.call("list_meetings", ["query": query])["meetings"] as? [[String: Any]])
            XCTAssertEqual(rows.compactMap { $0["id"] as? String }, [own1.uuidString], query)
            let snippet = try XCTUnwrap(rows.first?["snippet"] as? String, query)
            XCTAssertTrue(snippet.localizedCaseInsensitiveContains("cobaltite"), "\(query): got snippet '\(snippet)'")
        }

        let topazRows = try XCTUnwrap(server.call("list_meetings", ["query": "topaz"])["meetings"] as? [[String: Any]])
        XCTAssertEqual(topazRows.compactMap { $0["id"] as? String }, [own2.uuidString])
        let topazSnippet = try XCTUnwrap(topazRows.first?["snippet"] as? String)
        XCTAssertTrue(topazSnippet.localizedCaseInsensitiveContains("topaz"), "got snippet '\(topazSnippet)'")

        let peridotRows = try XCTUnwrap(server.call("list_meetings", ["query": "Sprint Garnet peridot"])["meetings"] as? [[String: Any]])
        XCTAssertEqual(peridotRows.compactMap { $0["id"] as? String }, [own3.uuidString])
        let peridotSnippet = try XCTUnwrap(peridotRows.first?["snippet"] as? String)
        XCTAssertTrue(peridotSnippet.localizedCaseInsensitiveContains("peridot"), "got snippet '\(peridotSnippet)'")
    }

    // MARK: MCP description check

    func testListMeetingsDescriptionMentionsLocalRecordingPreference() throws {
        let tool = try XCTUnwrap(MeetMCPServer.tools.first { $0["name"] as? String == "list_meetings" })
        let description = try XCTUnwrap(tool["description"] as? String)
        XCTAssertTrue(description.contains("local recording"), description)
        XCTAssertTrue(description.contains("Plaud recording"), description)
    }
}
