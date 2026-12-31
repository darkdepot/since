import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

/// Spaces UI (project Meet Spaces): model behaviour over the in-memory store, and screen
/// renders across Spaces screens in both themes.
@MainActor final class SpacesUITests: XCTestCase {

    // MARK: Model (the data branch's SpacesModel over InMemorySpacesStore)

    func testSidebarListAndInboxProjection() throws {
        let spaces = SpacesPreview.model()
        XCTAssertEqual(spaces.spaces.map(\.name), ["Mobile App", "Platform", "Cabin Build", "Personal"], "by position")
        XCTAssertEqual(spaces.inboxCount, 4, "two recordings, one calendar meeting, one new promise")
        XCTAssertTrue(spaces.inboxNewestFirst, "newest first by default, like Linear (UI-01)")
        let items = spaces.inboxItems
        XCTAssertEqual(items.map(\.reason), ["New promise from 11-20 Безопасность инфраструктуры и автоматизация деплоя",
                                             "Calendar", "Recording", "Recording"], "the source only, no «No space» (UI-02)")
        XCTAssertEqual(items.map { spaces.shortDate($0.date) }, ["Nov 21", "Nov 19", "Oct 23", "Oct 22"])
        XCTAssertEqual(spaces.selectedInboxItem?.id, SpacesPreview.domainPromise, "the first row opens")
        spaces.inboxFilter = .promises
        XCTAssertEqual(spaces.inboxItems.map(\.id), [SpacesPreview.domainPromise])
        spaces.inboxFilter = .meetings
        XCTAssertEqual(spaces.inboxItems.count, 3)
        spaces.inboxFilter = .all; spaces.inboxNewestFirst = false
        XCTAssertEqual(spaces.inboxItems.first?.id, SpacesPreview.onCall, "Oldest first in Display options")
        spaces.inboxNewestFirst = true
        XCTAssertEqual(spaces.proposal(forCard: SpacesPreview.onCall)?.space.id, SpacesPreview.platform)
        XCTAssertEqual(spaces.space(forCard: SpacesPreview.sprint)?.name, "Mobile App")
        XCTAssertEqual(spaces.space(forPerson: SpacesPreview.robin)?.name, "Mobile App")
        XCTAssertEqual(spaces.space(forCalendar: SpacesPreview.personalCalendar)?.name, "Personal")
        XCTAssertNil(spaces.space(forCalendar: SpacesPreview.workCalendar))
    }

    /// A date of another year shows it; recordings of one meeting say their length.
    func testInboxDateYearAndRecordingLengths() throws {
        let spaces = SpacesPreview.model()
        let today = spaces.now()
        XCTAssertFalse(spaces.shortDate(today).contains(","), spaces.shortDate(today))
        XCTAssertTrue(spaces.shortDate(today.addingTimeInterval(-400 * 86_400)).hasSuffix(", 2025"), spaces.shortDate(today.addingTimeInterval(-400 * 86_400)))
        XCTAssertEqual([1_800, 3_600, 3_597, 25_242].map(MeetingCard.length), ["30 min", "1 h", "1 h", "7 h 1 min"])
        let meeting = MeetMeeting(id: UUID(), calendarItemExternalID: "sync", occurrenceStart: "", calendarID: "a", calendarTitle: "Work", title: "Cycle Sync",
                                  start: "2026-11-16T10:00:00Z", end: "2026-11-16T11:00:00Z", attendees: [])
        func recording(_ seconds: Int) -> MeetNoteSummary {
            MeetNoteSummary(id: UUID(), plaudID: UUID().uuidString, title: "Cycle Sync", plaudTitle: "Cycle Sync", manualTitle: nil,
                            start: "2026-11-16T10:00:36Z", durationSeconds: seconds, transcriptStatus: .ready)
        }
        let short = MeetingCard(recording: recording(3_597), meeting: meeting), long = MeetingCard(recording: recording(25_242), meeting: meeting)
        let alone = MeetingCard(recording: recording(600), meeting: nil)
        XCTAssertEqual(MeetingCard.recordingDetails([short, long, alone]), [short.id: "1 h", long.id: "7 h 1 min"])
        XCTAssertEqual(MeetingCard.recordingDetails([short, alone]), [:], "one recording: nothing to tell apart")
        XCTAssertEqual(PersonMeeting.rows([short, long]).map(\.detail), ["1 h", "7 h 1 min"])
    }

    func testSpacePageProjection() throws {
        let spaces = SpacesPreview.model()
        spaces.open(SpacesPreview.product)
        XCTAssertEqual(spaces.days(for: SpacesPreview.product).map { spaces.dayLabel($0.date) }, ["Tue, Nov 17"])
        XCTAssertEqual(spaces.openPromises(SpacesPreview.product).map(\.title), ["Отправить заметки к релизу отчётов"])
        let people = spaces.peopleRows(SpacesPreview.product)
        XCTAssertEqual(people.map(\.person.displayName), ["Avery Chen", "Jordan Blake", "Robin Montgomery"], "equal counts sort by name")
        XCTAssertEqual(people.map(\.meetingCount), [1, 1, 1])
        XCTAssertEqual(spaces.avatars(card: SpacesPreview.sprint).count, 3, "the meeting's people, not the owner")
        XCTAssertEqual(spaces.resources(SpacesPreview.product).map(\.displayTitle), ["Отчёты: интерфейс", "Тёмная тема", "Push-уведомления"])
        XCTAssertEqual(spaces.candidates(for: SpacesPreview.product).map(\.displayName), ["Casey Morgan", "Quinn Harper"])
        spaces.open(SpacesPreview.cabin)
        XCTAssertTrue(spaces.days(for: SpacesPreview.cabin).isEmpty)
        XCTAssertTrue(spaces.peopleRows(SpacesPreview.cabin).isEmpty)
        XCTAssertTrue(spaces.isLoaded(SpacesPreview.cabin))
        XCTAssertFalse(spaces.isLoaded(SpacesPreview.product), "only the open page is loaded")
    }

    func testSpaceEmptyStateVariantsAndOpenInboxButton() async throws {
        let model = try await signedInModel()
        let people = SpacesPreview.peopleModel()
        let spaces = SpacesPreview.model(people: people)
        XCTAssertGreaterThan(spaces.inboxCount, 0, "precondition: shared Inbox has items")

        // While the page is not loaded, no empty state is shown.
        spaces.open(SpacesPreview.product)
        let unloadedCabin = try XCTUnwrap(spaces.space(SpacesPreview.cabin))
        XCTAssertFalse(spaces.isLoaded(unloadedCabin.id))
        let loadingText = try renderedText(SpaceColumn(spaces: spaces, space: unloadedCabin, openMeeting: { _ in }).frame(width: 700))
        XCTAssertFalse(loadingText.contains("This space is empty for now"), loadingText)
        XCTAssertFalse(loadingText.contains("No meetings or promises yet"), loadingText)
        XCTAssertFalse(loadingText.contains("Open Inbox"), loadingText)

        func renderColumn() throws -> String {
            let space = try XCTUnwrap(spaces.selectedSpace)
            return try renderedText(SpaceColumn(spaces: spaces, space: space, openMeeting: { _ in }).frame(width: 700))
        }
        func assertNoHintLabels(_ text: String, expectedDetail: String, file: StaticString = #filePath, line: UInt = #line) {
            let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            for forbidden in ["Meetings", "Promises", "People"] {
                XCTAssertFalse(lines.contains(forbidden), "Unexpected standalone hint label \(forbidden) in: \(text)", file: file, line: line)
            }
            let keep: (Character) -> Bool = { $0.isLetter || $0.isNumber }
            let normalized = String(text.filter(keep)).replacingOccurrences(of: String(expectedDetail.filter(keep)), with: "")
            for forbidden in ["Meetings", "Promises", "People"] {
                XCTAssertNil(normalized.range(of: forbidden), "Unexpected hint label \(forbidden) outside detail in: \(text)", file: file, line: line)
            }
        }
        func assertOpenInboxWithoutCount(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
            let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            XCTAssertTrue(lines.contains("Open Inbox"), "Expected exact 'Open Inbox' button line without count: \(text)", file: file, line: line)
            XCTAssertFalse(text.contains(where: \.isNumber), "Open Inbox button must not include Inbox count digits: \(text)", file: file, line: line)
        }

        // 1. Completely empty space: no meetings, promises, people, resources, or context.
        spaces.open(SpacesPreview.cabin)
        XCTAssertFalse(spaces.hasSidebarContent(SpacesPreview.cabin))
        let emptyDetail = "Add meetings, promises and people to this space."
        let emptyText = try renderColumn()
        XCTAssertTrue(emptyText.contains("This space is empty for now"), emptyText)
        XCTAssertTrue(emptyText.contains(emptyDetail), emptyText)
        XCTAssertFalse(emptyText.contains("No meetings or promises yet"), emptyText)
        assertOpenInboxWithoutCount(emptyText)
        assertNoHintLabels(emptyText, expectedDetail: emptyDetail)
        try assertOpenInboxButtonOpensInbox(spaces)

        // App sidebar keeps its Inbox counter unchanged.
        XCTAssertEqual(spaces.inboxCount, 4)
        let sidebar = try renderedText(MeetAppSidebar(settings: .constant(false), section: .constant(.general),
                                                      main: .space(SpacesPreview.cabin), spaces: spaces).frame(height: 900))
        let emptyInboxSpaces = SpacesPreview.model(store: SpacesPreview.emptyInboxStore(), people: people)
        let emptyInboxSidebar = try renderedText(MeetAppSidebar(settings: .constant(false), section: .constant(.general),
                                                                main: .space(SpacesPreview.cabin), spaces: emptyInboxSpaces).frame(height: 900))
        let inboxLine = sidebar.components(separatedBy: .newlines).first { $0.hasPrefix("Inbox") }
        let emptyInboxLine = emptyInboxSidebar.components(separatedBy: .newlines).first { $0.hasPrefix("Inbox") }
        XCTAssertNotNil(inboxLine)
        XCTAssertNotEqual(inboxLine, emptyInboxLine, "Sidebar must keep showing its Inbox counter when Inbox is non-empty")

        // 2a. Space with one person only (no meetings or open promises).
        let partialDetail = "Meetings and promises from this space will appear here."
        spaces.addPerson(SpacesPreview.quinn, to: SpacesPreview.cabin)
        XCTAssertTrue(spaces.hasSidebarContent(SpacesPreview.cabin))
        let personOnlyText = try renderColumn()
        XCTAssertTrue(personOnlyText.contains("No meetings or promises yet"), personOnlyText)
        XCTAssertTrue(personOnlyText.contains(partialDetail), personOnlyText)
        XCTAssertFalse(personOnlyText.contains("This space is empty for now"), personOnlyText)
        assertOpenInboxWithoutCount(personOnlyText)
        assertNoHintLabels(personOnlyText, expectedDetail: partialDetail)
        try capture(MeetView(model: model, people: people, spaces: spaces), name: "spaces-f2-no-meetings-space")
        try assertOpenInboxButtonOpensInbox(spaces)

        spaces.removePerson(SpacesPreview.quinn, from: SpacesPreview.cabin)
        XCTAssertFalse(spaces.hasSidebarContent(SpacesPreview.cabin))
        XCTAssertTrue(try renderColumn().contains("This space is empty for now"))

        // 2b. Space with one resource only.
        try spaces.saveResource(nil, url: "https://example.test/spec", title: "Spec", space: SpacesPreview.cabin)
        XCTAssertTrue(spaces.hasSidebarContent(SpacesPreview.cabin))
        let resourceOnlyText = try renderColumn()
        XCTAssertTrue(resourceOnlyText.contains("No meetings or promises yet"), resourceOnlyText)
        XCTAssertTrue(resourceOnlyText.contains(partialDetail), resourceOnlyText)
        XCTAssertFalse(resourceOnlyText.contains("This space is empty for now"), resourceOnlyText)
        assertOpenInboxWithoutCount(resourceOnlyText)
        assertNoHintLabels(resourceOnlyText, expectedDetail: partialDetail)
        let resourceID = try XCTUnwrap(spaces.resources(SpacesPreview.cabin).first?.id)
        spaces.deleteResource(resourceID, space: SpacesPreview.cabin)
        XCTAssertFalse(spaces.hasSidebarContent(SpacesPreview.cabin))
        XCTAssertTrue(try renderColumn().contains("This space is empty for now"))

        // 2c. Space with context only.
        XCTAssertTrue(spaces.setContext("Notes for cabin builders", for: SpacesPreview.cabin))
        XCTAssertTrue(spaces.hasSidebarContent(SpacesPreview.cabin))
        let contextOnlyText = try renderColumn()
        XCTAssertTrue(contextOnlyText.contains("No meetings or promises yet"), contextOnlyText)
        XCTAssertTrue(contextOnlyText.contains(partialDetail), contextOnlyText)
        XCTAssertFalse(contextOnlyText.contains("This space is empty for now"), contextOnlyText)
        assertOpenInboxWithoutCount(contextOnlyText)
        assertNoHintLabels(contextOnlyText, expectedDetail: partialDetail)
        XCTAssertTrue(spaces.setContext("", for: SpacesPreview.cabin))
        XCTAssertFalse(spaces.hasSidebarContent(SpacesPreview.cabin))
        XCTAssertTrue(try renderColumn().contains("This space is empty for now"))
    }

    private func assertOpenInboxButtonOpensInbox(_ spaces: SpacesModel, file: StaticString = #filePath, line: UInt = #line) throws {
        let space = try XCTUnwrap(spaces.selectedSpace, file: file, line: line)
        let state = SpaceColumn.emptyState(spaces: spaces, space: space)
        XCTAssertEqual(state.button, "Open Inbox", file: file, line: line)
        XCTAssertNil(state.accessory, file: file, line: line)
        XCTAssertFalse(spaces.showsInbox, file: file, line: line)
        state.action()
        XCTAssertTrue(spaces.showsInbox, "Open Inbox button must open Inbox", file: file, line: line)
        XCTAssertNil(spaces.selectedSpaceID, file: file, line: line)
        spaces.open(space.id)
    }

    func testMoveFromInboxAdvancesSelectionAndKeepInInbox() throws {
        let store = SpacesPreview.store()
        let spaces = SpacesPreview.model(store: store)
        spaces.inboxNewestFirst = false // Oldest first: the promise follows the calendar meeting.
        spaces.showInbox()
        spaces.inboxSelection = SpacesPreview.journey
        spaces.move(card: SpacesPreview.journey, to: SpacesPreview.platform)
        XCTAssertNil(spaces.editError)
        XCTAssertEqual(spaces.space(forCard: SpacesPreview.journey)?.id, SpacesPreview.platform)
        XCTAssertEqual(spaces.source(forCard: SpacesPreview.journey), .owner)
        XCTAssertEqual(spaces.inboxCount, 3)
        XCTAssertEqual(spaces.inboxSelection, SpacesPreview.domainPromise, "the next row takes the place")
        // Keep in Inbox drops the agent's suggestion; the card stays.
        spaces.keepInInbox(card: SpacesPreview.onCall)
        XCTAssertNil(spaces.proposal(forCard: SpacesPreview.onCall))
        XCTAssertEqual(spaces.inboxCount, 3)
        // «Move to <suggested>» places the card and clears the suggestion.
        store.propose(SpaceProposal(cardID: SpacesPreview.cabinCall, spaceID: SpacesPreview.cabin, reason: "Plot and loan", agent: "Claude", createdAt: ""))
        spaces.acceptProposal(card: SpacesPreview.cabinCall)
        XCTAssertEqual(spaces.space(forCard: SpacesPreview.cabinCall)?.id, SpacesPreview.cabin)
        XCTAssertNil(spaces.proposal(forCard: SpacesPreview.cabinCall))
        XCTAssertEqual(spaces.inboxCount, 2)
        // Moving a card that has no space to «nothing» is a no-op.
        spaces.move(card: SpacesPreview.onCall, to: nil)
        XCTAssertEqual(spaces.inboxCount, 2)
    }

    func testPromiseAcceptDeclineUsePromisesStatusChange() throws {
        let store = SpacesPreview.store()
        let spaces = SpacesPreview.model(store: store)
        let promisesStore = InMemoryPromisesStore(promises: SpacesPreview.promises.map { Promise(record: $0.promise) })
        let promises = PromisesModel(store: promisesStore, timeZone: .gmt, now: { SpacesPreview.now })
        spaces.promises = promises
        spaces.showInbox()
        spaces.inboxSelection = SpacesPreview.domainPromise
        spaces.accept(promise: SpacesPreview.domainPromise)
        XCTAssertNil(promises.editError)
        XCTAssertEqual(promises.store.promise(id: SpacesPreview.domainPromise)?.status.id, PromiseStatus.todo.id, "Accept moves it to Todo")
        // The database observation drops it from the Inbox; the in-memory store is told.
        store.replacePromises(SpacesPreview.promises.filter { $0.id != SpacesPreview.domainPromise })
        XCTAssertEqual(spaces.inboxCount, 3, "a promise out of Triage leaves the Inbox")
        spaces.decline(promise: SpacesPreview.releasePromise)
        XCTAssertEqual(promises.store.promise(id: SpacesPreview.releasePromise)?.status.id, PromiseStatus.canceled.id, "Decline moves it to Canceled")
        XCTAssertTrue(SpacesPreview.model(store: SpacesPreview.emptyInboxStore()).inboxItems.isEmpty)
    }

    func testCreateEditResourcesPeopleAndDelete() throws {
        let spaces = SpacesPreview.model()
        spaces.startNewSpace()
        XCTAssertEqual(spaces.draft?.color, "purple", "the palette continues after four spaces")
        XCTAssertEqual(spaces.draft?.icon, "box", "a new space starts with a box")
        XCTAssertNil(spaces.createSpace(), "a name first")
        XCTAssertEqual(spaces.editError, "Name the space first.")
        spaces.draft?.name = "Research"; spaces.draft?.description = "Interviews and notes"; spaces.draft?.icon = "rocket"
        let id = try XCTUnwrap(spaces.createSpace())
        XCTAssertNil(spaces.draft)
        XCTAssertEqual(spaces.selectedSpaceID, id, "the new space opens")
        XCTAssertEqual(spaces.spaces.last.map { [$0.name, $0.icon, $0.color] }, ["Research", "rocket", "purple"])
        spaces.startNewSpace(); spaces.draft?.name = "research"
        XCTAssertNil(spaces.createSpace())
        XCTAssertEqual(spaces.editError, "A space named “research” already exists.")
        spaces.cancelNewSpace()

        spaces.rename(id, to: "User Research")
        spaces.setDescription("Interviews", for: id)
        spaces.setContext("  Agent: put interviews here.  ", for: id)
        XCTAssertTrue(spaces.setIcon(.lucide("trees", color: .green), for: id))
        let space = try XCTUnwrap(spaces.space(id))
        XCTAssertEqual([space.name, space.description, space.context, space.icon, space.color], ["User Research", "Interviews", "Agent: put interviews here.", "trees", "green"])
        XCTAssertEqual(space.noteIcon, "lucide:trees:green")
        spaces.setIcon(.emoji("🧪"), for: id)
        XCTAssertEqual(spaces.space(id)?.noteIcon, "emoji:🧪")
        spaces.setIcon(.clear, for: id)
        XCTAssertNil(spaces.space(id)?.noteIcon)
        spaces.rename(id, to: String(repeating: "x", count: 61))
        XCTAssertEqual(spaces.editError, "Name the space in one line of at most 60 characters.")
        spaces.rename(id, to: "  ")
        XCTAssertEqual(spaces.space(id)?.name, "User Research", "an empty name is ignored")

        try spaces.saveResource(nil, url: "figma.com/file/abc", title: "", space: id)
        XCTAssertEqual(spaces.resources(id).map(\.url), ["https://figma.com/file/abc"])
        XCTAssertEqual(spaces.resources(id).first?.displayTitle, "figma.com/file/abc")
        XCTAssertThrowsError(try spaces.saveResource(nil, url: "https://figma.com/file/abc", title: "", space: id)) { error in
            XCTAssertEqual(error.localizedDescription, "This link is already in this space.")
        }
        XCTAssertThrowsError(try spaces.saveResource(nil, url: "ftp://files.test", title: "", space: id)) { error in
            XCTAssertEqual(error.localizedDescription, "Only http and https links can be added.")
        }
        let resource = try XCTUnwrap(spaces.resources(id).first)
        try spaces.saveResource(resource.id, url: resource.url, title: "Design file", space: id)
        XCTAssertEqual(spaces.resources(id).first?.displayTitle, "Design file")
        try spaces.saveResource(nil, url: "https://linear.app/example", title: "Linear", space: id)
        XCTAssertEqual(spaces.resources(id).map(\.displayTitle), ["Design file", "Linear"])
        spaces.deleteResource(spaces.resources(id)[0].id, space: id)
        XCTAssertEqual(spaces.resources(id).map(\.displayTitle), ["Linear"])

        spaces.addPerson(SpacesPreview.quinn, to: id)
        XCTAssertEqual(spaces.peopleRows(id).map(\.person.displayName), ["Quinn Harper"])
        spaces.setSpace(nil, forPerson: SpacesPreview.quinn)
        XCTAssertTrue(spaces.peopleRows(id).isEmpty)
        spaces.setSpace(SpacesPreview.platform, forCalendar: SpacesPreview.workCalendar)
        XCTAssertEqual(spaces.space(forCalendar: SpacesPreview.workCalendar)?.id, SpacesPreview.platform)

        // Delete space: cards return to Inbox, people and calendars lose the space, the window shows Inbox.
        spaces.open(SpacesPreview.platform)
        let before = spaces.inboxCount
        spaces.delete(SpacesPreview.platform)
        XCTAssertNil(spaces.editError)
        XCTAssertTrue(spaces.showsInbox)
        XCTAssertNil(spaces.space(SpacesPreview.platform))
        XCTAssertEqual(spaces.inboxCount, before + 1, "its recording is back in Inbox")
        XCTAssertNil(spaces.space(forPerson: SpacesPreview.casey))
        XCTAssertNil(spaces.space(forCalendar: SpacesPreview.workCalendar))
        XCTAssertNil(spaces.proposal(forCard: SpacesPreview.onCall), "a proposal for a deleted space is gone")
    }

    func testStoreChangesElsewhere() throws {
        let store = SpacesPreview.store()
        let spaces = SpacesPreview.model(store: store)
        spaces.open(SpacesPreview.cabin)
        try store.deleteSpace(SpacesPreview.cabin)
        XCTAssertNil(spaces.selectedSpaceID, "a space deleted by the agent closes its page")
        XCTAssertEqual(spaces.inboxCount, 4)
        store.propose(SpaceProposal(cardID: SpacesPreview.cabinCall, spaceID: SpacesPreview.personal, reason: "Looks personal", agent: "Claude", createdAt: ""))
        XCTAssertEqual(spaces.proposal(forCard: SpacesPreview.cabinCall)?.reason, "Looks personal")
        XCTAssertFalse(SpacesModel.app().hasSpaces, "the window starts empty until the database attaches")
        XCTAssertEqual(SpacesModel.duration(126 * 60), "2 h 6 min")
        XCTAssertEqual(SpacesModel.duration(36 * 60), "36 min")
        XCTAssertEqual(PromiseQuoteTime.text(891), "14:51")
        XCTAssertEqual(spaces.due("2026-11-24"), "Nov 24")
    }

    func testMeetingPickerHasNoMoveToInbox() throws {
        // Placed meetings omit «Move to Inbox» on purpose; only the Inbox offers «Keep in Inbox».
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let components = try String(contentsOf: root.appendingPathComponent("Sources/MeetKit/DesignSystem/SpacesComponents.swift"), encoding: .utf8)
        let screens = try String(contentsOf: root.appendingPathComponent("Sources/MeetKit/Screens/SpacesScreens.swift"), encoding: .utf8)
        XCTAssertNil((components + screens).range(of: "\"Move to Inbox\""), "the meeting page picker offers spaces only")
        XCTAssertNotNil(screens.range(of: "clearTitle: \"Keep in Inbox\""))
    }

    func testRecordingRowsUseTheFeedIconRule() throws {
        // Space page rows come from the same card mapping as the person page; a recording
        // without a calendar meeting is marked, a calendar meeting is not.
        let spaces = SpacesPreview.model()
        spaces.open(SpacesPreview.platform)
        let platform = spaces.days(for: SpacesPreview.platform).flatMap(\.meetings)
        XCTAssertEqual(platform.map(\.recording), [true], "11-20 is a Plaud recording without an event")
        spaces.open(SpacesPreview.product)
        XCTAssertEqual(spaces.days(for: SpacesPreview.product).flatMap(\.meetings).map(\.recording), [false], "Синк спринта is a calendar meeting")

        // The shared row icon (feed row and space/person rows): own icon first, else waveform
        // for a recording, else the calendar.
        let calendar = try iconPixels(MeetNoteIcon(title: "Sync", presentation: .row))
        let waveform = try iconPixels(MeetNoteIcon(title: "Sync", presentation: .row, recording: true))
        XCTAssertNotEqual(calendar, waveform, "a recording without its own icon draws the waveform")
        XCTAssertEqual(waveform, try iconPixels(MeetNoteIcon(title: "Sync", presentation: .row, recording: true)), "stable render")
        let own = try iconPixels(MeetNoteIcon(title: "Sync", icon: "lucide:rocket:green", presentation: .row))
        XCTAssertEqual(own, try iconPixels(MeetNoteIcon(title: "Sync", icon: "lucide:rocket:green", presentation: .row, recording: true)),
                       "the card's own icon wins over the recording fallback")
        XCTAssertEqual(try iconPixels(MeetNoteRow(title: "Sync", time: "21:03", recording: true).frame(width: 400)),
                       try iconPixels(MeetNoteRow(title: "Sync", time: "21:03", recording: true).frame(width: 400)))
        XCTAssertNotEqual(try iconPixels(MeetNoteRow(title: "Sync", time: "21:03", recording: true).frame(width: 400)),
                          try iconPixels(MeetNoteRow(title: "Sync", time: "21:03").frame(width: 400)), "the feed row uses the same rule")
        XCTAssertNotEqual(try iconPixels(MeetNoteRow(meeting: platform[0], time: "21:03", action: {}).frame(width: 600)),
                          try iconPixels(MeetNoteRow(meeting: PersonMeeting(id: platform[0].id, title: platform[0].title, start: platform[0].start,
                                                                           end: platform[0].end), time: "21:03", action: {}).frame(width: 600)),
                          "the space page row draws the waveform for the recording")
    }

    func testInboxEmptyStatePerFilter() throws {
        XCTAssertEqual(InboxEmptyState.content(filter: .promises, inboxIsEmpty: false).title, "No promises to review")
        XCTAssertEqual(InboxEmptyState.content(filter: .meetings, inboxIsEmpty: false).title, "No meetings to sort")
        for filter in InboxFilter.allCases {
            XCTAssertEqual(InboxEmptyState.content(filter: filter, inboxIsEmpty: true).title, "You're all caught up", "\(filter)")
        }
        XCTAssertEqual(InboxEmptyState.content(filter: .all, inboxIsEmpty: false).title, "You're all caught up")

        // Promises filter with no triage promises while meetings remain.
        let store = SpacesPreview.store()
        let spaces = SpacesPreview.model(store: store)
        store.replacePromises(SpacesPreview.promises.filter { $0.promise.status.stage != .triage })
        spaces.showInbox(); spaces.inboxFilter = .promises
        XCTAssertTrue(spaces.inboxItems.isEmpty)
        XCTAssertGreaterThan(spaces.inboxCount, 0)
        let promises = try renderedText(InboxScreen(spaces: spaces).frame(width: 1200, height: 700))
        XCTAssertTrue(promises.contains("No promises to review"), promises)
        XCTAssertFalse(promises.contains("all caught up"), promises)
        // Meetings filter with every card placed while a promise waits.
        let placed = SpacesPreview.emptyInboxStore()
        placed.replacePromises(SpacesPreview.promises)
        let meetings = SpacesPreview.model(store: placed)
        meetings.showInbox(); meetings.inboxFilter = .meetings
        let meetingsText = try renderedText(InboxScreen(spaces: meetings).frame(width: 1200, height: 700))
        XCTAssertTrue(meetingsText.contains("No meetings to sort"), meetingsText)
        // The whole Inbox empty: all caught up under any filter.
        let empty = SpacesPreview.model(store: SpacesPreview.emptyInboxStore())
        empty.showInbox(); empty.inboxFilter = .promises
        XCTAssertTrue(try renderedText(InboxScreen(spaces: empty).frame(width: 1200, height: 700)).contains("all caught up"))
    }

    func testInboxPromisePaneFitsAtNarrowAndWideWidths() throws {
        let spaces = SpacesPreview.model(people: SpacesPreview.peopleModel())
        let domain = try XCTUnwrap(SpacesPreview.promises.first)
        var measuredByWidth: [CGFloat: [String: CGRect]] = [:]
        for width: CGFloat in [356, 432, 676] {
            let frames = try measureBounds(
                InboxPromisePane(spaces: spaces, item: domain, openPromise: { _ in }, openMeeting: { _ in }, scrolls: false)
                    .frame(width: width, height: 640)
            )
            measuredByWidth[width] = frames
            let pane = try XCTUnwrap(frames["inbox-promise-pane"], "width \(width)")
            let accept = try XCTUnwrap(frames["inbox-accept"], "width \(width)")
            let decline = try XCTUnwrap(frames["inbox-decline"], "width \(width)")
            XCTAssertNil(frames["inbox-more"], "no overflow menu at \(width)")
            let body = try XCTUnwrap(frames["inbox-body"], "width \(width)")
            XCTAssertGreaterThanOrEqual(pane.minX, -0.5, "width \(width): \(pane)")
            XCTAssertLessThanOrEqual(pane.maxX, width + 0.5, "width \(width): \(pane)")
            XCTAssertLessThanOrEqual(pane.width, width + 0.5, "width \(width): \(pane)")
            for (name, frame) in [("accept", accept), ("decline", decline)] {
                XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(name) at \(width): \(frame)")
                XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(name) at \(width): \(frame)")
                XCTAssertEqual(frame.height, MeetSize.controlSm, accuracy: 1, "\(name) must stay single line at \(width)")
            }
            XCTAssertLessThanOrEqual(accept.maxX, decline.minX + 0.5, "Accept/Decline overlap at \(width)")
            XCTAssertGreaterThanOrEqual(body.minX, MeetSpacesMetrics.inboxBodyInset - 0.5, "leading inset at \(width): \(body)")
            XCTAssertLessThanOrEqual(body.maxX, width - MeetSpacesMetrics.inboxBodyInset + 0.5, "trailing inset at \(width): \(body)")
            if width < MeetSpacesMetrics.inboxBody + 2 * MeetSpacesMetrics.inboxBodyInset {
                XCTAssertEqual(body.width, width - 2 * MeetSpacesMetrics.inboxBodyInset, accuracy: 1, "narrow body at \(width)")
                XCTAssertEqual(body.minX, MeetSpacesMetrics.inboxBodyInset, accuracy: 1, "narrow leading margin at \(width)")
            } else {
                XCTAssertEqual(body.width, MeetSpacesMetrics.inboxBody, accuracy: 1, "wide body width at \(width)")
                XCTAssertEqual(body.minX, (width - MeetSpacesMetrics.inboxBody) / 2, accuracy: 1, "wide body stays centred at \(width)")
            }
        }
        // Labels on Accept and Decline must not shrink or truncate in the narrowest pane.
        let narrow = try XCTUnwrap(measuredByWidth[356])
        let wide = try XCTUnwrap(measuredByWidth[676])
        XCTAssertEqual(try XCTUnwrap(narrow["inbox-accept"]).width, try XCTUnwrap(wide["inbox-accept"]).width, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(narrow["inbox-decline"]).width, try XCTUnwrap(wide["inbox-decline"]).width, accuracy: 1)
    }

    func testInboxMeetingPaneFitsWithLongSuggestedSpaceName() throws {
        let store = SpacesPreview.store()
        let longSpaceID = try store.createSpace(name: "Безопасность инфраструктуры и автоматизация релизов",
                                                description: "", icon: "shield", color: "blue")
        store.propose(SpaceProposal(cardID: SpacesPreview.onCall, spaceID: longSpaceID,
                                    reason: "Упомянуты безопасность, релизы и инфраструктура.", agent: "Claude", createdAt: ""))
        let spaces = SpacesPreview.model(store: store, people: SpacesPreview.peopleModel())
        spaces.summary = { id in
            guard id == SpacesPreview.onCall else { return nil }
            return NoteSummary(id: id, body: """
            ### Decisions

            | Owner | Area | Target |
            | --- | --- | --- |
            | Robin Montgomery | Infrastructure security automation | Next release |
            """, writtenAt: "2026-11-20T12:00:00Z")
        }
        let onCall = try XCTUnwrap(spaces.card(SpacesPreview.onCall))
        var measuredByWidth: [CGFloat: [String: CGRect]] = [:]
        for width: CGFloat in [356, 432, 676] {
            let frames = try measureBounds(
                InboxCardPane(spaces: spaces, card: onCall, moveOpen: .constant(false), openMeeting: { _ in }, scrolls: false)
                    .frame(width: width, height: 640)
            )
            measuredByWidth[width] = frames
            let pane = try XCTUnwrap(frames["inbox-card-pane"], "width \(width)")
            let suggested = try XCTUnwrap(frames["inbox-move-suggested"], "width \(width)")
            let move = try XCTUnwrap(frames["inbox-move"], "width \(width)")
            XCTAssertNil(frames["inbox-more"], "no overflow menu at \(width)")
            let body = try XCTUnwrap(frames["inbox-body"], "width \(width)")
            let summary = try XCTUnwrap(frames["inbox-summary"], "width \(width)")
            XCTAssertGreaterThanOrEqual(pane.minX, -0.5, "width \(width): \(pane)")
            XCTAssertLessThanOrEqual(pane.maxX, width + 0.5, "width \(width): \(pane)")
            XCTAssertLessThanOrEqual(pane.width, width + 0.5, "width \(width): \(pane)")
            for (name, frame) in [("suggested", suggested), ("move", move)] {
                XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(name) at \(width): \(frame)")
                XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(name) at \(width): \(frame)")
                XCTAssertEqual(frame.height, MeetSize.controlSm, accuracy: 1, "\(name) must stay single line at \(width)")
            }
            XCTAssertGreaterThanOrEqual(suggested.width, 80, "suggested button remains readable at \(width): \(suggested)")
            XCTAssertLessThanOrEqual(suggested.maxX, move.minX + 0.5, "Suggested/Move overlap at \(width)")
            XCTAssertGreaterThanOrEqual(body.minX, MeetSpacesMetrics.inboxBodyInset - 0.5, "leading inset at \(width): \(body)")
            XCTAssertLessThanOrEqual(body.maxX, width - MeetSpacesMetrics.inboxBodyInset + 0.5, "trailing inset at \(width): \(body)")
            XCTAssertLessThanOrEqual(summary.maxX, body.maxX + 0.5, "summary stays inside body at \(width): \(summary)")
            if width < MeetSpacesMetrics.inboxBody + 2 * MeetSpacesMetrics.inboxBodyInset {
                XCTAssertEqual(body.width, width - 2 * MeetSpacesMetrics.inboxBodyInset, accuracy: 1, "narrow body at \(width)")
                XCTAssertEqual(body.minX, MeetSpacesMetrics.inboxBodyInset, accuracy: 1, "narrow leading margin at \(width)")
            } else {
                XCTAssertEqual(body.width, MeetSpacesMetrics.inboxBody, accuracy: 1, "wide body width at \(width)")
                XCTAssertEqual(body.minX, (width - MeetSpacesMetrics.inboxBody) / 2, accuracy: 1, "wide body stays centred at \(width)")
            }
        }
        // Only the suggested button shrinks to fit; «Move to space» keeps its full width.
        let narrow = try XCTUnwrap(measuredByWidth[356])
        let wide = try XCTUnwrap(measuredByWidth[676])
        XCTAssertEqual(try XCTUnwrap(narrow["inbox-move"]).width, try XCTUnwrap(wide["inbox-move"]).width, accuracy: 1)
        XCTAssertLessThan(try XCTUnwrap(narrow["inbox-move-suggested"]).width, try XCTUnwrap(wide["inbox-move-suggested"]).width)
    }

    func testEmptySpaceFitsInNarrowWindowAboveSidebarCards() async throws {
        let key = MeetNoteSidebarMetrics.storageKey
        let previousSidebarVisible = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer {
            if let previousSidebarVisible { UserDefaults.standard.set(previousSidebarVisible, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }

        let model = try await signedInModel()
        let people = SpacesPreview.peopleModel()
        let narrowSize = NSSize(width: 960, height: 672)

        // 1. Completely empty space in a 960×672 window with app sidebar open.
        let emptySpaces = SpacesPreview.model(people: people)
        emptySpaces.open(SpacesPreview.cabin)
        XCTAssertTrue(emptySpaces.isLoaded(SpacesPreview.cabin))
        XCTAssertFalse(emptySpaces.hasSidebarContent(SpacesPreview.cabin))

        let emptyFrames = try measureLiveBounds(
            MeetView(model: model, people: people, spaces: emptySpaces),
            size: narrowSize
        )
        let emptyDescription = try XCTUnwrap(emptyFrames["space-description"], "completely empty: space-description")
        let emptyState = try XCTUnwrap(emptyFrames["space-empty"], "completely empty: space-empty")
        let emptyCards = try XCTUnwrap(emptyFrames["note-sidebar-below"], "completely empty: cards below header")
        XCTAssertNil(emptyFrames["note-sidebar-panel"], "960×672 must place sidebar cards under header")
        XCTAssertGreaterThanOrEqual(emptyState.minY, emptyDescription.maxY - 0.5, "empty state sits below header")
        XCTAssertLessThanOrEqual(emptyState.maxY, emptyCards.minY + 0.5, "empty state sits above sidebar cards in narrow window")
        XCTAssertLessThanOrEqual(emptyState.maxY, narrowSize.height, "empty state including Open Inbox button must fit in 960×672 without scrolling")
        try capture(MeetView(model: model, people: people, spaces: emptySpaces), name: "spaces-narrow-empty-space",
                    width: narrowSize.width, height: narrowSize.height)

        // 2. Empty space with multi-line context, three resources, and three people (still no meetings or promises).
        let populatedSpaces = SpacesPreview.model(people: people)
        populatedSpaces.open(SpacesPreview.cabin)
        XCTAssertTrue(populatedSpaces.setContext(
            "Quarterly planning for the cabin build.\nTrack permits, architect reviews, and material deliveries.\nKeep contractor quotes and milestones linked here.",
            for: SpacesPreview.cabin
        ))
        try populatedSpaces.saveResource(nil, url: "https://example.test/permits", title: "Permits checklist", space: SpacesPreview.cabin)
        try populatedSpaces.saveResource(nil, url: "https://example.test/floorplan", title: "Floorplan v3", space: SpacesPreview.cabin)
        try populatedSpaces.saveResource(nil, url: "https://example.test/budget", title: "Materials budget", space: SpacesPreview.cabin)
        populatedSpaces.addPerson(SpacesPreview.robin, to: SpacesPreview.cabin)
        populatedSpaces.addPerson(SpacesPreview.avery, to: SpacesPreview.cabin)
        populatedSpaces.addPerson(SpacesPreview.quinn, to: SpacesPreview.cabin)
        XCTAssertEqual(populatedSpaces.resources(SpacesPreview.cabin).count, 3)
        XCTAssertEqual(populatedSpaces.peopleRows(SpacesPreview.cabin).count, 3)
        XCTAssertTrue(populatedSpaces.openPromises(SpacesPreview.cabin).isEmpty)
        XCTAssertTrue(populatedSpaces.days(for: SpacesPreview.cabin).isEmpty)

        let populatedFrames = try measureLiveBounds(
            MeetView(model: model, people: people, spaces: populatedSpaces),
            size: narrowSize
        )
        let populatedDescription = try XCTUnwrap(populatedFrames["space-description"], "populated empty: space-description")
        let populatedEmpty = try XCTUnwrap(populatedFrames["space-empty"], "populated empty: space-empty")
        let populatedCards = try XCTUnwrap(populatedFrames["note-sidebar-below"], "populated empty: cards below header")
        XCTAssertNil(populatedFrames["note-sidebar-panel"])
        XCTAssertGreaterThanOrEqual(populatedEmpty.minY, populatedDescription.maxY - 0.5)
        XCTAssertLessThanOrEqual(populatedEmpty.maxY, populatedCards.minY + 0.5,
                                 "empty state must stay above cards even with context, 3 resources, and 3 people")
        XCTAssertLessThanOrEqual(populatedEmpty.maxY, narrowSize.height,
                                 "empty state including Open Inbox button must fit in 960×672 with sidebar content")
        try capture(MeetView(model: model, people: people, spaces: populatedSpaces), name: "spaces-narrow-empty-with-sidebar-content",
                    width: narrowSize.width, height: narrowSize.height)

        // 3. Space with meetings/promises keeps cards directly under header before the feed.
        let nonEmptySpaces = SpacesPreview.model(people: people)
        nonEmptySpaces.open(SpacesPreview.product)
        let nonEmptyFrames = try measureLiveBounds(
            MeetView(model: model, people: people, spaces: nonEmptySpaces),
            size: narrowSize
        )
        XCTAssertNil(nonEmptyFrames["space-empty"])
        let nonEmptyDescription = try XCTUnwrap(nonEmptyFrames["space-description"])
        let nonEmptyCards = try XCTUnwrap(nonEmptyFrames["note-sidebar-below"])
        let nonEmptyPromises = try XCTUnwrap(nonEmptyFrames["space-promises"])
        XCTAssertGreaterThanOrEqual(nonEmptyCards.minY, nonEmptyDescription.maxY - 0.5)
        XCTAssertLessThanOrEqual(nonEmptyCards.maxY, nonEmptyPromises.minY + 0.5,
                                 "non-empty space keeps cards under header above promises/meetings")

        // 4. Wide window keeps sidebar beside the column and preserves stacked empty state + 64 pt top padding.
        let wideSize = NSSize(width: MeetLayout.windowWidth, height: MeetLayout.windowHeight)
        let wideFrames = try measureLiveBounds(
            MeetView(model: model, people: people, spaces: emptySpaces),
            size: wideSize
        )
        XCTAssertNotNil(wideFrames["note-sidebar-panel"], "wide window keeps sidebar beside column")
        XCTAssertNil(wideFrames["note-sidebar-below"], "wide window must not place sidebar under header")
        let wideDescription = try XCTUnwrap(wideFrames["space-description"])
        let wideEmpty = try XCTUnwrap(wideFrames["space-empty"])
        let wideGap = wideEmpty.minY - wideDescription.maxY
        let narrowGap = emptyState.minY - emptyDescription.maxY
        XCTAssertGreaterThanOrEqual(wideGap, MeetPeopleMetrics.headerToFeed - 1,
                                    "wide empty state keeps headerToFeed top spacing")
        XCTAssertGreaterThan(wideEmpty.height, emptyState.height + 50,
                             "wide empty state keeps stacked layout and 64 pt top padding vs compact narrow inline layout")
        XCTAssertLessThan(narrowGap, MeetPeopleMetrics.headerToFeed + 16,
                          "narrow empty state removes the extra 64 pt top padding")
        let cabin = try XCTUnwrap(emptySpaces.space(SpacesPreview.cabin))
        XCTAssertEqual(SpaceColumn.emptyState(spaces: emptySpaces, space: cabin).layout, .stacked)
        XCTAssertEqual(SpaceColumn.emptyState(spaces: emptySpaces, space: cabin, layout: .inline).layout, .inline)
        try capture(MeetView(model: model, people: people, spaces: emptySpaces), name: "spaces-wide-empty-space",
                    width: wideSize.width, height: wideSize.height)

        // 5. Unloaded space in a narrow window shows no empty state while data is loading.
        let unloadedSpaces = SpacesPreview.model(people: people)
        unloadedSpaces.open(SpacesPreview.product)
        let unloadedCabin = try XCTUnwrap(unloadedSpaces.space(SpacesPreview.cabin))
        XCTAssertFalse(unloadedSpaces.isLoaded(unloadedCabin.id))
        let unloadedFrames = try measureLiveBounds(
            SpacePageScreen(spaces: unloadedSpaces, space: unloadedCabin),
            size: NSSize(width: narrowSize.width - MeetLayout.sidebar, height: narrowSize.height)
        )
        XCTAssertNil(unloadedFrames["space-empty"], "unloaded space must not show empty state in narrow window")
        XCTAssertNotNil(unloadedFrames["note-sidebar-below"])
    }

    private func measureLiveBounds<V: View>(_ view: V, size: NSSize) throws -> [String: CGRect] {
        MeetTextRendering.configure()
        _ = NSApplication.shared
        var frames: [String: CGRect] = [:]
        let root = AnyView(
            view
                .frame(width: size.width, height: size.height)
                .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { frames = anchors.mapValues { proxy[$0] } }()
                        Color.clear
                    }
                }
                .environment(\.meetNativeControls, false)
                .environment(\.meetMeasureToolbarGlyphs, true)
                .environment(\.colorScheme, .light)
        )
        let host = NSHostingView(rootView: root)
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        for _ in 0..<5 {
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return frames
    }

    func testInboxScreenGeometryAtMinimumAndDefaultWindowWidths() async throws {
        XCTAssertEqual(MeetLayout.minimumWidth, 960, "minimum window width contract stays 960")
        XCTAssertEqual(MeetLayout.sidebar, 216, "sidebar width contract stays 216")
        XCTAssertEqual(MeetSpacesMetrics.inboxList, 380, "Inbox list width contract stays 380")

        let store = SpacesPreview.store()
        let longSpaceID = try store.createSpace(name: "Безопасность инфраструктуры и автоматизация релизов",
                                                description: "", icon: "shield", color: "blue")
        store.propose(SpaceProposal(cardID: SpacesPreview.onCall, spaceID: longSpaceID,
                                    reason: "Упомянуты безопасность и инфраструктура.", agent: "Claude", createdAt: ""))
        let spaces = SpacesPreview.model(store: store, people: SpacesPreview.peopleModel())
        spaces.showInbox()

        // 736 = 960 - 216 - 8 (minimum window); 1056 = 1280 - 216 - 8 (default window).
        for inboxWidth: CGFloat in [736, 1056] {
            let expectedPaneWidth = inboxWidth - MeetSpacesMetrics.inboxList
            spaces.inboxSelection = SpacesPreview.domainPromise
            let promiseFrames = try measureBounds(InboxScreen(spaces: spaces).frame(width: inboxWidth, height: 640))
            let promiseList = try XCTUnwrap(promiseFrames["inbox-list"])
            let promisePane = try XCTUnwrap(promiseFrames["inbox-promise-pane"])
            XCTAssertEqual(promiseList.minX, 0, accuracy: 0.5, "list flush left at \(inboxWidth)")
            XCTAssertEqual(promiseList.width, MeetSpacesMetrics.inboxList, accuracy: 0.5, "list stays 380 at \(inboxWidth)")
            XCTAssertEqual(promisePane.minX, MeetSpacesMetrics.inboxList, accuracy: 0.5, "pane starts after list at \(inboxWidth)")
            XCTAssertEqual(promisePane.width, expectedPaneWidth, accuracy: 0.5, "pane fills remaining space at \(inboxWidth)")
            XCTAssertLessThanOrEqual(promisePane.maxX, inboxWidth + 0.5, "pane stays inside Inbox at \(inboxWidth)")
            XCTAssertNil(promiseFrames["inbox-more"], "no overflow menu at \(inboxWidth)")
            for id in ["inbox-accept", "inbox-decline"] {
                let button = try XCTUnwrap(promiseFrames[id], "\(id) at \(inboxWidth)")
                XCTAssertGreaterThanOrEqual(button.minX, promisePane.minX - 0.5, "\(id) inside pane at \(inboxWidth)")
                XCTAssertLessThanOrEqual(button.maxX, inboxWidth + 0.5, "\(id) inside Inbox at \(inboxWidth)")
            }

            spaces.inboxSelection = SpacesPreview.onCall
            let meetingFrames = try measureBounds(InboxScreen(spaces: spaces).frame(width: inboxWidth, height: 640))
            let meetingList = try XCTUnwrap(meetingFrames["inbox-list"])
            let meetingPane = try XCTUnwrap(meetingFrames["inbox-card-pane"])
            XCTAssertEqual(meetingList.minX, 0, accuracy: 0.5, "list flush left for meeting at \(inboxWidth)")
            XCTAssertEqual(meetingList.width, MeetSpacesMetrics.inboxList, accuracy: 0.5, "list stays 380 for meeting at \(inboxWidth)")
            XCTAssertEqual(meetingPane.minX, MeetSpacesMetrics.inboxList, accuracy: 0.5, "meeting pane starts after list at \(inboxWidth)")
            XCTAssertEqual(meetingPane.width, expectedPaneWidth, accuracy: 0.5, "meeting pane fills remaining space at \(inboxWidth)")
            XCTAssertLessThanOrEqual(meetingPane.maxX, inboxWidth + 0.5, "meeting pane stays inside Inbox at \(inboxWidth)")
            XCTAssertNil(meetingFrames["inbox-more"], "no overflow menu for meeting at \(inboxWidth)")
            for id in ["inbox-move-suggested", "inbox-move"] {
                let button = try XCTUnwrap(meetingFrames[id], "\(id) at \(inboxWidth)")
                XCTAssertGreaterThanOrEqual(button.minX, meetingPane.minX - 0.5, "\(id) inside meeting pane at \(inboxWidth)")
                XCTAssertLessThanOrEqual(button.maxX, inboxWidth + 0.5, "\(id) inside Inbox at \(inboxWidth)")
            }
        }

        // Empty Inbox keeps the 380 pt list flush left and the empty state inside the narrow pane.
        let emptySpaces = SpacesPreview.model(store: SpacesPreview.emptyInboxStore(), people: SpacesPreview.peopleModel())
        emptySpaces.showInbox()
        let emptyFrames = try measureBounds(InboxScreen(spaces: emptySpaces).frame(width: 736, height: 640))
        let emptyList = try XCTUnwrap(emptyFrames["inbox-list"])
        let emptyState = try XCTUnwrap(emptyFrames["inbox-empty"])
        XCTAssertEqual(emptyList.minX, 0, accuracy: 0.5)
        XCTAssertEqual(emptyList.width, MeetSpacesMetrics.inboxList, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(emptyState.minX, MeetSpacesMetrics.inboxList + MeetSpacesMetrics.inboxBodyInset - 0.5)
        XCTAssertLessThanOrEqual(emptyState.maxX, 736 - MeetSpacesMetrics.inboxBodyInset + 0.5)

        // Full window check at 960 and 1280 with open sidebar.
        let model = try await signedInModel()
        let people = SpacesPreview.peopleModel()
        spaces.inboxSelection = SpacesPreview.domainPromise
        for windowWidth: CGFloat in [MeetLayout.minimumWidth, MeetLayout.windowWidth] {
            let frames = try measureBounds(MeetView(model: model, people: people, spaces: spaces).frame(width: windowWidth, height: MeetLayout.minimumHeight))
            let list = try XCTUnwrap(frames["inbox-list"], "window \(windowWidth)")
            let pane = try XCTUnwrap(frames["inbox-promise-pane"], "window \(windowWidth)")
            let decline = try XCTUnwrap(frames["inbox-decline"], "window \(windowWidth)")
            XCTAssertNil(frames["inbox-more"], "no overflow menu at \(windowWidth)")
            XCTAssertEqual(list.minX, MeetLayout.sidebar, accuracy: 1, "list starts after sidebar at \(windowWidth)")
            XCTAssertEqual(list.width, MeetSpacesMetrics.inboxList, accuracy: 0.5, "list stays 380 at \(windowWidth)")
            XCTAssertEqual(pane.width, windowWidth - MeetLayout.sidebar - MeetSpace.s100 - MeetSpacesMetrics.inboxList, accuracy: 1)
            XCTAssertLessThanOrEqual(decline.maxX, pane.maxX + 0.5, "Decline fits window \(windowWidth)")
        }
    }

    private func measureBounds<V: View>(_ view: V) throws -> [String: CGRect] {
        var frames: [String: CGRect] = [:]
        let content = view
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
            .environment(\.meetNativeControls, false).environment(\.meetMeasureToolbarGlyphs, true)
        let renderer = ImageRenderer(content: content); renderer.scale = 1
        _ = try XCTUnwrap(renderer.cgImage)
        return frames
    }

    private func iconPixels<V: View>(_ view: V) throws -> Data {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .light).fixedSize())
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    func testFixturesAreNeutral() {
        let emails = SpacesPreview.people.map(\.email) + SpacesPreview.cards.flatMap(\.attendees)
        XCTAssertTrue(emails.allSatisfy { $0.hasSuffix(".test") })
        XCTAssertTrue(SpacesPreview.spaces.allSatisfy { IconCatalog.shared.containsIcon($0.icon) })
    }

    // MARK: Renders (light and dark)

    func testSpacePageRendersInBothThemes() async throws {
        let model = try await signedInModel()
        let people = SpacesPreview.peopleModel()
        let spaces = SpacesPreview.model(people: people)
        spaces.open(SpacesPreview.product)
        try capture(MeetView(model: model, people: people, spaces: spaces), name: "spaces-f1-space-page")
        let product = try XCTUnwrap(spaces.selectedSpace)
        let page = try renderedText(HStack(alignment: .top) {
            SpaceColumn(spaces: spaces, space: product, openMeeting: { _ in }).frame(width: 700)
            SpaceSidebar(spaces: spaces, space: product, openPerson: { _ in })
        })
        for text in ["Mobile App", "Релизы, спринты и продуктовая аналитика", "Open promises", "Отправить заметки к релизу", "Tue, Nov 17", "Синк спринта",
                     "Context", "Мобильное приложение: релизы", "Resources", "Отчёты: интерфейс", "People", "Robin Montgomery", "Владелец продукта"] {
            XCTAssertTrue(page.contains(text), "Missing \(text): \(page)")
        }
        let sidebar = try renderedText(MeetAppSidebar(settings: .constant(false), section: .constant(.general), main: .space(SpacesPreview.product), spaces: spaces).frame(height: 900))
        for text in ["Inbox", "Meetings", "Promises", "People", "Companies", "Spaces", "Mobile App", "Platform", "Cabin Build", "Personal", "Settings"] {
            XCTAssertTrue(sidebar.contains(text), "Missing \(text): \(sidebar)")
        }
        XCTAssertFalse(sidebar.contains("Coming soon"))
        XCTAssertFalse(sidebar.contains("My notes"))

        // F1a: the header tile with the icon picker open (the picker itself is a popover).
        try capture(HStack(alignment: .top, spacing: 48) {
            SpaceColumn(spaces: spaces, space: product, openMeeting: { _ in }, iconOpen: true).frame(width: 700)
            MeetNoteIconPicker(recents: RecentIcons(), currentIcon: product.noteIcon, tileColor: product.tileColor)
        }.padding(48), name: "spaces-f1a-icon-picker", width: 1300, height: 760, checkContent: false)

        // Add resource and Context in edit.
        try capture(VStack(alignment: .trailing, spacing: 16) {
            SpaceSidebar(spaces: spaces, space: product, openPerson: { _ in }, editingContext: true)
            MeetResourceEditor(url: "linear.app/example/project/security-notifications", title: "Security notifications", save: { _, _ in }, cancel: {})
        }.padding(32), name: "spaces-f4-f5-resource-context", width: 480, height: 760, checkContent: false)

        spaces.open(SpacesPreview.cabin)
        try capture(MeetView(model: model, people: people, spaces: spaces), name: "spaces-f2-empty-space")
        let cabin = try XCTUnwrap(spaces.selectedSpace)
        let empty = try renderedText(HStack(alignment: .top) {
            SpaceColumn(spaces: spaces, space: cabin, openMeeting: { _ in }).frame(width: 700)
            SpaceSidebar(spaces: spaces, space: cabin, openPerson: { _ in })
        })
        for text in ["Cabin Build", "Add a description…", "This space is empty for now",
                     "Add meetings, promises and people to this space.", "Open Inbox",
                     "Add context for you and the agent…", "Add resource", "Add person"] {
            XCTAssertTrue(empty.contains(text), "Missing \(text): \(empty)")
        }

        // Delete confirmation over the empty space.
        try capture(ZStack { MeetView(model: model, people: people, spaces: spaces); MeetSpaceDeleteOverlay(name: "Cabin Build") },
                    name: "spaces-f13-delete-space")
        XCTAssertEqual(MeetSpaceDeleteOverlay.message("Cabin Build"),
                       "Meetings in Cabin Build go back to Inbox. Its context and resources are deleted; people and promises stay.")

        // New space over the Mobile App page.
        spaces.open(SpacesPreview.product)
        spaces.startNewSpace()
        spaces.draft?.name = "Garden House"; spaces.draft?.icon = "trees"; spaces.draft?.color = "green"
        try capture(MeetView(model: model, people: people, spaces: spaces), name: "spaces-f3-new-space")
        let sheet = try renderedText(MeetNewSpaceSheet(spaces: spaces).frame(width: 1222, height: 600))
        for text in ["New space", "Garden House", "Add a description…", "Create space"] { XCTAssertTrue(sheet.contains(text), "Missing \(text): \(sheet)") }
        spaces.cancelNewSpace()
    }

    func testInboxRendersInBothThemes() async throws {
        let model = try await signedInModel()
        let people = SpacesPreview.peopleModel()
        let spaces = SpacesPreview.model(people: people)
        spaces.showInbox()
        try capture(MeetView(model: model, people: people, spaces: spaces), name: "spaces-f10-inbox-meeting")
        let onCall = try XCTUnwrap(spaces.card(SpacesPreview.onCall))
        let meeting = try renderedText(VStack(spacing: 0) {
            ForEach(spaces.inboxItems) { MeetInboxRow(item: $0, date: spaces.shortDate($0.date)) }
            InboxCardPane(spaces: spaces, card: onCall, moveOpen: .constant(false), openMeeting: { _ in }, scrolls: false)
        }.frame(width: 842))
        // PDF text drops hyphens and middle dots inside runs, so checks use plain words.
        for text in ["Обзор платформы", "Recording", "Oct 22", "Синк по пути клиента", "Calendar",
                     "New promise from", "Move to Platform", "Move to space", "Thu, Oct 22", "2 h 6 min",
                     "Агент не уверен", "No summary yet", "Copy prompt"] {
            XCTAssertTrue(meeting.contains(text), "Missing \(text): \(meeting)")
        }
        try capture(MeetSpaceMenu(spaces: spaces.spaces, selected: nil, suggested: SpacesPreview.platform, clearTitle: "Keep in Inbox") { _ in }.padding(40),
                    name: "spaces-f10-move-menu", width: 360, height: 360, checkContent: false)
        let menu = try renderedText(MeetSpaceMenu(spaces: spaces.spaces, selected: nil, suggested: SpacesPreview.platform, clearTitle: "Keep in Inbox") { _ in })
        for text in ["Platform", "Suggested", "Mobile App", "Keep in Inbox"] { XCTAssertTrue(menu.contains(text), "Missing \(text): \(menu)") }

        spaces.inboxSelection = SpacesPreview.domainPromise
        try capture(MeetView(model: model, people: people, spaces: spaces), name: "spaces-f11-inbox-promise")
        let domain = try XCTUnwrap(SpacesPreview.promises.first)
        let promise = try renderedText(InboxPromisePane(spaces: spaces, item: domain, openPromise: { _ in }, openMeeting: { _ in }, scrolls: false).frame(width: 842))
        for text in ["Accept", "Decline", "New · I owe", "Отдельный домен для внутренних сервисов", "Person", "Casey Morgan",
                     "From meeting", "Space", "Platform", "From the transcript", "14:51"] {
            XCTAssertTrue(promise.contains(text), "Missing \(text): \(promise)")
        }

        let empty = SpacesPreview.model(store: SpacesPreview.emptyInboxStore(), people: people)
        empty.showInbox()
        // Inbox zero is one quiet line with an icon, under the generic "content pixels" floor; the text checks below cover it.
        try capture(MeetView(model: model, people: people, spaces: empty), name: "spaces-f12-inbox-empty", checkContent: false)
        XCTAssertNil(empty.selectedInboxItem)
        let caughtUp = try renderedText(InboxEmptyState())
        XCTAssertTrue(caughtUp.contains("all caught up"), caughtUp)
        // Inbox zero uses one quiet line with no detail under it.
        XCTAssertFalse(caughtUp.contains("show up here"), caughtUp)
    }

    func testSpaceElsewhereRendersInBothThemes() async throws {
        let model = try await signedInModel()
        let people = SpacesPreview.peopleModel()
        let spaces = SpacesPreview.model(people: people)

        // The meeting's Space property and its picker.
        let noteSidebar = MeetNoteSidebar(date: "Nov 17 · 21:00 – 21:45", recordingLength: "45 min",
                                          participants: ["Jordan Blake", "Avery Chen", "Robin Montgomery"], cardID: SpacesPreview.sprint)
            .environment(\.meetSpaces, spaces)
        try capture(HStack(alignment: .top, spacing: 24) {
            noteSidebar
            MeetSpaceMenu(spaces: spaces.spaces, selected: SpacesPreview.product) { _ in }
        }.padding(32), name: "spaces-f6-meeting-space", width: 760, height: 360, checkContent: false)
        let properties = try renderedText(noteSidebar)
        for text in ["Properties", "Space", "Mobile App", "Date"] { XCTAssertTrue(properties.contains(text), "Missing \(text): \(properties)") }
        let withoutSpaces = try renderedText(MeetNoteSidebar(date: "Nov 17", cardID: SpacesPreview.sprint).environment(\.meetSpaces, SpacesModel.app()))
        XCTAssertFalse(withoutSpaces.contains("Space"), "no Space row before the first space")

        // Feed rows with the space label.
        let feed = VStack(alignment: .leading, spacing: 0) {
            MeetGroupLabel(title: "Fri, Nov 20")
            MeetNoteRow(title: "11-20 Безопасность инфраструктуры и автоматизация деплоя", time: "21:03", cardID: SpacesPreview.securityReview)
            MeetGroupLabel(title: "Thu, Nov 19").padding(.top, 24)
            MeetNoteRow(title: "Синк по пути клиента", time: "20:30", attendees: ["Robin Montgomery", "Casey Morgan", "Quinn Harper"], cardID: SpacesPreview.journey)
            MeetGroupLabel(title: "Tue, Nov 17").padding(.top, 24)
            MeetNoteRow(title: "Синк спринта", time: "21:00", attendees: ["Robin Montgomery", "Avery Chen", "Jordan Blake"], cardID: SpacesPreview.sprint)
        }.frame(width: 805).environment(\.meetSpaces, spaces)
        try capture(feed.padding(48), name: "spaces-f7-feed-labels", width: 901, height: 380, checkContent: false)
        let feedText = try renderedText(feed)
        XCTAssertTrue(feedText.contains("Platform") && feedText.contains("Mobile App"), feedText)

        // The person page Space property.
        people.open(SpacesPreview.robin)
        try capture(MeetView(model: model, people: people, spaces: spaces), name: "spaces-f8-person-space")
        let person = try renderedText(PersonSidebar(people: people, person: try XCTUnwrap(people.selectedPerson)).environment(\.meetSpaces, spaces))
        for text in ["Role", "Владелец продукта", "Space", "Mobile App"] { XCTAssertTrue(person.contains(text), "Missing \(text): \(person)") }
        people.leave()

        // Settings › Calendars with a Space per enabled calendar.
        let calendars = await calendarModel()
        let settings = MeetPage(kind: .settings) { CalendarsScreen(model: calendars, spaces: spaces) }.frame(width: 1222)
        try capture(HStack(spacing: 0) { Color.clear.frame(width: 218); settings }, name: "spaces-f9-settings-calendars")
        let settingsText = try renderedText(CalendarsScreen(model: calendars, spaces: spaces).frame(width: 700))
        for text in ["Calendars", "Give a calendar a space and its meetings go straight there instead of Inbox.", "Work account", "No space", "Personal"] {
            XCTAssertTrue(settingsText.contains(text), "Missing \(text): \(settingsText)")
        }
        let disabled = settingsText.components(separatedBy: "No space").count - 1
        XCTAssertEqual(disabled, 2, "only the two enabled work calendars without a space show «No space»: \(settingsText)")
    }

    func testInboxShortcutsIgnoredUnderOverlaysAndWorkAfterClose() throws {
        let spaces = SpacesPreview.model()
        let promises = PromisesModel(store: InMemoryPromisesStore(promises: SpacesPreview.promises.map { Promise(record: $0.promise) }),
                                     timeZone: .gmt, now: { SpacesPreview.now })
        spaces.promises = promises; spaces.showInbox(); spaces.inboxSelection = SpacesPreview.domainPromise
        var openedMeetings = 0
        struct Harness: View {
            @Bindable var spaces: SpacesModel; @Bindable var promises: PromisesModel; var openMeeting: (UUID) -> Void
            var body: some View {
                ZStack { InboxScreen(spaces: spaces, openMeeting: openMeeting, openPromise: { promises.present($0) }) }
                    .overlay { if let p = promises.modalPromise { PromiseModalScreen(promises: promises, promise: p) } }
                    .overlay { if promises.draft != nil { NewPromiseSheet(promises: promises) } }
                    .overlay { SpacesOverlays(spaces: spaces) }.frame(width: 1000, height: 640)
            }
        }
        let (window, host) = MeetUITestHelpers.makeWindow(rootView: Harness(spaces: spaces, promises: promises, openMeeting: { _ in openedMeetings += 1 }), width: 1000, height: 640)
        defer { MeetUITestHelpers.tearDownWindow(window) }
        func press(_ code: UInt16, _ chars: String, modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) throws {
            let ev = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: isRepeat, keyCode: code))
            if MeetOpenDialogs.handleKeyDown(ev) != nil { window.sendEvent(ev) }
            MeetUITestHelpers.drain(0.02)
        }
        enum Overlay: String, CaseIterable { case promiseModal, newPromise, newSpace, dialog }
        let keys: [(UInt16, String)] = [(38, "j"), (40, "k"), (125, "\u{F701}"), (126, "\u{F700}"), (36, "\r"), (0, "a"), (2, "d"), (46, "m"),
                                        (38, "о"), (40, "л"), (0, "ф"), (2, "в"), (46, "ь")]
        for overlay in Overlay.allCases {
            spaces.inboxSelection = SpacesPreview.domainPromise
            switch overlay {
            case .promiseModal: promises.present(SpacesPreview.domainPromise)
            case .newPromise: promises.startNew()
            case .newSpace: spaces.startNewSpace()
            case .dialog: spaces.pendingDeletion = SpacesPreview.platform
            }
            host.layoutSubtreeIfNeeded(); MeetUITestHelpers.drain()
            for (code, chars) in keys {
                try press(code, chars)
                XCTAssertEqual(spaces.inboxSelection, SpacesPreview.domainPromise, "\(chars) under \(overlay.rawValue)")
                XCTAssertEqual(promises.store.promise(id: SpacesPreview.domainPromise)?.status.id, PromiseStatus.new.id, "\(chars) under \(overlay.rawValue)")
                XCTAssertEqual(openedMeetings, 0); XCTAssertTrue(MeetOpenPopovers.open.isEmpty)
            }
            switch overlay {
            case .promiseModal: promises.dismissModal()
            case .newPromise: promises.cancelNew()
            case .newSpace: spaces.cancelNewSpace()
            case .dialog: spaces.pendingDeletion = nil
            }
            host.layoutSubtreeIfNeeded(); MeetUITestHelpers.drain()
        }
        let ids = spaces.inboxItems.map(\.id)
        // Russian layout, Shift and Caps Lock move selection; Command/Option/Control are ignored.
        for (code, chars, mods, expected) in [(38 as UInt16, "о", [] as NSEvent.ModifierFlags, ids[1]),
                                              (40, "л", [], ids[0]), (38, "О", .shift, ids[1]),
                                              (40, "Л", .capsLock, ids[0]), (38, "J", .capsLock, ids[1])] {
            try press(code, chars, modifiers: mods)
            XCTAssertEqual(spaces.inboxSelection, expected, "\(chars) \(mods.rawValue)")
        }
        for mod in [NSEvent.ModifierFlags.command, .option, .control] {
            let kept = spaces.inboxSelection
            try press(38, "о", modifiers: mod)
            XCTAssertEqual(spaces.inboxSelection, kept, "modifier \(mod.rawValue) ignored")
        }
        // Russian A accepts, D declines (held repeat ignored), M opens Move to space on a meeting card.
        spaces.inboxSelection = SpacesPreview.domainPromise; MeetUITestHelpers.drain(0.02)
        try press(0, "ф", isRepeat: true); XCTAssertEqual(promises.store.promise(id: SpacesPreview.domainPromise)?.status.id, PromiseStatus.new.id)
        try press(2, "в", isRepeat: true); XCTAssertEqual(promises.store.promise(id: SpacesPreview.domainPromise)?.status.id, PromiseStatus.new.id)
        try press(0, "ф"); XCTAssertEqual(promises.store.promise(id: SpacesPreview.domainPromise)?.status.id, PromiseStatus.todo.id)
        promises.setStatus(.new, for: SpacesPreview.domainPromise, undoable: false)
        spaces.inboxSelection = SpacesPreview.domainPromise; MeetUITestHelpers.drain(0.02)
        try press(2, "в"); XCTAssertEqual(promises.store.promise(id: SpacesPreview.domainPromise)?.status.id, PromiseStatus.canceled.id)
        spaces.inboxSelection = SpacesPreview.onCall; MeetUITestHelpers.drain(0.02)
        try press(46, "ь"); XCTAssertFalse(MeetOpenPopovers.open.isEmpty, "Russian M opens Move to space")
    }

    func testInboxLabelsAndProperties() throws {
        let people = SpacesPreview.peopleModel()
        let localID = UUID(), plaudID = UUID()
        let localCard = MeetingCard(recording: MeetNoteSummary(id: localID, plaudID: "", title: "Own Call", plaudTitle: "Own Call", manualTitle: nil,
                                                               start: "2026-11-20T10:00:00Z", durationSeconds: 900, transcriptStatus: .ready, callApp: "Meet"), meeting: nil)
        let plaudCard = MeetingCard(recording: MeetNoteSummary(id: plaudID, plaudID: "plaud-1", title: "Imported Call", plaudTitle: "Imported Call", manualTitle: nil,
                                                               start: "2026-11-20T11:00:00Z", durationSeconds: 7560, transcriptStatus: .ready), meeting: nil)
        let spaces = SpacesPreview.model(people: people)
        for (card, length) in [(localCard, "15 min"), (plaudCard, "2 h 6 min")] {
            XCTAssertEqual(SpaceInbox.reason(for: card), "Recording")
            let spoken = MeetNoteRow.spokenLabel(title: card.title, detail: InboxItem.card(card).reason, time: "Nov 20")
            XCTAssertTrue(spoken.contains("Recording") && !spoken.contains("Plaud"), spoken)
            let text = try renderedText(InboxCardPane(spaces: spaces, card: card, moveOpen: .constant(false), openMeeting: { _ in }, scrolls: false).frame(width: 700))
            XCTAssertTrue(text.contains(length), text)
            XCTAssertFalse(text.contains("Plaud"), text)
            XCTAssertFalse(text.contains("No space"), text)
        }
        for (hasSpace, hasDue) in [(false, false), (true, false), (false, true), (true, true)] {
            let cardID = hasSpace ? SpacesPreview.securityReview : SpacesPreview.onCall
            let rec = PromiseRecord(id: UUID(), title: "Check", description: "", status: .new, direction: .owe, personID: SpacesPreview.casey,
                                    personName: "Casey Morgan", dueDate: hasDue ? "2026-11-24" : "", dueText: "", cardID: cardID, quote: "", quoteAt: nil,
                                    quoteSpeaker: "", closedAt: nil, createdAt: "2026-11-21T09:00:00Z", updatedAt: "2026-11-21T09:00:00Z")
            let item = PromiseListItem(promise: rec, meetingTitle: "Review", meetingDate: "2026-11-20T21:03:00Z", person: SpacesPreview.people.first { $0.id == SpacesPreview.casey })
            let text = try renderedText(InboxPromisePane(spaces: spaces, item: item, openPromise: { _ in }, openMeeting: { _ in }, scrolls: false).frame(width: 700))
            XCTAssertTrue(text.contains("Person") && text.contains("From meeting"), text)
            XCTAssertEqual(text.contains("Space"), hasSpace, "hasSpace=\(hasSpace): \(text)")
            XCTAssertEqual(text.contains("Due"), hasDue, "hasDue=\(hasDue): \(text)")
            XCTAssertFalse(text.contains("No space") || text.contains("Not set"), text)
        }
    }

    func testInboxScrollAndListAnimation() throws {
        let cards = (0..<10).map { i in
            MeetingCard(recording: MeetNoteSummary(id: UUID(), plaudID: "p-\(i)", title: "Call \(i)", plaudTitle: "Call \(i)", manualTitle: nil,
                                                   start: MeetDatabase.timestamp(SpacesPreview.now.addingTimeInterval(Double(-i - 1) * 3600)),
                                                   durationSeconds: 600, transcriptStatus: .ready), meeting: nil)
        }
        let store = InMemorySpacesStore(directory: SpacesPreview.directory(proposal: false), cards: cards, people: SpacesPreview.people, promises: SpacesPreview.promises)
        let spaces = SpacesModel(store: store, people: SpacesPreview.peopleModel(), timeZone: .gmt, now: { SpacesPreview.now })
        spaces.useFeed { cards }; spaces.showInbox()
        let (window, host) = MeetUITestHelpers.makeWindow(rootView: InboxScreen(spaces: spaces).frame(width: 840, height: 240), width: 840, height: 240)
        defer { MeetUITestHelpers.tearDownWindow(window) }
        let scrollView = try XCTUnwrap(MeetUITestHelpers.findSubview(of: NSScrollView.self, in: host))
        let doc = try XCTUnwrap(scrollView.documentView)
        func clipY() -> CGFloat { scrollView.contentView.bounds.origin.y }
        func rowSpan(index: Int, count: Int) -> ClosedRange<CGFloat> {
            let step = (doc.frame.height - 2 * MeetSpace.s075) / CGFloat(max(count, 1))
            let top = MeetSpace.s075 + CGFloat(index) * step
            return top...(top + step - MeetBorder.thin)
        }
        func selectedRowFullyVisible() -> Bool {
            guard let id = spaces.selectedInboxItem?.id, let idx = spaces.inboxItems.firstIndex(where: { $0.id == id }) else { return false }
            let span = rowSpan(index: idx, count: spaces.inboxItems.count)
            let visible = scrollView.contentView.bounds
            return span.lowerBound >= visible.minY - 2 && span.upperBound <= visible.maxY + 2
        }
        // Clicking the partially visible bottom row selects that exact row without scrolling.
        spaces.inboxSelection = spaces.inboxItems.first?.id; MeetUITestHelpers.drain(0.05)
        let beforeClickY = clipY()
        let partialIndex = try XCTUnwrap(spaces.inboxItems.indices.first { idx in
            let span = rowSpan(index: idx, count: spaces.inboxItems.count)
            return span.lowerBound < scrollView.contentView.bounds.maxY && span.upperBound > scrollView.contentView.bounds.maxY
        })
        let partialID = spaces.inboxItems[partialIndex].id
        let clickPoint = scrollView.convert(NSPoint(x: 100, y: scrollView.bounds.height - 6), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let ev = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: clickPoint, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(ev)
        }
        MeetUITestHelpers.drain(0.1)
        XCTAssertEqual(spaces.inboxSelection, partialID, "click must select the partially visible row")
        XCTAssertEqual(clipY(), beforeClickY, accuracy: 0.5, "click must not scroll list (before=\(beforeClickY), after=\(clipY()))")
        // Pressing J past the last row (clipped at the boundary) still reveals it completely.
        for _ in 0..<spaces.inboxItems.count {
            let ev = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "j", charactersIgnoringModifiers: "j", isARepeat: false, keyCode: 38))
            window.sendEvent(ev); MeetUITestHelpers.drain(0.02)
        }
        MeetUITestHelpers.drain(0.08)
        XCTAssertTrue(selectedRowFullyVisible(), "keyboard selection must be fully visible: clip=\(scrollView.contentView.bounds)")
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, clipY() - 24))); scrollView.reflectScrolledClipView(scrollView.contentView)
        MeetUITestHelpers.drain(0.04)
        XCTAssertFalse(selectedRowFullyVisible(), "precondition: boundary row clipped")
        window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "j", charactersIgnoringModifiers: "j", isARepeat: false, keyCode: 38)))
        MeetUITestHelpers.drain(0.08)
        XCTAssertTrue(selectedRowFullyVisible(), "boundary J must reveal clipped selected row")
        // Triaging the selected item keeps the next selected row visible.
        if let id = spaces.selectedInboxItem?.id { spaces.move(card: id, to: SpacesPreview.platform) }
        MeetUITestHelpers.drain(0.1)
        XCTAssertTrue(selectedRowFullyVisible(), "post-triage selection must be visible")
        // Filter/order change does not animate; triaging a row animates unless Reduce Motion is on.
        func listPixels() throws -> Data {
            window.layoutIfNeeded(); host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); CATransaction.flush()
            let bitmap = try XCTUnwrap(scrollView.oneXBitmapForCachingDisplay(in: scrollView.bounds))
            scrollView.cacheDisplay(in: scrollView.bounds, to: bitmap)
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        func animates(during action: () -> Void) throws -> Bool {
            action()
            MeetUITestHelpers.drain(0.02)
            let mid = try listPixels()
            MeetUITestHelpers.drain(0.35)
            let settled = try listPixels()
            return mid != settled
        }
        // Sort change from first row (moves to bottom) keeps selection visible without animation.
        spaces.inboxSelection = spaces.inboxItems.first?.id; MeetUITestHelpers.drain(0.1)
        XCTAssertFalse(try animates { spaces.inboxNewestFirst.toggle() }, "sort change must not animate")
        XCTAssertTrue(selectedRowFullyVisible(), "selected row stays visible after sort change")
        XCTAssertFalse(try animates { spaces.inboxFilter = .meetings }, "filter change must not animate")
        XCTAssertTrue(selectedRowFullyVisible(), "selected row stays visible after filter change")
        spaces.inboxSelection = spaces.inboxItems.first?.id; MeetUITestHelpers.drain(0.1)
        XCTAssertEqual(try animates {
            if let id = spaces.inboxItems.first?.id { spaces.move(card: id, to: SpacesPreview.platform) }
        }, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "triaging animates unless Reduce Motion is on")
    }

    // MARK: Helpers (as CompaniesUITests)

    private func calendarModel() async -> CalendarModel {
        let source = FakeCalendarSource(access: .fullAccess, calendars: [
            .init(id: SpacesPreview.workCalendar, title: "example.test", account: "Work account", accountID: "work"),
            .init(id: SpacesPreview.partnersCalendar, title: "Partners", account: "Work account", accountID: "work"),
            .init(id: "calendar-shared", title: "Shared", account: "Work account", accountID: "work"),
            .init(id: SpacesPreview.personalCalendar, title: "Personal", account: "Personal account", accountID: "personal"),
            .init(id: "calendar-birthdays", title: "Birthdays", account: "Personal account", accountID: "personal")
        ], events: [])
        let model = CalendarModel(source: source, preferences: CalendarPreferences(defaults: UserDefaults(suiteName: "spaces-" + UUID().uuidString)!),
                                  clock: FakeCalendarClock(SpacesPreview.now))
        await model.refresh()
        await model.setEnabled(false, id: "calendar-shared")
        await model.setEnabled(false, id: "calendar-birthdays")
        return model
    }
    private func signedInModel() async throws -> MeetModel {
        let source = ImportSource([[]])
        let model = MeetModel(source: source, database: try MeetDatabase(url: nil),
            preferences: MemoryFeedPreferences(SpacesPreview.now.addingTimeInterval(-86400 * 30)), timeZone: .gmt, now: { SpacesPreview.now })
        await source.setAuth(.notSignedIn); await model.start()
        await model.connect()
        return model
    }
    private func capture<V: View>(_ view: V, name: String, width: CGFloat = 1440, height: CGFloat = 900, checkContent: Bool = true) throws {
        MeetTextRendering.configure()
        for scheme in [ColorScheme.light, .dark] {
            let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
            let root = view.environment(\.meetNativeControls, false).environment(\.colorScheme, scheme)
                .frame(width: width, height: height).background(MeetColor.bgSidebar.color)
            let host = NSHostingView(rootView: root)
            host.appearance = appearance
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds), name)
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertEqual(bitmap.pixelsWide, Int(width)); XCTAssertEqual(bitmap.pixelsHigh, Int(height))
            if checkContent {
                let background = MeetColor.nsColor(hex: scheme == .dark ? "#121213" : "#f9f9fa")
                var content = 0
                for y in stride(from: 60, to: bitmap.pixelsHigh - 40, by: 3) {
                    for x in stride(from: 400, to: bitmap.pixelsWide - 40, by: 3) {
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        if abs(color.redComponent - background.redComponent) + abs(color.greenComponent - background.greenComponent)
                            + abs(color.blueComponent - background.blueComponent) > 0.1 { content += 1 }
                    }
                }
                XCTAssertGreaterThan(content, 200, "Blank main content: \(name) \(scheme)")
            }
            if ProcessInfo.processInfo.environment["MEET_CAPTURE_SCREENSHOTS"] == "1" {
                let directory = ProcessInfo.processInfo.environment["MEET_SPACES_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
                    ?? FileManager.default.temporaryDirectory.appendingPathComponent("spaces-renders")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: directory.appendingPathComponent(name + (scheme == .dark ? "-dark.png" : "-light.png")))
            }
        }
    }
    private func renderedText<V: View>(_ view: V) throws -> String {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view.environment(\.meetNativeControls, false)).render { size, render in
            var bounds = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
            context.beginPDFPage(nil); render(context); context.endPDFPage(); context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data)?.string)
    }

    func testResourceEditorReturnAndEnterInBothFieldsAndInvalidAndIME() throws {
        _ = NSApplication.shared
        // 1. Valid URL: Return and Enter in both URL and Title fields save once.
        for (index, fieldName) in [(0, "url"), (1, "title")] {
            for (code, chars, keyName) in [(UInt16(36), "\r", "Return"), (UInt16(76), "\u{3}", "Enter")] {
                let editor = NoteLinkEditor(url: "https://example.com/space", title: "Spec")
                var open = true, saved: [(String, String)] = []
                let (win, presenter, panel) = try NoteLinksUITests.presentLinkPopover(open: Binding(get: { open }, set: { open = $0 })) {
                    MeetResourceEditor(editor: editor, save: { saved.append(($0, $1)) }, cancel: { open = false })
                }
                defer { presenter.close(); win.close() }
                let fields = NoteLinksUITests.editableFields(in: try XCTUnwrap(panel.contentView))
                XCTAssertEqual(fields.count, 2, "\(fieldName)/\(keyName)")
                XCTAssertTrue(panel.makeFirstResponder(fields[index])); MeetUITestHelpers.drain(0.03)
                try NoteLinksUITests.sendPanelKey(code, chars, to: panel)
                XCTAssertEqual(saved.count, 1, "\(fieldName)/\(keyName)"); XCTAssertEqual(saved.first?.0, "https://example.com/space")
            }
        }
        // 2. Empty URL does not save; refused URL surfaces error and stays open.
        let empty = NoteLinkEditor(url: "   ", title: "Draft")
        var emptyOpen = true, emptySaves = 0
        let (eWin, ePres, ePanel) = try NoteLinksUITests.presentLinkPopover(open: Binding(get: { emptyOpen }, set: { emptyOpen = $0 })) {
            MeetResourceEditor(editor: empty, save: { _, _ in emptySaves += 1; emptyOpen = false }, cancel: { emptyOpen = false })
        }
        defer { ePres.close(); eWin.close() }
        XCTAssertTrue(ePanel.makeFirstResponder(NoteLinksUITests.editableFields(in: try XCTUnwrap(ePanel.contentView))[0]))
        MeetUITestHelpers.drain(0.03); try NoteLinksUITests.sendPanelKey(36, "\r", to: ePanel)
        XCTAssertEqual(emptySaves, 0); XCTAssertTrue(emptyOpen); XCTAssertEqual(empty.title, "Draft")

        let spaces = SpacesPreview.model(), bad = NoteLinkEditor(url: "javascript:alert(1)", title: "Bad")
        var badOpen = true, caught: String?
        let (bWin, bPres, bPanel) = try NoteLinksUITests.presentLinkPopover(open: Binding(get: { badOpen }, set: { badOpen = $0 })) {
            MeetResourceEditor(editor: bad, save: { url, title in
                do { try spaces.saveResource(nil, url: url, title: title, space: SpacesPreview.product); badOpen = false }
                catch { caught = error.localizedDescription; throw error }
            }, cancel: { badOpen = false })
        }
        defer { bPres.close(); bWin.close() }
        XCTAssertTrue(bPanel.makeFirstResponder(NoteLinksUITests.editableFields(in: try XCTUnwrap(bPanel.contentView))[0]))
        MeetUITestHelpers.drain(0.03); try NoteLinksUITests.sendPanelKey(36, "\r", to: bPanel)
        XCTAssertTrue(badOpen); XCTAssertEqual(caught, "Only http and https links can be added."); XCTAssertEqual(bad.url, "javascript:alert(1)")

        // 3. Active IME composition: first Return does not save; after unmarking, Return saves once.
        let ime = NoteLinkEditor(url: "https://example.com/ime", title: "")
        var imeOpen = true, imeSaves = 0
        let (iWin, iPres, iPanel) = try NoteLinksUITests.presentLinkPopover(open: Binding(get: { imeOpen }, set: { imeOpen = $0 })) {
            MeetResourceEditor(editor: ime, save: { _, _ in imeSaves += 1; imeOpen = false }, cancel: { imeOpen = false })
        }
        defer { iPres.close(); iWin.close() }
        XCTAssertTrue(iPanel.makeFirstResponder(NoteLinksUITests.editableFields(in: try XCTUnwrap(iPanel.contentView))[0]))
        MeetUITestHelpers.drain(0.03)
        let fieldEditor = try XCTUnwrap(iPanel.firstResponder as? NSTextView)
        fieldEditor.setSelectedRange(NSRange(location: (fieldEditor.string as NSString).length, length: 0))
        fieldEditor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try NoteLinksUITests.sendPanelKey(36, "\r", to: iPanel)
        XCTAssertEqual(imeSaves, 0); XCTAssertTrue(imeOpen)
        fieldEditor.unmarkText(); try NoteLinksUITests.sendPanelKey(36, "\r", to: iPanel)
        XCTAssertEqual(imeSaves, 1); XCTAssertFalse(imeOpen)
    }
}

private extension String {
    /// PDF text drops or swaps spaces, hyphens and dots inside runs: compare letters and digits only.
    func contains(_ other: String) -> Bool {
        let keep: (Character) -> Bool = { $0.isLetter || $0.isNumber }
        return String(filter(keep)).range(of: String(other.filter(keep))) != nil
    }
}
