import SwiftUI
import AppKit
import MarkdownEngine

/// One owner token lives for this mounted page. Id and initial text belong to
/// the model; an attachment never trusts a previous page's SwiftUI state.
struct NotesTabContent: View {
    var model: NotesModel
    let id: UUID
    /// A document page mounts the same editor over `documents.body`.
    var kind: NotesTextKind = .notes
    /// False while the meeting page shows another tab and keeps this editor mounted
    /// behind it: the editor is hidden, gives up focus and saves.
    var isActive = true
    @State private var owner: UUID
    @State private var mountError: String?
    init(model: NotesModel, id: UUID, kind: NotesTextKind = .notes, isActive: Bool = true, owner: UUID = UUID()) {
        self.model = model; self.id = id; self.kind = kind; self.isActive = isActive; _owner = State(initialValue: owner)
    }
    private var noun: String { kind == .document ? "document" : "notes" }
    var body: some View {
        let _ = MeetRenderProbe.hit("NotesTabContent")
        VStack(alignment: .leading, spacing: .zero) {
            if let page = model.page, page.owner == owner {
                if let text = page.editorText {
                    NotesEditor(model: model, owner: owner, id: page.id, document: page.document, text: text, kind: kind,
                                isActive: isActive)
                        .id(page.document)
                } else if case .failed(let error) = page.state {
                    MeetErrorBanner(title: "Cannot open \(noun)", detail: error) { model.retryPage(owner: owner) }
                } else if kind == .document, case .deleted = page.state {
                    Text("This document was deleted.").meetText(.body).foregroundStyle(MeetColor.textTertiary.color)
                        .accessibilityIdentifier("document-deleted")
                }
            } else if let mountError {
                MeetErrorBanner(title: "Cannot open \(noun)", detail: mountError, retry: mount)
            }
        }
        .onAppear(perform: mount)
        .onChange(of: id) { _, _ in mount() }
        .onDisappear { model.unmountPage(owner: owner) }
    }
    private func mount() {
        do { try model.mountPage(owner: owner, id: id, kind: kind); mountError = nil }
        catch { mountError = error.localizedDescription }
    }
}

/// The engine owns its binding copy. In particular, do not feed model.buffer back
/// into it after an undo: that would reload the document and move the caret.
struct NotesEditor: View {
    var model: NotesModel
    let owner: UUID
    let id: UUID
    let document: UUID
    var kind: NotesTextKind = .notes
    var isActive = true
    @State private var engineText: String
    @State private var focused = false
    @State private var connection: NotesEditorConnection = .waiting
    @State private var connectionGeneration = 0
    private let baseConfiguration: MarkdownEditorConfiguration
    @Environment(\.meetReadingWidth) private var readingWidth
    @Environment(\.meetDocumentLinks) private var documentLinks
    private var configuration: MarkdownEditorConfiguration {
        var configuration = baseConfiguration.withDocumentLinks(documentLinks)
        configuration.readingWidth = readingWidth
        return configuration
    }
    init(model: NotesModel, owner: UUID, id: UUID, document: UUID, text: String, kind: NotesTextKind = .notes, isActive: Bool = true) {
        self.model = model; self.owner = owner; self.id = id; self.document = document; self.kind = kind; self.isActive = isActive
        _engineText = State(initialValue: text)
        var configuration = MeetMarkdownTheme.configuration()
        configuration.services.bus = model.formatBus.engine
        configuration.insertionPointColor = NotesEditorStyle.color(.accentDefault)
        configuration.insertionPointSize = NotesEditorStyle.insertionPointSize
        baseConfiguration = configuration
    }
    var body: some View {
        let _ = MeetRenderProbe.hit("NotesEditor")
        VStack(alignment: .leading, spacing: MeetSpace.s200) {
            NativeTextViewWrapper(text: $engineText, configuration: configuration,
                fontName: MeetTypography.fontName, fontSize: MeetType.docBody.size,
                documentId: id.uuidString, isEditable: connection == .ready && model.canAttach(owner: owner, id: id, document: document), isFocused: $focused,
                placeholder: kind == .document ? NotesEditorStyle.documentPlaceholder : NotesEditorStyle.placeholder)
                .focusedValue(\.notesEditor, focused ? model : nil)
            if case .failed(let error) = connection {
                MeetErrorBanner(title: kind == .document ? "Cannot open document" : "Cannot open notes", detail: error) {
                    connection = .waiting; connectionGeneration += 1
                }
            }
            if connection == .ready, let error = model.error {
                MeetErrorBanner(title: kind == .document ? "Cannot save document" : "Cannot save notes", detail: error, retry: model.saveReportingError)
            }
            Spacer(minLength: MeetLayout.pageBottom)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(NotesEditorAttachment(model: model, owner: owner, id: id, document: document,
            accessibilityName: kind == .document ? "Document" : "Notes", isActive: isActive,
            state: $connection, generation: connectionGeneration))
        .onChange(of: isActive) { _, active in
            // Hidden behind another tab: save now, as leaving the tab used to.
            if !active { focused = false; model.saveReportingError() }
        }
        .onDisappear { model.releaseEditor(owner: owner, id: id, document: document) }
    }
}
enum NotesEditorConnection: Equatable { case waiting, ready, failed(String) }

/// Engine 0.15 exposes no attachment callback. Locate its NSTextView once, gate
/// editing until observation is installed, and report a bounded connection failure.
struct NotesEditorAttachment: NSViewRepresentable {
    let model: NotesModel
    let owner: UUID
    let id: UUID
    let document: UUID
    var accessibilityName = "Notes"
    var isActive = true
    @Binding var state: NotesEditorConnection
    let generation: Int
    func makeNSView(context: Context) -> AttachmentView {
        let view = AttachmentView(model: model, owner: owner, id: id, document: document, state: $state, generation: generation)
        view.accessibilityName = accessibilityName
        view.isActive = isActive
        return view
    }
    func updateNSView(_ view: AttachmentView, context: Context) {
        view.isActive = isActive
        view.update(owner: owner, id: id, document: document, state: $state, generation: generation)
    }
    static func dismantleNSView(_ view: AttachmentView, coordinator: ()) { view.stop() }
    final class AttachmentView: NSView {
        let model: NotesModel
        private var owner: UUID
        private var id: UUID
        private var document: UUID
        private var state: Binding<NotesEditorConnection>
        private var generation: Int
        private weak var editor: NSTextView?
        private var pending: DispatchWorkItem?
        private var attempts = 0
        private var stopped = false
        var accessibilityName = "Notes"
        /// A kept-alive editor behind another tab is hidden: no drawing, no AX element,
        /// and no keyboard focus, so typing cannot land in an invisible note.
        var isActive = true { didSet { if oldValue != isActive { applyActive() } } }
        private func applyActive() {
            guard let editor else { return }
            editor.isHidden = !isActive
            if !isActive, let window = editor.window, window.firstResponder === editor {
                window.makeFirstResponder(nil)
            }
            window?.invalidateCursorRects(for: self)
        }
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard isActive, let editor, !editor.isHidden, editor.isEditable else { return nil }
            return super.hitTest(point)
        }
        override func mouseDown(with event: NSEvent) {
            guard isActive, let editor, !editor.isHidden, editor.isEditable,
                  let window, editor.window === window else {
                super.mouseDown(with: event)
                return
            }
            window.makeFirstResponder(editor)
            let end = (editor.string as NSString).length
            editor.setSelectedRange(NSRange(location: end, length: 0))
        }
        override func resetCursorRects() {
            if isActive, let editor, !editor.isHidden, editor.isEditable {
                addCursorRect(bounds, cursor: .iBeam)
            }
        }
        init(model: NotesModel, owner: UUID, id: UUID, document: UUID, state: Binding<NotesEditorConnection>, generation: Int) {
            self.model = model; self.owner = owner; self.id = id; self.document = document
            self.state = state; self.generation = generation
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { pending?.cancel(); pending = nil } else { connect() }
        }
        func update(owner: UUID, id: UUID, document: UUID, state: Binding<NotesEditorConnection>, generation: Int) {
            self.state = state
            if self.owner != owner || self.id != id || self.document != document || self.generation != generation {
                pending?.cancel(); pending = nil; attempts = 0; editor = nil
                self.owner = owner; self.id = id; self.document = document; self.generation = generation
            }
            connect()
        }
        func stop() { stopped = true; pending?.cancel(); pending = nil }
        func connect() {
            guard !stopped, window != nil, pending == nil, attempts < 8,
                  model.canAttach(owner: owner, id: id, document: document) else { return }
            if let editor, model.isAttached(to: editor, owner: owner, id: id, document: document), editor.window === window {
                editor.insertionPointColor = NotesEditorStyle.color(.accentDefault)
                return
            }
            let owner = owner, id = id, document = document, generation = generation
            let work = DispatchWorkItem { [weak self] in
                self?.tryConnection(owner: owner, id: id, document: document, generation: generation)
            }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (attempts == 0 ? 0 : 0.03), execute: work)
        }
        private func tryConnection(owner: UUID, id: UUID, document: UUID, generation: Int) {
            guard self.owner == owner, self.id == id, self.document == document, self.generation == generation else { return }
            pending = nil
            guard !stopped, window != nil, model.canAttach(owner: owner, id: id, document: document) else { return }
            attempts += 1
            var ancestor = superview
            while let view = ancestor {
                if let editor = Self.editor(in: view) {
                    do {
                        guard try model.attach(editor, owner: owner, id: id, document: document) else {
                            guard model.isCurrentPage(owner: owner, id: id, document: document) else { return }
                            editor.isEditable = false
                            state.wrappedValue = .failed("The editor is not ready. Try again.")
                            return
                        }
                        self.editor = editor
                        applyActive()
                        editor.setAccessibilityLabel(accessibilityName)
                        editor.setAccessibilityIdentifier(accessibilityName == "Document" ? "meeting-document-editor" : "meeting-notes-editor")
                        Self.disableSubstitutions(editor)
                        editor.insertionPointColor = NotesEditorStyle.color(.accentDefault)
                        editor.isEditable = model.canAttach(owner: owner, id: id, document: document)
                        if state.wrappedValue != .ready { state.wrappedValue = .ready }
                    } catch {
                        guard model.isCurrentPage(owner: owner, id: id, document: document) else { return }
                        editor.isEditable = false
                        state.wrappedValue = .failed(error.localizedDescription)
                    }
                    return
                }
                ancestor = view.superview
            }
            if attempts == 8 { state.wrappedValue = .failed("The editor is not ready. Try again.") }
            else { connect() }
        }
        private static func disableSubstitutions(_ editor: NSTextView) {
            editor.enabledTextCheckingTypes = 0
            editor.isContinuousSpellCheckingEnabled = false
            editor.isGrammarCheckingEnabled = false
            editor.isAutomaticSpellingCorrectionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticLinkDetectionEnabled = false
            editor.isAutomaticDataDetectionEnabled = false
            editor.isAutomaticTextCompletionEnabled = false
            editor.inlinePredictionType = .no
            editor.smartInsertDeleteEnabled = false
        }
        private static func editor(in view: NSView) -> NSTextView? {
            if let editor = view as? NSTextView, editor.delegate is NativeTextViewCoordinator { return editor }
            for child in view.subviews { if let editor = editor(in: child) { return editor } }
            return nil
        }
    }
}
