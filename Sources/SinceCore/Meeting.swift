import Foundation

/// The recording clock is integral, half-open and excludes deliberate pauses.
public struct Span: Hashable, Sendable {
    public let startUS: Int64
    public let endUS: Int64

    public init?(_ startUS: Int64, _ endUS: Int64) {
        guard startUS >= 0, startUS < endUS else { return nil }
        self.startUS = startUS
        self.endUS = endUS
    }

    public var durationUS: Int64 { endUS - startUS }
    public var timestamp: String {
        let s = startUS / 1_000_000
        return String(format: "%02lld:%02lld", s / 60, s % 60)
    }

    public func intersecting(_ other: Span) -> Span? {
        Span(max(startUS, other.startUS), min(endUS, other.endUS))
    }
}

/// Cluster numbers are local to one analysis run. Never reuse them as people IDs.
public enum Speaker: Equatable, Sendable {
    case me
    case remote(Int)
    case unknown
}

public struct Participant: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    /// Opaque reference supplied by the client. The local ID stays meeting-scoped.
    public let externalID: String?

    public init(id: String, name: String, externalID: String? = nil) {
        self.id = id
        self.name = name
        self.externalID = externalID
    }
}

public struct Turn: Identifiable, Equatable, Sendable {
    public let id: String
    public let span: Span
    public let speaker: Speaker
    public let text: String
    public let channel: Channel
    public let overlap: Bool

    public init(id: String, span: Span, speaker: Speaker, text: String, overlap: Bool = false, channel: Channel? = nil) {
        self.id = id
        self.span = span
        self.speaker = speaker
        self.text = text
        self.channel = channel ?? (speaker == .me ? .mic : .remote)
        self.overlap = overlap
    }
}

public struct ReviewKey: Codable, Equatable, Sendable {
    public let meetingID: UUID
    public let runID: UUID
    public init(meetingID: UUID, runID: UUID) {
        self.meetingID = meetingID
        self.runID = runID
    }
}

public struct Meeting: Sendable {
    public let key: ReviewKey
    public let title: String
    public let people: [Participant]
    public let turns: [Turn]
    public let groups: [Int]

    public init?(key: ReviewKey, title: String, people: [Participant], turns: [Turn]) {
        self.init(key: key, title: title, people: people,
                  orderedTurns: turns.sorted { ($0.span.startUS, $0.id) < ($1.span.startUS, $1.id) }, sourceTurns: turns)
    }

    package init?(key: ReviewKey, title: String, people: [Participant], orderedTurns turns: [Turn], sourceTurns: [Turn]) {
        guard Set(people.map(\.id)).count == people.count,
              Set(turns.map(\.id)).count == turns.count,
              people.allSatisfy({ !$0.id.isEmpty && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              turns.allSatisfy({ !$0.id.isEmpty }) else { return nil }
        self.key = key
        self.title = title
        self.people = people
        self.turns = turns
        let ids: [Int] = sourceTurns.compactMap { if case .remote(let n) = $0.speaker { n } else { nil } }
        groups = Set(ids).sorted()
    }
}
