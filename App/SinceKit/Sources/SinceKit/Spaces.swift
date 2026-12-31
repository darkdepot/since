import Observation
import Foundation
import GRDB

// Meet Spaces: the model layer the screens bind to (the views bind to
// screens on it). The app uses `DatabaseSpacesStore`; `InMemorySpacesStore` backs
// previews and tests. `MeetModel.spaces` is the window's instance; its database
// store is attached together with the feed observation.

/// Storage boundary for the Spaces screens, the Inbox, Properties pickers and
/// Settings › Calendars.
@MainActor public protocol SpacesStore: AnyObject {
    /// Spaces, card rows, proposals, calendar and explicit person spaces (cheap, always current).
    var directory: SpaceDirectory { get }
    /// Promises in a triage-stage status, for the Inbox (wherever their meeting is).
    var inboxPromises: [PromiseListItem] { get }
    /// The open space page; nil until loaded or once deleted.
    func page(_ id: UUID) -> SpacePageData?
    /// The open page (nil: none); a store observes only that space's page.
    func focus(_ id: UUID?)
    func createSpace(name: String, description: String, icon: String, color: String?) throws -> UUID
    func updateSpace(_ id: UUID, _ changes: SpaceChanges) throws
    func deleteSpace(_ id: UUID) throws
    func reorderSpaces(_ ids: [UUID]) throws
    /// The owner's move (`assignSpace(by: .owner)`); nil moves the card to the Inbox.
    func assign(_ space: UUID?, card: UUID) throws
    /// «Keep in Inbox»: drops the agent's proposal, the card stays without a space.
    func dismissProposal(card: UUID) throws
    func setCalendarSpace(_ space: UUID?, calendarID: String) throws
    func setPersonSpace(_ space: UUID?, person: UUID) throws
    /// person id -> derived space of everyone without an explicit one; kept current.
    var derivedPersonSpaces: [UUID: UUID] { get }
    /// Called after any change, including ones made elsewhere (agent, calendar).
    var onChange: (() -> Void)? { get set }
    /// Why an observation stopped (GRDB ends it after an error); nil while it runs.
    var observationError: String? { get }
    /// Starts the stopped observations again.
    func retryObservation()
    /// Deletes a space and returns what puts it back with its links (for Undo); nil when
    /// this store cannot.
    func deleteSpaceRestorably(_ id: UUID) throws -> MeetRestore?
    /// Undo of Move to space and Keep in Inbox: the card row and proposal as they were.
    func restoreCard(_ card: UUID, row: CardSpace?, proposal: SpaceProposal?) throws
}

extension SpacesStore {
    public var observationError: String? { nil }
    public func retryObservation() {}
    public func deleteSpaceRestorably(_ id: UUID) throws -> MeetRestore? { try deleteSpace(id); return nil }
    public func restoreCard(_ card: UUID, row: CardSpace?, proposal: SpaceProposal?) throws { try assign(row?.spaceID, card: card) }
}

/// Where a Spaces write was made: its error shows there and nowhere else.
public enum SpacesErrorScope: Hashable, Sendable {
    /// The New space sheet.
    case newSpace
    /// A space page: name, description, icon, context, resources, people, delete.
    case space(UUID)
    /// A space's Context card.
    case context(UUID)
    /// An Inbox meeting or promise, or a meeting's Space in Properties.
    case item(UUID)
    /// A calendar's row in Settings › Calendars.
    case calendar(String)
    /// The person page Space field.
    case person(UUID)
    /// The order of spaces (Settings › Spaces, the sidebar).
    case list
}

public struct SpacesFailure: Equatable, Sendable {
    public let scope: SpacesErrorScope
    public let message: String
}

public enum SpacesStoreError: LocalizedError, Equatable {
    case rejected(String)
    public var errorDescription: String? { switch self { case .rejected(let message): message } }
    /// The data layer writes for agents (tool names, fields); the owner reads plain English.
    static func owner(_ error: Error) -> SpacesStoreError {
        if let error = error as? SpacesStoreError { return error }
        switch error as? NoteLinkError {
        case .unsupportedScheme?: return .rejected("Only http and https links can be added.")
        case .invalid?, .invalidWebAddress?: return .rejected("Enter a web link, like https://linear.app/team.")
        case .duplicate?: return .rejected("This link is already in this space.")
        default: break
        }
        switch error as? SpaceError {
        case .nameTaken(let name)?: return .rejected("A space named “\(name)” already exists.")
        case .notFound?: return .rejected("This space no longer exists.")
        case .conflict(let field)?: return .rejected("The \(field) changed while you were editing. Your text is kept: save again to replace it, or press Escape to keep the new one.")
        case .resourceNotFound?: return .rejected("This resource was removed in the meantime.")
        case .locked(let space)?: return .rejected("You chose \(space.name) yourself; the agent can't change it.")
        case .invalid(let raw)?:
            // Agent wording (tool and field names) never reaches the owner.
            let message = raw.lowercased()
            if message.contains("control character") { return .rejected("Remove the special characters from the text.") }
            if message.contains("resources.title") { return .rejected("Keep the resource title to one line of at most \(SpaceFieldLimit.resourceTitle) characters.") }
            if message.contains("at most \(SpaceFieldLimit.resources) resources") { return .rejected("A space holds at most \(SpaceFieldLimit.resources) resources.") }
            if message.contains("resource") { return .rejected("Enter a web link, like https://linear.app/team.") }
            if message.contains("every space") { return .rejected("The spaces changed in the meantime. Try again.") }
            if message.contains("context") { return .rejected("Context is limited to \(SpaceFieldLimit.context) characters.") }
            if message.contains("description") { return .rejected("Keep the description to one line of at most \(SpaceFieldLimit.description) characters.") }
            if message.contains("none") { return .rejected("“None” is reserved for the Inbox; choose another name.") }
            if message.contains("look like an id") { return .rejected("A space name can't look like an ID. Choose a name in words.") }
            if message.contains("name") { return .rejected("Name the space in one line of at most \(SpaceFieldLimit.name) characters.") }
            if message.contains("color") || message.contains("icon") { return .rejected("Choose an icon from the picker.") }
            return .rejected("Not saved. Check the text and try again.")
        default:
            if case .notFound? = error as? MeetReadError { return .rejected("This meeting is no longer in Since.") }
            return .rejected("Not saved. Try again.")
        }
    }
}


/// New space sheet: the look in the stored form (`SpaceRecord.icon`, `.color`).
public struct SpaceDraft: Equatable, Sendable {
    public var name: String
    public var description: String
    /// A Lucide name or one emoji; "" draws the name's letter.
    public var icon: String
    /// A preset or `#rrggbb`, kept only with a Lucide icon.
    public var color: String?
    public init(name: String = "", description: String = "", icon: String = SpaceDraft.defaultIcon, color: String? = NoteTileColor.indigo.rawValue) {
        self.name = name; self.description = description; self.icon = icon; self.color = color
    }
    /// A new space starts with a box in the next palette color, so the sheet and the sidebar agree.
    public static let defaultIcon = "box"
    var isLucide: Bool { IconCatalog.shared.containsIcon(icon) }
    /// A name that fits and a description that fits; a leaving sheet reads its kept draft.
    public var canCreate: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= SpaceFieldLimit.name
            && description.trimmingCharacters(in: .whitespacesAndNewlines).count <= SpaceFieldLimit.description
    }
}

extension SpaceRecord {
    /// The note icon form (`lucide:<name>[:<color>]`, `emoji:<glyph>`) the shared glyph views read.
    var noteIcon: String? {
        if icon.isEmpty { return nil }
        if IconCatalog.shared.containsIcon(icon) { return "lucide:" + icon + (color.isEmpty ? "" : ":" + color) }
        return "emoji:" + icon
    }
    /// The palette color behind a letter or an emoji; a hex color reads as gray.
    var tileColor: NoteTileColor { NoteTileColor(rawValue: color) ?? .gray }
    /// A record that is not stored (the New space sheet preview, renders).
    static func draft(id: UUID = UUID(), name: String, description: String = "", icon: String = "", color: String = "",
                      context: String = "", position: Int = 0, resources: [SpaceResource] = []) -> SpaceRecord {
        SpaceRecord(id: id, name: name, description: description, icon: icon, color: color, context: context, position: position,
                    createdAt: "", updatedAt: "", resources: resources)
    }
}

extension SpaceResource {
    /// The row text: the title, else the address without the scheme.
    public var displayTitle: String {
        if !title.isEmpty { return title }
        return url.replacingOccurrences(of: "^https?://(www\\.)?", with: "", options: .regularExpression)
    }
}

/// One Inbox row: a feed card without a space or a promise in a triage status.
public enum InboxItem: Identifiable, Equatable {
    case card(MeetingCard)
    case promise(PromiseListItem)
    public var id: UUID { switch self { case .card(let card): card.id; case .promise(let item): item.id } }
    public var title: String { switch self { case .card(let card): card.title; case .promise(let item): item.promise.title } }
    public var date: Date {
        switch self {
        case .card(let card): card.date
        case .promise(let item): PlaudTime.parseUTC(item.promise.createdAt) ?? .distantPast
        }
    }
    /// Reasons a card landed in the Inbox.
    public var reason: String {
        switch self {
        case .card(let card): SpaceInbox.reason(for: card)
        case .promise(let item): item.meetingTitle.map { "New promise from " + $0 } ?? "New promise"
        }
    }
    public var isPromise: Bool { if case .promise = self { true } else { false } }
}

public enum InboxFilter: String, CaseIterable, Identifiable {
    case all = "All", meetings = "Meetings", promises = "Promises"
    public var id: String { rawValue }
}

/// Screen state for Spaces, the Inbox and the space pickers. Every collection is
/// its own observed property and is assigned only when it changes, so a view that
/// reads `spaces` (the sidebar) does not re-render when a card moves.
@MainActor @Observable public final class SpacesModel {
    public private(set) var spaces: [SpaceRecord] = []
    /// card id -> its row; a feed card without one is in the Inbox.
    public private(set) var cardSpaces: [UUID: CardSpace] = [:]
    /// card id -> the agent's suggestion (Inbox «Move to <space>»).
    public private(set) var proposals: [UUID: SpaceProposal] = [:]
    /// calendar id -> space (Settings › Calendars; absent: No space).
    public private(set) var calendarSpaces: [String: UUID] = [:]
    /// person id -> explicit space (the person page; derived ones via `personSpace`).
    public private(set) var personSpaces: [UUID: UUID] = [:]
    /// person id -> derived space, observed: a move, a new attendance or a moved start
    /// updates the person page Space field at once.
    public private(set) var derivedPersonSpaces: [UUID: UUID] = [:]
    /// Triage promises for the Inbox, due date first.
    public private(set) var inboxPromises: [PromiseListItem] = []
    /// The open space page (people, cards, promises); nil while none or loading.
    public private(set) var page: SpacePageData?
    /// The sidebar counter: Inbox cards plus triage promises. Assigned only when it
    /// changes, so the badge does not follow every feed refresh.
    public private(set) var inboxCount = 0
    /// The Inbox or a space page is shown instead of Meetings.
    public var isActive = false
    /// The open space; nil (with `isActive`) shows the Inbox. Setting it starts that page's observation.
    public var selectedSpaceID: UUID? {
        didSet { guard selectedSpaceID != oldValue else { return }; storage.focus(selectedSpaceID); refreshPage() }
    }
    /// The Inbox row shown on the right; nil opens the first one.
    public var inboxSelection: UUID?
    public var inboxFilter: InboxFilter = .all
    /// Newest first by default, like Linear; the window remembers the owner's choice.
    public var inboxNewestFirst = true {
        didSet { if inboxNewestFirst != oldValue { settings?.set(inboxNewestFirst, forKey: Self.newestFirstKey) } }
    }
    @ObservationIgnored private var settings: UserDefaults?
    var defaults: UserDefaults { settings ?? .standard }
    static let newestFirstKey = "meetInboxNewestFirst"
    /// New space sheet; nil when closed.
    public var draft: SpaceDraft?
    /// Delete space confirmation for this space; nil when closed.
    public var pendingDeletion: UUID?
    /// Rename from a menu (Space actions, the sidebar row): the space page puts its title in edit and clears it.
    public var renameRequest: UUID?
    /// Opens the space and starts renaming its title in place.
    public func startRename(_ id: UUID) { open(id); renameRequest = id }
    /// Create space opens the new page (sidebar «+»), or stays in Settings › Spaces.
    @ObservationIgnored private var opensCreatedSpace = true
    /// Unfinished New space draft kept across closes while it has a name or description.
    @ObservationIgnored private var keptDraft: SpaceDraft?
    /// The last failed owner write and where it was made: each view shows only its own.
    public private(set) var failure: SpacesFailure?
    /// The last failed write's message, wherever it was made.
    public var editError: String? { failure?.message }
    /// The message of a write that failed in this place; nil elsewhere.
    public func error(for scope: SpacesErrorScope) -> String? { failure?.scope == scope ? failure?.message : nil }
    /// A store observation stopped: the screens say so and offer Try again.
    public private(set) var loadError: String?
    public func retryLoad() { storage.retryObservation(); storeChanged() }
    /// People for Add person, avatars and promise people; the window shares its model.
    @ObservationIgnored public var people: PeopleModel?
    /// Inbox Accept and Decline use the promise status change of the window's model.
    @ObservationIgnored public var promises: PromisesModel?
    /// The window's undo (⌘Z and the toast); nil records nothing.
    @ObservationIgnored public var undo: MeetUndo?
    /// The Meetings feed (`MeetModel.feedItems`); read inside a body it observes the feed.
    @ObservationIgnored var feed: @MainActor () -> [NoteFeedItem] = { [] }
    /// The card's Summary for the Inbox pane (the app reads the database; nil without one).
    @ObservationIgnored var summary: @MainActor (UUID) -> NoteSummary? = { _ in nil }
    /// «Written by your agent via MCP · …» under a Summary.
    @ObservationIgnored var summarySignature: @MainActor (NoteSummary) -> String = { _ in "Written by your agent via MCP" }
    /// The Summary prompt with the owner's template (Settings › Summary).
    @ObservationIgnored var summaryPrompt: (@MainActor (MeetingCard) -> String)?
    public var timeFormat: MeetTimeFormat = .twentyFourHour
    public var timeZone: TimeZone = .current
    @ObservationIgnored var now: () -> Date = Date.init
    @ObservationIgnored private var storage: any SpacesStore
    @ObservationIgnored let followsDatabase: Bool

    public init(store: any SpacesStore, people: PeopleModel? = nil, timeZone: TimeZone = .current, now: @escaping () -> Date = Date.init) {
        storage = store; followsDatabase = false
        self.people = people; self.timeZone = timeZone; self.now = now
        storage.onChange = { [weak self] in self?.storeChanged() }
        storeChanged()
    }
    private init(followsDatabase: Bool) {
        storage = InMemorySpacesStore(); self.followsDatabase = followsDatabase
        storage.onChange = { [weak self] in self?.storeChanged() }
    }
    /// The window's model; `attachDatabase` replaces the empty store with `DatabaseSpacesStore`.
    static func app(settings: UserDefaults = .standard) -> SpacesModel {
        let model = SpacesModel(followsDatabase: true)
        model.inboxNewestFirst = settings.object(forKey: newestFirstKey) as? Bool ?? true
        model.settings = settings
        return model
    }
    func attachDatabase(_ database: MeetDatabase?, context: DatabasePeopleStore.Context) {
        guard followsDatabase, let database else { return }
        if let attached = storage as? DatabaseSpacesStore, attached.database === database { attached.configure(context); return }
        storage.onChange = nil
        storage = DatabaseSpacesStore(database: database, context: context)
        storage.onChange = { [weak self] in self?.storeChanged() }
        storage.focus(selectedSpaceID)
        storeChanged()
    }
    /// Previews and tests: the cards the Inbox reads (the app passes `MeetModel.feedItems`).
    func useFeed(_ feed: @escaping @MainActor () -> [NoteFeedItem]) {
        self.feed = feed
        refreshInboxCount()
    }
    public var store: any SpacesStore { storage }

    // MARK: Navigation

    public func showInbox() { isActive = true; selectedSpaceID = nil; failure = nil }
    public func open(_ id: UUID) { isActive = true; selectedSpaceID = id; failure = nil }
    public func leave() { isActive = false; selectedSpaceID = nil }
    public var selectedSpace: SpaceRecord? { space(selectedSpaceID) }
    public var showsInbox: Bool { isActive && selectedSpaceID == nil }

    // MARK: Reads

    public var hasSpaces: Bool { !spaces.isEmpty }
    public func space(_ id: UUID?) -> SpaceRecord? { id.flatMap { id in spaces.first { $0.id == id } } }
    /// The card's space; nil is the Inbox.
    public func space(forCard id: UUID) -> SpaceRecord? { space(cardSpaces[id]?.spaceID) }
    public func source(forCard id: UUID) -> SpaceSource? { cardSpaces[id]?.source }
    public func proposal(forCard id: UUID) -> (space: SpaceRecord, reason: String)? {
        guard let proposal = proposals[id], let space = space(proposal.spaceID) else { return nil }
        return (space, proposal.reason)
    }
    /// Feed cards without a space, in feed order (pass `MeetModel.feedItems`).
    public func inboxCards(from feed: [NoteFeedItem]) -> [NoteFeedItem] { SpaceInbox.cards(feed, placed: cardSpaces) }
    /// The sidebar counter for a feed: Inbox cards plus triage promises.
    public func inboxCount(feed: [NoteFeedItem]) -> Int { inboxCards(from: feed).count + inboxPromises.count }
    /// Feed cards in this space, in feed order.
    public func cards(inSpace id: UUID, from feed: [NoteFeedItem]) -> [NoteFeedItem] {
        feed.filter { !$0.isSecondaryRecording && cardSpaces[$0.id]?.spaceID == id }
    }
    public func calendarSpace(_ calendarID: String) -> SpaceRecord? { space(calendarSpaces[calendarID]) }
    public func space(forCalendar id: String) -> SpaceRecord? { calendarSpace(id) }
    /// Explicit or derived space, both observed values: no database read in a view body.
    public func personSpace(_ personID: UUID) -> (space: SpaceRecord, source: PersonSpace.Source)? {
        if let explicit = personSpaces[personID], let space = space(explicit) { return (space, .explicit) }
        if let derived = derivedPersonSpaces[personID], let space = space(derived) { return (space, .derived) }
        return nil
    }
    public func space(forPerson id: UUID) -> SpaceRecord? { personSpace(id)?.space }

    /// Every Inbox item, oldest first (`inboxItems` applies the owner's order). Built once per change of the feed, the
    /// card rows or the Inbox promises: the Inbox body, the selection and every
    /// move read it, and each read used to filter the feed and parse dates while sorting.
    public var allInboxItems: [InboxItem] {
        let token = inboxToken
        if let cached = inboxCache, cached.token == token { return cached.items }
        let cards = inboxCards(from: feed()).map { (item: InboxItem.card($0), date: $0.date) }
        let promises = inboxPromises.map { (item: InboxItem.promise($0), date: PlaudTime.parseUTC($0.promise.createdAt) ?? .distantPast) }
        let items = (cards + promises).sorted { $0.date == $1.date ? $0.item.id.uuidString < $1.item.id.uuidString : $0.date < $1.date }.map(\.item)
        inboxCache = (token, items)
        return items
    }
    public var inboxItems: [InboxItem] {
        let key = InboxKey(token: inboxToken, filter: inboxFilter, newestFirst: inboxNewestFirst)
        if let cached = filteredInboxCache, cached.key == key { return cached.items }
        var items = allInboxItems.filter { item in
            switch inboxFilter { case .all: true; case .meetings: !item.isPromise; case .promises: item.isPromise }
        }
        if inboxNewestFirst { items.reverse() }
        filteredInboxCache = (key, items)
        return items
    }
    /// Bumped when the feed, the card rows or the Inbox promises change; views that read
    /// the Inbox through the caches depend on it.
    private var inboxToken = 0
    private struct InboxKey: Equatable { let token: Int; let filter: InboxFilter; let newestFirst: Bool }
    @ObservationIgnored private var inboxCache: (token: Int, items: [InboxItem])?
    @ObservationIgnored private var filteredInboxCache: (key: InboxKey, items: [InboxItem])?
    /// The selected row, else the first one (Linear opens the first item).
    public var selectedInboxItem: InboxItem? {
        let items = inboxItems
        return items.first { $0.id == inboxSelection } ?? items.first
    }
    /// A feed card by id (promise rows name their meeting).
    public func card(_ id: UUID) -> MeetingCard? { feed().first { $0.id == id } ?? page?.cards.first { $0.id == id } }

    /// The page data when it belongs to this space.
    private func loaded(_ id: UUID) -> SpacePageData? { page?.space.id == id ? page : nil }
    public func isLoaded(_ id: UUID) -> Bool { loaded(id) != nil }
    /// Open promises of the space's meetings, newest first.
    public func openPromises(_ id: UUID) -> [Promise] {
        (loaded(id)?.promises ?? []).map { Promise(record: $0.promise) }.filter { !$0.status.isClosed }.sorted { $0.createdAt > $1.createdAt }
    }
    /// The space's past meetings by day, newest first.
    public func days(for id: UUID) -> [PersonMeetingDay] {
        guard let page = loaded(id) else { return [] }
        let current = now()
        let past = PersonMeeting.rows(page.cards.filter { $0.date <= current })
        let grouped = Dictionary(grouping: past) { calendar.startOfDay(for: $0.start) }
        return grouped.keys.sorted(by: >).map { PersonMeetingDay(date: $0, meetings: grouped[$0, default: []].sorted { $0.start > $1.start }) }
    }
    /// People card rows: the space's people, most meetings here first (the data layer's order).
    public func peopleRows(_ id: UUID) -> [CompanyPersonRow] {
        (loaded(id)?.people ?? []).map { row in
            CompanyPersonRow(person: people?.store.person(id: row.person.id) ?? Person(record: row.person), meetingCount: row.meetingsCount)
        }
    }
    /// Feed row avatars on the space page: the people linked to that meeting.
    public func avatars(card id: UUID) -> [Person] { people?.participants(forCard: id) ?? [] }
    /// People for Add person: everyone not yet in the space, by name.
    public func candidates(for id: UUID) -> [Person] {
        (people?.store.allPeople() ?? []).filter { personSpaces[$0.id] != id }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }
    public func resources(_ id: UUID) -> [SpaceResource] { space(id)?.resources ?? [] }
    /// Whether the space has people, resources or context in its sidebar.
    public func hasSidebarContent(_ id: UUID) -> Bool {
        let current = space(id) ?? loaded(id)?.space
        let hasContext = !(current?.context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasResources = !(current?.resources.isEmpty ?? true)
        let hasPeople = !(loaded(id)?.people.isEmpty ?? true)
        return hasContext || hasResources || hasPeople
    }

    // MARK: Writes (the owner)

    public func startNewSpace() {
        failure = nil
        opensCreatedSpace = true
        draft = keptDraft ?? SpaceDraft(color: Self.nextColor(after: spaces.count))
        keptDraft = nil
    }
    /// Settings › Spaces: the same sheet; the new space joins the list and Settings stays open.
    public func startNewSpaceInSettings() { startNewSpace(); opensCreatedSpace = false }
    public func cancelNewSpace() {
        if let draft,
           !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
           || !draft.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            keptDraft = draft
        } else {
            keptDraft = nil
        }
        draft = nil
        if failure?.scope == .newSpace { failure = nil }
    }
    /// Typing in the New space sheet: an old error goes as soon as the text changes.
    public func editDraft(_ change: (inout SpaceDraft) -> Void) {
        guard var next = draft else { return }
        change(&next)
        draft = next
        if failure?.scope == .newSpace { failure = nil }
    }
    /// Create space waits for a name that fits; the sheet's counters say why.
    public var canCreateDraft: Bool { draft?.canCreate ?? false }
    /// Create space: opens the new space page.
    @discardableResult public func createSpace() -> UUID? {
        guard let draft else { return nil }
        guard !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { failure = SpacesFailure(scope: .newSpace, message: "Name the space first."); return nil }
        guard let id = createSpace(name: draft.name, description: draft.description, icon: draft.icon,
                                   color: draft.isLucide ? draft.color : nil) else { return nil }
        self.draft = nil
        keptDraft = nil
        if opensCreatedSpace {
            MeetOpenDialogs.suppressSheetFocusRestore()
            open(id)
        }
        return id
    }
    /// The «+» in the sidebar (New space: icon, name, description). Returns the new id.
    @discardableResult
    public func createSpace(name: String, description: String = "", icon: String = "", color: String? = nil) -> UUID? {
        var id: UUID?
        run(.newSpace) { id = try storage.createSpace(name: name, description: description, icon: icon, color: color) }
        return id
    }
    /// False when it was refused: the page keeps the draft open and says why.
    @discardableResult public func rename(_ id: UUID, to name: String) -> Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            failure = SpacesFailure(scope: .space(id), message: "A space needs a name."); return false
        }
        update(id, SpaceChanges(name: name))
        return editError == nil
    }
    /// `base`: the description the editor started from; false when the write failed
    /// (a newer description from the agent is never overwritten silently).
    @discardableResult public func setDescription(_ value: String, for id: UUID, base: String? = nil) -> Bool {
        update(id, SpaceChanges(description: value, descriptionBase: base)); return editError == nil
    }
    /// Lucide name with optional color, or one emoji; "" resets.
    public func setLook(_ id: UUID, icon: String?, color: String? = nil) { update(id, SpaceChanges(icon: icon, color: color)) }
    /// The note icon picker's choice; false keeps the picker open after a failed write.
    @discardableResult public func setIcon(_ icon: CardIcon, for id: UUID) -> Bool {
        switch icon {
        case .lucide(let name, let color): setLook(id, icon: name, color: color?.rawValue)
        case .recolorLucide(let color, _): setLook(id, icon: nil, color: color.rawValue)
        case .emoji(let glyph): setLook(id, icon: glyph)
        case .clear: setLook(id, icon: "")
        }
        return editError == nil
    }
    /// `base`: the context the editor started from; false when the write failed,
    /// for example because the agent changed the context meanwhile.
    @discardableResult public func setContext(_ value: String, for id: UUID, base: String? = nil) -> Bool {
        run(.context(id)) { try storage.updateSpace(id, SpaceChanges(context: value, contextBase: base)) }; return editError == nil
    }
    /// Adds a resource (id nil) or edits one; throws an owner-readable error, so the editor stays open.
    public func saveResource(_ id: UUID?, url: String, title: String, space spaceID: UUID) throws {
        let current = resources(spaceID)
        let saved = current.first { $0.id == id }
        let link: NormalizedNoteLink
        do { link = try NormalizedNoteLink.normalize(url, title: title, savedURL: saved?.url) } catch { throw SpacesStoreError.owner(error) }
        let others = current.filter { $0.id != id }
        if others.contains(where: { (try? NormalizedNoteLink.normalize($0.url, savedURL: $0.url).urlKey) == link.urlKey }) {
            throw SpacesStoreError.rejected("This link is already in this space.")
        }
        let next = SpaceResourceInput(url: link.url, title: title.trimmingCharacters(in: .whitespacesAndNewlines))
        // One targeted change; resources the agent added meanwhile stay.
        let change: SpaceResourceChange
        if let id { change = .update(id, next) } else {
            guard current.count < SpaceFieldLimit.resources else { throw SpacesStoreError.rejected("A space keeps up to \(SpaceFieldLimit.resources) resources.") }
            change = .add(next)
        }
        do { try storage.updateSpace(spaceID, SpaceChanges(resources: [change])); failure = nil } catch { throw SpacesStoreError.owner(error) }
        storeChanged()
    }
    public func deleteResource(_ id: UUID, space spaceID: UUID) {
        let removed = resources(spaceID).first { $0.id == id }
        update(spaceID, SpaceChanges(resources: [.remove(id)]))
        guard editError == nil, let removed else { return }
        undo?.record("Resource removed", name: "Remove Resource") { [weak self] in
            guard let self else { return }
            self.run(.space(spaceID)) {
                try self.storage.updateSpace(spaceID, SpaceChanges(resources: [.add(SpaceResourceInput(url: removed.url, title: removed.title))]))
            }
            guard self.editError == nil, let back = self.resources(spaceID).first(where: { $0.url == removed.url }) else { return }
            self.undo?.record("Resource removed", name: "Remove Resource") { [weak self] in self?.deleteResource(back.id, space: spaceID) }
        }
    }
    public func update(_ id: UUID, _ changes: SpaceChanges) { run(.space(id)) { try storage.updateSpace(id, changes) } }
    /// After the owner confirms: cards back to the Inbox, context and resources gone; the window shows the Inbox.
    /// Undo puts the space back with its resources, cards, people and calendars.
    public func delete(_ id: UUID) {
        let name = space(id)?.name ?? "Space"
        let wasOpen = selectedSpaceID == id
        var restore: MeetRestore?
        run(.space(id)) { restore = try storage.deleteSpaceRestorably(id) }
        guard editError == nil else { return }
        if wasOpen { showInbox() }
        guard let restore else { return }
        undo?.record("Deleted “\(name)”", name: "Delete Space") { [weak self] in
            guard let self else { return }
            self.run(.list) { try restore() }
            guard self.editError == nil else { return }
            if wasOpen { self.open(id) }
            self.undo?.record("Deleted “\(name)”", name: "Delete Space") { [weak self] in self?.delete(id) }
        }
    }
    public func reorder(_ ids: [UUID]) { run(.list) { try storage.reorderSpaces(ids) } }
    /// Drag, Move up/down: the space lands at `index` of the sidebar order (Personal moves
    /// like any other space). The same place writes nothing. Returns whether it moved.
    @discardableResult public func move(_ id: UUID, to index: Int) -> Bool {
        let ids = spaces.map(\.id)
        let next = MeetReorder.moved(ids, id, to: index)
        guard next != ids else { return false }
        reorder(next)
        return editError == nil
    }
    /// One step up (-1) or down (+1); nothing at the edge.
    @discardableResult public func move(_ id: UUID, by offset: Int) -> Bool {
        guard let next = MeetReorder.moved(spaces.map(\.id), id, by: offset), let index = next.firstIndex(of: id) else { return false }
        return move(id, to: index)
    }
    /// Whether Move up (-1) or Move down (+1) applies to this space.
    public func canMove(_ id: UUID, by offset: Int) -> Bool { MeetReorder.moved(spaces.map(\.id), id, by: offset) != nil }
    /// Feed meetings per space (Settings › Spaces; `list_spaces` meetingsCount counts the same cards).
    public var meetingCounts: [UUID: Int] {
        feed().reduce(into: [:]) { counts, item in if let space = cardSpaces[item.id]?.spaceID { counts[space, default: 0] += 1 } }
    }
    /// «Move to space» (Properties, Inbox); nil back to the Inbox. Locks out the agent.
    public func move(card: UUID, to space: UUID?) {
        if space == nil, cardSpaces[card] == nil { return }
        let row = cardSpaces[card], proposal = proposals[card]
        let next = nextInboxID(after: card)
        run(.item(card)) { try storage.assign(space, card: card) }
        guard editError == nil else { return }
        if inboxSelection == card { inboxSelection = next }
        guard row?.spaceID != space || row?.source != .owner else { return }
        let message = space.flatMap { self.space($0)?.name }.map { "Moved to " + $0 } ?? "Moved to Inbox"
        recordPlacement(card, row: row, proposal: proposal, message: message, name: "Move to Space")
    }
    /// Undo of a card move: the row and the proposal as they were; back in the Inbox it is selected again.
    private func recordPlacement(_ card: UUID, row: CardSpace?, proposal: SpaceProposal?, message: String, name: String) {
        undo?.record(message, name: name) { [weak self] in
            guard let self else { return }
            let after = self.cardSpaces[card], afterProposal = self.proposals[card]
            self.run(.item(card)) { try self.storage.restoreCard(card, row: row, proposal: proposal) }
            guard self.editError == nil else { return }
            if row == nil { self.inboxSelection = card }
            self.recordPlacement(card, row: after, proposal: afterProposal, message: message, name: name)
        }
    }
    /// «Move to <proposed space>».
    public func acceptProposal(card: UUID) {
        guard let proposal = proposals[card] else { return }
        move(card: card, to: proposal.spaceID)
    }
    /// «Keep in Inbox»: drops the agent's proposal; the card stays.
    public func keepInInbox(card: UUID) {
        let row = cardSpaces[card], proposal = proposals[card]
        run(.item(card)) { try storage.dismissProposal(card: card) }
        guard editError == nil, proposal != nil else { return }
        recordPlacement(card, row: row, proposal: proposal, message: "Kept in Inbox", name: "Keep in Inbox")
    }
    public func setCalendarSpace(_ space: UUID?, calendarID: String) { run(.calendar(calendarID)) { try storage.setCalendarSpace(space, calendarID: calendarID) } }
    public func setSpace(_ space: UUID?, forCalendar calendar: String) { setCalendarSpace(space, calendarID: calendar) }
    /// The person page Space field and «Add person» on a space page.
    /// `scope`: where the owner did it (the person page by default; a space page's People card).
    public func setPersonSpace(_ space: UUID?, person: UUID, scope: SpacesErrorScope? = nil) {
        let before = personSpaces[person]
        run(scope ?? .person(person)) { try storage.setPersonSpace(space, person: person) }
        guard editError == nil, before != space else { return }
        let name = people?.store.person(id: person)?.displayName
        let message: String
        if let space, let target = self.space(space)?.name { message = (name.map { $0 + " moved to " } ?? "Moved to ") + target }
        else { message = (name.map { $0 + " removed from " } ?? "Removed from ") + (self.space(before)?.name ?? "space") }
        undo?.record(message, name: space == nil ? "Remove from Space" : "Move to Space") { [weak self] in
            self?.setPersonSpace(before, person: person, scope: scope)
        }
    }
    public func setSpace(_ space: UUID?, forPerson person: UUID) { setPersonSpace(space, person: person) }
    public func addPerson(_ person: UUID, to space: UUID) { setPersonSpace(space, person: person, scope: .space(space)) }
    /// The People card's «Remove from space».
    public func removePerson(_ person: UUID, from space: UUID) { setPersonSpace(nil, person: person, scope: .space(space)) }
    /// Inbox Accept and Decline: the promise status change of Promises. Accept moves to the
    /// default status (or the first unstarted one), Decline to the first canceled status,
    /// so renamed or deleted built-in statuses keep working.
    public func accept(promise id: UUID) { if let promises { decide(id, promises.acceptStatus, accept: true) } }
    public func decline(promise id: UUID) { if let promises { decide(id, promises.declineStatus, accept: false) } }
    private func decide(_ id: UUID, _ status: PromiseStatus, accept: Bool) {
        guard let promises else { return }
        let next = nextInboxID(after: id)
        let previous = inboxPromises.first { $0.id == id }.map { Promise(record: $0.promise).status } ?? promises.store.promise(id: id)?.status
        promises.setStatus(status, for: id, undoable: false)
        // The Inbox shows it beside Accept and Decline, not on the promise page later.
        if let message = promises.editError {
            promises.clearError()
            failure = SpacesFailure(scope: .item(id), message: message)
            return
        }
        if failure?.scope == .item(id) { failure = nil }
        if inboxSelection == id || inboxSelection == nil { inboxSelection = next }
        guard let previous, previous != status else { return }
        recordDecision(id, from: previous, to: status, accept: accept)
    }
    /// Undo of Accept or Decline: the triage status again, the promise selected in the Inbox.
    private func recordDecision(_ id: UUID, from previous: PromiseStatus, to status: PromiseStatus, accept: Bool) {
        undo?.record(accept ? "Promise accepted" : "Promise declined", name: accept ? "Accept" : "Decline") { [weak self] in
            guard let self, let promises = self.promises else { return }
            promises.setStatus(previous, for: id, undoable: false)
            if let message = promises.editError {
                promises.clearError()
                self.failure = SpacesFailure(scope: .item(id), message: message)
                return
            }
            if self.showsInbox { self.inboxSelection = id }
            self.undo?.record(accept ? "Promise accepted" : "Promise declined", name: accept ? "Accept" : "Decline") { [weak self] in
                self?.decide(id, status, accept: accept)
            }
        }
    }
    // MARK: Inbox keyboard (Linear-style triage keys)

    /// ↑/↓ and J/K: the next (+1) or previous (-1) row; stays at the ends.
    public func moveInboxSelection(by offset: Int) {
        let items = inboxItems
        guard !items.isEmpty else { return }
        let current = selectedInboxItem.flatMap { item in items.firstIndex { $0.id == item.id } } ?? 0
        inboxSelection = items[min(max(current + offset, 0), items.count - 1)].id
    }
    /// A: Accept a promise, or Move a meeting to the agent's suggested space.
    public func acceptSelectedInboxItem() {
        switch selectedInboxItem {
        case .promise(let item)?: accept(promise: item.id)
        case .card(let card)?: acceptProposal(card: card.id)
        case nil: break
        }
    }
    /// D: Decline a promise, or Keep a meeting in the Inbox (drops the suggestion).
    public func declineSelectedInboxItem() {
        switch selectedInboxItem {
        case .promise(let item)?: decline(promise: item.id)
        case .card(let card)?: keepInInbox(card: card.id)
        case nil: break
        }
    }
    /// The Inbox keys, shown in tooltips beside the actions.
    public enum InboxShortcut {
        public static let accept: Character = "a", decline: Character = "d", move: Character = "m"
    }

    /// Clears the error of one place (nil: any).
    public func clearError(_ scope: SpacesErrorScope? = nil) { if scope == nil || failure?.scope == scope { failure = nil } }

    private func nextInboxID(after id: UUID) -> UUID? {
        let items = inboxItems
        guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        let rest = items.enumerated().filter { $0.offset != index }.map(\.element)
        return rest.isEmpty ? nil : rest[min(index, rest.count - 1)].id
    }
    private func run(_ scope: SpacesErrorScope, _ body: () throws -> Void) {
        do { try body(); failure = nil } catch { failure = SpacesFailure(scope: scope, message: SpacesStoreError.owner(error).localizedDescription) }
        storeChanged()
    }
    private func storeChanged() {
        let error = storage.observationError
        if loadError != error { loadError = error }
        let directory = storage.directory
        if spaces != directory.spaces { spaces = directory.spaces }
        if cardSpaces != directory.cardSpaces { cardSpaces = directory.cardSpaces }
        if proposals != directory.proposals { proposals = directory.proposals }
        if calendarSpaces != directory.calendarSpaces { calendarSpaces = directory.calendarSpaces }
        if personSpaces != directory.personSpaces { personSpaces = directory.personSpaces }
        let derived = storage.derivedPersonSpaces
        if derivedPersonSpaces != derived { derivedPersonSpaces = derived }
        let promises = storage.inboxPromises
        if inboxPromises != promises { inboxPromises = promises }
        // A space deleted elsewhere (the agent) closes its page.
        if let id = selectedSpaceID, !directory.spaces.contains(where: { $0.id == id }) { selectedSpaceID = nil }
        refreshPage()
        refreshInboxCount()
    }
    /// The feed changed (`MeetModel` calls it after every refresh).
    func refreshInboxCount() {
        inboxToken &+= 1
        let count = inboxCount(feed: feed())
        if inboxCount != count { inboxCount = count }
    }
    private func refreshPage() {
        let next = selectedSpaceID.flatMap { storage.page($0) }
        if page != next { page = next }
    }

    /// New spaces cycle the preset palette, skipping gray.
    static func nextColor(after count: Int) -> String {
        let palette: [NoteTileColor] = [.indigo, .teal, .green, .yellow, .purple, .blue, .red, .slate]
        return palette[count % palette.count].rawValue
    }

    // MARK: Formatting

    private var calendar: Calendar { var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone; return calendar }
    func dayLabel(_ date: Date) -> String { calendar.isDate(date, inSameDayAs: now()) ? "Today" : DisplayDateFormatters.string(date, "EEE, MMM d", timeZone: timeZone) }
    func time(_ date: Date) -> String { DisplayDateFormatters.string(date, timeFormat.pattern("HH:mm"), timeZone: timeZone) }
    /// «Nov 24»; a date of another year adds it, «Nov 24, 2025».
    func shortDate(_ date: Date) -> String {
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now())
        return DisplayDateFormatters.string(date, sameYear ? "MMM d" : "MMM d, yyyy", timeZone: timeZone)
    }
    /// A promise's `yyyy-MM-dd` due day as «Nov 24».
    func due(_ day: String) -> String? {
        let formatter = DateFormatter()
        formatter.calendar = calendar; formatter.timeZone = timeZone; formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: day).map(shortDate)
    }
    func dateTime(_ date: Date) -> String { DisplayDateFormatters.string(date, timeFormat.pattern("EEE, MMM d · HH:mm"), timeZone: timeZone) }
    /// «2 h 6 min», «36 min»: the app's one length format (`MeetDuration`).
    static func duration(_ seconds: Double) -> String { MeetDuration.text(seconds) }
}

/// The app's Spaces store: the directory and the Inbox promises are observed
/// always; a space page only while it is open (on GRDB's reader queue).
@MainActor public final class DatabaseSpacesStore: SpacesStore {
    let database: MeetDatabase
    private let now: @Sendable () -> Date
    private var context: DatabasePeopleStore.Context
    public private(set) var directory = SpaceDirectory()
    public private(set) var inboxPromises: [PromiseListItem] = []
    private var directoryObservation: AnyDatabaseCancellable?
    private var promisesObservation: AnyDatabaseCancellable?
    private var focusedID: UUID?
    private var focusedPage: SpacePageData?
    private var focusObservation: AnyDatabaseCancellable?
    private var derivedObservation: AnyDatabaseCancellable?
    public private(set) var derivedPersonSpaces: [UUID: UUID] = [:]
    public private(set) var observationError: String?
    public var onChange: (() -> Void)?

    public init(database: MeetDatabase, context: DatabasePeopleStore.Context = .init(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database; self.context = context; self.now = now
        startObservations()
    }
    public func retryObservation() {
        observationError = nil
        startObservations()
        if let focusedID { observeFocus(focusedID) }
    }
    private func startObservations() {
        directoryObservation = database.observeSpaceDirectory(onError: { [weak self] in self?.failed($0) }) { [weak self] directory in
            guard let self else { return }
            self.directory = directory
            self.onChange?()
        }
        promisesObservation = database.observeInboxPromises(onError: { [weak self] in self?.failed($0) }) { [weak self] items in
            guard let self else { return }
            self.inboxPromises = items
            self.onChange?()
        }
        derivedObservation = database.observeDerivedPersonSpaces(onError: { [weak self] in self?.failed($0) }) { [weak self] spaces in
            guard let self else { return }
            self.derivedPersonSpaces = spaces
            self.onChange?()
        }
    }
    public func configure(_ next: DatabasePeopleStore.Context) {
        guard next != context else { return }
        context = next
        if let focusedID { observeFocus(focusedID) }
    }
    public func page(_ id: UUID) -> SpacePageData? { id == focusedID ? focusedPage : nil }
    public func focus(_ id: UUID?) {
        guard id != focusedID else { return }
        focusObservation = nil; focusedID = id; focusedPage = nil
        if let id { observeFocus(id) }
    }
    public func createSpace(name: String, description: String, icon: String, color: String?) throws -> UUID {
        try database.createSpace(name: name, description: description, icon: icon, color: color).id
    }
    public func updateSpace(_ id: UUID, _ changes: SpaceChanges) throws { try database.updateSpace(id, changes) }
    public func deleteSpace(_ id: UUID) throws { try database.deleteSpace(id) }
    public func deleteSpaceRestorably(_ id: UUID) throws -> MeetRestore? { try database.deleteSpaceRestorably(id) }
    public func restoreCard(_ card: UUID, row: CardSpace?, proposal: SpaceProposal?) throws {
        try database.restoreCardSpace(card, row: row, proposal: proposal)
    }
    public func reorderSpaces(_ ids: [UUID]) throws { try database.reorderSpaces(ids) }
    public func assign(_ space: UUID?, card: UUID) throws { try database.assignSpace(space, toCard: card, by: .owner) }
    public func dismissProposal(card: UUID) throws { try database.dismissSpaceProposal(card) }
    public func setCalendarSpace(_ space: UUID?, calendarID: String) throws { try database.setCalendarSpace(space, calendarID: calendarID) }
    public func setPersonSpace(_ space: UUID?, person: UUID) throws { try database.setPersonSpace(space, person: person) }

    private func observeFocus(_ id: UUID) {
        let feed = PersonFeedSettings(disabledIDs: context.disabledIDs, firstLaunch: context.firstLaunch)
        focusObservation = database.observeSpacePage(id, feed: feed, now: now, timeZone: context.timeZone,
                                                     onError: { [weak self] in self?.failed($0) }) { [weak self] page in
            guard let self, self.focusedID == id else { return }
            self.focusedPage = page
            self.onChange?()
        }
    }
    private func failed(_ error: Error) {
        observationError = error.localizedDescription
        onChange?()
    }
}

/// Previews and tests: the same rules as the database for assignments (owner only).
/// A page comes from `pages`, else from `cards`, `people` and `promises` as the
/// database builds it (cards by their row, promises of those cards, people by space).
@MainActor public final class InMemorySpacesStore: SpacesStore {
    public private(set) var directory: SpaceDirectory
    public private(set) var inboxPromises: [PromiseListItem]
    private var pages: [UUID: SpacePageData]
    private let cards: [MeetingCard]
    private let people: [PersonRecord]
    private var promises: [PromiseListItem]
    public var onChange: (() -> Void)?
    public init(directory: SpaceDirectory = SpaceDirectory(), inboxPromises: [PromiseListItem] = [], pages: [UUID: SpacePageData] = [:]) {
        self.directory = directory; self.inboxPromises = inboxPromises; self.pages = pages
        cards = []; people = []; promises = inboxPromises
    }
    public init(directory: SpaceDirectory, cards: [MeetingCard], people: [PersonRecord], promises: [PromiseListItem]) {
        self.directory = directory; self.cards = cards; self.people = people; self.promises = promises; pages = [:]
        inboxPromises = promises.filter { $0.promise.status.stage == .triage }
    }
    public func page(_ id: UUID) -> SpacePageData? {
        if let page = pages[id] {
            return SpacePageData(space: directory.space(id) ?? page.space, cards: page.cards, promises: page.promises, people: page.people)
        }
        guard let space = directory.space(id) else { return nil }
        let allInSpace = cards.filter { directory.cardSpaces[$0.id]?.spaceID == id }
        let inside = allInSpace.filter { !$0.isSecondaryRecording }.sorted { $0.date > $1.date }
        let ids = Set(allInSpace.map(\.id))
        var members: [SpacePerson] = []
        for person in people where directory.personSpaces[person.id] == id {
            let count = inside.filter { card in card.attendees.contains { (email: String) -> Bool in PersonEmail.normalize(email) == person.email } }.count
            members.append(SpacePerson(person: person, meetingsCount: count))
        }
        members.sort { (a: SpacePerson, b: SpacePerson) -> Bool in
            a.meetingsCount == b.meetingsCount ? a.person.displayName < b.person.displayName : a.meetingsCount > b.meetingsCount
        }
        return SpacePageData(space: space, cards: inside, promises: promises.filter { $0.promise.cardID.map(ids.contains) ?? false }, people: members)
    }
    public func focus(_ id: UUID?) {}
    public func createSpace(name: String, description: String, icon: String, color: String?) throws -> UUID {
        let name = try MeetDatabase.spaceName(name)
        guard !directory.spaces.contains(where: { $0.name.compare(name, options: .caseInsensitive) == .orderedSame }) else { throw SpaceError.nameTaken(name) }
        let look = try MeetDatabase.spaceLook(icon: icon, color: color, current: nil)
        let id = UUID()
        directory.spaces.append(SpaceRecord(id: id, name: name, description: try MeetDatabase.spaceLine(description, "description", limit: SpaceFieldLimit.description),
                                            icon: look.icon, color: look.color, context: "", position: directory.spaces.count, createdAt: "", updatedAt: "", resources: []))
        onChange?()
        return id
    }
    public func updateSpace(_ id: UUID, _ changes: SpaceChanges) throws {
        guard let index = directory.spaces.firstIndex(where: { $0.id == id }) else { throw SpaceError.notFound([]) }
        let old = directory.spaces[index]
        if let name = try changes.name.map(MeetDatabase.spaceName),
           directory.spaces.contains(where: { $0.id != id && $0.name.compare(name, options: .caseInsensitive) == .orderedSame }) { throw SpaceError.nameTaken(name) }
        let look = changes.icon != nil || changes.color != nil ? try MeetDatabase.spaceLook(icon: changes.icon, color: changes.color, current: old) : (old.icon, old.color)
        if let base = changes.contextBase, let context = try changes.context.map(MeetDatabase.spaceContext), context != old.context,
           old.context != base.trimmingCharacters(in: .whitespacesAndNewlines) { throw SpaceError.conflict("context") }
        if let base = changes.descriptionBase,
           let description = try changes.description.map({ try MeetDatabase.spaceLine($0, "description", limit: SpaceFieldLimit.description) }),
           description != old.description, old.description != base.trimmingCharacters(in: .whitespacesAndNewlines) { throw SpaceError.conflict("description") }
        var resources = old.resources
        for change in try MeetDatabase.validatedResourceChanges(changes.resources) {
            switch change {
            case let .add(url, _, title):
                if let index = resources.firstIndex(where: { $0.url == url }) {
                    if !title.isEmpty { resources[index] = SpaceResource(id: resources[index].id, url: url, title: title, position: resources[index].position) }
                } else {
                    guard resources.count < SpaceFieldLimit.resources else { throw SpaceError.invalid("A space keeps at most \(SpaceFieldLimit.resources) resources.") }
                    resources.append(SpaceResource(id: UUID(), url: url, title: title, position: resources.count))
                }
            case let .update(id, url, _, title):
                guard let index = resources.firstIndex(where: { $0.id == id }) else { throw SpaceError.resourceNotFound }
                if resources.contains(where: { $0.id != id && $0.url == url }) { throw NoteLinkError.duplicate }
                resources[index] = SpaceResource(id: id, url: url, title: title, position: resources[index].position)
            case .remove(let id): resources.removeAll { $0.id == id }
            case .removeKey(let key): resources.removeAll { (try? NormalizedNoteLink.normalize($0.url, savedURL: $0.url).urlKey) == key }
            }
        }
        directory.spaces[index] = SpaceRecord(id: id, name: try changes.name.map(MeetDatabase.spaceName) ?? old.name,
                                              description: try changes.description.map { try MeetDatabase.spaceLine($0, "description", limit: SpaceFieldLimit.description) } ?? old.description,
                                              icon: look.0, color: look.1, context: try changes.context.map(MeetDatabase.spaceContext) ?? old.context,
                                              position: old.position, createdAt: old.createdAt, updatedAt: old.updatedAt, resources: resources)
        onChange?()
    }
    public func deleteSpace(_ id: UUID) throws {
        guard directory.space(id) != nil else { throw SpaceError.notFound(directory.spaces.map(\.name)) }
        directory.spaces.removeAll { $0.id == id }
        directory.cardSpaces = directory.cardSpaces.filter { $0.value.spaceID != id }
        directory.proposals = directory.proposals.filter { $0.value.spaceID != id }
        directory.calendarSpaces = directory.calendarSpaces.filter { $0.value != id }
        directory.personSpaces = directory.personSpaces.filter { $0.value != id }
        pages[id] = nil
        onChange?()
    }
    public func deleteSpaceRestorably(_ id: UUID) throws -> MeetRestore? {
        let before = directory, page = pages[id]
        try deleteSpace(id)
        return { [weak self] in
            guard let self else { return }
            guard let space = before.space(id), !self.directory.spaces.contains(where: { $0.id == id }) else { return }
            var spaces = self.directory.spaces
            spaces.insert(space, at: min(before.spaces.firstIndex { $0.id == id } ?? spaces.count, spaces.count))
            self.directory.spaces = spaces
            for (card, row) in before.cardSpaces where row.spaceID == id && self.directory.cardSpaces[card] == nil { self.directory.cardSpaces[card] = row }
            for (card, proposal) in before.proposals where proposal.spaceID == id && self.directory.proposals[card] == nil { self.directory.proposals[card] = proposal }
            for (calendar, space) in before.calendarSpaces where space == id && self.directory.calendarSpaces[calendar] == nil { self.directory.calendarSpaces[calendar] = space }
            for (person, space) in before.personSpaces where space == id && self.directory.personSpaces[person] == nil { self.directory.personSpaces[person] = space }
            self.pages[id] = page
            self.onChange?()
        }
    }
    public func restoreCard(_ card: UUID, row: CardSpace?, proposal: SpaceProposal?) throws {
        directory.cardSpaces[card] = row
        directory.proposals[card] = proposal
        onChange?()
    }
    public func reorderSpaces(_ ids: [UUID]) throws {
        directory.spaces = ids.compactMap { directory.space($0) }
        onChange?()
    }
    public func assign(_ space: UUID?, card: UUID) throws {
        if let space, directory.space(space) == nil { throw SpaceError.notFound(directory.spaces.map(\.name)) }
        directory.proposals[card] = nil
        directory.cardSpaces[card] = space.map { CardSpace(cardID: card, spaceID: $0, source: .owner, updatedAt: "") }
        onChange?()
    }
    public func dismissProposal(card: UUID) throws { directory.proposals[card] = nil; onChange?() }
    public func setCalendarSpace(_ space: UUID?, calendarID: String) throws { directory.calendarSpaces[calendarID] = space; onChange?() }
    public func setPersonSpace(_ space: UUID?, person: UUID) throws { directory.personSpaces[person] = space; onChange?() }
    /// Previews and tests set derived spaces directly.
    public var derivedPersonSpaces: [UUID: UUID] = [:] { didSet { onChange?() } }
    /// Test hook: the agent's proposal (`update_meeting proposeSpace`).
    public func propose(_ proposal: SpaceProposal) { directory.proposals[proposal.cardID] = proposal; onChange?() }
    /// Test hook: a promise status changed elsewhere (Promises); triage ones stay in the Inbox.
    public func replacePromises(_ items: [PromiseListItem]) {
        promises = items
        inboxPromises = items.filter { $0.promise.status.stage == .triage }
        onChange?()
    }
}

extension MeetDatabase {
    /// «Keep in Inbox»: removes the agent's proposal; the card stays without a space.
    public func dismissSpaceProposal(_ cardID: UUID) throws {
        try writer.write { try $0.execute(sql: "DELETE FROM cardSpaceProposals WHERE cardID = ?", arguments: [cardID.uuidString]) }
    }
}
