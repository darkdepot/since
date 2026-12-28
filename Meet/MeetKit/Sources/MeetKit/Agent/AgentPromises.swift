import Foundation
import GRDB

/// save_promise arguments, validated identically by the helper and the app.
struct PromiseSave {
    static let fields: Set<String> = ["id", "title", "description", "direction", "person", "personName", "meeting", "quote", "at",
                                      "due", "dueText", "url", "removeLinks", "status", "proof", "reason", "mention"]
    static let maximumRemovedLinks = 50
    struct Moment { var meeting: String?; var quote: String; var at: Int?; var url: String? }
    var id: UUID?
    var title: String?
    var description: String?
    var direction: PromiseDirection?
    var person: String?
    var personName: String?
    var meeting: String?
    var quote: String?
    var at: Int?
    var due: String?
    var dueText: String?
    var url: String?
    /// Link ids (get_promise links) to remove; edit only.
    var removeLinks: [UUID] = []
    /// A status name or id from list_promise_statuses, resolved inside the write.
    var status: String?
    var proof: Moment?
    var reason: String?
    var mention: Moment?

    init(_ args: [String: Any]) throws {
        guard Set(args.keys).isSubset(of: Self.fields) else { throw PromiseError.invalid("Use only the save_promise arguments listed in tools/list.") }
        func string(_ key: String, in object: [String: Any] = args, label: String? = nil) throws -> String? {
            guard let value = object[key] else { return nil }
            guard let string = value as? String else {
                throw PromiseError.invalid("Pass \(label ?? key) as a string: an empty string clears the field, null is invalid.")
            }
            return string
        }
        func object(_ key: String, allowed: Set<String>) throws -> [String: Any]? {
            guard let value = args[key] else { return nil }
            guard let object = value as? [String: Any], Set(object.keys).isSubset(of: allowed) else {
                throw PromiseError.invalid("Pass \(key) as an object with the fields " + allowed.sorted().joined(separator: ", ") + ".")
            }
            return object
        }
        if let raw = try string("id") {
            guard let id = UUID(uuidString: raw) else { throw PromiseError.invalid("Pass id: the promise id (UUID) from list_promises.") }
            self.id = id
        }
        title = try string("title"); description = try string("description")
        if let raw = try string("direction") {
            guard let direction = PromiseDirection(rawValue: raw.trimmingCharacters(in: .whitespaces).lowercased()) else {
                throw PromiseError.invalid("Pass direction: owe (the owner owes) or owed (owed to the owner).")
            }
            self.direction = direction
        }
        person = try string("person"); personName = try string("personName")
        // A card and a free name together would show the card under another name.
        if let person, let personName, !person.trimmingCharacters(in: .whitespaces).isEmpty,
           !personName.trimmingCharacters(in: .whitespaces).isEmpty {
            throw PromiseError.invalid("Pass person (a card from list_people) or personName (a name without a card), not both.")
        }
        meeting = try string("meeting"); quote = try string("quote")
        at = try Self.seconds(args["at"], field: "at")
        due = try string("due"); dueText = try string("dueText"); url = try string("url")
        if let raw = args["removeLinks"] {
            guard let items = raw as? [String], !items.isEmpty, items.count <= Self.maximumRemovedLinks else {
                throw PromiseError.invalid("Pass removeLinks as an array of 1 to \(Self.maximumRemovedLinks) link ids from get_promise links.")
            }
            removeLinks = try items.map { item in
                guard let id = UUID(uuidString: item) else { throw PromiseError.invalid("removeLinks holds link ids (UUIDs) from get_promise links.") }
                return id
            }
        }
        if let raw = try string("status") {
            let name = raw.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { throw PromiseError.invalid("Pass status: a status name from list_promise_statuses, like Todo.") }
            self.status = name
        }
        if let proof = try object("proof", allowed: ["meeting", "quote", "at", "url"]) {
            self.proof = Moment(meeting: try string("meeting", in: proof, label: "proof.meeting"), quote: try string("quote", in: proof, label: "proof.quote") ?? "",
                                at: try Self.seconds(proof["at"], field: "proof.at"), url: try string("url", in: proof, label: "proof.url"))
        }
        reason = try string("reason")
        if let mention = try object("mention", allowed: ["meeting", "quote", "at"]) {
            guard let meeting = try string("meeting", in: mention, label: "mention.meeting"), !meeting.isEmpty else {
                throw PromiseError.invalid("Pass mention with meeting (an id or exact meeting title), quote and at.")
            }
            self.mention = Moment(meeting: meeting, quote: try string("quote", in: mention, label: "mention.quote") ?? "",
                                  at: try Self.seconds(mention["at"], field: "mention.at"))
        }
        if let due { _ = try PromiseValidate.dueDate(due) }
        if proof != nil, status == nil { throw PromiseError.invalid("Pass proof only with a status of the completed stage, like Done.") }
        if reason != nil, status == nil { throw PromiseError.invalid("Pass reason together with status.") }
        if id == nil {
            guard let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, direction != nil,
                  (person ?? personName).map({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }) == true else {
                throw PromiseError.invalid("To create a promise pass title, direction (owe or owed) and the other side: person or personName.")
            }
            guard proof == nil, reason == nil, mention == nil, removeLinks.isEmpty else {
                throw PromiseError.invalid("proof, reason, mention and removeLinks change an existing promise: pass its id.")
            }
            if (quote?.isEmpty == false || at != nil), meeting?.isEmpty != false {
                throw PromiseError.invalid("quote and at point into a meeting transcript: pass meeting too.")
            }
            // A quote is checked against the transcript line at `at`, as proof is.
            if quote?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false, at == nil {
                throw PromiseError.invalid("Pass at with quote: the second or timecode of the transcript line the quote comes from.")
            }
        } else {
            guard quote == nil, at == nil else {
                throw PromiseError.invalid("quote and at are set on create only. For another meeting use mention; to close the promise use proof.")
            }
            guard title != nil || description != nil || direction != nil || person != nil || personName != nil || meeting != nil
                    || due != nil || dueText != nil || url != nil || status != nil || mention != nil || !removeLinks.isEmpty else {
                throw PromiseError.invalid("Pass at least one change: a field, status, url, removeLinks or mention.")
            }
        }
    }
    /// Seconds as an integer, or a transcript heading `mm:ss` / `h:mm:ss`.
    static func seconds(_ value: Any?, field: String) throws -> Int? {
        guard let value else { return nil }
        let message = "Pass \(field) as the second of the recording (2905) or the line's timecode as a string (\"48:25\")."
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            guard number.doubleValue.rounded(.towardZero) == number.doubleValue, number.doubleValue >= 0,
                  number.doubleValue <= Double(PromiseLimit.seconds) else { throw PromiseError.invalid(message) }
            return number.intValue
        }
        guard let text = value as? String, let seconds = PromiseTranscriptIndex.seconds(text), seconds <= PromiseLimit.seconds else {
            throw PromiseError.invalid(message)
        }
        return seconds
    }
}

extension MeetDatabase {
    /// The agent's save_promise in one transaction: all of it or nothing.
    /// Updates apply fields, then mention, then url, then removeLinks, then status (proof last).
    /// `live`: calendar events the request names that are not stored yet; they are
    /// stored first, as `save_document` and `update_meeting` do.
    func saveAgentPromise(_ save: PromiseSave, agent: String, timeZone: TimeZone, live: [MeetMeeting] = [], at date: Date = Date()) throws
        -> (detail: PromiseDetail, created: Bool, cardTitles: [UUID: String]) {
        let actor = PromiseActor.agent(PromiseActor.agentName(agent))
        let color = live.isEmpty ? nil : profileColor()
        return try writer.write { db in
            for meeting in live { try Self.materialize(meeting, as: meeting.id, color: color, in: db) }
            func card(_ reference: String) throws -> UUID {
                try MeetingCardResolver.resolve(reference, timeZone: timeZone, in: db).id
            }
            let statuses = try Self.promiseStatuses(in: db)
            /// A live status by id or name; unknown names list the statuses.
            func resolveStatus(_ reference: String) throws -> PromiseStatus {
                guard let status = statuses.named(reference) else {
                    throw PromiseError.invalid("There is no status “\(reference)”. Statuses (list_promise_statuses): " + statuses.ordered.map(\.name).joined(separator: ", ") + ".")
                }
                return status
            }
            func party() throws -> PromiseParty? {
                if let person = save.person, !person.trimmingCharacters(in: .whitespaces).isEmpty {
                    return PromiseParty(personID: try Self.resolvePerson(person, in: db).id, name: save.personName ?? "")
                }
                return save.personName.map { PromiseParty(name: $0) }
            }
            let id: UUID, created: Bool
            if let existing = save.id {
                _ = try Self.requirePromise(existing, in: db)
                let meeting: PromiseChanges.Meeting? = try save.meeting.map { $0.trimmingCharacters(in: .whitespaces).isEmpty ? .clear : .set(try card($0)) }
                let changes = PromiseChanges(title: save.title, description: save.description, direction: save.direction, party: try party(),
                                             dueDate: save.due, dueText: save.dueText, meeting: meeting)
                _ = try Self.updatePromise(existing, changes, by: actor, at: date, in: db)
                if let mention = save.mention {
                    _ = try Self.mentionPromise(existing, cardID: try card(mention.meeting!), quote: mention.quote, at: mention.at, by: actor, date: date, in: db)
                }
                if let url = save.url, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    _ = try Self.addPromiseLink(existing, url: url, title: "", by: actor, at: date, in: db)
                }
                for link in save.removeLinks { try Self.removePromiseLink(link, of: existing, by: actor, at: date, in: db) }
                if let status = save.status {
                    let proof = try save.proof.map { moment in
                        PromiseProof(cardID: try moment.meeting.flatMap { $0.isEmpty ? nil : try card($0) }, quote: moment.quote, at: moment.at, url: moment.url)
                    }
                    _ = try Self.setPromiseStatus(existing, try resolveStatus(status).id, proof: proof, reason: save.reason ?? "", by: actor, at: date, in: db)
                }
                id = existing; created = false
            } else {
                let cardID = try save.meeting.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : try card($0) }
                let party = try party()!
                // An agent creates in Triage: the named triage status, else the first one.
                let initial = try save.status.map(resolveStatus) ?? statuses.first(in: .triage) ?? .new
                let draft = PromiseDraft(title: save.title!, description: save.description ?? "", status: initial, direction: save.direction!,
                                         personID: party.personID, personName: party.name, dueDate: save.due ?? "", dueText: save.dueText ?? "",
                                         cardID: cardID, quote: save.quote ?? "", quoteAt: save.at, url: save.url)
                let result = try Self.createPromise(draft, by: actor, at: date, in: db)
                id = result.promise.id; created = result.created
            }
            // Only the cards the answer names: writes never change cards.
            let cards = try Self.promiseCards(id, in: db)
            return (try Self.promiseDetail(id, in: db, cards: cards)!, created, cards.mapValues(\.title))
        }
    }
}

extension MeetingJSON {
    /// A list_promises row: filled fields only.
    static func promise(_ item: PromiseListItem) -> [String: Any] {
        let promise = item.promise
        var row: [String: Any] = ["id": promise.id.uuidString, "title": promise.title, "status": promise.status.name, "stage": promise.status.stage.rawValue,
                                  "direction": promise.direction.rawValue, "createdAt": promise.createdAt, "updatedAt": promise.updatedAt]
        var person: [String: Any] = ["name": promise.personName]
        if let id = promise.personID { person["id"] = id.uuidString }
        if let email = item.person?.contactEmail { person["email"] = email }
        row["person"] = person
        if !promise.dueDate.isEmpty { row["due"] = promise.dueDate }
        if !promise.dueText.isEmpty { row["dueText"] = promise.dueText }
        if let card = promise.cardID {
            var meeting: [String: Any] = ["id": card.uuidString]
            if let title = item.meetingTitle { meeting["title"] = title }
            if let date = item.meetingDate { meeting["date"] = date }
            row["meeting"] = meeting
        }
        if let closedAt = promise.closedAt { row["closedAt"] = closedAt }
        return row
    }
    /// get_promise and the save_promise answer. `events` is omitted for writes; `statuses`
    /// (deleted ones included) names the statuses of status events.
    static func promise(_ detail: PromiseDetail, anchor: PromiseAnchor?, cardTitles: [UUID: String], events: Bool,
                        statuses: [PromiseStatus] = []) -> [String: Any] {
        var row = promise(detail.item)
        let promise = detail.promise
        if !promise.description.isEmpty { row["description"] = promise.description }
        let quoteState = promise.quoteState.resolvingTitle { cardTitles[$0] }
        switch quoteState {
        case .visible:
            if !promise.quote.isEmpty {
                row["quoteState"] = "visible"
                row["quote"] = promise.quote
            }
            if let at = promise.quoteAt { row["at"] = at; row["timecode"] = PromiseTranscriptIndex.timecode(at) }
            if !promise.quoteSpeaker.isEmpty { row["quoteSpeaker"] = promise.quoteSpeaker }
        case .cut(let sourceTitle, let restoreUntil, _, _):
            row["quoteState"] = "cut"
            row["restoreUntil"] = MeetDatabase.timestamp(restoreUntil)
            if !sourceTitle.isEmpty { row["quoteSourceMeeting"] = sourceTitle }
        case .deleted(let sourceTitle, let deletedAt):
            row["quoteState"] = "deleted"
            row["deletedAt"] = MeetDatabase.timestamp(deletedAt)
            if !sourceTitle.isEmpty { row["quoteSourceMeeting"] = sourceTitle }
        }
        row["links"] = detail.links.map { link -> [String: Any] in
            var item: [String: Any] = ["id": link.id.uuidString, "url": link.url]
            if !link.title.isEmpty { item["title"] = link.title }
            return item
        }
        if quoteState.isVisible, let anchor {
            row["anchor"] = ["utterance": anchor.utterance, "speaker": anchor.speaker, "timecode": anchor.timecode,
                             "at": anchor.seconds, "quoteFound": anchor.quoteFound]
        }
        if let closure = detail.closure {
            var result: [String: Any] = ["status": closure.status.name, "stage": closure.status.stage.rawValue, "by": closure.byAgent ? closure.agent : "owner", "closedAt": closure.closedAt]
            if !closure.reason.isEmpty { result["reason"] = closure.reason }
            var proof: [String: Any] = [:]
            if let card = closure.proofCardID { proof["meeting"] = meeting(card, cardTitles) }
            let proofState = closure.proofQuoteState.resolvingTitle { cardTitles[$0] }
            switch proofState {
            case .visible:
                if !closure.proofQuote.isEmpty {
                    proof["quoteState"] = "visible"
                    proof["quote"] = closure.proofQuote
                }
                if let at = closure.proofAt { proof["at"] = at; proof["timecode"] = PromiseTranscriptIndex.timecode(at) }
                if !closure.proofSpeaker.isEmpty { proof["speaker"] = closure.proofSpeaker }
            case .cut(let sourceTitle, let restoreUntil, _, _):
                proof["quoteState"] = "cut"
                proof["restoreUntil"] = MeetDatabase.timestamp(restoreUntil)
                if !sourceTitle.isEmpty { proof["sourceMeeting"] = sourceTitle }
            case .deleted(let sourceTitle, let deletedAt):
                proof["quoteState"] = "deleted"
                proof["deletedAt"] = MeetDatabase.timestamp(deletedAt)
                if !sourceTitle.isEmpty { proof["sourceMeeting"] = sourceTitle }
            }
            if !closure.proofURL.isEmpty { proof["url"] = closure.proofURL }
            if !proof.isEmpty { result["proof"] = proof }
            row["closure"] = result
        }
        if events {
            let names = Dictionary(statuses.map { ($0.id, $0.name) }) { first, _ in first }
            row["events"] = detail.events.map { event -> [String: Any] in
                var item: [String: Any] = ["kind": event.kind.rawValue, "by": event.isOwner ? "owner" : event.agent, "createdAt": event.createdAt]
                if !event.field.isEmpty { item["field"] = event.field }
                // Status events store status ids; agents read names, as in list_promise_statuses.
                let named = event.kind == .status || event.kind == .created
                let from = named ? names[event.oldValue] ?? event.oldValue : event.oldValue
                let to = named ? names[event.newValue] ?? event.newValue : event.newValue
                if !from.isEmpty { item["from"] = from }
                if !to.isEmpty { item["to"] = to }
                if let card = event.cardID { item["meeting"] = meeting(card, cardTitles) }
                let eventQuoteState = event.quoteState.resolvingTitle { cardTitles[$0] }
                switch eventQuoteState {
                case .visible:
                    if !event.quote.isEmpty {
                        item["quoteState"] = "visible"
                        item["quote"] = event.quote
                    }
                    if let at = event.quoteAt { item["at"] = at; item["timecode"] = PromiseTranscriptIndex.timecode(at) }
                    if !event.quoteSpeaker.isEmpty { item["speaker"] = event.quoteSpeaker }
                case .cut(let sourceTitle, let restoreUntil, _, _):
                    item["quoteState"] = "cut"
                    item["restoreUntil"] = MeetDatabase.timestamp(restoreUntil)
                    if !sourceTitle.isEmpty { item["sourceMeeting"] = sourceTitle }
                case .deleted(let sourceTitle, let deletedAt):
                    item["quoteState"] = "deleted"
                    item["deletedAt"] = MeetDatabase.timestamp(deletedAt)
                    if !sourceTitle.isEmpty { item["sourceMeeting"] = sourceTitle }
                }
                if !event.url.isEmpty { item["url"] = event.url }
                if !event.note.isEmpty { item["note"] = event.note }
                return item
            }
        }
        return row
    }
    private static func meeting(_ id: UUID, _ titles: [UUID: String]) -> [String: Any] {
        var meeting: [String: Any] = ["id": id.uuidString]
        if let title = titles[id] { meeting["title"] = title }
        return meeting
    }
}
