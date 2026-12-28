import Foundation
import GRDB
import WhisprMeetings

struct RecordingContinuation: Identifiable, Sendable, Equatable {
    let id: UUID
    let original: UUID
    let offsetUS: Int64
    let gapUS: Int64

    var label: String {
        let minutes = max(1, Int((Double(gapUS) / 60_000_000).rounded()))
        return "\(minutes) min not recorded"
    }
}

extension MeetDatabase {
    /// A gap follows its audio into a cut piece. `piece` names it and `sourceUS` keeps the gap's
    /// place on the engine's source timeline, so restoring the piece puts the gap back where it was.
    static func registerContinuationPieces(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v27-continuation-pieces") { db in
            try db.execute(sql: """
                ALTER TABLE recordingContinuations ADD COLUMN piece TEXT;
                ALTER TABLE recordingContinuations ADD COLUMN sourceUS INTEGER;
                """)
        }
    }

    func latestRecording(in meeting: UUID, available: Set<UUID>) async throws -> UUID? {
        try await writer.read { db in
            try Self.fetchMeetingSnapshot(db, matching: meeting).notes.lazy.compactMap(\.recordingID).first(where: available.contains)
        }
    }

    static func checkCanDeleteRecording(_ note: UUID, in db: Database) throws {
        if try Int.fetchOne(db, sql: "SELECT 1 FROM recordingContinuations WHERE noteID=? AND completed=0",
                            arguments: [note.uuidString]) != nil {
            throw MeetingAudioError.recordingInProgress
        }
    }

    /// Pending links are read before opening the engine. Finished links are the
    /// persistent dividers of the original note, independent of transcript versions.
    func recordingContinuations(completedFor original: UUID? = nil) async throws -> [RecordingContinuation] {
        try await writer.read { db in
            // A gap inside a cut piece waits there for its audio to return.
            // Pending links keep capture order; an edit can move dividers, so finished ones go by place.
            let filter = original == nil ? "c.completed=0 ORDER BY c.rowid"
                : "c.completed=1 AND c.noteID=? AND c.piece IS NULL ORDER BY c.offsetUS, c.rowid"
            let arguments: StatementArguments = original.map { [RecordingNote.id($0).uuidString] } ?? []
            return try Row.fetchAll(db, sql: """
                SELECT c.recordingID, n.plaudID, c.offsetUS, c.gapUS FROM recordingContinuations c
                JOIN notes n ON c.noteID=n.id WHERE \(filter)
                """, arguments: arguments).map { row in
                    guard let id = UUID(uuidString: row["recordingID"]),
                          let source = RecordingNote.recordingID(row["plaudID"]) else { throw MeetReadError.notFound }
                    return RecordingContinuation(id: id, original: source, offsetUS: row["offsetUS"], gapUS: row["gapUS"])
                }
        }
    }

    // A preceding join may have been pending when capture started. Persist
    // the corrected position before handing this part to the engine.
    func repositionContinuation(_ link: RecordingContinuation, at offsetUS: Int64, after stop: Date) async throws {
        try await writer.write { db in
            guard let raw = try String.fetchOne(db, sql: "SELECT startedAt FROM recordingIntents WHERE recordingID=?",
                                               arguments: [link.id.uuidString]),
                  let start = PlaudTime.parseUTC(raw) else { throw MeetReadError.notFound }
            let gap = Int64((max(0, start.timeIntervalSince(stop)) * 1_000_000).rounded())
            try db.execute(sql: """
                UPDATE recordingContinuations SET offsetUS=?,gapUS=? WHERE recordingID=? AND completed=0
                """, arguments: [offsetUS, gap, link.id.uuidString])
        }
    }

    func completeContinuation(_ link: RecordingContinuation) async throws {
        try await writer.write { db in
            try db.execute(sql: """
                UPDATE recordingContinuations SET completed=1 WHERE recordingID=? AND noteID=?;
                DELETE FROM recordingIntents WHERE recordingID=?;
                """, arguments: [link.id.uuidString, RecordingNote.id(link.original).uuidString, link.id.uuidString])
        }
    }
}
