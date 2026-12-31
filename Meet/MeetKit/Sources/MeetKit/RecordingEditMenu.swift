import Foundation
import GRDB
import WhisprMeetings

/// What a recording card's «…» menu and Summary tab show about its split and trims.
struct RecordingEditState: Equatable, Sendable {
    enum Undo: Equatable, Sendable {
        case available
        /// The item stays in the menu, grey, with this reason on hover.
        case unavailable(String)
    }
    /// Why the old summary is gone and a new one is needed.
    enum Rewrite: Equatable, Sendable { case split, trimmed }

    var recordingID: UUID?
    /// Nil when the card is not a part of a split that is still in effect.
    var undo: Undo?
    /// At least one cut piece of this recording is still stored on this Mac.
    var hasPieces = false
    var rewrite: Rewrite?

    static let none = RecordingEditState()

    /// «Undo split» only on a part, «Restore trimmed…» only with stored pieces.
    @MainActor func menuItems(undoSplit: @escaping () -> Void, restoreTrimmed: @escaping () -> Void) -> [MeetGlassMenuItem] {
        var items: [MeetGlassMenuItem] = []
        if let undo {
            var item = MeetGlassMenuItem(id: "recording-undo-split", title: "Undo split", icon: .copy, lucide: "undo-2",
                                         action: undoSplit)
            if case .unavailable(let reason) = undo { item.enabled = false; item.reason = reason }
            items.append(item)
        }
        if hasPieces {
            items.append(MeetGlassMenuItem(id: "recording-restore-trimmed", title: "Restore trimmed…", icon: .copy,
                                           lucide: "rotate-ccw", action: restoreTrimmed))
        }
        return items
    }
}

extension MeetDatabase {
    static func recordingEditState(recording: UUID, now: Date, in db: Database) throws -> RecordingEditState {
        guard try db.tableExists("recordingEdits") else { return .none }
        var state = RecordingEditState(recordingID: recording)
        switch try splitUndo(for: recording, in: db) {
        case .available: state.undo = .available
        case .unavailable(let reason): state.undo = .unavailable(reason)
        case .notSplit: break
        }
        let key = recording.uuidString
        state.hasPieces = try Int.fetchOne(db, sql: """
            SELECT 1 FROM recordingPieces WHERE recordingID=? AND state='hidden' AND expiresAt>?
            """, arguments: [key, now.timeIntervalSince1970]) != nil
        // A deleted part or an expired cut with speech erases the summaries saved before it: ask as before.
        let erased = try state.undo == .unavailable(splitPartDeleted) || Int.fetchOne(db, sql: """
            SELECT 1 FROM recordingPieces WHERE recordingID=? AND speech=1 AND state='erased'
            """, arguments: [key]) != nil
        guard try erased || hidSummary(recording, in: db) else { return state }
        if state.undo != nil {
            state.rewrite = .split
        } else if try Int.fetchOne(db, sql: """
            SELECT 1 FROM recordingPieces WHERE recordingID=? AND speech=1 AND state IN ('hidden','erased')
            """, arguments: [key]) != nil {
            // A returned piece brings its summary back; a hidden or erased one with speech leaves a gap.
            state.rewrite = .trimmed
        }
        return state
    }

    /// Only an edit that hid a summary asks for a new one. A part looks back through the splits
    /// that made it, at what its source had saved up to that split.
    static func hidSummary(_ recording: UUID, in db: Database) throws -> Bool {
        var card = recording.uuidString, upTo = Int64.max
        while true {
            if try Int.fetchOne(db, sql: """
                SELECT 1 FROM recordingSummaries s JOIN recordingEdits e USING(operation) WHERE s.recordingID=? AND e.rowid<=?
                """, arguments: [card, upTo]) != nil { return true }
            guard let split = try Row.fetchOne(db, sql: """
                SELECT rowid, source FROM recordingEdits WHERE kind='split' AND target=? AND rowid<?
                """, arguments: [card, upTo]) else { return false }
            card = split["source"]; upTo = split["rowid"]
        }
    }

    @MainActor func observeRecordingEditState(for recording: UUID,
                                              onError: @escaping @MainActor @Sendable (Error) -> Void,
                                              onChange: @escaping @MainActor @Sendable (RecordingEditState) -> Void) -> AnyDatabaseCancellable {
        // The clock is read on every change: the expiry job erasing a piece refreshes the menu.
        ValueObservation.tracking { db in try Self.recordingEditState(recording: recording, now: Date(), in: db) }
            .removeDuplicates()
            .start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }

    /// The edge each piece was cut from, by piece ID: `before` or `after`.
    func trimEdges(_ pieces: [UUID]) async throws -> [UUID: TrimEdge] {
        guard !pieces.isEmpty else { return [:] }
        return try await writer.read { db in
            var edges: [UUID: TrimEdge] = [:]
            for piece in pieces {
                if let kind = try String.fetchOne(db, sql: "SELECT kind FROM recordingEdits WHERE target=? AND kind IN ('before','after')",
                                                  arguments: [piece.uuidString]),
                   let edge = TrimEdge(rawValue: kind) { edges[piece] = edge }
            }
            return edges
        }
    }
}

/// One row of «Restore trimmed».
struct TrimmedPieceRow: Equatable, Identifiable, Sendable {
    let id: UUID
    let title: String
    let detail: String

    /// «Start of recording · 48 s», «End of recording · 4 s, no speech»; «Cut Dec 18 · Deleted on Jan 17».
    static func make(id: UUID, edge: TrimEdge?, durationUS: Int64, hasSpeech: Bool, expiresAt: Date,
                     date: (Date) -> String) -> TrimmedPieceRow {
        let place = switch edge {
        case .before: "Start of recording"
        case .after: "End of recording"
        case nil: "Part of recording"
        }
        let length = MeetDuration.text(microseconds: durationUS) + (hasSpeech ? "" : ", no speech")
        let cut = expiresAt.addingTimeInterval(-CutPiece.retention)
        return TrimmedPieceRow(id: id, title: place + " · " + length,
                               detail: "Cut " + date(cut) + " · Deleted on " + date(expiresAt))
    }
}

/// The open «Restore trimmed» sheet for one recording, from its card menu or a cut quote's link.
@MainActor @Observable final class RestoreTrimmedModel {
    static let failed = "Couldn’t restore the cut part. Try again."
    static let restoringTitle = "Restoring…"

    let recordingID: UUID
    private(set) var rows: [TrimmedPieceRow] = []
    private(set) var loading = true
    private(set) var restoring: UUID?
    private(set) var error: String?
    /// The last piece came back: the sheet has nothing left to show.
    @ObservationIgnored var onEmpty: () -> Void = {}
    @ObservationIgnored private let controller: MeetingRecording
    @ObservationIgnored private let database: MeetDatabase
    @ObservationIgnored private let date: (Date) -> String

    init(recordingID: UUID, controller: MeetingRecording, database: MeetDatabase, date: @escaping (Date) -> String) {
        self.recordingID = recordingID; self.controller = controller; self.database = database; self.date = date
    }

    func load() async {
        do {
            guard let store = controller.store else { throw MeetingAudioError.unavailable }
            let pieces = try await store.cutPieces(recordingID)
            let edges = try await database.trimEdges(pieces.map(\.id))
            show(pieces.map { piece in
                TrimmedPieceRow.make(id: piece.id, edge: edges[piece.id],
                                     durationUS: piece.ranges.reduce(0) { $0 + $1.durationUS },
                                     hasSpeech: piece.hasSpeech, expiresAt: piece.expiresAt, date: date)
            })
        } catch {
            self.error = Self.failed
            loading = false
        }
    }

    /// The row's button: «Restoring…» while its piece comes back, like «Trimming…».
    func buttonTitle(_ piece: UUID) -> String { restoring == piece ? Self.restoringTitle : "Restore" }

    func show(_ rows: [TrimmedPieceRow]) { self.rows = rows; loading = false }

    /// Returns the piece to its place; edits made after the cut stay.
    func restore(_ piece: UUID) async {
        guard restoring == nil else { return }
        restoring = piece
        error = nil
        var restored = false
        do {
            try await controller.editRecording(recordingID, .restore(piece))
            restored = true
        } catch {
            // A refused edit already explains itself in the recording error dialog.
            if controller.problem == nil {
                if case MeetReadError.invalid(let text) = error { self.error = text } else { self.error = Self.failed }
            }
        }
        restoring = nil
        let shown = rows
        await load()
        // The last piece came back: the leaving sheet keeps its rows until it is gone.
        if restored && rows.isEmpty && error == nil { rows = shown; onEmpty() }
    }
}

extension MeetModel {
    /// «Undo split» and «Restore trimmed…» for the open card; empty for other cards.
    func recordingEditActions(for note: NoteFeedItem) -> [MeetGlassMenuItem] {
        let editsEnabled = recordings?.receivedMeetingEditsEnabled ?? ItemSync.enabled
        guard editsEnabled || note.recording?.isReceivedSync != true else { return [] }
        let state = selectedRecordingEdits
        guard let recording = state.recordingID, recording == note.recording?.recordingID, let controller = recordings,
              controller.store != nil, !controller.resetting else { return [] }
        return state.menuItems(undoSplit: { [weak self] in self?.undoSplit(recording) },
                               restoreTrimmed: { [weak self] in self?.openRestoreTrimmed(recording) })
    }

    /// The Summary tab's request for a new summary, only for the open card.
    func summaryRewrite(for note: NoteFeedItem) -> RecordingEditState.Rewrite? {
        let state = selectedRecordingEdits
        return state.recordingID != nil && state.recordingID == note.recording?.recordingID ? state.rewrite : nil
    }

    func undoSplit(_ recording: UUID) {
        // A second press while the files come back does nothing.
        guard let controller = recordings, !undoingSplit else { return }
        undoingSplit = true
        let shown = undo.showWorking(Self.undoingToast)
        let card = RecordingNote.id(recording)
        Task { [weak self] in
            defer { self?.undoingSplit = false; self?.undo.finish(shown) }
            // The second part's card goes before the engine cleanup ends; the feed follows it to the first.
            if let database = self?.peopleDatabase, self?.selectedID == card,
               case .available(let first, _, _)? = try? await database.splitUndo(for: recording), first != recording {
                self?.pendingSplitUndo = CardIDChange(from: card, to: RecordingNote.id(first))
            }
            defer { if self?.pendingSplitUndo?.from == card { self?.pendingSplitUndo = nil } }
            do {
                let first = try await controller.editRecording(recording, .undoSplit)
                if let self, self.selectedID == card, first != recording {
                    self.selectedID = RecordingNote.id(first)
                }
            } catch {
                guard controller.problem == nil else { return }
                if case MeetReadError.invalid(let text) = error { controller.problem = text }
                else { controller.problem = MeetingRecording.rejectedEdit }
            }
        }
    }

    func openRestoreTrimmed(_ recording: UUID) {
        guard let controller = recordings, let database = peopleDatabase else { return }
        let list = RestoreTrimmedModel(recordingID: recording, controller: controller, database: database,
                                       date: { [weak self] in self?.formatted($0, "MMM d") ?? "" })
        list.onEmpty = { [weak self, weak list] in if let list, self?.restoreTrimmed === list { self?.restoreTrimmed = nil } }
        restoreTrimmed = list
        Task { await list.load() }
    }

    func closeRestoreTrimmed() { restoreTrimmed = nil }
}
