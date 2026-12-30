import SwiftUI

struct NotePageScreen: View {
    @Bindable var model: MeetModel
    let note: NoteFeedItem
    @State private var review: RecordingTranscript?
    @State private var reviewFailed = false
    private struct ReviewRequest: Equatable {
        let id: UUID
        let version: Int
    }
    private var request: ReviewRequest? {
        guard let recording = note.recording, recording.transcriptStatus == .ready,
              let id = recording.recordingID, let controller = model.recordings, controller.store != nil else { return nil }
        return ReviewRequest(id: id, version: controller.transcriptVersions[id, default: 0])
    }
    private var transcriptReview: RecordingTranscript? {
        guard let review, review.key.meetingID == request?.id else { return nil }
        return review
    }

    /// Another note or another tab starts at the top (QA 2026-11-21). «Said at the meeting»
    /// still lands on its line: the jump scrolls after this reset.
    var scrollIdentity: ScrollKey { ScrollKey(note: note.id, tab: model.selectedTab) }
    struct ScrollKey: Hashable { let note: UUID; let tab: NoteTab }
    var body: some View {
        let _ = MeetRenderProbe.hit("NotePageScreen")
        if let notes = model.notesModel {
            NotesHintsPageState(model: notes, id: note.id) { page(showsNotesHints: $0) }
        } else {
            page(showsNotesHints: false)
        }
    }
    private func page(showsNotesHints: Bool) -> some View {
        let transcript = TranscriptCopy(transcript: model.selectedTranscript, error: model.transcriptError)
        let jump = model.transcriptJump.flatMap { jump in
            jump.cardID == note.id && model.selectedTab == .transcript
                ? MeetNoteJump(token: jump.id, target: Self.jumpTarget(jump.utterance, own: ownTranscript,
                                                                    loading: model.transcriptLoading, utterances: model.selectedUtterances))
                : nil
        }
        return MeetNotePage(back: { model.selectedID = nil }, copyTranscript: transcript,
            rename: { model.beginRenaming() }, record: recordAction, deleteRecording: deleteRecordingAction,
            editActions: [model.continueMenuItem(for: note), model.trimMenuItem(for: note, transcript: transcriptReview)]
                .compactMap { $0 } + model.recordingEditActions(for: note),
            fillsViewport: model.selectedTab == .notes,
            scrollIdentity: scrollIdentity,
            // Copy reads the summary only on the Summary tab: an agent write elsewhere
            // must not re-render the page.
            copy: NoteCopy(noteID: note.id, tab: model.selectedTab, summary: model.selectedTab == .summary ? model.selectedSummary : nil,
                           notes: model.notesModel, transcript: transcript),
            showsNotesHints: showsNotesHints && model.selectedTab == .notes, sidebar: AnyView(sidebar), jump: jump) {
            NoteScreen(model: model, note: note, review: transcriptReview, reviewFailed: reviewFailed).id(note.id)
        }.task(id: request) {
            reviewFailed = false
            guard let request, let controller = model.recordings else { review = nil; return }
            do {
                let loaded = try await controller.transcript(for: request.id)
                if !Task.isCancelled { review = loaded }
            } catch {
                if !Task.isCancelled { review = nil; reviewFailed = true }
            }
        }.task(id: trimSourceKey) {
            await model.refreshTrimSource(for: trimSourceKey.id)
        }
    }

    /// The engine's facts behind the trim entries change with the status, a new transcript or an edit.
    private struct TrimSourceKey: Equatable {
        let id: UUID?
        let status: TranscriptStatus?
        let version: Int
        let edits: RecordingEditState
    }
    private var trimSourceKey: TrimSourceKey {
        let id = model.recordings?.store == nil ? nil : note.recording?.recordingID
        return TrimSourceKey(id: id, status: note.recording?.transcriptStatus,
                             version: id.flatMap { model.recordings?.transcriptVersions[$0] } ?? 0,
                             edits: model.selectedRecordingEdits)
    }
}

extension NotePageScreen {
    /// The recording's own transcript loads apart from the plain one and replaces it (`NoteScreen`).
    enum OwnTranscript: Equatable { case none, loading, lines([Int]) }
    private var ownTranscript: OwnTranscript {
        guard request != nil, !reviewFailed else { return .none }
        guard let review = transcriptReview else { return .loading }
        return review.lines.isEmpty ? .none : .lines(review.lines.map(\.index))
    }
    /// Where «Said at the meeting» lands once the transcript that will show stays:
    /// its line, or the top when the line or the anchor is missing.
    static func jumpTarget(_ utterance: Int?, own: OwnTranscript, loading: Bool,
                           utterances: [TranscriptUtterance]?) -> MeetNoteJump.Target {
        guard let utterance else { return .top }
        let line = MeetNoteJump.Target.line(TranscriptScreenContent.rowID(utterance))
        switch own {
        case .loading: return .waiting
        case .lines(let lines): return lines.contains(utterance) ? line : .top
        case .none: break
        }
        if loading { return .waiting }
        return utterances?.contains { $0.id == utterance } == true ? line : .top
    }

    var deleteRecordingAction: (() -> Void)? {
        guard let id = note.recording?.recordingID, let controller = model.recordings,
              controller.store != nil, !controller.resetting else { return nil }
        return {
            guard controller.activeNoteID != RecordingNote.id(id) else {
                controller.problem = "Stop recording before deleting it."
                return
            }
            model.pendingRecordingDeletion = .recording(id, linked: note.meeting != nil)
        }
    }

    private var recordAction: (() -> Void)? {
        guard let meeting = note.meeting, model.recordings?.canRequestRecording == true else { return nil }
        return { model.record(meeting) }
    }

    private static func recordingSource(for recording: MeetNoteSummary) -> MeetSidebarRecording.Source {
        guard recording.recordingID != nil else { return .plaud }
        return recording.isReceivedSync ? .anotherMac : .thisMac
    }

    var sidebar: some View {
        let plaudEnabled = model.plaudEnabled
        let recordings = model.meetingRecordings(for: note).map { card in
            MeetSidebarRecording(
                id: card.id,
                source: card.recording.map(Self.recordingSource) ?? .plaud,
                length: card.recording.flatMap { $0.transcriptStatus == .recording ? nil : MeetDuration.text(Double($0.durationSeconds)) },
                isCurrent: card.id == note.id,
                showPlaudName: plaudEnabled
            )
        }
        let recordingSource = note.recording.map(Self.recordingSource)
        return MeetNoteSidebar(date: NoteDateLine.text(note, model: model), meeting: note.meeting, editable: !note.isEmpty, chooseMeeting: {
            if model.picker != nil { model.closeNotePicker() } else { model.openMeetingPicker() }
        }, pickerPresented: Binding(get: { model.picker == .meeting(note.id) }, set: { if !$0 { model.closeNotePicker() } }),
            pickerContent: AnyView(NotePickerScreen(model: model)),
            recordingLength: note.recording.flatMap { $0.transcriptStatus == .recording ? nil : MeetDuration.text(Double($0.durationSeconds)) },
            recordedHere: recordingSource == .thisMac,
            recordingSource: recordingSource,
            plaudEnabled: plaudEnabled,
            recordings: recordings,
            openRecording: { model.selectedID = $0 },
            callApp: note.recording?.callApp,
            participants: note.meeting?.attendees ?? [], cardID: note.id, talks: transcriptReview?.talks)
    }
}
enum NoteDateLine {
    @MainActor static func text(_ note: NoteFeedItem, model: MeetModel) -> String {
        let start = model.formatted(note.date, "MMM d · HH:mm")
        if note.meeting == nil, note.recording?.recordingID != nil { return start }
        return start + " – " + model.formatted(note.endDate, "HH:mm")
    }
}

/// Observe the mounted editor independently of MeetModel and never reuse a
/// previous note's empty state while the next page is still loading.
private struct NotesHintsPageState<Content: View>: View {
    var model: NotesModel
    let id: UUID
    @ViewBuilder var content: (Bool) -> Content
    var body: some View {
        let _ = MeetRenderProbe.hit("NotesHintsPageState")
        content(model.page?.id == id && model.page?.editorText != nil
            && (model.cardID == id ? model.isEmpty : model.page?.editorText?.isEmpty == true))
    }
}

struct NoteScreen: View {
    static let recordingUnavailable = "Recording unavailable. Reopen Since to play or change names."
    @Bindable var model: MeetModel
    let note: NoteFeedItem
    @Environment(\.meetPromises) private var promisesModel
    /// Once the Notes tab has been opened on this page its editor stays mounted
    /// (hidden) while another tab shows, so switching back does not rebuild and
    /// re-style the whole note. The page is keyed by note id, so this resets per note.
    @State private var keepsNotesEditor = false
    private var review: RecordingTranscript?
    private var reviewFailed = false
    init(model: MeetModel, note: NoteFeedItem, review: RecordingTranscript? = nil, reviewFailed: Bool = false) {
        self.model = model
        self.note = note
        self.review = review
        self.reviewFailed = reviewFailed
    }
    init(model: MeetModel, note: MeetNoteSummary) {
        self.model = model
        self.note = model.feedItems.first { $0.id == note.id } ?? NoteFeedItem(recording: note, meeting: nil)
    }
    var body: some View {
        let _ = MeetRenderProbe.hit("NoteScreen")
        if let promisesModel {
            MeetPromisesReader(promises: promisesModel) { content(promises: $0) }
        } else {
            content(promises: nil)
        }
    }
    private func content(promises: PromisesModel?) -> some View {
        VStack(alignment: .leading, spacing: .zero) {
            // Its own view: header drafts and errors re-render the header alone.
            NoteHeaderSection(model: model, note: note, promises: promises)
            if let notesModel = model.notesModel, keepsNotesEditor || model.selectedTab == .notes {
                let active = model.selectedTab == .notes
                NotesTabContent(model: notesModel, id: note.id, isActive: active)
                    .padding(.top, MeetSpace.docContentTop)
                    .frame(height: active ? nil : .zero, alignment: .top)
                    .clipped()
                    .opacity(active ? 1 : 0)
                    .allowsHitTesting(active)
                    .accessibilityHidden(!active)
            }
            switch model.selectedTab {
            case .summary: SummaryScreen(model: model, note: note)
            case .notes: EmptyView()
            case .promises:
                if let promises { MeetingPromisesTab(promises: promises, cardID: note.id).padding(.top, MeetSpace.s250) }
            case .transcript: transcript(promises: promises)
            }
        }.onExitCommand(perform: model.escapeHeaderEditing)
            .onAppear { if model.selectedTab == .notes { keepsNotesEditor = true } }
            .onChange(of: model.selectedTab) { _, tab in if tab == .notes { keepsNotesEditor = true } }
    }
    @ViewBuilder private func transcript(promises: PromisesModel?) -> some View {
            if let controller = model.recordings, let recording = note.recording,
               let id = recording.recordingID, controller.skippedRecordings.contains(id) {
                // Recovery couldn't read this interrupted recording: it isn't live, reopening retries.
                MeetInlineError(message: Self.recordingUnavailable, style: .caption)
                    .padding(.top, MeetSpace.s250)
            } else if let controller = model.recordings, let recording = note.recording,
               let id = recording.recordingID, recording.transcriptStatus != .ready {
                let failedUpdate = controller.failedUpdates.contains(id)
                RecordingPauseReader(controller: controller, id: id) { paused in
                    RecordingTranscriptState(status: failedUpdate ? .failed : recording.transcriptStatus,
                                             reason: controller.reason(for: id), failedUpdate: failedUpdate, paused: paused) {
                        Task { await controller.retry(id) }
                    }
                }
            } else if let review, let controller = model.recordings, !review.lines.isEmpty {
                RecordingTranscriptView(transcript: review, cardID: note.id, controller: controller,
                    marks: promises.flatMap { promises in model.selectedUtterances.map { promises.marks(cardID: note.id, utterances: $0) } } ?? [:],
                    openPromise: { promises?.present($0) },
                    trim: TranscriptTrim(availability: model.trimAvailability(for: note), editorOpen: model.trimEditor != nil) { [model, note] entry in
                        model.openTrimEditor(note: note, transcript: review, entry: entry)
                    })
                    .id(review.key.runID)
                    .padding(.top, MeetSpace.s250)
            } else if note.isEmpty, model.recordings != nil {
                VStack(spacing: MeetSpace.s200) {
                    Text("No recording yet").meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color)
                    if model.notes.contains(where: { $0.recordingID == nil }) {
                        MeetButton(title: "Attach recording", size: .sm, action: model.openRecordingPicker)
                            .meetPopover(isPresented: presentation(.recording(note.id))) { NotePickerScreen(model: model) }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, MeetLayout.transcriptEmptyTop)
                .meetShellMeasurement("transcript-state")
            } else if note.isEmpty {
                MeetEmptyPlacement {
                    MeetNoRecordingState(time: model.formatted(note.date, "HH:mm"), plaudEnabled: model.plaudEnabled, attach: model.openRecordingPicker)
                        .meetPopover(isPresented: presentation(.recording(note.id))) { NotePickerScreen(model: model) }
                        .meetShellMeasurement("transcript-state")
                }.padding(.top, MeetLayout.transcriptEmptyTop - MeetLayout.emptyTop)
            } else if let error = model.transcriptError {
                MeetEmptyPlacement { MeetEmptyState(title: "Cannot open transcript", detail: error, icon: .statusAlert,
                button: model.canRetryDatabaseObservation ? "Try again" : nil, action: model.retryDatabaseObservation).meetShellMeasurement("transcript-state") }
                    .padding(.top, MeetLayout.transcriptEmptyTop - MeetLayout.emptyTop)
            } else if model.transcriptLoading {
                // The first read and parse run off the main actor (a few frames at most):
                // no «Processing» flash while switching meetings.
                Color.clear.frame(height: MeetSpace.s250)
            } else {
                switch model.selectedTranscript {
                case .ready(let text):
                    if note.recording?.recordingID != nil && (reviewFailed || model.recordings?.libraryUnavailable == true) {
                        MeetInlineError(message: Self.recordingUnavailable, style: .caption)
                            .padding(.top, MeetSpace.s250)
                    }
                    TranscriptScreenContent(text: text, utterances: model.selectedUtterances,
                        marks: promises.flatMap { promises in model.selectedUtterances.map { promises.marks(cardID: note.id, utterances: $0) } } ?? [:],
                        openPromise: { promises?.present($0) })
                        .padding(.top, MeetSpace.s250)
                case .processing, .noRecording: MeetEmptyPlacement {
                    (model.plaudEnabled ? MeetEmptyState.processing : .noTranscriptWithoutPlaud).meetShellMeasurement("transcript-state")
                }
                    .padding(.top, MeetLayout.transcriptEmptyTop - MeetLayout.emptyTop)
                case .unavailable: MeetEmptyPlacement {
                    (note.recording?.recordingID == nil
                        ? (model.plaudEnabled ? MeetEmptyState.noTranscript : .noTranscriptWithoutPlaud)
                        : .noSpeech).meetShellMeasurement("transcript-state")
                }
                    .padding(.top, MeetLayout.transcriptEmptyTop - MeetLayout.emptyTop)
                }
            }
    }
    private func presentation(_ mode: NotePickerMode) -> Binding<Bool> {
        Binding(get: { model.picker == mode }, set: { if !$0 { model.closeNotePicker() } })
    }
}

/// Reads only the pause flag, and only for the meeting being recorded: the level
/// meter updates 8 times a second and must not re-render the meeting page.
private struct RecordingPauseReader<Content: View>: View {
    let controller: MeetingRecording
    let id: UUID
    @ViewBuilder let content: (Bool) -> Content
    var body: some View {
        content(controller.activeNoteID == RecordingNote.id(id) && controller.progress.paused)
    }
}

/// The meeting header with its error lines. Title and description drafts, links,
/// documents and header errors are read here, so typing re-renders only this.
private struct NoteHeaderSection: View {
    @Bindable var model: MeetModel
    let note: NoteFeedItem
    let promises: PromisesModel?
    @State private var iconPresented = false
    @StateObject private var recents: RecentIcons
    init(model: MeetModel, note: NoteFeedItem, promises: PromisesModel?) {
        self.model = model
        self.note = note
        self.promises = promises
        _recents = StateObject(wrappedValue: RecentIcons(defaults: model.defaults))
    }
    var body: some View {
        let _ = MeetRenderProbe.hit("NoteHeaderSection")
        VStack(alignment: .leading, spacing: .zero) {
            header
            if let error = model.linksError {
                MeetErrorBanner(title: "Cannot load links", detail: error, retry: model.retryDatabaseObservation).padding(.top, MeetSpace.s100)
            }
            if let error = model.renameError {
                MeetErrorBanner(title: "Cannot rename meeting", detail: error, retry: model.retryTitle).padding(.top, MeetSpace.s250)
            }
            if let error = model.descriptionError {
                MeetErrorBanner(title: "Cannot save description", detail: error, retry: model.retryDescription).padding(.top, MeetSpace.s150)
            }
            MeetInlineError(message: model.documentsError ?? model.documentError).padding(.top, MeetSpace.s100)
            MeetInlineError(message: model.iconError).padding(.top, MeetSpace.s100)
        }
    }
    private var renameAction: (() -> Void)? {
        { model.beginRenaming() }
    }
    private var header: some View {
        let noteID = note.id
        let titleSession = model.titleEditSession
        let descriptionSession = model.descriptionEditSession
        return MeetNoteHeader(title: model.renamingNoteID == note.id ? (model.titleDraft.isEmpty ? (note.meeting?.title ?? note.recording?.plaudTitle ?? note.title) : model.titleDraft) : note.title, date: dateLine,
                icon: note.icon, tileColor: note.tileColor, iconPresented: $iconPresented,
                iconPickerContent: AnyView(MeetNoteIconPicker(recents: recents, cardID: note.id, currentIcon: note.icon, tileColor: note.tileColor,
                    select: model.setCardIcon, close: { iconPresented = false })),
                description: note.description ?? "", editingDescription: model.editingDescriptionID == note.id,
                descriptionDraft: $model.descriptionDraft, editDescription: model.beginDescriptionEditing,
                saveDescription: { model.finishDescriptionEditing(for: noteID, session: descriptionSession, kind: $0) },
                cancelDescription: { model.cancelDescriptionEditing(for: noteID, session: descriptionSession) },
                renaming: model.renamingNoteID == note.id,
                titleDraft: titleDraft, rename: renameAction,
                saveTitle: { model.finishTitleEditing(for: noteID, session: titleSession, kind: $0) },
                cancelTitle: { model.cancelTitleEditing(for: noteID, session: titleSession) },
                showMeetingProperties: true,
                meeting: note.meeting, editable: !note.isEmpty, chooseMeeting: {
                    if model.picker != nil { model.closeNotePicker() } else { model.openMeetingPicker() }
                }, pickerPresented: presentation(.meeting(note.id)), pickerContent: AnyView(NotePickerScreen(model: model)), selectedTab: $model.selectedTab,
                promisesCount: promises.map { $0.meetingPromises(cardID: note.id).count },
                cardID: note.id,
                links: model.selectedLinks, saveLink: { id, url, title in
                    try await model.saveLink(cardID: note.id, id: id, url: url, title: title)
                }, deleteLink: { id in try await model.deleteLink(id: id) },
                documents: model.selectedDocuments, documentActions: MeetNoteDocumentActions(
                    create: model.createDocument, open: { model.openDocument($0.id) },
                    remove: { document in Task { await model.removeDocumentFromMeeting(document) } },
                    delete: model.requestDocumentDeletion),
                shortcutsEnabled: model.meetingPageCommandsEnabled)
    }
    private var titleDraft: Binding<String> {
        Binding(get: { model.renamingNoteID == note.id ? model.titleDraft : note.title }, set: { value in
            if model.renamingNoteID == note.id { model.titleDraft = value }
        })
    }
    private func presentation(_ mode: NotePickerMode) -> Binding<Bool> {
        Binding(get: { model.picker == mode }, set: { if !$0 { model.closeNotePicker() } })
    }
    private var dateLine: String { NoteDateLine.text(note, model: model) }
}
struct NotePickerScreen: View {
    @Bindable var model: MeetModel
    /// Hover and arrow keys change only these, so they re-render the popover alone.
    @ObservedObject private var highlight: ListHighlight<CalendarEvent.Identity>
    @ObservedObject private var recordingHighlight: ListHighlight<UUID>
    init(model: MeetModel) {
        self.model = model
        highlight = model.meetingHighlight
        recordingHighlight = model.recordingHighlight
    }
    private var attaching: Bool { if case .recording = model.picker { true } else { false } }
    private var message: String? {
        if let error = model.pickerError { return error }
        if model.pickerLoading { return nil }
        return attaching ? (model.recordingOptions.isEmpty ? "No recordings found" : nil) : (model.filteredMeetingOptions.isEmpty ? "No meetings found" : nil)
    }
    var body: some View {
        let _ = MeetRenderProbe.hit("NotePickerScreen")
        MeetMeetingPicker(query: $model.pickerQuery, placeholder: attaching ? "Find a recording" : "Find a meeting",
            loading: model.pickerLoading, message: message,
            rowCount: attaching ? model.recordingOptions.count : model.filteredMeetingOptions.count,
            rowHeight: attaching ? MeetSize.controlMd : MeetMeetingMetrics.pickerRowHeight,
            scrollTarget: attaching ? recordingHighlight.id.map(AnyHashable.init) : highlight.id.map(AnyHashable.init),
            move: { if attaching { model.moveRecordingHighlight($0) } else { model.moveMeetingHighlight($0) } },
            open: {
                if attaching { Task { await model.attachHighlightedRecording() } }
                else { Task { await model.chooseHighlightedMeeting() } }
            }, close: model.closeNotePicker) {
            if attaching {
                ForEach(model.recordingOptions) { recording in
                    MeetOption(title: recording.title, detail: model.formatted(recording.date, "MMM d · HH:mm"),
                               highlighted: recordingHighlight.id == recording.id,
                               onHighlight: { model.highlightRecording(recording.id) }) {
                        Task { await model.attachRecording(recording.id) }
                    }.id(recording.id)
                }
            } else {
                ForEach(model.filteredMeetingOptions) { event in
                    MeetMeetingOption(event: event,
                        detail: model.formatted(event.start, "HH:mm") + " – " + model.formatted(event.end, "HH:mm") + " · " + event.calendarTitle,
                        selected: highlight.id == event.id,
                        highlight: { model.highlightMeeting(event.id) }) { Task { await model.chooseMeeting(event) } }
                        .id(event.id)
                }
            }
        }
    }
}
struct TranscriptScreenContent: View {
    let text: String
    let utterances: [TranscriptUtterance]?
    /// Promises anchored to a line: a plain line under it.
    var marks: [Int: [Promise]] = [:]
    var openPromise: (UUID) -> Void = { _ in }
    private let fallback: MeetTranscriptText?
    init(text: String, utterances: [TranscriptUtterance]?, marks: [Int: [Promise]] = [:], openPromise: @escaping (UUID) -> Void = { _ in }) {
        self.text = text; self.utterances = utterances; self.marks = marks; self.openPromise = openPromise
        fallback = utterances == nil ? MeetTranscriptText(text: text) : nil
    }
    init(text: String) { self.init(text: text, utterances: TranscriptUtterance.parse(text)) }
    static func rowID(_ utterance: Int) -> String { "transcript-line-\(utterance)" }
    var body: some View {
        if let utterances {
            LazyVStack(alignment: .leading, spacing: .zero) {
                ForEach(utterances) { utterance in
                    VStack(alignment: .leading, spacing: MeetSpace.s050) {
                        MeetTranscriptUtterance(speaker: utterance.speaker, initials: utterance.initials, timecode: utterance.timecode,
                            text: utterance.content, accessibilityText: utterance.accessibilityText, continuation: utterance.continuation)
                        ForEach(marks[utterance.id] ?? []) { promise in
                            MeetTranscriptPromiseLine(promise: promise) { openPromise(promise.id) }
                        }
                    }
                    // A new speaker starts a group; the same speaker continues it closely.
                    .padding(.top, utterance.id == utterances.first?.id ? .zero : utterance.continuation ? MeetSpace.s100 : MeetLayout.utteranceGap)
                    .id(Self.rowID(utterance.id))
                }
            }.textSelection(.enabled)
                .accessibilityIdentifier("meeting-transcript-content")
        } else if let fallback { fallback.accessibilityIdentifier("meeting-transcript-content") }
    }
}
