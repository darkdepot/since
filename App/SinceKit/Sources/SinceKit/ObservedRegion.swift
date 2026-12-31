import GRDB

/// The tables an observation of many rows follows.
///
/// `ValueObservation.tracking { … }` learns its region while it fetches, so GRDB
/// re-runs that fetch synchronously inside every commit that touches it. An owner
/// write from the main thread (a status change) therefore waited for the feed, the
/// promises and the Inbox to be fetched again. With the region known up front GRDB
/// fetches on a reader after the commit and the write returns at once.
/// `ObservationCostTests` checks that every list covers what its fetch reads.
enum ObservedRegion {
    typealias Region = [any DatabaseRegionConvertible]
    /// What `fetchMeetingSnapshot` and `MeetingCardResolver` read. Notes without the
    /// transcript columns. Clearing or refilling a calendar Notes page changes the cards.
    static let cards: Region = tables("meetings", "noteMeetings", "noteTitles", "noteProfiles", "deletedPlaudIDs")
        + [Table("noteBodies").select(Column("id"), Column("body"))]
        + [Table("notes").select(Column("id"), Column("plaudID"), Column("title"), Column("start"), Column("durationSeconds"), Column("transcriptStatus"), Column("callApp"))]
        + [Table("syncMeetings").select(Column("noteID"), Column("origin"))]
    /// Person rows with their photo flag.
    static let people = tables("people", "personPhotos")
    /// Who attended which meeting.
    static let attendance = people + tables("meetingPeople")
    /// Promise rows with their status (`promiseSelect`) and cut quote state.
    static let promises = tables("promises", "promiseStatuses", "recordingCutQuotes")
    /// The Promises store: rows, statuses and links. Events are listed so a new
    /// history line reaches an open promise page; the store reads them per promise.
    static let promisesStore = promises + tables("promiseLinks", "promiseEvents")
    static let inboxPromises = promises + people + cards
    static let spaces = tables("spaces", "spaceResources", "cardSpaces", "cardSpaceProposals", "calendarSpaces", "personSpaces")
    static let spacePage = spaces + promises + attendance + cards
    /// `derivedPersonSpaces`: attendance, meeting starts, primary links and the space rows.
    static let derivedPersonSpaces: Region = tables("meetingPeople", "meetings", "noteMeetings", "cardSpaces", "personSpaces", "deletedPlaudIDs")
        + [Table("notes").select(Column("id"), Column("plaudID"))]
    static let directory = tables("companies", "companyDomains", "companyLogos", "ownerEmails", "labels")
    static let peopleCounts = attendance + cards
    static let companyCounts = tables("companies", "companyDomains", "companyLogos", "ownerEmails") + attendance + cards
    static let participants = attendance + tables("noteMeetings")

    static func tables(_ names: String...) -> Region { names.map { Table($0) } }
    static func observation<Value: Sendable>(_ region: Region, fetch: @escaping @Sendable (Database) throws -> Value)
        -> ValueObservation<ValueReducers.Fetch<Value>> {
        ValueObservation.tracking(regions: region, fetch: fetch)
    }
}

extension ValueObservation where Reducer.Value: Sendable {
    /// The first value of a heavy observation: fetched on a reader and delivered on the
    /// main queue when the database is a file (the app), so opening a page or the window
    /// never waits for it on the main thread. In-memory databases (tests, previews)
    /// keep the synchronous first value.
    @MainActor func startOffMain(in database: MeetDatabase, onError: @escaping @MainActor @Sendable (Error) -> Void,
                                 onChange: @escaping @MainActor @Sendable (Reducer.Value) -> Void) -> AnyDatabaseCancellable {
        if database.writer is DatabasePool {
            return start(in: database.writer, scheduling: .async(onQueue: .main), onError: onError, onChange: onChange)
        }
        return start(in: database.writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
}
