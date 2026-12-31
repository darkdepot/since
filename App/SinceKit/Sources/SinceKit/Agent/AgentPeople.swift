import Foundation
import GRDB

/// save_person arguments, validated identically by the helper and the app.
struct PersonSave {
    static let fields: Set<String> = ["id", "email", "name", "label", "role", "company", "about", "photo", "space"]
    var id: UUID?
    var email: String?
    var changes = PersonChanges()
    /// "" removes the photo; otherwise an https link or an absolute file path.
    var photo: String?

    init(_ args: [String: Any]) throws {
        // Agents with instructions from before Since Companies still send `type`.
        if args["type"] != nil {
            throw PersonError.invalid("There is no type field: a person's type is now a label. Pass label: a label name from list_labels (by default Team, Client, Partner, Personal), or an empty string to clear it.")
        }
        guard Set(args.keys).isSubset(of: Self.fields) else { throw PersonError.invalid("Use only the save_person arguments listed in tools/list.") }
        func string(_ key: String) throws -> String? {
            guard let value = args[key] else { return nil }
            guard let string = value as? String else {
                throw PersonError.invalid("Pass \(key) as a string: an empty string clears the field, null is invalid.")
            }
            return string
        }
        if let raw = try string("id") {
            guard let id = UUID(uuidString: raw) else { throw PersonError.invalid("Pass id: the person id (UUID) from list_people.") }
            self.id = id
        }
        email = try string("email")
        guard (id == nil) != (email == nil) else {
            throw PersonError.invalid("Pass email (to create or find a person) or id (to change one), not both.")
        }
        if let email {
            let normalized = PersonEmail.normalize(email)
            guard PersonEmail.isValid(normalized) else { throw PersonError.invalid("Pass the person's email, like name@example.com.") }
            guard PersonEmail.isPerson(normalized) else { throw PersonError.invalid("This address is a room, resource or group, not a person.") }
            guard PersonEmail.visible(normalized) != nil else { throw PersonError.invalid("Use a person id for a speaker without email.") }
            self.email = normalized
        }
        let company = try string("company")
        if let company, company.rangeOfCharacter(from: .newlines) != nil || company.trimmingCharacters(in: .whitespaces).count > CompanyFieldLimit.name {
            throw PersonError.invalid("company must be one line of at most \(CompanyFieldLimit.name) characters: a company id or name.")
        }
        changes = PersonChanges(name: try string("name"), label: try string("label").map(PersonLabelChange.parse), role: try string("role"),
                                company: company.map(PersonCompanyChange.parse), about: try string("about"),
                                space: try string("space").map(PersonSpaceChange.parse))
        photo = try string("photo")
        if let photo, !photo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { _ = try PersonPhoto.Source(photo) }
        if id != nil, changes.isEmpty, photo == nil {
            throw PersonError.invalid("Pass at least one field to change: name, label, role, company, about, photo or space.")
        }
    }
}

extension MeetingJSON {
    /// Filled fields only: label by name, company as {id, name} (name falls back to the domain).
    static func person(_ person: PersonRecord, directory: PeopleDirectory? = nil) -> [String: Any] {
        var row = card(person, directory: directory)
        if let company = directory?.company(person.companyID) {
            row["company"] = ["id": company.id.uuidString, "name": company.displayName]
        }
        return row
    }
    /// The card without the company: participants carry only `companyId`.
    private static func card(_ person: PersonRecord, directory: PeopleDirectory?) -> [String: Any] {
        var row: [String: Any] = ["id": person.id.uuidString]
        if let email = person.contactEmail { row["email"] = email }
        for (key, value) in [("name", person.name), ("role", person.role), ("about", person.about)] where !value.isEmpty {
            row[key] = value
        }
        if let label = directory?.label(person.labelID) { row["label"] = label.name }
        if person.hasPhoto { row["hasPhoto"] = true }
        return row
    }
    static func summary(_ summary: PersonSummary, directory: PeopleDirectory? = nil) -> [String: Any] {
        var row = person(summary.person, directory: directory)
        row["meetingsCount"] = summary.meetingsCount
        if let first = summary.firstMeetingAt { row["firstMeetingAt"] = first }
        if let last = summary.lastMeetingAt { row["lastMeetingAt"] = last }
        return row
    }
    /// A person's card fields with `companyId`, or `{email, name, companyId}` for an email without a person.
    static func participant(_ participant: MeetingParticipant, directory: PeopleDirectory? = nil) -> [String: Any] {
        var row: [String: Any]
        if let person = participant.person {
            row = card(person, directory: directory)
            if person.name.isEmpty, !participant.name.isEmpty { row["name"] = participant.name }
        } else {
            row = [:]
            if let email = PersonEmail.visible(participant.email) { row["email"] = email }
            if !participant.name.isEmpty { row["name"] = participant.name }
        }
        if let directory, let company = directory.companyID(for: participant), directory.companies[company] != nil {
            row["companyId"] = company.uuidString
        }
        if participant.organizer { row["organizer"] = true }
        if participant.declined { row["declined"] = true }
        return row
    }
    /// One meeting's `companies` block: each participant company once, in participant order.
    static func companies(_ participants: [MeetingParticipant], directory: PeopleDirectory) -> [[String: Any]] {
        var seen = Set<UUID>()
        return participants.compactMap { participant in
            guard let id = directory.companyID(for: participant), let company = directory.companies[id], seen.insert(id).inserted else { return nil }
            return companyBlock(company, directory: directory)
        }
    }
    /// {id, name, domains, description, own}: the meeting block and `list_companies` rows share it.
    static func companyBlock(_ company: CompanyRecord, directory: PeopleDirectory) -> [String: Any] {
        var row: [String: Any] = ["id": company.id.uuidString, "name": company.displayName, "domains": company.domains,
                                  "own": directory.isOwn(company)]
        if !company.description.isEmpty { row["description"] = company.description }
        if company.hasLogo { row["hasLogo"] = true }
        return row
    }
    /// participants (with companyId) and the meeting's companies.
    static func participantFields(_ participants: [MeetingParticipant], directory: PeopleDirectory?) -> [String: Any] {
        var result: [String: Any] = ["participants": participants.map { participant($0, directory: directory) }]
        if let directory { result["companies"] = companies(participants, directory: directory) }
        return result
    }
}

extension AppDatabase {
    /// `person` argument: id, email (contains @) or an exact case-insensitive name.
    static func resolvePerson(_ reference: String, in db: Database) throws -> PersonRecord {
        let value = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw PersonError.invalid("Pass person: an id, email or exact name from list_people.") }
        if let id = UUID(uuidString: value) {
            guard let person = try person(id, in: db) else { throw PersonError.notFound }
            return person
        }
        if value.contains("@") {
            guard let person = try person(personID(for: value), in: db) else { throw PersonError.notFound }
            return person
        }
        let matches = try allPeople(in: db).filter { $0.name.compare(value, options: [.caseInsensitive]) == .orderedSame }
        guard !matches.isEmpty else { throw PersonError.notFound }
        guard matches.count == 1 else { throw PersonError.ambiguous(matches) }
        return matches[0]
    }
    /// `company` argument: id, a domain (contains a dot and no spaces, e.g. trellis.example) or an exact case-insensitive name.
    static func resolveCompanyReference(_ reference: String, in db: Database) throws -> CompanyRecord {
        let value = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw CompanyError.invalid("Pass company: an id, domain or exact name from list_companies.") }
        if let id = UUID(uuidString: value) {
            guard let company = try company(id, in: db) else { throw CompanyError.notFound }
            return company
        }
        let all = try allCompanies(in: db)
        if let domain = CompanyDomain.normalize(value), let company = all.first(where: { $0.domains.contains(domain) }) { return company }
        let matches = all.filter { $0.displayName.compare(value, options: .caseInsensitive) == .orderedSame }
        guard !matches.isEmpty else { throw CompanyError.notFound }
        guard matches.count == 1 else { throw CompanyError.ambiguous(matches) }
        return matches[0]
    }
}
