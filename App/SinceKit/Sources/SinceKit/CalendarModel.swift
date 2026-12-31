import Foundation
import Combine
import Observation
import AppKit

@MainActor public final class CalendarPreferences {
    public static let disabledIDsKey = "meetDisabledCalendarIDs"
    public static let lastReconcileKey = "meetLastReconcile"
    public static let reconcileFailureKey = "meetReconcileFailure"
    private let defaults: UserDefaults
    public init(defaults: UserDefaults) { self.defaults = defaults }
    public var disabledIDs: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.disabledIDsKey) ?? []) }
        set { defaults.set(newValue.sorted(), forKey: Self.disabledIDsKey) }
    }
    public var lastReconcile: Date? {
        get { defaults.object(forKey: Self.lastReconcileKey) as? Date }
        set { defaults.set(newValue, forKey: Self.lastReconcileKey) }
    }
    /// The last failed reconcile, until one succeeds (survives a relaunch).
    public var reconcileFailure: SyncFailure? {
        get { defaults.defaultsDecoded(SyncFailure.self, forKey: Self.reconcileFailureKey) }
        set { defaults.defaultsEncode(newValue, forKey: Self.reconcileFailureKey) }
    }
    public func isEnabled(_ id: String) -> Bool { !disabledIDs.contains(id) }
    public func setEnabled(_ enabled: Bool, id: String) {
        var ids = disabledIDs
        if enabled { ids.remove(id) } else { ids.insert(id) }
        disabledIDs = ids
    }
}

@MainActor public protocol CalendarClock: AnyObject {
    var now: Date { get }
    var timeZone: TimeZone { get }
    func updates() -> AsyncStream<Void>
}

@MainActor final class SystemCalendarClock: CalendarClock {
    var now: Date { Date() }
    var timeZone: TimeZone { .autoupdatingCurrent }
    func updates() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let subscription = CalendarClockSubscription(continuation: continuation)
            continuation.onTermination = { _ in Task { @MainActor in subscription.cancel() } }
        }
    }
}

@MainActor private final class CalendarClockSubscription {
    private let timer: Timer
    private let center = NotificationCenter.default
    private let workspace = NSWorkspace.shared.notificationCenter
    private var tokens: [NSObjectProtocol] = []
    private var wake: NSObjectProtocol?
    init(continuation: AsyncStream<Void>.Continuation) {
        timer = Timer(timeInterval: 60, repeats: true) { _ in continuation.yield(()) }
        RunLoop.main.add(timer, forMode: .common)
        tokens = [Notification.Name.NSCalendarDayChanged, .NSSystemTimeZoneDidChange,
                  NSApplication.didBecomeActiveNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in continuation.yield(()) }
        }
        wake = workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in continuation.yield(()) }
    }
    func cancel() {
        timer.invalidate()
        tokens.forEach(center.removeObserver); tokens = []
        if let wake { workspace.removeObserver(wake) }; wake = nil
    }
}

public enum CalendarHomeState: Equatable {
    case loading, connect, denied, upcoming([UpcomingDay]), failed(String)
}

@MainActor @Observable public final class CalendarModel {
    public private(set) var access: CalendarAccess = .notDetermined
    public private(set) var loaded = false
    public private(set) var calendars: [SourceCalendar] = []
    public private(set) var days: [UpcomingDay] = []
    public private(set) var error: String?
    public private(set) var requesting = false
    /// Why the last reconcile failed and when; nil after a successful one.
    public private(set) var reconcileFailure: SyncFailure?
    /// Settings «Try again» for a failed reconcile (set by the feed model).
    @ObservationIgnored var retryReconcile: (@MainActor () async -> Void)?
    @ObservationIgnored private var running = false
    public private(set) var displayNow: Date
    public private(set) var timeZone: TimeZone
    public private(set) var displayTimeZone: TimeZone
    public private(set) var timeFormat: TimeFormat = .twentyFourHour
    @ObservationIgnored private var displayZoneIdentifier = ""
    @ObservationIgnored private var timeSettingsSubscription: AnyCancellable?
    /// Enabled calendars, 14 days from today (People «Next» reads it; Coming up shows two days).
    private(set) var liveEvents: [CalendarEvent] = []
    public let preferences: CalendarPreferences
    let source: any CalendarSource
    @ObservationIgnored var onSourceChange: (@MainActor () async -> Void)?
    @ObservationIgnored var onClockChange: (@MainActor (Date, TimeZone) -> Void)?
    private let clock: any CalendarClock
    private(set) var reminders: [CalendarEvent] = []
    /// The last reminder check, also at each start, so a recording shows the next meeting on time.
    private(set) var remindersCheckedAt = Date.distantPast
    private static let reminderLifetime: TimeInterval = 5 * 60
    @ObservationIgnored private var reminderCandidates: [CalendarEvent] = []
    @ObservationIgnored private(set) var reminderTimer: Timer?
    @ObservationIgnored private var handledUntil: [UUID: Date] = [:]
    @ObservationIgnored private var cardTitles: [UUID: String] = [:]
    private var liveDays: [UpcomingDay] = [] {
        didSet {
            var byID: [UUID: CalendarEvent] = [:]
            for event in liveDays.flatMap(\.events) where byID[event.meetingID] == nil { byID[event.meetingID] = event }
            liveByID = byID
        }
    }
    func updateCardTitles(_ snapshot: MeetingSnapshot) {
        updateCardTitles(ResolvedMeetings(snapshot: snapshot).titlesByMeeting)
    }
    /// Titles come precomputed with the feed's cards; unchanged titles skip the projection.
    func updateCardTitles(_ titles: [UUID: String]) {
        guard titles != cardTitles else { return }
        cardTitles = titles
        projectTitles()
    }
    /// Live events by card id: the feed and People look one up per row.
    private var liveByID: [UUID: CalendarEvent] = [:]
    func liveMeeting(_ id: UUID) -> CalendarMeeting? {
        liveByID[id].map(CalendarMeeting.init(event:))
    }
    private func projectTitles() {
        let next = liveDays.map { day in
            UpcomingDay(date: day.date, events: day.events.map { event in
                event.withTitle(cardTitles[event.meetingID] ?? event.title)
            })
        }
        if next != days { days = next }
    }
    /// The last EventKit read and the day/zone it covered: the minute tick reads
    /// EventKit again only after 5 minutes or a new day/zone (changes arrive by notification).
    @ObservationIgnored private var lastEventRead: (at: Date, day: Date, zone: TimeZone)?
    static let eventReadInterval: TimeInterval = 5 * 60
    /// EKEventStoreChanged often fires several times per sync: one refresh per quiet second.
    @ObservationIgnored var changeDebounce: Duration = .milliseconds(1_200)
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var refreshWaiters: [CheckedContinuation<Void, Never>] = []
    public init(source: any CalendarSource, preferences: CalendarPreferences, clock: any CalendarClock, loaded: Bool = false) {
        self.source = source; self.preferences = preferences; self.clock = clock; self.loaded = loaded
        displayNow = clock.now; timeZone = clock.timeZone
        displayTimeZone = clock.timeZone
        reconcileFailure = preferences.reconcileFailure
    }
    func recordReconcile(_ failure: SyncFailure?) {
        guard failure != reconcileFailure else { return }
        reconcileFailure = failure
        preferences.reconcileFailure = failure
    }
    public func configureTimeSettings(_ settings: GeneralSettingsModel) {
        timeSettingsSubscription = settings.$timeFormat.combineLatest(settings.$timeZoneIdentifier).sink { [weak self] format, identifier in
            guard let self else { return }
            self.timeFormat = format
            self.displayZoneIdentifier = identifier
            self.projectTime()
        }
    }
    private func projectTime() {
        let zone = TimeZone(identifier: displayZoneIdentifier) ?? timeZone
        if zone != displayTimeZone { displayTimeZone = zone }
        let ids = Set(calendars.filter { preferences.isEnabled($0.id) }.map(\.id))
        let next = UpcomingMeetings.days(events: liveEvents, enabledIDs: ids, now: displayNow, timeZone: displayTimeZone)
        // The minute tick usually leaves the days as they were: no republish of `days`.
        guard next != liveDays else { return }
        liveDays = next
        projectTitles()
    }
    public static func live() -> CalendarModel {
        CalendarModel(source: EventKitCalendarSource(), preferences: CalendarPreferences(defaults: .standard), clock: SystemCalendarClock())
    }
    public var homeState: CalendarHomeState {
        guard loaded else { return .loading }
        return switch access {
        case .notDetermined: .connect
        case .denied, .restricted, .writeOnly: .denied
        case .fullAccess: error.map(CalendarHomeState.failed) ?? .upcoming(days)
        }
    }
    public var accounts: [CalendarAccount] {
        Dictionary(grouping: calendars, by: \.accountID).map { id, calendars in
            CalendarAccount(id: id, title: calendars[0].account)
        }.sorted { ($0.title, $0.id) < ($1.title, $1.id) }
    }
    /// Calendar switches live in `preferences` (not observed): readers of `isEnabled` follow this.
    private var enabledRevision = 0
    public func isEnabled(_ id: String) -> Bool { _ = enabledRevision; return preferences.isEnabled(id) }
    public func setEnabled(_ enabled: Bool, id: String) async {
        preferences.setEnabled(enabled, id: id)
        enabledRevision += 1
        if !enabled { updateReminders() }
        onClockChange?(clock.now, clock.timeZone)
        await refresh()
        await onSourceChange?()
    }
    public func requestAccess() async {
        guard !requesting else { return }
        requesting = true
        var requestError: String?
        do { try await source.requestAccess() } catch { requestError = error.localizedDescription }
        await refresh()
        if let requestError { error = requestError }
        requesting = false
        await onSourceChange?()
    }
    /// `clockOnly`: the minute timer and wake/day/zone notifications; EventKit is read
    /// only when the last read is stale (see `lastEventRead`).
    public func refresh(clockOnly: Bool = false) async {
        guard !refreshing else {
            refreshAgain = true
            await withCheckedContinuation { refreshWaiters.append($0) }
            return
        }
        refreshing = true
        var readEvents = !clockOnly
        repeat {
            refreshAgain = false
            displayNow = clock.now; timeZone = clock.timeZone
            onClockChange?(displayNow, timeZone)
            projectTime()
            let status = await source.accessStatus()
            if status != access { access = status }
            guard access == .fullAccess else {
                if !calendars.isEmpty { calendars = [] }
                if !liveEvents.isEmpty { liveEvents = [] }
                liveDays = []; if !days.isEmpty { days = [] }
                if error != nil { error = nil }
                lastEventRead = nil
                reminderCandidates = []
                updateReminders()
                if !loaded { loaded = true }
                continue
            }
            let day = UpcomingMeetings.interval(now: displayNow, timeZone: timeZone).start
            if let last = lastEventRead, !readEvents, last.day == day, last.zone == timeZone,
               displayNow.timeIntervalSince(last.at) < Self.eventReadInterval { continue }
            do {
                let available = try await source.calendars()
                let ids = Set(available.filter { preferences.isEnabled($0.id) }.map(\.id))
                // The feed starts at local midnight. A short meeting that already
                // ended yesterday can still have a live reminder just after midnight.
                let earliest = displayNow.addingTimeInterval(-Self.reminderLifetime)
                var previous: [CalendarEvent] = []
                if earliest < day {
                    previous = try await source.events(in: DateInterval(start: earliest, end: day), calendarIDs: ids)
                        .filter { $0.end <= day }
                }
                let events = try await source.events(in: UpcomingMeetings.interval(now: displayNow, timeZone: timeZone), calendarIDs: ids)
                let sorted = available.sorted { ($0.account, $0.title, $0.id) < ($1.account, $1.title, $1.id) }
                if sorted != calendars { calendars = sorted }
                if events != liveEvents { liveEvents = events }
                lastEventRead = (displayNow, day, timeZone)
                reminderCandidates = (previous + events).filter { $0.isMeeting && !$0.participants.isEmpty && ids.contains($0.calendarID) }
                updateReminders()
                projectTime()
                if error != nil { error = nil }
            } catch { self.error = error.localizedDescription }
            if !loaded { loaded = true }
            readEvents = true
        } while refreshAgain && !Task.isCancelled
        refreshing = false
        let waiters = refreshWaiters
        refreshWaiters = []
        waiters.forEach { $0.resume() }
    }
    /// The app session owns subscriptions, the minute timer and wake/day/time-zone refreshes
    /// for the app's lifetime. A second caller returns at once.
    public func run() async {
        guard !running else { return }
        running = true
        // The clock also emits a refresh on wake. Discard the five-minute cache
        // and catch up immediately, even when the Mac slept across a deadline.
        let wake = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                self?.lastEventRead = nil
                self?.updateReminders()
            }
        defer {
            wake.cancel()
            reminderTimer?.invalidate()
            running = false
        }
        let changes = await source.changes()
        let updates = clock.updates()
        await refresh()
        let debounce = changeDebounce
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                // Debounced: a burst of EventKit notifications costs one read and one reconcile.
                var pending: Task<Void, Never>?
                for await _ in changes {
                    guard !Task.isCancelled else { break }
                    if debounce == .zero { await self?.refresh(); await self?.onSourceChange?(); continue }
                    pending?.cancel()
                    pending = Task { [weak self] in
                        do { try await Task.sleep(for: debounce) } catch { return }
                        await self?.refresh(); await self?.onSourceChange?()
                    }
                }
                pending?.cancel()
            }
            group.addTask { [weak self] in for await _ in updates { guard !Task.isCancelled else { break }; await self?.refresh(clockOnly: true) } }
            await group.waitForAll()
        }
    }
}

extension CalendarModel {
    func handledReminder(for meeting: CalendarMeeting) {
        guard handledUntil[meeting.id] == nil else { return }
        handledUntil[meeting.id] = meeting.date.addingTimeInterval(Self.reminderLifetime)
        updateReminders()
    }

    // Use the enabled source events, not Coming up: short meetings can end
    // before their reminder expires. One alarm covers both arrivals and expiry.
    private func updateReminders() {
        reminderTimer?.invalidate()
        reminderTimer = nil
        let now = clock.now
        handledUntil = handledUntil.filter { $0.value > now }
        let disabled = preferences.disabledIDs
        var deadline = Date.distantFuture
        var visible: [CalendarEvent] = []
        for event in reminderCandidates where !disabled.contains(event.calendarID) {
            let show = event.start.addingTimeInterval(-60)
            let hide = event.start.addingTimeInterval(Self.reminderLifetime)
            guard now < hide else { continue }
            if now < show {
                deadline = min(deadline, show)
            } else if handledUntil[event.meetingID] == nil {
                visible.append(event)
                deadline = min(deadline, now < event.start ? event.start : hide)
            }
        }
        remindersCheckedAt = now
        var seen = Set<CalendarEvent.Identity>()
        let next = visible.sorted {
            ($0.start, $0.calendarItemExternalID, $0.calendarID) < ($1.start, $1.calendarItemExternalID, $1.calendarID)
        }.filter { seen.insert($0.id).inserted }
        if next != reminders { reminders = next }
        guard deadline != .distantFuture else { return }
        let timer = Timer(timeInterval: deadline.timeIntervalSince(now), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateReminders() }
        }
        reminderTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
}

extension CalendarModel {
    /// Live EventKit read, independent of the two-day home projection. No snapshot
    /// is written to the database and calendar settings stay on MainActor.
    public func upcoming(from: Date? = nil, to: Date? = nil, days: Int = 7) async throws -> [CalendarEvent] {
        guard (1...30).contains(days) else { throw CardReadError.invalid("The upcoming window is 1 to 30 days.") }
        let now = clock.now
        let start = max(from ?? now, now)
        let maximum = now.addingTimeInterval(30 * 86400)
        let end = to ?? now.addingTimeInterval(Double(days) * 86400)
        guard start < end, end <= maximum else { throw CardReadError.invalid("Upcoming meetings are read from now up to 30 days ahead: the window must end after now and within 30 days.") }
        guard await source.accessStatus() == .fullAccess else { throw CardReadError.invalid("Since has no access to Calendar. The owner can allow it in System Settings › Privacy & Security › Calendars.") }
        let ids = Set(try await source.calendars().map(\.id)).subtracting(preferences.disabledIDs)
        let events = try await source.events(in: DateInterval(start: start, end: end), calendarIDs: ids)
        guard await source.accessStatus() == .fullAccess else { throw CardReadError.invalid("Since has no access to Calendar. The owner can allow it in System Settings › Privacy & Security › Calendars.") }
        let enabled = Set(try await source.calendars().map(\.id)).intersection(ids).subtracting(preferences.disabledIDs)
        var seen = Set<CalendarEvent.Identity>()
        return events.sorted { $0.calendarID < $1.calendarID }.filter {
            enabled.contains($0.calendarID) && $0.isMeeting && $0.end > start && $0.start < end && seen.insert($0.id).inserted
        }.sorted { $0.start == $1.start ? $0.meetingID.uuidString < $1.meetingID.uuidString : $0.start < $1.start }
    }
}
