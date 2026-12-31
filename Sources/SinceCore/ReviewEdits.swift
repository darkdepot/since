import Foundation

/// nil = inherit from the group. Explicit uncertainty must survive a group rename.
public enum Override: Equatable, Codable, Sendable {
    case person(String)
    case unknown
}

public enum Edit: Sendable {
    case group(Int, person: String?)
    case turn(String, author: Override?)
}

public enum ReviewError: Error, Equatable {
    case wrongRun, invalidPerson, invalidGroup, invalidTurn, unsupportedVersion
}

public struct ReviewEdits: Codable, Equatable, Sendable {
    public let key: ReviewKey
    public private(set) var names: [Int: String] = [:]
    public private(set) var overrides: [String: Override] = [:]

    public init(key: ReviewKey) { self.key = key }

    public mutating func apply(_ edit: Edit, in meeting: Meeting) throws {
        guard meeting.key == key else { throw ReviewError.wrongRun }
        switch edit {
        case .group(let id, let person):
            guard meeting.groups.contains(id) else { throw ReviewError.invalidGroup }
            if let person { try check(person, in: meeting) }
            names[id] = person
        case .turn(let id, let author):
            guard let turn = meeting.turns.first(where: { $0.id == id }),
                  turn.speaker != .me else { throw ReviewError.invalidTurn }
            if case .person(let person) = author { try check(person, in: meeting) }
            overrides[id] = author
        }
    }

    public func validate(in meeting: Meeting) throws {
        guard key == meeting.key else { throw ReviewError.wrongRun }
        var checked = ReviewEdits(key: key)
        for (id, person) in names { try checked.apply(.group(id, person: person), in: meeting) }
        for (id, author) in overrides { try checked.apply(.turn(id, author: author), in: meeting) }
    }

    private func check(_ id: String, in meeting: Meeting) throws {
        guard meeting.people.contains(where: { $0.id == id }) else { throw ReviewError.invalidPerson }
    }
}

/// Synchronous calls are for the tiny demo edit file only. Keep real media I/O off MainActor.
public protocol ReviewStore: Sendable {
    func load(_ key: ReviewKey) throws -> ReviewEdits?
    func save(_ edits: ReviewEdits) throws
}
