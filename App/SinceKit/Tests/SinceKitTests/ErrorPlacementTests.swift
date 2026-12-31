import XCTest
@testable import MeetKit

/// Every owner write reports its error where it was made, limits show before
/// submit, refused edits keep the draft, and stopped observations say so.
@MainActor final class ErrorPlacementTests: XCTestCase {

    // MARK: Spaces errors stay with their action

    func testNewSpaceErrorStaysInTheSheet() throws {
        let spaces = SpacesPreview.model()
        spaces.open(SpacesPreview.personal)
        spaces.startNewSpace()
        spaces.editDraft { $0.name = "Personal" }
        XCTAssertNil(spaces.createSpace())
        XCTAssertEqual(spaces.error(for: .newSpace), "A space named “Personal” already exists.")
        XCTAssertNil(spaces.error(for: .space(SpacesPreview.personal)), "the space page behind the sheet shows nothing (UI-24)")
        // Typing again clears the stale error.
        spaces.editDraft { $0.name = "Personal 2" }
        XCTAssertNil(spaces.error(for: .newSpace))
        spaces.cancelNewSpace()
    }

    func testInboxPropertiesPersonAndCalendarWritesReportInPlace() throws {
        let store = SpacesPreview.store()
        let spaces = SpacesPreview.model(store: store)
        spaces.showInbox()
        let missing = UUID()
        spaces.move(card: SpacesPreview.onCall, to: missing)
        XCTAssertEqual(spaces.error(for: .item(SpacesPreview.onCall)), "This space no longer exists.", "Inbox and Properties show it")
        XCTAssertNil(spaces.error(for: .space(missing)))
        XCTAssertNil(spaces.error(for: .list))
        // A later successful write elsewhere clears it; navigation clears it too.
        spaces.move(card: SpacesPreview.onCall, to: missing)
        spaces.open(SpacesPreview.platform)
        XCTAssertNil(spaces.editError)
        // The person page and a space page's People card each get their own place.
        spaces.setPersonSpace(SpacesPreview.platform, person: SpacesPreview.robin)
        XCTAssertNil(spaces.error(for: .person(SpacesPreview.robin)))
        spaces.addPerson(SpacesPreview.avery, to: SpacesPreview.platform)
        XCTAssertEqual(spaces.space(forPerson: SpacesPreview.avery)?.id, SpacesPreview.platform)
        spaces.removePerson(SpacesPreview.avery, from: SpacesPreview.platform)
        XCTAssertNil(spaces.editError)
    }

    func testRenameRefusalKeepsTheFieldOpen() throws {
        let spaces = SpacesPreview.model()
        let id = SpacesPreview.platform
        XCTAssertFalse(spaces.rename(id, to: "Personal"), "a taken name is refused (CA-07)")
        XCTAssertEqual(spaces.error(for: .space(id)), "A space named “Personal” already exists.")
        XCTAssertFalse(spaces.rename(id, to: "  "))
        XCTAssertEqual(spaces.error(for: .space(id)), "A space needs a name.")
        XCTAssertTrue(spaces.rename(id, to: "Platform team"))
        XCTAssertNil(spaces.editError)
    }

    func testContextConflictShowsInTheContextCard() throws {
        let spaces = SpacesPreview.model()
        let id = SpacesPreview.platform
        let base = try XCTUnwrap(spaces.space(id)).context
        XCTAssertTrue(spaces.setContext("Owner draft", for: id, base: base))
        XCTAssertFalse(spaces.setContext("Second draft", for: id, base: base))
        XCTAssertNotNil(spaces.error(for: .context(id)))
        XCTAssertNil(spaces.error(for: .space(id)), "not repeated under the page title")
        spaces.clearError(.context(id))
        XCTAssertNil(spaces.editError)
    }

    func testCreateSpaceWaitsForANameThatFits() throws {
        let spaces = SpacesPreview.model()
        spaces.startNewSpace()
        XCTAssertFalse(spaces.canCreateDraft, "no name yet (UI-25)")
        spaces.editDraft { $0.name = String(repeating: "n", count: 61) }
        XCTAssertFalse(spaces.canCreateDraft, "over the 60-character limit (UI-05)")
        spaces.editDraft { $0.name = String(repeating: "n", count: 60); $0.description = String(repeating: "d", count: 201) }
        XCTAssertFalse(spaces.canCreateDraft, "the description is over its limit")
        spaces.editDraft { $0.description = "Fits" }
        XCTAssertTrue(spaces.canCreateDraft)
    }

    func testNewSpaceDraftPersistsAcrossClosesAndFollowsLastOpener() throws {
        let spaces = SpacesPreview.model()
        spaces.startNewSpace()
        spaces.editDraft {
            $0.name = "Operations"
            $0.description = "Runbooks and reviews"
            $0.icon = "rocket"
            $0.color = "teal"
        }
        spaces.cancelNewSpace()
        XCTAssertNil(spaces.draft)

        // Reopening restores name, description, icon and color.
        spaces.startNewSpace()
        XCTAssertEqual(spaces.draft, SpaceDraft(name: "Operations", description: "Runbooks and reviews", icon: "rocket", color: "teal"))

        // Opening in Settings shares the same draft and keeps the owner in Settings after create.
        spaces.cancelNewSpace()
        spaces.startNewSpaceInSettings()
        XCTAssertEqual(spaces.draft?.name, "Operations")
        let created = try XCTUnwrap(spaces.createSpace())
        XCTAssertNil(spaces.draft)
        XCTAssertNil(spaces.selectedSpaceID, "creating from Settings stays in Settings")
        XCTAssertNotNil(spaces.space(created))

        // After creation, the next sheet opens clean.
        spaces.startNewSpace()
        XCTAssertEqual(spaces.draft?.name, "")
        XCTAssertEqual(spaces.draft?.description, "")
        XCTAssertEqual(spaces.draft?.icon, SpaceDraft.defaultIcon)

        // An icon/color change without text is not kept.
        spaces.editDraft { $0.icon = "star"; $0.color = "red" }
        spaces.cancelNewSpace()
        spaces.startNewSpace()
        XCTAssertEqual(spaces.draft?.name, "")
        XCTAssertEqual(spaces.draft?.icon, SpaceDraft.defaultIcon)
        XCTAssertNotEqual(spaces.draft?.color, "red")

        // A description alone keeps the draft; erasing text clears it.
        spaces.editDraft { $0.description = "Only description"; $0.icon = "flame"; $0.color = "green" }
        spaces.cancelNewSpace()
        spaces.startNewSpace()
        XCTAssertEqual(spaces.draft?.description, "Only description")
        XCTAssertEqual(spaces.draft?.icon, "flame")
        XCTAssertEqual(spaces.draft?.color, "green")
        spaces.editDraft { $0.description = "   " }
        spaces.cancelNewSpace()
        spaces.startNewSpace()
        XCTAssertEqual(spaces.draft?.description, "")
        XCTAssertEqual(spaces.draft?.icon, SpaceDraft.defaultIcon)
    }

    func testNewPromiseDraftKeepsPendingLinkWithDraftAndClearsOnCreate() throws {
        let promises = PromisesModel(store: InMemoryPromisesStore(), timeZone: .gmt, now: { SpacesPreview.now })
        promises.startNew()
        promises.editDraft {
            $0.title = "Send deck"
            $0.linkDraftURL = "linear.app/example/issue/EX-1"
            $0.linkDraftTitle = "EX-1"
        }
        promises.cancelNew()
        promises.startNew()
        XCTAssertEqual(promises.draft?.linkDraftURL, "linear.app/example/issue/EX-1")
        XCTAssertEqual(promises.draft?.linkDraftTitle, "EX-1")

        promises.editDraft { $0.personName = "Robin" }
        let created = try XCTUnwrap(promises.createDraft())
        XCTAssertTrue(promises.links(created).isEmpty, "unsubmitted link draft is never written to the database")
        promises.startNew()
        XCTAssertEqual(promises.draft?.linkDraftURL, "")
        XCTAssertEqual(promises.draft?.linkDraftTitle, "")

        // Without title or description, the pending link is not kept (New promise rule).
        promises.editDraft { $0.linkDraftURL = "https://example.com" }
        promises.cancelNew()
        promises.startNew()
        XCTAssertEqual(promises.draft?.linkDraftURL, "")
    }

    func testRejectedResourceLinkSaysWhy() throws {
        let spaces = SpacesPreview.model()
        XCTAssertThrowsError(try spaces.saveResource(nil, url: "javascript:alert(1)", title: "", space: SpacesPreview.platform)) { error in
            XCTAssertEqual(error.localizedDescription, "Only http and https links can be added.")
        }
    }

    // MARK: Inbox Accept and Decline follow edited statuses

    func testInboxAcceptAndDeclineFollowEditedStatuses() throws {
        let spaces = SpacesPreview.model()
        let triage = Promise(id: UUID(), title: "Send the deck", status: .new, direction: .owe, personName: "Robin", createdAt: SpacesPreview.now)
        let later = Promise(id: UUID(), title: "Share notes", status: .new, direction: .owe, personName: "Robin", createdAt: SpacesPreview.now)
        let promises = PromisesModel(store: InMemoryPromisesStore(promises: [triage, later]), timeZone: .gmt, now: { SpacesPreview.now })
        spaces.promises = promises
        // The owner renames Todo, adds «Next», makes it the default and deletes Todo.
        promises.renameStatus(PromiseStatus.todo.id, to: "Planned")
        let next = try XCTUnwrap(promises.addStatus(in: .unstarted))
        promises.renameStatus(next.id, to: "Next")
        promises.makeDefaultStatus(next.id)
        promises.deleteStatus(PromiseStatus.todo.id, movingTo: next.id)
        XCTAssertNil(promises.statusError)
        XCTAssertEqual(promises.acceptStatus.name, "Next")
        spaces.accept(promise: triage.id)
        XCTAssertNil(spaces.error(for: .item(triage.id)))
        XCTAssertEqual(promises.store.promise(id: triage.id)?.status.id, next.id)
        promises.renameStatus(PromiseStatus.canceled.id, to: "Dropped")
        XCTAssertEqual(promises.declineStatus.name, "Dropped")
        spaces.decline(promise: later.id)
        XCTAssertEqual(promises.store.promise(id: later.id)?.status.id, PromiseStatus.canceled.id)
        // A refused change shows beside Accept, not later on the promise page.
        let gone = UUID()
        spaces.accept(promise: gone)
        XCTAssertEqual(spaces.error(for: .item(gone)), "This promise no longer exists.")
        XCTAssertNil(promises.editError)
    }

    // MARK: New promise composer

    func testComposerKeepsTheDraftCapsLimitsAndClearsErrors() throws {
        let promises = PromisesModel(store: InMemoryPromisesStore(), timeZone: .gmt, now: { SpacesPreview.now })
        promises.startNew()
        XCTAssertEqual(promises.draftMissing, "Add a title and choose a person")
        promises.editDraft { $0.title = String(repeating: "t", count: 260); $0.description = String(repeating: "d", count: 6000) }
        XCTAssertEqual(promises.draftMissing, "Shorten the title to 200 characters", "Create waits for the text to fit (UI-05)")
        promises.editDraft { $0.title = String(repeating: "t", count: 200) }
        XCTAssertEqual(promises.draftMissing, "Shorten the description to 5000 characters")
        promises.editDraft { $0.description = "" }
        XCTAssertEqual(promises.draftMissing, "Choose who the promise is with", "Person is required (UI-04)")
        XCTAssertNil(promises.createDraft())
        XCTAssertEqual(promises.editError, "Choose who the promise is with.")
        promises.editDraft { $0.title = "Send the deck"; $0.description = "Line one\n**bold** and [link](https://example.com)" }
        XCTAssertNil(promises.editError, "editing clears the old error (UI-06)")
        // Close keeps the text for the next New promise from the same place.
        promises.cancelNew()
        XCTAssertNil(promises.draft)
        promises.startNew()
        XCTAssertEqual(promises.draft?.title, "Send the deck")
        XCTAssertEqual(promises.draft?.description, "Line one\n**bold** and [link](https://example.com)")
        promises.editDraft { $0.personName = "Robin" }
        XCTAssertNil(promises.draftMissing)
        let created = try XCTUnwrap(promises.createDraft())
        XCTAssertEqual(created.description, "Line one\n**bold** and [link](https://example.com)")
        // After creating, the next composer starts empty; another meeting never gets this draft.
        promises.startNew()
        XCTAssertEqual(promises.draft?.title, "")
        promises.editDraft { $0.title = "For the review" }
        promises.cancelNew()
        promises.startNew(cardID: UUID())
        XCTAssertEqual(promises.draft?.title, "")
    }

    func testComposerSavesTheDescriptionInTheDatabase() throws {
        let db = try MeetDatabase(url: nil)
        let promises = PromisesModel(store: DatabasePromisesStore(database: db), timeZone: .gmt, now: { SpacesPreview.now })
        promises.startNew()
        promises.editDraft { $0.title = "Send the deck"; $0.personName = "Robin"; $0.description = "Line one\n**bold**" }
        let created = try XCTUnwrap(promises.createDraft(), promises.editError ?? "")
        XCTAssertEqual(promises.store.promise(id: created.id)?.description, "Line one\n**bold**", "UI-11")
    }

    func testPromiseRefusalsNameTheField() {
        XCTAssertEqual(DatabasePromisesStore.invalidMessage("title must be one line of at most 200 characters."),
                       "Keep the title to one line of at most 200 characters.")
        XCTAssertEqual(DatabasePromisesStore.invalidMessage("description is too long: at most 5000 characters."),
                       "Keep the description to at most 5000 characters.")
        XCTAssertEqual(DatabasePromisesStore.invalidMessage("personName must be one line of at most 200 characters."),
                       "Keep the person's name to one line of at most 200 characters.")
        XCTAssertEqual(DatabasePromisesStore.invalidMessage("title contains the control character U+0000. Pass one line without control characters."),
                       "Remove the special characters from the text.")
    }

    // MARK: People and companies keep the draft

    func testPersonAndCompanyEditsReportRefusal() {
        let people = SpacesPreview.peopleModel()
        XCTAssertFalse(people.setName("Robin", for: UUID()))
        XCTAssertNotNil(people.editError)
        XCTAssertTrue(people.setName("Robin Doe", for: SpacesPreview.robin))
        XCTAssertNil(people.editError)
        let companies = CompaniesModel(store: InMemoryCompaniesStore(), people: people, timeZone: .gmt, now: { SpacesPreview.now })
        XCTAssertFalse(companies.setName("Acme", for: UUID()))
        XCTAssertNotNil(companies.editError)
    }

    // MARK: Limits before submit

    func testLimitCaptionShowsNearTheLimit() {
        XCTAssertNil(MeetLimitCaption.text(count: 53, limit: 60))
        XCTAssertEqual(MeetLimitCaption.text(count: 54, limit: 60), "54/60")
        XCTAssertEqual(MeetLimitCaption.text(count: 60, limit: 60), "60 characters max")
        XCTAssertEqual(MeetLimitCaption.text(count: 4000, limit: 4000), "4000 characters max")
        XCTAssertEqual(MeetLimitCaption.text(count: 76, limit: 60), "76/60", "over the limit in a sheet field")
        XCTAssertEqual("abcdef".meetCapped(3), "abc")
    }

    // MARK: Observation errors

    func testStoppedObservationShowsAndRetries() {
        let store = FailingSpacesStore(SpacesPreview.store())
        let spaces = SpacesModel(store: store, timeZone: .gmt, now: { SpacesPreview.now })
        XCTAssertNil(spaces.loadError)
        store.fail("SQLite error 5: database is locked")
        XCTAssertEqual(spaces.loadError, "SQLite error 5: database is locked")
        spaces.retryLoad()
        XCTAssertEqual(store.retries, 1)
        XCTAssertNil(spaces.loadError)
    }
}

/// A Spaces store whose observation can stop, over the in-memory store.
@MainActor private final class FailingSpacesStore: SpacesStore {
    let base: InMemorySpacesStore
    private(set) var observationError: String?
    private(set) var retries = 0
    var onChange: (() -> Void)? { didSet { base.onChange = onChange } }
    init(_ base: InMemorySpacesStore) { self.base = base }
    func fail(_ message: String) { observationError = message; onChange?() }
    func retryObservation() { retries += 1; observationError = nil }
    var directory: SpaceDirectory { base.directory }
    var inboxPromises: [PromiseListItem] { base.inboxPromises }
    func page(_ id: UUID) -> SpacePageData? { base.page(id) }
    func focus(_ id: UUID?) { base.focus(id) }
    func createSpace(name: String, description: String, icon: String, color: String?) throws -> UUID {
        try base.createSpace(name: name, description: description, icon: icon, color: color)
    }
    func updateSpace(_ id: UUID, _ changes: SpaceChanges) throws { try base.updateSpace(id, changes) }
    func deleteSpace(_ id: UUID) throws { try base.deleteSpace(id) }
    func reorderSpaces(_ ids: [UUID]) throws { try base.reorderSpaces(ids) }
    func assign(_ space: UUID?, card: UUID) throws { try base.assign(space, card: card) }
    func dismissProposal(card: UUID) throws { try base.dismissProposal(card: card) }
    func setCalendarSpace(_ space: UUID?, calendarID: String) throws { try base.setCalendarSpace(space, calendarID: calendarID) }
    func setPersonSpace(_ space: UUID?, person: UUID) throws { try base.setPersonSpace(space, person: person) }
    var derivedPersonSpaces: [UUID: UUID] { base.derivedPersonSpaces }
}
