import Foundation
import GRDB
import WhisprCore
import WhisprMeetings

/// The «Continue» gaps of a recording follow their audio through a split, a cut, a restore and
/// an undo split. A gap sits right before the audio at its offset, so it goes wherever that audio
/// goes: to the second part, into a cut piece, or back into the recording.
struct RecordingGapPlan: Sendable {
    struct Move: Sendable, Equatable {
        /// The continuation recording the gap belongs to (the row's key).
        let continuation: String
        let recording: UUID
        let offsetUS: Int64
        let piece: UUID?
        let sourceUS: Int64?
    }

    var moves: [Move] = []
    /// Every gap of the edited recordings before the edit, visible or inside a piece,
    /// on the engine's shared source timeline.
    var gaps: [(sourceUS: Int64, gapUS: Int64)] = []
    /// The engine joined a continuation into this audio whose gap Meet never stored,
    /// so the boundary's calendar time is unknown.
    var unknownPause = false

    /// Calendar time between two points of the source timeline beyond their recorded distance:
    /// the gaps in `(from, to]`, negative when `to` lies before `from`.
    func gapsUS(from: Int64, to: Int64) -> Int64 {
        let low = min(from, to), high = max(from, to)
        let total = gaps.reduce(Int64(0)) { sum, gap in
            gap.sourceUS > low && gap.sourceUS <= high ? sum + gap.gapUS : sum
        }
        return to < from ? -total : total
    }
}

extension MeetDatabase {
    private struct StoredGap: Sendable {
        let continuation: String
        let card: String
        let offsetUS: Int64
        let gapUS: Int64
        let piece: UUID?
        let sourceUS: Int64?
    }

    /// Reads the gaps of the edited recordings and maps each through the engine timelines, the same
    /// way quotes move. `pieces` are the pieces the second part takes over in a split.
    func prepareGapEditPlan(for edit: PendingSplit, pieces: [CutPiece], in store: MeetingStore) async throws -> RecordingGapPlan {
        let source = edit.source
        let merged = edit.kind == .merge ? edit.meetingID : nil
        let cards = [source, merged].compactMap { $0 }.map { RecordingNote.id($0).uuidString }
        let (stored, known) = try await writer.read { db -> ([StoredGap], Set<String>) in
            let rows = try Row.fetchAll(db, sql: """
                SELECT recordingID, noteID, offsetUS, gapUS, piece, sourceUS FROM recordingContinuations
                WHERE completed=1 AND noteID IN (\(databaseQuestionMarks(count: cards.count)))
                """, arguments: StatementArguments(cards)).map { row in
                StoredGap(continuation: row["recordingID"], card: row["noteID"], offsetUS: row["offsetUS"],
                          gapUS: row["gapUS"], piece: (row["piece"] as String?).flatMap(UUID.init(uuidString:)),
                          sourceUS: row["sourceUS"])
            }
            return (rows, try String.fetchSet(db, sql: "SELECT recordingID FROM recordingContinuations"))
        }
        var plan = RecordingGapPlan()
        if edit.kind == .split {
            // A pause the engine knows but Meet has no gap for: the boundary's real time is unknown.
            // The engine's join offsets go stale after a cut or a split, so any such pause in the
            // recording's audio counts, wherever the boundary is.
            plan.unknownPause = try await store.joinedParts(source).contains { !known.contains($0.uuidString) }
        }
        guard !stored.isEmpty else { return plan }

        let sourceCard = RecordingNote.id(source).uuidString
        guard let before = try await store.recordingTimeline(source, original: true),
              let after = try await store.recordingTimeline(source, original: false) else {
            throw MeetReadError.invalid(MeetingRecording.rejectedEdit)
        }
        var mergedBefore: RecordingTimeline?
        if let merged {
            // The engine keeps the second part's rows until cleanup, as for quotes.
            guard let timeline = try await store.recordingTimeline(merged, original: false) else {
                throw MeetReadError.invalid(MeetingRecording.rejectedEdit)
            }
            mergedBefore = timeline
        }
        // Where audio lives after the edit: the recording, the second part, or the new piece.
        var places: [(recording: UUID, piece: UUID?, timeline: RecordingTimeline)] = [(source, nil, after)]
        switch edit.kind {
        case .split:
            guard let second = try await store.recordingTimeline(edit.meetingID, original: false) else {
                throw MeetReadError.invalid(MeetingRecording.rejectedEdit)
            }
            places.append((edit.meetingID, nil, second))
        case .before, .after:
            guard let piece = try await store.recordingTimeline(source, piece: edit.meetingID, original: false) else {
                throw MeetReadError.invalid(MeetingRecording.rejectedEdit)
            }
            places.append((source, edit.meetingID, piece))
        case .restore, .merge, .expire:
            break
        }
        func locate(_ sourceUS: Int64) -> (recording: UUID, piece: UUID?, offsetUS: Int64) {
            for place in places {
                if let local = place.timeline.sourceToLocal(sourceUS) { return (place.recording, place.piece, local) }
            }
            // A gap at the very end of its audio stays at the end of the part that ends there.
            for place in places {
                if let range = place.timeline.ranges.first(where: { $0.sourceEndUS == sourceUS }) {
                    return (place.recording, place.piece, range.localEndUS)
                }
            }
            return (source, nil, after.durationUS)
        }
        func sourceTime(_ local: Int64, in timeline: RecordingTimeline) -> Int64 {
            timeline.localToSource(local) ?? timeline.ranges.last?.sourceEndUS ?? local
        }
        let movedPieces = Set(pieces.map(\.id))
        for gap in stored {
            let time: Int64
            if let piece = gap.piece {
                time = gap.sourceUS ?? 0
                plan.gaps.append((time, gap.gapUS))
                guard edit.kind == .restore, piece == edit.meetingID, gap.card == sourceCard else {
                    // A piece the second part takes over, or one of the joined second part, keeps its gap.
                    let owner: UUID? = edit.kind == .split && movedPieces.contains(piece) ? edit.meetingID
                        : (gap.card == sourceCard ? nil : source)
                    if let owner {
                        plan.moves.append(.init(continuation: gap.continuation, recording: owner, offsetUS: gap.offsetUS,
                                                piece: piece, sourceUS: gap.sourceUS))
                    }
                    continue
                }
            } else {
                let timeline = gap.card == sourceCard ? before : (mergedBefore ?? before)
                time = sourceTime(gap.offsetUS, in: timeline)
                plan.gaps.append((time, gap.gapUS))
            }
            let place = locate(time)
            plan.moves.append(.init(continuation: gap.continuation, recording: place.recording, offsetUS: place.offsetUS,
                                    piece: place.piece, sourceUS: place.piece == nil ? nil : time))
        }
        return plan
    }

    /// Inside the Meet transaction, after the second part's note exists and before a merged one goes.
    static func applyGapEditPlan(_ plan: RecordingGapPlan, in db: Database) throws {
        for move in plan.moves {
            try db.execute(sql: """
                UPDATE recordingContinuations SET noteID=?,offsetUS=?,piece=?,sourceUS=? WHERE recordingID=? AND completed=1
                """, arguments: [RecordingNote.id(move.recording).uuidString, move.offsetUS, move.piece?.uuidString,
                                 move.sourceUS, move.continuation])
        }
    }
}
