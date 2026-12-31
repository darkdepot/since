import Foundation
import CoreFoundation
import GRDB

// Meet Spaces MCP: reads in the helper (Meet may be closed),
// writes through the app socket, validated identically on both sides. The rules
// for agents live in the tool descriptions; the instructions carry one sentence.

/// save_space arguments.
struct SpaceSave {
    static let fields: Set<String> = ["id", "name", "description", "icon", "iconColor", "context", "contextBase", "descriptionBase",
                                      "addResources", "removeResources"]
    var id: UUID?
    var changes = SpaceChanges()
    /// Create: the first resources in order. Edit: the same links as `.add` changes.
    var addResources: [SpaceResourceInput] = []

    init(_ args: [String: Any]) throws {
        guard Set(args.keys).isSubset(of: Self.fields) else { throw SpaceError.invalid("Use only the save_space arguments listed in tools/list.") }
        func string(_ key: String) throws -> String? {
            guard let value = args[key] else { return nil }
            guard let string = value as? String else { throw SpaceError.invalid("Pass \(key) as a string: an empty string clears the field, null is invalid.") }
            return string
        }
        if let raw = try string("id") {
            guard let id = UUID(uuidString: raw) else { throw SpaceError.invalid("Pass id: the space id (UUID) from list_spaces.") }
            self.id = id
        }
        // Targeted edits, never a whole list, so a concurrent edit is not undone.
        if let value = args["addResources"] {
            guard let items = value as? [[String: Any]], !items.isEmpty, items.count <= SpaceFieldLimit.resources else {
                throw SpaceError.invalid("Pass addResources as an array of 1 to \(SpaceFieldLimit.resources) objects {url, title?}.")
            }
            addResources = try items.map { item in
                guard Set(item.keys).isSubset(of: ["url", "title"]), let url = item["url"] as? String,
                      item["title"] == nil || item["title"] is String else {
                    throw SpaceError.invalid("Each item of addResources is {url, title?} with url and title as strings.")
                }
                return SpaceResourceInput(url: url, title: item["title"] as? String ?? "")
            }
        }
        var removeResources: [String] = []
        if let value = args["removeResources"] {
            guard let items = value as? [String], !items.isEmpty, items.count <= SpaceFieldLimit.resources else {
                throw SpaceError.invalid("Pass removeResources as an array of 1 to \(SpaceFieldLimit.resources) resource urls from get_space.")
            }
            removeResources = items
        }
        // Removals first, so a full space can swap a link in one call.
        changes = SpaceChanges(name: try string("name"), description: try string("description"), icon: try string("icon"),
                               color: try string("iconColor"), context: try string("context"),
                               resources: removeResources.map(SpaceResourceChange.removeURL) + addResources.map(SpaceResourceChange.add),
                               contextBase: try string("contextBase"), descriptionBase: try string("descriptionBase"))
        // Validate every field the app would refuse, so the helper rejects first.
        if let name = changes.name { _ = try MeetDatabase.spaceName(name) }
        if let description = changes.description { _ = try MeetDatabase.spaceLine(description, "description", limit: SpaceFieldLimit.description) }
        if let context = changes.context { _ = try MeetDatabase.spaceContext(context) }
        _ = try MeetDatabase.validatedResourceChanges(changes.resources)
        if changes.contextBase != nil, changes.context == nil { throw SpaceError.invalid("Pass contextBase only together with context.") }
        if changes.descriptionBase != nil, changes.description == nil { throw SpaceError.invalid("Pass descriptionBase only together with description.") }
        if changes.icon != nil { _ = try MeetDatabase.spaceLook(icon: changes.icon, color: changes.color, current: nil) }
        if id == nil {
            guard changes.name != nil else { throw SpaceError.invalid("Without id a space is created: pass name.") }
            guard removeResources.isEmpty, changes.contextBase == nil, changes.descriptionBase == nil else {
                throw SpaceError.invalid("A new space takes addResources only; removeResources, contextBase and descriptionBase are for edits by id.")
            }
            if changes.icon == nil, changes.color != nil { throw SpaceError.invalid("Pass iconColor together with icon (a Lucide name).") }
        } else if changes.context != nil, changes.contextBase == nil {
            throw SpaceError.invalid("Pass contextBase: the context you read with get_space (empty when there was none). If the owner changed it since, nothing is written and you get conflict.")
        } else if changes.isEmpty {
            throw SpaceError.invalid("Pass at least one field to change: name, description, icon, iconColor, context, addResources or removeResources.")
        }
    }
}

extension MeetingJSON {
    /// Space fields for list rows and blocks: icon/iconColor as in update_meeting.
    static func spaceFields(_ space: SpaceRecord) -> [String: Any] {
        var row: [String: Any] = ["id": space.id.uuidString, "name": space.name]
        if !space.description.isEmpty { row["description"] = space.description }
        if !space.icon.isEmpty { row["icon"] = space.icon }
        if !space.color.isEmpty { row["iconColor"] = space.color }
        return row
    }
    static func resources(_ space: SpaceRecord) -> [[String: Any]] {
        space.resources.map { resource -> [String: Any] in
            var item: [String: Any] = ["url": resource.url]
            if !resource.title.isEmpty { item["title"] = resource.title }
            return item
        }
    }
    /// get_meeting `space`: the card's space with context and resources, or NSNull (Inbox).
    static func spaceBlock(_ row: CardSpace?, directory: SpaceDirectory) -> Any {
        guard let row, let space = directory.space(row.spaceID) else { return NSNull() }
        var block = spaceFields(space)
        block["context"] = space.context
        block["resources"] = resources(space)
        block["source"] = row.source.rawValue
        return block
    }
    static func proposalBlock(_ proposal: SpaceProposal?, directory: SpaceDirectory) -> [String: Any]? {
        guard let proposal, let space = directory.space(proposal.spaceID) else { return nil }
        var block: [String: Any] = ["space": ["id": space.id.uuidString, "name": space.name], "reason": proposal.reason]
        if !proposal.agent.isEmpty { block["agent"] = proposal.agent }
        return block
    }
    /// get_person `space`: {id, name, source explicit|derived}.
    static func personSpace(_ value: PersonSpace?, directory: SpaceDirectory) -> [String: Any]? {
        guard let value, let space = directory.space(value.spaceID) else { return nil }
        return ["id": space.id.uuidString, "name": space.name, "source": value.source.rawValue]
    }
}

extension MeetMCPServer {
    static let spaceTools: [[String: Any]] = [
        tool("list_spaces", "List the owner's spaces (like Linear teams: work teams, personal projects, friends), in sidebar order. Rows: id, name, description, icon, iconColor, meetingsCount (feed meetings in the space), peopleCount (people whose space it is: set explicitly, or derived from their latest placed meetings), hasContext, resourcesCount. Every meeting is in one space or in none: none is the Inbox (list it with list_meetings space none). How to work with spaces: read a meeting's space with get_meeting (space: context and resources; null means Inbox) before writing its Summary or promises, and use that context. When you process a recording that is in the Inbox, place it with update_meeting space only when the transcript makes the space clear; when unsure or no space fits, leave it in the Inbox and pass proposeSpace with a short proposeReason instead. A space the owner chose (source owner) is final: update_meeting returns space_locked and you leave it. You may change spaces you or Since's rules set (source agent or rule). Placing a meeting also counts toward the derived space of its participants without an explicit one. Create a space with save_space only when the owner asks. Reads stored data and works even when Since is closed.", [:], required: []),
        tool("get_space", "Read one space by id or exact case-insensitive name: the list fields plus context (free text from the owner for you: who, what, conventions), resources (url, title: Linear, Figma, Notion, GitHub and others the team owns), people (id, name, email, meetingsCount in this space; most meetings first), meetings (up to 20 latest: id, title, date) and openPromisesCount. Works even when Since is closed. Unknown spaces return space_not_found with the names.", [
            "space": ["type": "string", "description": "Space id or exact name."]
        ], required: ["space"]),
        tool("save_space", "Create or change a space; requires running Since. There is no deletion for agents. Without id: create with name and optional fields. With id: change only the fields you pass; empty strings clear (name stays required). name: one line, at most 60 characters, unique without case (space_name_taken), not none and not shaped like an id (UUID). description: one line, at most 200. icon: a curated Lucide name or one emoji, empty clears; iconColor: gray, slate, indigo, blue, teal, green, yellow, purple, red or #rrggbb, only with a Lucide icon (as update_meeting). context: free text up to 4000 characters, read by the owner and agents; when changing it by id also pass contextBase, the context exactly as you read it with get_space (empty when there was none): if the owner changed it since, nothing is written and you get conflict, so read again, merge and retry. descriptionBase works the same for description (optional). Resources change one by one, never as a whole list: addResources adds {url, title?} links at the end (http(s); missing scheme becomes https; a URL already in the space only takes the new title), removeResources removes links by url; removals run first; a space keeps at most 20 resources. Control characters are rejected (context keeps tab and newline). Returns the space with context, resources and created. On outcome_unknown read get_space or list_spaces before retrying: a repeated create returns space_name_taken.", [
            "id": ["type": "string", "format": "uuid", "description": "Space id to change; omit to create."],
            "name": ["type": "string", "maxLength": SpaceFieldLimit.name],
            "description": ["type": "string", "maxLength": SpaceFieldLimit.description],
            "icon": ["type": "string", "description": "Lucide name or one emoji; empty clears."],
            "iconColor": ["type": "string", "pattern": NoteIconColor.pattern],
            "context": ["type": "string", "maxLength": SpaceFieldLimit.context],
            "contextBase": ["type": "string", "description": "With context on an existing space: the context as you read it."],
            "descriptionBase": ["type": "string", "description": "Optional with description: the description as you read it."],
            "addResources": ["type": "array", "minItems": 1, "maxItems": SpaceFieldLimit.resources, "items": [
                "type": "object", "required": ["url"], "additionalProperties": false,
                "properties": ["url": ["type": "string", "maxLength": 2048], "title": ["type": "string", "maxLength": SpaceFieldLimit.resourceTitle]]]],
            "removeResources": ["type": "array", "minItems": 1, "maxItems": SpaceFieldLimit.resources, "items": ["type": "string", "maxLength": 2048],
                                "description": "Resource urls from get_space to remove."]
        ], required: [], readOnly: false, destructive: false)
    ]

    /// nil: not a space tool.
    func callSpaces(_ name: String, _ args: [String: Any]) throws -> [String: Any]? {
        let allowed: Set<String>
        switch name {
        case "list_spaces": allowed = []
        case "get_space": allowed = ["space"]
        case "save_space": allowed = SpaceSave.fields
        default: return nil
        }
        try Self.checkArguments(name, args, allowed)
        if name == "save_space" {
            _ = try SpaceSave(args)
            return try channel.saveSpace(args)
        }
        let db = try database()
        let settings = feed(), clock = now(), zone = timeZone
        if name == "list_spaces" {
            let rows = try db.writer.read { db -> [[String: Any]] in
                let directory = try SpaceDirectory.load(in: db)
                let cards = MeetDatabase.feedCards(MeetingCardResolver(snapshot: try MeetDatabase.fetchMeetingSnapshot(db)).cards,
                                                   feed: settings, now: clock, timeZone: zone)
                var meetings: [UUID: Int] = [:], people: [UUID: Int] = [:]
                for card in cards { if let space = directory.cardSpaces[card.id]?.spaceID { meetings[space, default: 0] += 1 } }
                for space in try MeetDatabase.personSpaceMap(in: db).values { people[space, default: 0] += 1 }
                return directory.spaces.map { space in
                    var row = MeetingJSON.spaceFields(space)
                    row["meetingsCount"] = meetings[space.id] ?? 0
                    row["peopleCount"] = people[space.id] ?? 0
                    row["hasContext"] = !space.context.isEmpty
                    row["resourcesCount"] = space.resources.count
                    return row
                }
            }
            return ["spaces": rows]
        }
        guard let reference = try string(args, "space"), !reference.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw SpaceError.invalid("Pass space: an id or exact name from list_spaces.")
        }
        let page = try db.writer.read { db -> SpacePageData in
            let space = try MeetDatabase.resolveSpace(reference, in: db)
            guard let page = try MeetDatabase.spacePage(space.id, in: db, feed: settings, now: clock, timeZone: zone) else {
                throw SpaceError.notFound(try MeetDatabase.allSpaces(in: db).map(\.name))
            }
            return page
        }
        return Self.spacePageJSON(page)
    }
    static func spacePageJSON(_ page: SpacePageData) -> [String: Any] {
        var result = MeetingJSON.spaceFields(page.space)
        result["context"] = page.space.context
        result["resources"] = MeetingJSON.resources(page.space)
        result["meetingsCount"] = page.cards.count
        result["peopleCount"] = page.people.count
        result["people"] = page.people.map { member -> [String: Any] in
            var row: [String: Any] = ["id": member.person.id.uuidString, "meetingsCount": member.meetingsCount]
            if let email = member.person.contactEmail { row["email"] = email }
            if !member.person.name.isEmpty { row["name"] = member.person.name }
            return row
        }
        result["meetings"] = page.cards.prefix(20).map { ["id": $0.id.uuidString, "title": $0.title, "date": $0.meeting?.start ?? $0.start] as [String: Any] }
        result["openPromisesCount"] = page.promises.filter { !$0.promise.status.isClosed }.count
        return result
    }
}

extension AgentMeetingService {
    func respondSpaces(_ request: [String: Any]) async throws -> [String: Any] {
        guard request.keys.allSatisfy({ SpaceSave.fields.contains($0) || ["operation", "protocol", "migration"].contains($0) }) else {
            throw SpaceError.invalid("Use only the save_space arguments listed in tools/list.")
        }
        let save = try SpaceSave(request.filter { SpaceSave.fields.contains($0.key) })
        let database = database
        let space = try await Task.detached { () throws -> SpaceRecord in
            if let id = save.id { return try database.updateSpace(id, save.changes) }
            let changes = save.changes
            return try database.createSpace(name: changes.name ?? "", description: changes.description ?? "", icon: changes.icon ?? "",
                                            color: changes.color, context: changes.context ?? "", resources: save.addResources)
        }.value
        var response = MeetingJSON.spaceFields(space)
        response["context"] = space.context
        response["resources"] = MeetingJSON.resources(space)
        response["ok"] = true; response["created"] = save.id == nil
        return response
    }
}

extension AgentSocketClient {
    /// `args` are save_space tool arguments, already validated by `SpaceSave`.
    public func saveSpace(_ args: [String: Any]) throws -> [String: Any] {
        let id = (args["id"] as? String).flatMap(UUID.init(uuidString:))
        var intent = args.filter { SpaceSave.fields.contains($0.key) }
        intent["operation"] = "save_space"
        let response = try write(intent)
        guard let raw = response["id"] as? String, let saved = UUID(uuidString: raw), id == nil || saved == id,
              response["name"] is String, response["resources"] is [[String: Any]],
              let created = response["created"] as? NSNumber, CFGetTypeID(created) == CFBooleanGetTypeID(),
              created.boolValue == (id == nil) else { throw AgentChannelError.unknownWriteOutcome(for: "save_space") }
        return response
    }
}
