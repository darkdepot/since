import Foundation
import CoreFoundation
import GRDB

// Meet Companies MCP: reads in the helper (Meet may be closed),
// writes through the app socket, validated identically on both sides.

/// save_company arguments.
struct CompanySave {
    static let fields: Set<String> = ["id", "name", "description", "domains", "addDomains", "removeDomains", "logo"]
    var id: UUID?
    var name: String?
    var description: String?
    var domains: [String] = []
    var changes = CompanyChanges()

    init(_ args: [String: Any]) throws {
        guard Set(args.keys).isSubset(of: Self.fields) else { throw CompanyError.invalid("Use only the save_company arguments listed in tools/list.") }
        func string(_ key: String) throws -> String? {
            guard let value = args[key] else { return nil }
            guard let string = value as? String else { throw CompanyError.invalid("Pass \(key) as a string: an empty string clears the field, null is invalid.") }
            return string
        }
        func list(_ key: String) throws -> [String] {
            guard let value = args[key] else { return [] }
            guard let items = value as? [String] else { throw CompanyError.invalid("Pass \(key) as an array of domain strings.") }
            for item in items where CompanyDomain.normalize(item) == nil {
                throw CompanyError.invalid("“\(item)” is not a domain. Pass an email domain, like acme.com.")
            }
            return items
        }
        if let raw = try string("id") {
            guard let id = UUID(uuidString: raw) else { throw CompanyError.invalid("Pass id: the company id (UUID) from list_companies.") }
            self.id = id
        }
        name = try string("name"); description = try string("description")
        for (field, value, limit) in [("name", name, CompanyFieldLimit.name), ("description", description, CompanyFieldLimit.description)] {
            if let value, value.rangeOfCharacter(from: .newlines) != nil || value.trimmingCharacters(in: .whitespaces).count > limit {
                throw CompanyError.invalid("\(field) must be one line of at most \(limit) characters.")
            }
        }
        logo = try string("logo")
        if let logo, !logo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do { _ = try PersonPhoto.Source(logo) } catch PersonError.photo(let message) { throw CompanyError.logo(message) }
        }
        if id == nil {
            guard args["addDomains"] == nil, args["removeDomains"] == nil else {
                throw CompanyError.invalid("Without id a company is created: pass name and optional domains. addDomains and removeDomains need id.")
            }
            domains = try list("domains")
            guard !(name ?? "").trimmingCharacters(in: .whitespaces).isEmpty || !domains.isEmpty else {
                throw CompanyError.invalid("Pass name or at least one domain in domains.")
            }
        } else {
            guard args["domains"] == nil else { throw CompanyError.invalid("With id pass addDomains and removeDomains instead of domains.") }
            changes = CompanyChanges(name: name, description: description, addDomains: try list("addDomains"), removeDomains: try list("removeDomains"))
            guard !changes.isEmpty || logo != nil else {
                throw CompanyError.invalid("Pass at least one field to change: name, description, addDomains, removeDomains or logo.")
            }
        }
    }
    /// save_company `logo`: https link or absolute file path; "" removes the image.
    var logo: String?
    /// Reads and shrinks the logo before the write: any logo error rejects the whole call.
    func logoChange() async throws -> CompanyLogoChange? {
        guard let logo else { return nil }
        let trimmed = logo.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .remove }
        do { return .set(try await PersonPhoto.loadLogo(trimmed)) } catch PersonError.photo(let message) { throw CompanyError.logo(message) }
    }
}

extension MeetMCPServer {
    static let companyTools: [[String: Any]] = [
        companyTool("list_companies", "Find companies. Since creates a company for each work email domain of the people it meets (personal mailboxes such as gmail.com never create one); the owner and agents create more and link people by hand. query matches word prefixes (AND) of the name and the domains. Ordered by name (an unnamed company sorts and shows by its first domain), then id. Rows: id, name, domains, description when set, hasLogo when it has its own image, own (one of its domains is the owner's work domain), peopleCount, meetingsCount (distinct past meetings with at least one of its people who did not decline; a meeting with three of its people counts once), lastMeetingAt. List one company's meetings with list_meetings(company) and people with list_people(company). Reads stored data and works even when Since is closed. Follow hasNextPage/cursor with the same query.", [
            "query": ["type": "string", "description": "Words matched by prefix (AND) in name and domains."],
            "limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 20],
            "cursor": ["type": "string", "description": "Opaque cursor from the previous page; keep the same query."]
        ], required: []),
        companyTool("get_company", "Read one company by id, domain (trellis.example) or exact case-insensitive name; namesakes return ambiguous with candidates (id, name, domains), so pass an id. Returns the list fields plus people (id, name, email, role, label, meetingsCount; most meetings first) and meetings: up to 20 latest (id, title, date). Works even when Since is closed. Unknown companies return company_not_found.", [
            "company": ["type": "string", "description": "Company id, domain or exact name."]
        ], required: ["company"]),
        companyTool("save_company", "Create or change a company; requires running Since. Without id: create with name and optional domains and description (name or at least one domain is required); people without a company whose work email uses one of the domains join it. With id: change name, description, addDomains, removeDomains, logo. logo (create or change): the company's own image, an https link to an image up to 5 MB or an absolute file path on this Mac up to 10 MB; Since stores a 256 px PNG and shows it instead of the site favicon everywhere; empty removes it (back to the favicon, else the first letter); a logo error rejects the whole call (invalid_logo). Text is trimmed, one line; name at most 200 characters, description at most 500; empty strings clear (a company keeps a name or a domain). Domains are email domains (acme.com), lowercased; subdomains stay separate; personal mailboxes are rejected. A domain of another company returns domain_taken with that companyId: merge with merge_companies instead. Removing a domain keeps the company's people. Names are unique without case: a create or rename onto an existing name returns company_name_taken with that companyId and changes nothing, so a repeated create is safe. Any change makes the company manual. Returns the company and created. On outcome_unknown read get_company or list_companies before retrying; a repeated create returns company_name_taken.", [
            "id": ["type": "string", "format": "uuid", "description": "Company id to change; omit to create."],
            "name": ["type": "string", "maxLength": CompanyFieldLimit.name],
            "description": ["type": "string", "maxLength": CompanyFieldLimit.description, "description": "One line: what this company is to the owner."],
            "domains": ["type": "array", "items": ["type": "string"], "maxItems": CompanyFieldLimit.domains, "description": "Create only: email domains."],
            "addDomains": ["type": "array", "items": ["type": "string"], "maxItems": CompanyFieldLimit.domains],
            "removeDomains": ["type": "array", "items": ["type": "string"], "maxItems": CompanyFieldLimit.domains],
            "logo": ["type": "string", "description": "https image link or absolute file path; empty removes the logo."]
        ], required: [], readOnly: false, destructive: false),
        companyTool("merge_companies", "Merge company from into company into, for example trellis.test into trellis.example: from's domains and people move to into, into's empty name and description are filled from from, then from is deleted. One step, requires running Since. Both accept an id, domain or exact name. Returns the merged company. On outcome_unknown read get_company for both before retrying.", [
            "into": ["type": "string", "description": "The company that stays: id, domain or exact name."],
            "from": ["type": "string", "description": "The company that is merged and deleted: id, domain or exact name."]
        ], required: ["into", "from"], readOnly: false),
        companyTool("delete_company", "Delete a company without people by id; its domains go with it. A company with people returns has_people and stays: move them with save_person company or merge the companies. Requires running Since. On outcome_unknown read get_company before retrying.", [
            "id": ["type": "string", "format": "uuid"]
        ], required: ["id"], readOnly: false),
        companyTool("list_labels", "List the owner's person labels (Settings › Labels), in display order: id, name, icon (Lucide name), color, peopleCount. Set one on a person with save_person label (by name). Agents never create, rename or delete labels. Works even when Since is closed.", [:], required: [])
    ]
    private static func companyTool(_ name: String, _ description: String, _ properties: [String: Any], required: [String], readOnly: Bool = true,
                                    destructive: Bool? = nil) -> [String: Any] {
        tool(name, description, properties, required: required, readOnly: readOnly, destructive: destructive)
    }

    /// nil: not a company tool.
    func callCompanies(_ name: String, _ args: [String: Any]) throws -> [String: Any]? {
        let allowed: Set<String>
        switch name {
        case "list_companies": allowed = ["query", "limit", "cursor"]
        case "get_company": allowed = ["company"]
        case "save_company": allowed = CompanySave.fields
        case "merge_companies": allowed = ["into", "from"]
        case "delete_company": allowed = ["id"]
        case "list_labels": allowed = []
        default: return nil
        }
        try Self.checkArguments(name, args, allowed)
        switch name {
        case "save_company":
            _ = try CompanySave(args)
            return try channel.saveCompany(args)
        case "merge_companies":
            guard let into = try string(args, "into"), !into.isEmpty, let from = try string(args, "from"), !from.isEmpty else {
                throw CompanyError.invalid("Pass into and from: a company id, domain or exact name each.")
            }
            return try channel.mergeCompanies(into: into, from: from)
        case "delete_company":
            guard let raw = try string(args, "id"), let id = UUID(uuidString: raw) else { throw CompanyError.invalid("Pass id: the company id (UUID) from list_companies.") }
            return try channel.deleteCompany(id: id)
        default: break
        }
        let db = try database()
        if name == "list_labels" {
            let rows = try db.writer.read { db -> [[String: Any]] in
                var counts: [String: Int] = [:]
                for row in try Row.fetchAll(db, sql: "SELECT labelID, count(*) AS n FROM people WHERE labelID IS NOT NULL GROUP BY labelID") {
                    counts[row["labelID"]] = row["n"]
                }
                return try MeetDatabase.allLabels(in: db).map {
                    ["id": $0.id.uuidString, "name": $0.name, "icon": $0.icon, "color": $0.color, "peopleCount": counts[$0.id.uuidString] ?? 0]
                }
            }
            return ["labels": rows]
        }
        let settings = feed(), clock = now(), zone = timeZone
        if name == "get_company" {
            guard let reference = try string(args, "company") else { throw CompanyError.invalid("Pass company: an id, domain or exact name from list_companies.") }
            let (page, directory) = try db.writer.read { db -> (CompanyPageData, PeopleDirectory) in
                let company = try MeetDatabase.resolveCompanyReference(reference, in: db)
                guard let page = try MeetDatabase.companyPage(company.id, in: db, now: clock, disabledIDs: settings.disabledIDs,
                                                              firstLaunch: settings.firstLaunch, timeZone: zone) else { throw CompanyError.notFound }
                return (page, try PeopleDirectory.load(in: db))
            }
            var result = Self.companyRow(page.summary, directory: directory)
            result["people"] = page.summary.people.map { summary -> [String: Any] in
                let person = summary.person
                var row: [String: Any] = ["id": person.id.uuidString, "meetingsCount": summary.meetingsCount]
                if let email = person.contactEmail { row["email"] = email }
                if !person.name.isEmpty { row["name"] = person.name }
                if !person.role.isEmpty { row["role"] = person.role }
                if let label = directory.label(person.labelID) { row["label"] = label.name }
                return row
            }
            result["meetings"] = page.cards.prefix(20).map { ["id": $0.id.uuidString, "title": $0.title, "date": $0.meeting?.start ?? $0.start] as [String: Any] }
            return result
        }
        // list_companies: keyset paging over (lowercased shown name, id).
        let query = try string(args, "query") ?? "", limit = try pageLimit(args)
        let (summaries, directory) = try db.writer.read { db in
            (try MeetDatabase.companySummaries(in: db, now: clock, disabledIDs: settings.disabledIDs, firstLaunch: settings.firstLaunch, timeZone: zone),
             try PeopleDirectory.load(in: db))
        }
        func key(_ company: CompanyRecord) -> String { company.displayName.lowercased() }
        var rows = summaries.filter { Self.titleMatches(([$0.company.name] + $0.company.domains).joined(separator: " "), query: query) }
            .sorted { key($0.company) == key($1.company) ? $0.id.uuidString < $1.id.uuidString : key($0.company) < key($1.company) }
        if let raw = try string(args, "cursor") {
            guard let data = Data(base64Encoded: raw), let cursor = try? JSONDecoder().decode(CompanyCursor.self, from: data), cursor.query == query else {
                throw MeetReadError.invalid("This cursor belongs to another query: keep query as on the previous page, or repeat without cursor.")
            }
            rows = rows.filter { key($0.company) > cursor.key || (key($0.company) == cursor.key && $0.id.uuidString > cursor.id.uuidString) }
        }
        let page = Array(rows.prefix(limit))
        var result: [String: Any] = ["companies": page.map { Self.companyRow($0, directory: directory) }, "hasNextPage": rows.count > page.count]
        if rows.count > page.count, let last = page.last {
            result["cursor"] = try JSONEncoder().encode(CompanyCursor(query: query, key: key(last.company), id: last.id)).base64EncodedString()
        }
        return result
    }
    private struct CompanyCursor: Codable { let query: String; let key: String; let id: UUID }
    static func companyRow(_ summary: CompanySummary, directory: PeopleDirectory) -> [String: Any] {
        var row = MeetingJSON.companyBlock(summary.company, directory: directory)
        row["peopleCount"] = summary.people.count
        row["meetingsCount"] = summary.meetingsCount
        if let last = summary.lastMeetingAt { row["lastMeetingAt"] = last }
        return row
    }
}

extension AgentMeetingService {
    func respondCompanies(_ request: [String: Any]) async throws -> [String: Any] {
        let database = database
        switch request["operation"] as? String {
        case "save_company":
            guard request.keys.allSatisfy({ CompanySave.fields.contains($0) || ["operation", "protocol", "migration"].contains($0) }) else {
                throw CompanyError.invalid("Use only the save_company arguments listed in tools/list.")
            }
            let save = try CompanySave(request.filter { CompanySave.fields.contains($0.key) })
            var changes = save.changes
            changes.logo = try await save.logoChange()
            let final = changes
            let company = try await Task.detached { () throws -> CompanyRecord in
                if let id = save.id { return try database.updateCompany(id, final) }
                let logo: Data? = if case .set(let data)? = final.logo { data } else { nil }
                return try database.createCompany(name: save.name ?? "", description: save.description ?? "", domains: save.domains, logo: logo)
            }.value
            var response = try await companyResponse(company.id)
            response["created"] = save.id == nil
            return response
        case "merge_companies":
            guard let into = request["into"] as? String, let from = request["from"] as? String else {
                throw CompanyError.invalid("Pass into and from: a company id, domain or exact name each.")
            }
            let merged = try await Task.detached { () throws -> CompanyRecord in
                let (target, source) = try database.writer.read { db in
                    (try MeetDatabase.resolveCompanyReference(into, in: db), try MeetDatabase.resolveCompanyReference(from, in: db))
                }
                return try database.mergeCompanies(into: target.id, from: source.id)
            }.value
            var response = try await companyResponse(merged.id)
            response["merged"] = true
            return response
        case "delete_company":
            guard let raw = request["id"] as? String, let id = UUID(uuidString: raw) else { throw CompanyError.invalid("Pass id: the company id (UUID) from list_companies.") }
            try await Task.detached { try database.deleteCompany(id) }.value
            return ["ok": true, "id": id.uuidString, "deleted": true]
        default: throw MeetReadError.invalid("Unknown Since channel operation. Update the helper to match Since.")
        }
    }
    private func companyResponse(_ id: UUID) async throws -> [String: Any] {
        let database = database
        let (company, directory, people) = try await database.writer.read { db -> (CompanyRecord, PeopleDirectory, Int) in
            guard let company = try MeetDatabase.company(id, in: db) else { throw CompanyError.notFound }
            return (company, try PeopleDirectory.load(in: db), try MeetDatabase.companyPeopleIDs(id, in: db).count)
        }
        var response = MeetingJSON.companyBlock(company, directory: directory)
        response["peopleCount"] = people
        response["ok"] = true
        return response
    }
}

extension AgentSocketClient {
    /// `args` are save_company tool arguments, already validated by `CompanySave`.
    public func saveCompany(_ args: [String: Any]) throws -> [String: Any] {
        let id = (args["id"] as? String).flatMap(UUID.init(uuidString:))
        var intent = args.filter { CompanySave.fields.contains($0.key) }
        intent["operation"] = "save_company"
        let response = try write(intent)
        guard let raw = response["id"] as? String, let saved = UUID(uuidString: raw), id == nil || saved == id,
              response["domains"] is [String],
              let created = response["created"] as? NSNumber, CFGetTypeID(created) == CFBooleanGetTypeID(),
              created.boolValue == (id == nil) else { throw AgentChannelError.unknownCompanyOutcome("save_company") }
        return response
    }
    public func mergeCompanies(into: String, from: String) throws -> [String: Any] {
        let response = try write(["operation": "merge_companies", "into": into, "from": from])
        guard let raw = response["id"] as? String, UUID(uuidString: raw) != nil, response["merged"] as? Bool == true else {
            throw AgentChannelError.unknownCompanyOutcome("merge_companies")
        }
        return response
    }
    public func deleteCompany(id: UUID) throws -> [String: Any] {
        let response = try write(["operation": "delete_company", "id": id.uuidString])
        guard let raw = response["id"] as? String, UUID(uuidString: raw) == id, response["deleted"] as? Bool == true else {
            throw AgentChannelError.unknownCompanyOutcome("delete_company")
        }
        return response
    }
}

extension AgentChannelError {
    static func unknownCompanyOutcome(_ operation: String) -> Self {
        switch operation {
        case "merge_companies":
            return Self(code: "outcome_unknown", message: "It is unknown whether the companies were merged. Read get_company for both: if from is not found and its domains belong to into, the merge happened; otherwise repeat.")
        case "delete_company":
            return Self(code: "outcome_unknown", message: "It is unknown whether the company was deleted. Read get_company by id: company_not_found means deleted.")
        default:
            return Self(code: "outcome_unknown", message: "It is unknown whether save_company was saved. Read get_company (by id, domain or name) or list_companies before repeating: a repeated create returns company_name_taken with the companyId when the company exists.")
        }
    }
}
