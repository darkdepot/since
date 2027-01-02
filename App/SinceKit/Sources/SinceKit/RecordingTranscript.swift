import Foundation
import GRDB
import SinceCore
import SinceMeetings

/// One projection for the page, search, promises and the text-only MCP.
struct RecordingTranscript: Sendable {
    enum SpeakerID: Hashable, Sendable {
        case owner, person(UUID), imported(String), voice(Int), unknown
    }

    struct Line: Identifiable, Sendable {
        let turn: Turn
        let speaker: SpeakerID
        let name: String
        let index: Int
        /// Non-nil only when the shown name comes from `voiceNames` (not an owner signature).
        let voiceNamedPerson: UUID?
        var id: String { turn.id }
        var group: Int? {
            if case .remote(let number) = turn.speaker { return number }
            return nil
        }
        var editable: Bool { turn.channel == .remote && turn.speaker != .me }

        init(turn: Turn, speaker: SpeakerID, name: String, index: Int, voiceNamedPerson: UUID? = nil) {
            self.turn = turn
            self.speaker = speaker
            self.name = name
            self.index = index
            self.voiceNamedPerson = voiceNamedPerson
        }

        func target(onlyLine: Bool) -> ReviewTarget? {
            guard editable else { return nil }
            if !onlyLine, let group { return .group(group) }
            return .turn(turn.id)
        }
    }

    struct Talk: Identifiable, Sendable {
        var id: SpeakerID
        var name: String
        var durationUS: Int64
    }

    let review: MeetingReview
    let lines: [Line]
    let talks: [Talk]
    let gapsBeforeLine: [Int: [RecordingContinuation]]
    let revision: Int64
    var key: ReviewKey { review.meeting.key }

    static func speaker(for turn: Turn, participant: Participant?, voiceName: String? = nil,
                        names: [UUID: String]) -> (SpeakerID, String) {
        if let participant {
            if let external = participant.externalID,
               let id = UUID(uuidString: external), let current = names[id] {
                return (.person(id), current)
            }
            if participant.externalID == nil {
                return (.imported(participant.id), participant.name)
            }
        } else if let voiceName, let id = UUID(uuidString: voiceName), let current = names[id] {
            return (.person(id), current)
        }
        switch turn.speaker {
        case .me: return (.owner, "Me")
        case .remote(let n): return (.voice(n), "Speaker \(n)")
        case .unknown: return (.unknown, "Unknown speaker")
        }
    }

    init(review: MeetingReview, names: [UUID: String], gaps: [RecordingContinuation] = [],
         revision: Int64 = 0, showVoiceNames: Bool = false) async throws {
        self.review = review
        self.revision = revision
        var totals = [SpeakerID: Int64]()
        var speakers = [(SpeakerID, String)]()
        lines = try review.meeting.turns.enumerated().map { index, turn in
            try Task.checkCancellation()
            let participant = review.participant(for: turn)
            let voiceName = showVoiceNames ? review.voiceName(for: turn) : nil
            let (speaker, name) = Self.speaker(for: turn, participant: participant,
                                               voiceName: voiceName, names: names)
            let voiceNamedPerson: UUID?
            if participant == nil, let voiceName, let id = UUID(uuidString: voiceName), names[id] != nil {
                voiceNamedPerson = id
            } else {
                voiceNamedPerson = nil
            }
            if totals[speaker] == nil { speakers.append((speaker, name)) }
            totals[speaker, default: 0] += turn.span.durationUS
            return Line(turn: turn, speaker: speaker, name: name, index: index, voiceNamedPerson: voiceNamedPerson)
        }
        var dividers = [Int: [RecordingContinuation]]()
        var index = 0
        for gap in gaps where gap.gapUS > 0 {
            // Before the first line with words after the pause, even one that starts before it:
            // a split part has no engine join to break one voice's line at the pause.
            while index < lines.count && lines[index].turn.span.endUS <= gap.offsetUS { index += 1 }
            dividers[index, default: []].append(gap)
        }
        gapsBeforeLine = dividers
        talks = speakers.map { Talk(id: $0.0, name: $0.1, durationUS: totals[$0.0, default: 0]) }
    }

    func text() async throws -> String {
        try lines.map { line in
            try Task.checkCancellation()
            return try TranscriptFormat.line(speaker: line.name, seconds: Double(line.turn.span.startUS) / 1_000_000,
                                             text: line.turn.text)
        }.joined(separator: "\n")
    }
}

extension AppDatabase {
    struct RecordingPeople: Equatable, Sendable {
        var names = [UUID: String]()
        var removed = Set<UUID>()
    }

    static let forgetPrefix = "forgetRecordingPerson:"

    static func recordingPeople(_ db: Database) throws -> RecordingPeople {
        var people = RecordingPeople()
        for row in try Row.fetchAll(db, sql: "SELECT id, name, email FROM people") {
            guard let id = UUID(uuidString: row["id"]) else { continue }
            let name: String = row["name"]
            people.names[id] = name.isEmpty ? PersonEmail.visible(row["email"]) : name
        }
        let markers = try String.fetchAll(db, sql: "SELECT name FROM databaseMarkers WHERE name GLOB ?",
                                          arguments: [Self.forgetPrefix + "*"])
        for marker in markers {
            if let id = UUID(uuidString: String(marker.dropFirst(Self.forgetPrefix.count))) {
                people.removed.insert(id)
                people.names[id] = nil
            }
        }
        return people
    }

    /// Single shared check for speaker display names when rendering a meeting transcript.
    /// For foreign-account meetings (when item sync is enabled), names come strictly from the
    /// meeting itself (`lastAccepted` + `review.meeting.people`) and NEVER from `AppDatabase.people`,
    /// and voice-memory names are disabled.
    static func transcriptPeopleContext(
        for noteID: UUID,
        review: MeetingReview? = nil,
        localNames: [UUID: String]? = nil,
        showVoiceNames: Bool = true,
        itemSyncEnabled: Bool = ItemSync.enabled,
        homeAccount: String? = nil,
        in db: Database
    ) throws -> (names: [UUID: String], showVoiceNames: Bool, isForeign: Bool) {
        if itemSyncEnabled,
           let effectiveHome = try homeAccount ?? itemSyncHomeAccountHash(in: db),
           !effectiveHome.isEmpty,
           let sync = try syncMeeting(noteID, in: db),
           isForeignMeetingAccount(sync.accountHash, homeAccount: effectiveHome) {
            var meetingNames: [UUID: String] = [:]
            if let acceptedPeople = sync.lastAccepted?.people {
                for person in acceptedPeople {
                    guard let uuid = UUID(uuidString: person.id) else { continue }
                    let display = person.name.isEmpty ? PersonEmail.visible(person.email) : person.name
                    if let display, !display.isEmpty { meetingNames[uuid] = display }
                }
            }
            if let acceptedNames = sync.lastAccepted?.peopleNames {
                for (id, name) in acceptedNames where !name.isEmpty {
                    if let uuid = UUID(uuidString: id), meetingNames[uuid] == nil {
                        meetingNames[uuid] = name
                    }
                }
            }
            if let review {
                for participant in review.meeting.people {
                    guard let external = participant.externalID,
                          let uuid = UUID(uuidString: external),
                          !participant.name.isEmpty,
                          meetingNames[uuid] == nil else { continue }
                    meetingNames[uuid] = participant.name
                }
            }
            return (meetingNames, false, true)
        }
        let resolvedNames = try localNames ?? Self.recordingPeople(db).names
        return (resolvedNames, showVoiceNames, false)
    }

    @MainActor func observeRecordingPeople(onError: @escaping @MainActor @Sendable (Error) -> Void,
        onChange: @escaping @MainActor @Sendable (RecordingPeople) -> Void) -> AnyDatabaseCancellable {
        ValueObservation.tracking { db in
            try Self.recordingPeople(db)
        }.removeDuplicates().start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }

    // A deleted and immediately recreated email has the same UUID. Never link it
    // again until the engine has dropped the previous person's assignments.
    func recordingPerson(_ id: UUID) async throws -> PersonRecord {
        try await writer.read { db in
            guard try !Self.hasMarker(Self.forgetPrefix + id.uuidString, in: db),
                  let person = try Self.person(id, in: db) else { throw PersonError.notFound }
            return person
        }
    }

    func finishForgetting(_ id: UUID) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM databaseMarkers WHERE name=?", arguments: [Self.forgetPrefix + id.uuidString])
        }
    }
}
