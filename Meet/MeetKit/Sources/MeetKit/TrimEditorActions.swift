import Foundation
import WhisprCore
import WhisprMeetings

extension MeetModel {
    static let splitToast = "Split into 2 meetings"
    static let undoingToast = "Undoing…"
    static let trimToast = "Recording trimmed"

    /// Eligibility for this card's three entries: the line menu, «Trim or split…» and the silence divider.
    func trimAvailability(for note: NoteFeedItem) -> TrimAvailability {
        let recordingID = note.recording?.recordingID
        let source = recordingID.flatMap { id in trimSource?.recording == id ? trimSource?.state : nil }
        let controller = recordings
        return TrimRules.availability(recording: note.recording, recordingID: recordingID, source: source,
                                      continuing: controller?.continuationReason(card: note.id, recording: recordingID),
                                      libraryReady: controller?.store != nil && controller?.resetting == false,
                                      editing: trimEditor?.working == true,
                                      receivedMeetingEditsEnabled: controller?.receivedMeetingEditsEnabled ?? ItemSync.enabled)
    }

    /// Reads the engine's facts for the open recording; the page calls it on every status or edit change.
    func refreshTrimSource(for recording: UUID?) async {
        guard let recording, let controller = recordings, let store = controller.store else { trimSource = nil; return }
        if trimSource?.recording != recording { trimSource = (recording, .loading) }
        let state: TrimSourceState
        if !controller.receivedMeetingEditsEnabled,
           (try? await controller.database.isReceivedSyncMeeting(RecordingNote.id(recording))) == true {
            state = .received
        } else {
            do { state = .loaded(try await store.recordingEditSource(recording)) }
            catch MeetingAudioError.missingMeeting { state = .missing }
            catch { state = .missing }
        }
        guard !Task.isCancelled, selectedNote?.recording?.recordingID == recording else { return }
        trimSource = (recording, state)
    }

    /// «Trim or split…» in the «…» menu: first in the edit group, grey with its reason.
    func trimMenuItem(for note: NoteFeedItem, transcript: RecordingTranscript?) -> MeetGlassMenuItem? {
        let availability = trimAvailability(for: note)
        guard availability.shown else { return nil }
        var item = MeetGlassMenuItem(id: "recording-trim", title: "Trim or split…", icon: .copy, lucide: "scissors") { [weak self] in
            self?.openTrimEditor(note: note, transcript: transcript, entry: .menu)
        }
        if !availability.enabled || transcript == nil {
            item.enabled = false
            item.reason = availability.reason
        }
        return item
    }

    /// Opens the window on the entry's boundary; does nothing when the entry is unavailable.
    func openTrimEditor(note: NoteFeedItem, transcript: RecordingTranscript?, entry: TrimEntry) {
        guard trimAvailability(for: note).enabled, let controller = recordings, let store = controller.store,
              let recording = note.recording?.recordingID, let transcript, transcript.key.meetingID == recording,
              case .loaded(let source)? = trimSource.flatMap({ $0.recording == recording ? $0.state : nil }) else { return }
        restoreTrimmed = nil
        let player = RecordingPlayback()
        let editor = TrimEditorModel(
            recordingID: recording, title: note.title, source: source,
            lines: transcript.lines.map(TrimEditorModel.Line.init), entry: entry, player: player,
            loadSilences: { try await store.longSilences(recording, minimumUS: TrimRules.silenceMinimumUS) },
            load: {
                async let wave = store.wave(recording, bins: TrimRules.waveBins)
                async let silences = store.longSilences(recording, minimumUS: TrimRules.silenceMinimumUS)
                return (try await wave, try await silences)
            },
            listen: { [weak player] side, range in
                player?.toggle(side.rawValue, meeting: recording, controller: controller, failure: "Couldn’t play this part.") { store, output in
                    try await store.playMix(recording, range: range, outputDeviceID: output)
                }
            },
            commit: { [weak self, weak player] action, cut in
                guard let self else { throw MeetingAudioError.unavailable }
                do {
                    try await self.commitTrim(recording, cardID: note.id, action, at: cut,
                                              basis: (transcript.revision, transcript.key, source.partsSignature))
                } catch MeetReadError.invalid(let reason) where reason == MeetDatabase.recordingChanged {
                    // The recording changed after the window opened (an undo in Settings): nothing was cut;
                    // the window opens again on the current recording for the place to be chosen again.
                    player?.close()
                    await self.reopenTrimEditor(note: note)
                    throw MeetReadError.invalid(reason)
                }
            })
        editor.loadWords = { try await store.editWords(recording) }
        // Continue from the menu bar while the window is open: nothing can be confirmed.
        editor.blockedReason = { [weak controller] in
            guard let controller else { return MeetingRecording.rejectedEdit }
            return controller.continuationReason(card: note.id, recording: recording)
        }
        editor.close = { [weak self, weak editor] in
            editor?.player.close()
            if let editor, self?.trimEditor === editor { self?.trimEditor = nil }
        }
        trimEditor = editor
        Task { await editor.start() }
    }

    func closeTrimEditor() { trimEditor?.cancel() }

    /// The open window again on the current recording, at the «…» entry's default boundary.
    func reopenTrimEditor(note: NoteFeedItem) async {
        guard let controller = recordings, let recording = note.recording?.recordingID else { return }
        await refreshTrimSource(for: recording)
        let transcript = try? await controller.transcript(for: recording)
        guard trimEditor?.recordingID == recording else { return }
        // In one update: the window stays up and shows the new recording, no fade between.
        trimEditor = nil
        openTrimEditor(note: note, transcript: transcript, entry: .menu)
        trimEditor?.notice = MeetDatabase.recordingChanged
    }

    /// Runs the confirmed action through the recording controller (split, cut before, or cut after).
    /// A refused edit is explained by the window, not the recording dialog.
    func commitTrim(_ recording: UUID, cardID: UUID, _ action: TrimAction, at cut: Int64,
                    basis: (revision: Int64, key: ReviewKey, partsSignature: String?)? = nil) async throws {
        guard let controller = recordings else { throw MeetingAudioError.unavailable }
        if let reason = controller.continuationReason(card: cardID, recording: recording) {
            throw MeetReadError.invalid(reason)
        }
        let result: UUID
        do {
            switch action {
            case .split: result = try await controller.editRecording(recording, .split(at: cut), basis: basis)
            case .cutBefore: result = try await controller.editRecording(recording, .trim(.before, at: cut), basis: basis)
            case .cutAfter: result = try await controller.editRecording(recording, .trim(.after, at: cut), basis: basis)
            }
        } catch {
            if let problem = controller.problem,
               [MeetingRecording.rejectedEdit, MeetingRecording.processingReason, MeetingRecording.editFinishesLater]
                   .contains(problem) {
                controller.problem = nil
            }
            throw error
        }
        switch action {
        case .split:
            // Screen 08: the first part stays open on its Summary tab, asking for a new summary.
            if selectedID == cardID { selectedTab = .summary }
            undo.record(Self.splitToast, name: "Split") { [weak self] in self?.undoSplit(recording) }
        case .cutBefore, .cutAfter:
            // ⌘Z right after the trim returns the piece.
            undo.record(Self.trimToast, name: "Trim") { [weak self] in self?.restorePiece(result, to: recording) }
        }
    }

    func restorePiece(_ piece: UUID, to recording: UUID) {
        guard let controller = recordings else { return }
        Task {
            do { try await controller.editRecording(recording, .restore(piece)) }
            catch {
                guard controller.problem == nil else { return }
                if case MeetReadError.invalid(let text) = error { controller.problem = text }
                else { controller.problem = MeetingRecording.rejectedEdit }
            }
        }
    }
}
