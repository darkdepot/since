import SwiftUI

/// Availability never formats a transcript. Text is resolved on invocation so
/// Notes comes from the editor, even while its autosave is still pending.
@MainActor struct NoteCopy {
    let noteID: UUID
    let tab: NoteTab
    var summary: NoteSummary? = nil
    var notes: NotesModel? = nil
    var transcript = TranscriptCopy(transcript: .processing)

    var isAvailable: Bool {
        switch tab {
        case .summary: return summary?.hasContent == true
        case .notes:
            // R13 / S13: empty Notes intentionally keep the normal Copy button.
            // Readiness enables the affordance; a nil payload in perform below
            // preserves the clipboard and never flashes copied feedback.
            guard let page = notes?.page, page.id == noteID, case .ready = page.state else { return false }
            return true
        case .transcript: return transcript.isAvailable
        case .promises: return false
        }
    }
    var text: String? {
        switch tab {
        case .summary: summary?.hasContent == true ? summary?.body : nil
        case .notes: notes?.copyText(for: noteID)
        case .transcript: transcript.text
        case .promises: nil
        }
    }
    func perform(feedback: SummaryCopyFeedback, write: @MainActor (String) -> Void = { TranscriptCopy.writeToPasteboard($0) }) {
        if let text { feedback.perform(text, write: write) }
    }
    func button(feedback: SummaryCopyFeedback) -> some View {
        MeetButton(title: "Copy", variant: .secondary, size: .sm,
            icon: feedback.copied ? .check : .copy, iconSize: MeetSize.iconMd, iconColor: .textBody,
            horizontalPadding: MeetSpace.s150, contentGap: MeetSpace.s100) {
            perform(feedback: feedback)
        }.disabled(!isAvailable).accessibilityLabel("Copy").help("Copy")
            .meetShellMeasurement("note-copy")
    }
}

struct NoteCopyButton: View {
    let copy: NoteCopy
    @StateObject private var feedback = SummaryCopyFeedback()
    init(copy: NoteCopy, feedback: SummaryCopyFeedback? = nil) {
        self.copy = copy
        _feedback = StateObject(wrappedValue: feedback ?? SummaryCopyFeedback())
    }
    var body: some View {
        Group {
            if copy.tab == .notes, let notes = copy.notes {
                NotesCopyButton(model: notes, copy: copy, feedback: feedback)
            } else {
                copy.button(feedback: feedback)
            }
        }
        .onChange(of: copy.tab) { _, _ in feedback.cancel() }
        .onChange(of: copy.noteID) { _, _ in feedback.cancel() }
        .onDisappear { feedback.cancel() }
    }
}

/// Observe Notes independently of MeetModel, including whitespace-only edits.
private struct NotesCopyButton: View {
    var model: NotesModel
    let copy: NoteCopy
    @ObservedObject var feedback: SummaryCopyFeedback
    var body: some View {
        // Copy reads the editor text (not observed): follow the copyable flag it changes.
        let _ = model.hasCopyableText
        copy.button(feedback: feedback)
    }
}

/// Copy on the document page: the open editor's text, including edits
/// before autosave. Disabled while the document has no text.
@MainActor struct DocumentCopy {
    let documentID: UUID?
    var notes: NotesModel?
    var text: String? { documentID.flatMap { notes?.copyText(for: $0) } }
    var isAvailable: Bool { text != nil }
    func perform(feedback: SummaryCopyFeedback, write: @MainActor (String) -> Void = { TranscriptCopy.writeToPasteboard($0) }) {
        if let text { feedback.perform(text, write: write) }
    }
}

struct DocumentCopyButton: View {
    let copy: DocumentCopy
    @StateObject private var feedback = SummaryCopyFeedback()
    var body: some View {
        Group {
            if let notes = copy.notes { Observed(model: notes, copy: copy, feedback: feedback) }
            else { Self.button(copy: copy, feedback: feedback) }
        }
        .onChange(of: copy.documentID) { _, _ in feedback.cancel() }
        .onDisappear { feedback.cancel() }
    }
    fileprivate static func button(copy: DocumentCopy, feedback: SummaryCopyFeedback) -> some View {
        MeetButton(title: "Copy", variant: .secondary, size: .sm,
            icon: feedback.copied ? .check : .copy, iconSize: MeetSize.iconMd, iconColor: .textBody,
            horizontalPadding: MeetSpace.s150, contentGap: MeetSpace.s100) {
            copy.perform(feedback: feedback)
        }.disabled(!copy.isAvailable).accessibilityLabel("Copy").help("Copy document")
            .accessibilityIdentifier("document-copy")
            .meetShellMeasurement("note-copy")
    }
    /// Observe the editor so the first edit and whitespace-only text toggle availability.
    private struct Observed: View {
        var model: NotesModel
        let copy: DocumentCopy
        @ObservedObject var feedback: SummaryCopyFeedback
        var body: some View {
            // Availability reads the editor text (not observed): follow the copyable flag it changes.
            let _ = model.hasCopyableText
            DocumentCopyButton.button(copy: copy, feedback: feedback)
        }
    }
}
