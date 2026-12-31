import Foundation
import CoreFoundation
import GRDB

/// App-side operations. The helper supplies intent; only the app owns write time,
/// resolver decisions, enabled calendars and the database writer.
@MainActor public final class AgentMeetingService {
    let database: AppDatabase
    private let calendars: CalendarModel
    public init(database: AppDatabase, calendars: CalendarModel) { self.database = database; self.calendars = calendars }
    public func respond(_ request: [String: Any]) async throws -> [String: Any] {
        if AgentChannel.isWrite(request), !AgentChannel.isCurrent(request) {
            throw AgentChannelError(code: "version_mismatch", message: "Update Since and its helper: their protocol or database versions differ. Restart the helper after updating Since.")
        }
        switch request["operation"] as? String {
        case "ping": return AgentChannel.pingResponse
        case "append_notes":
            guard let reference = request["meeting"] as? String, !reference.isEmpty,
                  let raw = request["text"] as? String else {
                throw CardReadError.invalid("Pass meeting and text, both as strings.")
            }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw CardReadError.invalid("text is empty. Pass the markdown to append to Notes.") }
            // Before any resolution: a refused append never stores a live meeting either.
            try AgentInput.checkNotes(text)
            let card: MeetingCard
            do { card = try await resolve(reference) }
            catch CardReadError.notFound {
                // An ongoing or upcoming meeting (enabled calendars, Coming up's
                // window and beyond) without a row gets it as the card opening stores it.
                let live = try await liveResolver().resolve(reference, timeZone: calendars.timeZone)
                guard let meeting = live.meeting else { throw CardReadError.notFound }
                let database = database
                let id = try await Task.detached { try database.openMeeting(meeting) }.value
                card = try await resolve(id.uuidString)
            }
            let result = try await database.notesModel.appendNotes(card.id, text: text)
            switch result {
            case .noSuchMeeting: throw CardReadError.notFound
            case .added: return ["ok": true, "id": card.id.uuidString, "status": "added"]
            case .alreadyAdded: return ["ok": true, "id": card.id.uuidString, "status": "already_added", "message": "This text is already the last block of Notes; nothing was added."]
            }
        case "save_link":
            func string(_ key: String) throws -> String? {
                guard let value = request[key] else { return nil }
                guard let string = value as? String else { throw CardReadError.invalid("Pass \(key) as a string.") }
                return string
            }
            let id = try string("id"), meeting = try string("meeting"), url = try string("url"), title = try string("title")
            let saved: SavedNoteLink
            if let id {
                guard let uuid = UUID(uuidString: id), meeting == nil, url != nil || title != nil else {
                    throw CardReadError.invalid("To edit a link pass id with url and/or title, without meeting.")
                }
                saved = try await database.updateLink(id: uuid, url: url, title: title)
            } else {
                guard let meeting, !meeting.isEmpty, let url else { throw CardReadError.invalid("To add a link pass meeting and url.") }
                saved = try await database.addLink(meeting: meeting, url: url, title: title ?? "", timeZone: calendars.timeZone)
            }
            return ["ok": true, "id": saved.link.id.uuidString, "url": saved.link.url, "title": saved.link.title, "created": saved.created]
        case "delete_link":
            guard let id = request["id"] as? String, let uuid = UUID(uuidString: id) else { throw CardReadError.invalid("Pass id: the link id (UUID) from get_meeting links.") }
            try await database.deleteLink(id: uuid)
            return ["ok": true, "id": uuid.uuidString]
        case "update_meeting":
            let update = try MeetingCardUpdate(request)
            let card: MeetingCard
            var materializing: CalendarMeeting?
            do {
                card = try await resolve(update.meeting, date: update.date)
            } catch CardReadError.notFound {
                card = try await liveResolver().resolve(update.meeting, date: update.date, timeZone: calendars.timeZone)
                materializing = card.meeting
            }
            // One write transaction for the fields, the owner's lock and the space.
            // Waiting for the writer must not hold the UI actor while imports/reconcile run.
            let database = database, id = card.id
            let agent = PromiseActor.agentName(request["agent"] as? String)
            let applied = try await Task.detached { [materializing] in
                try database.applyAgentCardUpdate(update, card: id, materializing: materializing, agent: agent)
            }.value
            let saved = applied.card
            var result = MeetingJSON.profileFields(description: saved.description, icon: saved.icon)
            result["ok"] = true; result["id"] = saved.id.uuidString; result["title"] = saved.title
            result["description"] = saved.description ?? ""; result["icon"] = result["icon"] ?? ""
            if let spaces = applied.spaces {
                result["space"] = MeetingJSON.spaceBlock(applied.space, directory: spaces)
                if applied.space == nil, let block = MeetingJSON.proposalBlock(applied.proposal, directory: spaces) { result["spaceProposal"] = block }
            }
            return result
        case "save_document":
            guard request.keys.allSatisfy({ DocumentSave.fields.contains($0) || ["operation", "protocol", "migration"].contains($0) }) else {
                throw CardReadError.invalid("Use only the save_document arguments listed in tools/list.")
            }
            var save = try DocumentSave(request.filter { DocumentSave.fields.contains($0.key) })
            let zone = calendars.timeZone
            var live: [CalendarMeeting] = [], events: MeetingCardResolver?
            // Stored meetings first; a live calendar event missing from the
            // database is stored by the write, as update_meeting and links do.
            func resolveLive(_ reference: String) async throws -> String {
                do { return try await resolve(reference).id.uuidString }
                catch CardReadError.notFound {
                    if events == nil { events = try await liveResolver() }
                    let card = try events!.resolve(reference, timeZone: zone)
                    if let meeting = card.meeting, !live.contains(where: { $0.id == meeting.id }) { live.append(meeting) }
                    return card.id.uuidString
                }
            }
            if let meeting = save.meeting { save.meeting = try await resolveLive(meeting) }
            var added: [String] = []
            for reference in save.addMeetings { added.append(try await resolveLive(reference)) }
            save.addMeetings = added
            var removed: [String] = []
            for reference in save.removeMeetings { removed.append(try await resolve(reference).id.uuidString) }
            save.removeMeetings = removed
            let result = try await database.notesModel.saveAgentDocument(save, live: live, timeZone: zone)
            let meetings = result.document.meetings
            let titles = try await database.writer.read { try MCPServer.cardTitles(meetings, in: $0) }
            var response = MeetingJSON.document(result.document, cardTitles: titles, content: false)
            response["ok"] = true; response["created"] = result.created
            return response
        case "save_person":
            let save = try PersonSave(request.filter { PersonSave.fields.contains($0.key) })
            guard request.keys.allSatisfy({ PersonSave.fields.contains($0) || ["operation", "protocol", "migration"].contains($0) }) else {
                throw PersonError.invalid("Use only the save_person arguments listed in tools/list.")
            }
            var changes = save.changes
            // The photo is read and scaled before the write: any photo error rejects the whole call.
            if let source = save.photo {
                let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
                changes.photo = trimmed.isEmpty ? .remove : .set(try await PersonPhoto.load(trimmed))
            }
            let database = database, finalChanges = changes
            let saved = try await Task.detached { () throws -> (person: PersonRecord, created: Bool) in
                if let id = save.id { return (try database.updatePerson(id, finalChanges), false) }
                return try database.savePerson(email: save.email!, finalChanges)
            }.value
            let personID = saved.person.id
            let (directory, space, spaces) = try await database.writer.read { db in
                (try PeopleDirectory.load(in: db), try AppDatabase.personSpace(personID, in: db), try SpaceDirectory.load(in: db))
            }
            var response = MeetingJSON.person(saved.person, directory: directory)
            if let block = MeetingJSON.personSpace(space, directory: spaces) { response["space"] = block }
            response["ok"] = true; response["created"] = saved.created
            return response
        case "delete_person":
            guard let raw = request["id"] as? String, let id = UUID(uuidString: raw) else {
                throw PersonError.invalid("Pass id: the person id (UUID) from list_people.")
            }
            let database = database
            try await Task.detached { try database.deletePerson(id) }.value
            return ["ok": true, "id": id.uuidString, "deleted": true]
        case "save_promise":
            guard request.keys.allSatisfy({ PromiseSave.fields.contains($0) || ["operation", "protocol", "migration", "agent"].contains($0) }) else {
                throw PromiseError.invalid("Use only the save_promise arguments listed in tools/list.")
            }
            var save = try PromiseSave(request.filter { PromiseSave.fields.contains($0.key) })
            guard request["agent"] == nil || request["agent"] is String else { throw PromiseError.invalid("Pass agent as a string.") }
            let agent = PromiseActor.agentName(request["agent"] as? String), database = database, zone = calendars.timeZone
            // A live calendar event missing from the database is stored by the write,
            // as save_document and update_meeting do.
            var live: [CalendarMeeting] = [], events: MeetingCardResolver?
            func resolveLive(_ reference: String?) async throws -> String? {
                guard let reference, !reference.trimmingCharacters(in: .whitespaces).isEmpty else { return reference }
                do { return try await resolve(reference).id.uuidString }
                catch CardReadError.notFound {
                    if events == nil { events = try await liveResolver() }
                    guard let card = try? events!.resolve(reference, timeZone: zone), let meeting = card.meeting else {
                        throw CardReadError.notFound
                    }
                    if !live.contains(where: { $0.id == meeting.id }) { live.append(meeting) }
                    return card.id.uuidString
                }
            }
            save.meeting = try await resolveLive(save.meeting)
            if var mention = save.mention { mention.meeting = try await resolveLive(mention.meeting); save.mention = mention }
            if var proof = save.proof { proof.meeting = try await resolveLive(proof.meeting); save.proof = proof }
            let found = live
            let (detail, created, titles) = try await Task.detached { try database.saveAgentPromise(save, agent: agent, timeZone: zone, live: found) }.value
            if let store = database.notesModel.recordings?.store {
                try? await database.migratePromiseQuoteSources(using: store, promiseID: detail.promise.id)
            }
            var response = MeetingJSON.promise(detail, anchor: nil, cardTitles: titles, events: false)
            response["ok"] = true; response["created"] = created
            return response
        case "save_promise_comment":
            guard request.keys.allSatisfy({ PromiseCommentSave.fields.contains($0) || ["operation", "protocol", "migration", "agent"].contains($0) }) else {
                throw PromiseCommentError.invalid("Use only the save_promise_comment arguments listed in tools/list.")
            }
            let save = try PromiseCommentSave(request.filter { PromiseCommentSave.fields.contains($0.key) })
            guard request["agent"] == nil || request["agent"] is String else { throw PromiseCommentError.invalid("Pass agent as a string.") }
            let agent = PromiseActor.agentName(request["agent"] as? String), database = database
            let (comment, created) = try await Task.detached { try database.saveAgentPromiseComment(save, agent: agent) }.value
            var response = MeetingJSON.promiseComment(comment)
            response["ok"] = true; response["created"] = created; response["promiseId"] = comment.promiseID.uuidString
            return response
        case "set_summary":
            guard let reference = request["meeting"] as? String, let content = request["content"] as? String else {
                throw CardReadError.invalid("Pass meeting and content, both as strings.")
            }
            try AgentInput.checkSummary(content)
            let summary = try await database.setSummary(meeting: reference, markdown: content, timeZone: calendars.timeZone)
            return ["ok": true, "id": summary.id.uuidString, "summary": summary.body, "writtenAt": summary.writtenAt]
        case "upcoming":
            func date(_ key: String) throws -> Date? {
                guard let value = request[key] else { return nil }
                guard let string = value as? String, let date = PlaudTime.parseUTC(string) else { throw CardReadError.invalid("Pass \(key) as an ISO timestamp.") }
                return date
            }
            let days: Int
            if let raw = request["days"] {
                guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number.doubleValue.rounded(.towardZero) == number.doubleValue, let value = raw as? Int else { throw CardReadError.invalid("Pass days: a whole number from 1 to 30.") }
                days = value
            } else { days = 7 }
            let events = try await calendars.upcoming(from: date("from"), to: date("to"), days: days)
            // One async read keeps identity and text consistent without blocking
            // MainActor. Only returned cards need Summary or transcript flags.
            let (projections, summaries, bodies, candidateTimes, availability, participants, directory) = try await database.writer.read { db in
                var snapshot = try AppDatabase.fetchMeetingSnapshot(db)
                let liveIDs = Set(events.map(\.meetingID))
                snapshot.meetings.removeAll { liveIDs.contains($0.id) }
                snapshot.meetings += events.map { CalendarMeeting(event: $0) }
                let resolver = MeetingCardResolver(snapshot: snapshot)
                let projections = try events.map { event -> (card: MeetingCard, candidates: [MeetingCard]?) in
                    let live = CalendarMeeting(event: event)
                    do {
                        let stored = try resolver.resolve(event.meetingID.uuidString)
                        return (stored, nil)
                    } catch CardReadError.notFound {
                        return (MeetingCard(recording: nil, meeting: live, profile: snapshot.profiles[live.id], meetingProfile: snapshot.profiles[live.id], manualTitle: snapshot.titles[live.id]), nil)
                    } catch CardReadError.ambiguous(let candidates) {
                        // One calendar row remains visible, without silently
                        // choosing a recording or failing unrelated events.
                        return (MeetingCard(recording: nil, meeting: live, profile: snapshot.profiles[live.id], meetingProfile: snapshot.profiles[live.id], manualTitle: snapshot.titles[live.id]), candidates)
                    }
                }
                let ids = projections.map { $0.card.id }
                let candidateIDs = projections.flatMap { $0.candidates ?? [] }.map(\.id)
                return (projections, try AppDatabase.summaries(for: ids, in: db), try AppDatabase.noteBodies(for: ids, in: db),
                        try AppDatabase.summaryWrittenTimes(for: candidateIDs, in: db),
                        try AppDatabase.transcriptAvailability(for: ids + candidateIDs, in: db),
                        // Live invitees, matched to people: the calendar is fresher than stored links.
                        try events.map { try AppDatabase.liveParticipants($0.participants, in: db) },
                        try PeopleDirectory.load(in: db))
            }
            let rows = projections.indices.map { index in
                let projection = projections[index], card = projection.card
                var row = MeetingJSON.details(card, hasTranscript: availability[card.id] ?? false, summary: summaries[card.id], notes: bodies[card.id],
                                              participants: participants[index], directory: directory)
                if let candidates = projection.candidates {
                    row["ambiguous"] = true
                    row["candidates"] = candidates.map { candidate -> [String: Any] in
                        var fields: [String: Any] = ["id": candidate.id.uuidString, "title": candidate.recording?.title ?? "",
                            "hasSummary": candidateTimes[candidate.id] != nil,
                            "hasTranscript": availability[candidate.id] ?? false]
                        if let writtenAt = candidateTimes[candidate.id] { fields["writtenAt"] = writtenAt }
                        return fields
                    }
                }
                return row
            }
            return ["ok": true, "meetings": rows]
        case "save_company", "merge_companies", "delete_company":
            return try await respondCompanies(request)
        case "save_space":
            return try await respondSpaces(request)
        default: throw CardReadError.invalid("Unknown Since channel operation. Update the helper to match Since.")
        }
    }
    /// A stored card, resolved inside one read off the main actor: a UUID loads
    /// only its own rows, a title loads every card once.
    private func resolve(_ reference: String, date: String? = nil) async throws -> MeetingCard {
        let zone = calendars.timeZone
        return try await database.writer.read { try MeetingCardResolver.resolve(reference, date: date, timeZone: zone, in: $0) }
    }
    /// Live calendar events (30 days) as cards, with the profiles and titles stored for them.
    private func liveResolver() async throws -> MeetingCardResolver {
        let meetings = try await calendars.upcoming(days: 30).map { CalendarMeeting(event: $0) }
        let ids = meetings.map(\.id)
        let (profiles, titles) = try await database.writer.read { db in
            (try AppDatabase.profiles(for: ids, in: db), try AppDatabase.titles(for: ids, in: db))
        }
        return MeetingCardResolver(snapshot: MeetingSnapshot(notes: [], meetings: meetings, links: [], profiles: profiles, titles: titles))
    }
}

enum MeetingJSON {
    /// Storage syntax never crosses the MCP boundary; these values round-trip.
    static func profileFields(description: String?, icon: String?) -> [String: Any] {
        var result: [String: Any] = [:]
        if let description, !description.isEmpty { result["description"] = description }
        if let icon, icon.hasPrefix("emoji:"), icon.count > 6 {
            result["icon"] = String(icon.dropFirst(6))
        } else if let icon, icon.hasPrefix("lucide:") {
            let parts = icon.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count == 3 { result["icon"] = String(parts[1]); result["iconColor"] = String(parts[2]) }
        }
        return result
    }
    /// Document icons use the same round-trippable values as card icons.
    static func documentIcon(_ document: MeetingDocument) -> [String: Any] {
        guard let icon = document.icon else { return [:] }
        if icon.hasPrefix("emoji:"), icon.count > 6 { return ["icon": String(icon.dropFirst(6))] }
        if icon.hasPrefix("lucide:"), icon.count > 7 {
            var result: [String: Any] = ["icon": String(icon.dropFirst(7))]
            if let color = document.iconColor { result["iconColor"] = color }
            return result
        }
        return [:]
    }
    /// list_documents/get_document rows and the save_document response.
    static func document(_ document: MeetingDocument, cardTitles: [UUID: String], content: Bool) -> [String: Any] {
        var row = documentIcon(document)
        row["id"] = document.id.uuidString; row["title"] = document.title
        row["revision"] = document.revision; row["updatedAt"] = document.updatedAt
        row["meetings"] = document.meetings.map { id -> [String: Any] in
            var meeting: [String: Any] = ["id": id.uuidString]
            if let title = cardTitles[id] { meeting["title"] = title }
            return meeting
        }
        if content { row["content"] = document.body; row["createdAt"] = document.createdAt }
        return row
    }
    static func details(_ card: MeetingCard, hasTranscript: Bool, summary: NoteSummary?, notes: String? = nil, links: [NoteLink]? = nil,
                        documents: [MeetingDocument]? = nil, promises: [PromiseRecord]? = nil, participants: [MeetingParticipant]? = nil,
                        directory: PeopleDirectory? = nil) -> [String: Any] {
        var result: [String: Any] = ["id": card.id.uuidString, "title": card.title, "date": card.meeting?.start ?? card.start,
                                   "hasTranscript": hasTranscript, "hasSummary": summary != nil, "hasNotes": notes?.isEmpty == false]
        result.merge(profileFields(description: card.description, icon: card.icon)) { _, new in new }
        if let note = card.recording {
            result["durationSeconds"] = note.durationSeconds
            result["transcriptStatus"] = note.transcriptStatus.rawValue
        }
        if let meeting = card.meeting {
            result["end"] = meeting.end
            result["calendar"] = meeting.calendarTitle
            result["attendees"] = meeting.attendees
            if card.recording == nil { result["durationSeconds"] = Int(meeting.endDate.timeIntervalSince(meeting.date)) }
        }
        if let summary { result["summary"] = summary.body; result["writtenAt"] = summary.writtenAt }
        if let notes { result["notes"] = notes }
        if let links {
            result["links"] = links.map { link -> [String: Any] in
                var item: [String: Any] = ["id": link.id.uuidString, "url": link.url]
                if !link.title.isEmpty { item["title"] = link.title }
                return item
            }
        }
        if let documents {
            result["documents"] = documents.map { ["id": $0.id.uuidString, "title": $0.title] as [String: Any] }
        }
        if let promises {
            result["promises"] = promises.map {
                ["id": $0.id.uuidString, "title": $0.title, "status": $0.status.name, "stage": $0.status.stage.rawValue, "direction": $0.direction.rawValue] as [String: Any]
            }
        }
        if let participants { result.merge(participantFields(participants, directory: directory)) { _, new in new } }
        return result
    }
}

/// What update_meeting wrote, read back in the same transaction. `spaces` is nil
/// when the call touched no space.
struct AgentCardUpdateResult: Sendable {
    let card: NoteFeedItem
    let space: CardSpace?
    let proposal: SpaceProposal?
    let spaces: SpaceDirectory?
}

extension AppDatabase {
    /// update_meeting as one write transaction: a live event is stored, the
    /// title, description and icon are written and the space is assigned or proposed
    /// together. The owner's lock (`space_locked`), an unknown space or any other
    /// refusal rolls the whole call back, so nothing changes.
    func applyAgentCardUpdate(_ update: MeetingCardUpdate, card id: UUID, materializing: CalendarMeeting?, agent: String,
                              at date: Date = Date()) throws -> AgentCardUpdateResult {
        let title = try update.title.map { try CardTextLimit.validate($0, field: "title") }
        let description = try update.description.map { try CardTextLimit.validate($0, field: "description") }
        let reason = try update.proposeReason.map { try Self.spaceLine($0, "proposeReason", limit: SpaceFieldLimit.reason) }
        let color = profileColor()
        return try writer.write { db in
            // nil: no space change; .some(nil): the Inbox.
            var target: UUID??
            if let raw = update.space ?? update.proposeSpace {
                let reference = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if update.space != nil, reference.isEmpty || reference.lowercased() == "none" { target = .some(nil) }
                else { target = .some(try Self.resolveSpace(reference, in: db).id) }
            }
            // `iconColor` alone needs a Lucide icon to recolor; otherwise say so.
            if case .recolorLucide? = update.icon {
                let current = materializing == nil ? try MeetingCardResolver.resolve(id, in: db).icon : nil
                guard current?.hasPrefix("lucide:") == true else {
                    throw CardReadError.invalid("iconColor alone recolors the meeting's Lucide icon, and this meeting has none. Pass icon (a Lucide name) together with iconColor.")
                }
            }
            let card: NoteFeedItem
            if update.hasProfileFields {
                card = try writeCard(.reference(id.uuidString), title: title, description: description, icon: update.icon, materializing: materializing, in: db)
            } else {
                if let materializing { try Self.store(materializing, in: db, profileColor: color) }
                card = try MeetingCardResolver.resolve(id, in: db)
            }
            guard case .some(let space) = target else {
                return AgentCardUpdateResult(card: card, space: nil, proposal: nil, spaces: nil)
            }
            // Both check the owner's lock inside this transaction and throw space_locked.
            if update.proposeSpace != nil, let space {
                _ = try Self.proposeSpace(space, card: id, reason: reason ?? "", agent: agent, at: date, in: db)
            } else {
                _ = try Self.assignSpace(space, card: id, by: .agent(agent), at: date, in: db)
            }
            return AgentCardUpdateResult(card: card, space: try Self.cardSpace(card.id, in: db), proposal: try Self.cardProposal(card.id, in: db),
                                         spaces: try SpaceDirectory.load(in: db))
        }
    }

    /// Read only the returned cards. The helper never opens the editor model or
    /// writes to Notes; noteBodies arrives with the required schema migration.
    static func noteBodies(for ids: [UUID], in db: Database) throws -> [UUID: String] {
        var result: [UUID: String] = [:]
        for start in stride(from: 0, to: ids.count, by: 500) {
            let batch = ids[start..<min(start + 500, ids.count)]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            for row in try Row.fetchAll(db, sql: "SELECT id, body FROM noteBodies WHERE id IN (\(placeholders))", arguments: StatementArguments(batch.map(\.uuidString))) {
                if let id = UUID(uuidString: row["id"]) { result[id] = row["body"] }
            }
        }
        return result
    }
    func noteBodyIDs(for ids: [UUID]) throws -> Set<UUID> {
        try writer.read { try Self.noteBodyIDs(for: ids, in: $0) }
    }
    static func noteBodyIDs(for ids: [UUID], in db: Database) throws -> Set<UUID> {
        var result = Set<UUID>()
        for start in stride(from: 0, to: ids.count, by: 500) {
            let batch = ids[start..<min(start + 500, ids.count)]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let values = try String.fetchAll(db, sql: "SELECT id FROM noteBodies WHERE body <> '' AND id IN (\(placeholders))", arguments: StatementArguments(batch.map(\.uuidString)))
            result.formUnion(values.compactMap(UUID.init(uuidString:)))
        }
        return result
    }
}
