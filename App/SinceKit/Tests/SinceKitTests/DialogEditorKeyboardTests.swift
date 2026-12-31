import AppKit
import SwiftUI
import XCTest
@testable import WhisprAnalysis
@testable import WhisprMeetings
@testable import MeetKit

@MainActor @Observable private final class DialogEditorTestState {
    var editing = true
    var draft = "Initial description"
    var commits = 0
    var cancels = 0
    var commentDraft = "Draft comment"
    var commentFocused = false
    var commentSubmits: [String] = []
    var modalOpen = true
    var dialogDismisses = 0
    var dialogConfirms = 0
    var activeDialog: DialogKind?

    enum DialogKind: CaseIterable {
        case recordingDelete
        case meetingReset
        case documentDelete
        case spaceDelete
        case companyDelete
        case labelDelete
        case statusDelete
    }
}

@MainActor final class DialogEditorKeyboardTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func recordingSettings() -> RecordingSettings {
        let preferences = RecordingPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        return RecordingSettings(root: root, preferences: preferences,
                                 models: SpeechModels(inspect: { [] }, prepare: { _ in }))
    }

    private func drain(_ duration: TimeInterval = 0.08) { MeetUITestHelpers.drain(duration) }

    private func findSubview<T: NSView>(of type: T.Type, in view: NSView?) -> T? {
        MeetUITestHelpers.findSubview(of: type, in: view)
    }

    private func makeWindow<V: View>(rootView: V, width: CGFloat = 760, height: CGFloat = 520) -> (NSWindow, NSHostingView<V>) {
        MeetUITestHelpers.makeWindow(rootView: rootView, width: width, height: height)
    }

    private func tearDownWindow(_ window: NSWindow) { MeetUITestHelpers.tearDownWindow(window) }

    private func makeKeyDownEvent(
        keyCode: UInt16,
        characters: String,
        modifiers: NSEvent.ModifierFlags = [],
        isARepeat: Bool = false,
        window: NSWindow
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: isARepeat,
            keyCode: keyCode
        ))
    }

    /// Sends a keyDown event through NSApp.sendEvent so all local NSEvent monitors run.
    private func sendKeyDown(
        keyCode: UInt16,
        characters: String,
        modifiers: NSEvent.ModifierFlags = [],
        isARepeat: Bool = false,
        to window: NSWindow
    ) throws {
        let event = try makeKeyDownEvent(keyCode: keyCode, characters: characters, modifiers: modifiers, isARepeat: isARepeat, window: window)
        NSApp.sendEvent(event)
    }

    /// Dispatches a non-monitored keyDown event directly to the window (key equivalents first
    /// for command shortcuts, then window.sendEvent), matching active key-window routing in
    /// headless XCTest where NSApp.keyWindow is nil.
    private func sendWindowKeyDown(
        keyCode: UInt16,
        characters: String,
        modifiers: NSEvent.ModifierFlags = [],
        to window: NSWindow
    ) throws {
        let event = try makeKeyDownEvent(keyCode: keyCode, characters: characters, modifiers: modifiers, window: window)
        if event.modifierFlags.contains(.command), window.performKeyEquivalent(with: event) {
            return
        }
        window.sendEvent(event)
    }

    private func sendMouseDown(at point: NSPoint, to window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: point,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        NSApp.sendEvent(event)
    }

    // MARK: - Harnesses

    private struct RecordingErrorEditorHarness: View {
        @Bindable var state: DialogEditorTestState
        let controller: MeetingRecording
        var multiline = true

        var body: some View {
            ZStack {
                VStack(alignment: .leading) {
                    if state.editing {
                        MeetInPlaceTextEditor(
                            text: $state.draft,
                            style: multiline ? MeetType.docBody : MeetType.docTitle,
                            color: multiline ? .textBody : .textPrimary,
                            placeholder: multiline ? "Add a description…" : "Promise title",
                            multiline: multiline,
                            limit: PromiseLimit.description,
                            accessibilityName: multiline ? "Promise description" : "Promise title",
                            commit: {
                                state.commits += 1
                                state.editing = false
                            },
                            cancel: {
                                state.cancels += 1
                                state.editing = false
                                state.draft = "Initial description"
                            }
                        )
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .overlay {
                if let problem = controller.problem {
                    RecordingErrorDialog(controller: controller, message: problem) {}
                }
            }
            .frame(width: 720, height: 480)
        }
    }

    private struct CommentComposerDialogHarness: View {
        @Bindable var state: DialogEditorTestState
        let controller: MeetingRecording

        var body: some View {
            ZStack {
                VStack(alignment: .leading) {
                    MeetCommentField(
                        text: $state.commentDraft,
                        placeholder: "Leave a comment…",
                        accessibilityName: "Comment",
                        focused: $state.commentFocused,
                        submit: {
                            state.commentSubmits.append(state.commentDraft)
                            state.commentDraft = ""
                        }
                    )
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .overlay {
                if let problem = controller.problem {
                    RecordingErrorDialog(controller: controller, message: problem) {}
                }
            }
            .frame(width: 720, height: 480)
        }
    }

    private struct PromiseModalWithDialogHarness: View {
        @Bindable var state: DialogEditorTestState
        let controller: MeetingRecording

        var body: some View {
            ZStack {
                Color.clear
            }
            .overlay {
                if state.modalOpen {
                    MeetPromiseSheet(width: 600, top: 40, fill: .bgMain, dismiss: { state.modalOpen = false }) {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Spacer()
                                MeetPromiseIconButton(icon: .actionClose, size: MeetSize.controlSm, label: "Close") {
                                    state.modalOpen = false
                                }
                                .keyboardShortcut(.cancelAction)
                            }
                            if state.editing {
                                MeetInPlaceTextEditor(
                                    text: $state.draft,
                                    style: MeetType.docBody,
                                    color: .textBody,
                                    placeholder: "Add a description…",
                                    multiline: true,
                                    limit: PromiseLimit.description,
                                    accessibilityName: "Promise description",
                                    commit: {
                                        state.commits += 1
                                        state.editing = false
                                    },
                                    cancel: {
                                        state.cancels += 1
                                        state.editing = false
                                        state.draft = "Initial description"
                                    }
                                )
                            }
                        }
                        .padding(24)
                    }
                }
            }
            .overlay {
                if let problem = controller.problem {
                    RecordingErrorDialog(controller: controller, message: problem) {}
                }
            }
            .frame(width: 760, height: 520)
        }
    }

    private struct AllDialogsEditorHarness: View {
        @Bindable var state: DialogEditorTestState

        var body: some View {
            ZStack {
                VStack(alignment: .leading) {
                    if state.editing {
                        MeetInPlaceTextEditor(
                            text: $state.draft,
                            style: MeetType.docBody,
                            color: .textBody,
                            placeholder: "Add a description…",
                            multiline: true,
                            limit: PromiseLimit.description,
                            accessibilityName: "Promise description",
                            commit: {
                                state.commits += 1
                                state.editing = false
                            },
                            cancel: {
                                state.cancels += 1
                                state.editing = false
                                state.draft = "Initial description"
                            }
                        )
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .overlay {
                if let dialog = state.activeDialog {
                    dialogView(dialog)
                }
            }
            .frame(width: 720, height: 480)
        }

        @ViewBuilder
        private func dialogView(_ kind: DialogEditorTestState.DialogKind) -> some View {
            let cancel = {
                state.dialogDismisses += 1
                state.activeDialog = nil
            }
            let confirm = {
                state.dialogConfirms += 1
                state.activeDialog = nil
            }
            switch kind {
            case .recordingDelete:
                RecordingDeletionDialog(request: .recording(UUID(), linked: true), cancel: cancel, confirm: confirm)
            case .meetingReset:
                RecordingDeletionDialog(request: .reset, cancel: cancel, confirm: confirm)
            case .documentDelete:
                MeetDocumentDeleteOverlay(title: "Quarterly Plan", meetings: ["Team Sync"], cancel: cancel, delete: confirm)
            case .spaceDelete:
                MeetSpaceDeleteOverlay(name: "Operations", cancel: cancel, delete: confirm)
            case .companyDelete:
                MeetCompanyDeleteOverlay(name: "Quarry", domains: 1, cancel: cancel, delete: confirm)
            case .labelDelete:
                MeetLabelDeleteOverlay(name: "Partner", people: 2, cancel: cancel, delete: confirm)
            case .statusDelete:
                MeetPromiseStatusDeleteOverlay(
                    status: .inProgress,
                    count: 1,
                    others: PromiseStatus.defaults.filter { $0.id != PromiseStatus.inProgress.id },
                    cancel: cancel,
                    delete: { _ in confirm() }
                )
            }
        }
    }

    // MARK: - Tests

    /// Esc while RecordingErrorDialog is open over a focused
    /// promise description editor closes the dialog, preserves text, focus, and caret,
    /// and allows continued typing afterwards.
    func testEscapeClosesRecordingErrorDialogWithoutCancelingDescriptionEdit() throws {
        let db = try MeetDatabase(url: nil)
        let controller = MeetingRecording(database: db, settings: recordingSettings())
        let state = DialogEditorTestState()

        let (window, host) = makeWindow(rootView: RecordingErrorEditorHarness(state: state, controller: controller))
        defer { tearDownWindow(window) }

        let textView = try XCTUnwrap(findSubview(of: MeetInPlaceTextView.TextView.self, in: window.contentView))
        XCTAssertTrue(window.firstResponder === textView, "Editor should be first responder before dialog opens")

        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        textView.insertText(" with unsaved notes", replacementRange: textView.selectedRange())
        let expectedText = "Initial description with unsaved notes"
        XCTAssertEqual(state.draft, expectedText)
        let caret = NSRange(location: 19, length: 0)
        textView.setSelectedRange(caret)

        // Background recording error opens the dialog over the focused editor.
        controller.problem = "Couldn’t update the recording in Meet"
        host.layoutSubtreeIfNeeded()
        drain()

        try sendKeyDown(keyCode: 53, characters: "\u{1b}", to: window)
        drain()

        XCTAssertNil(controller.problem, "Esc should dismiss RecordingErrorDialog")
        XCTAssertTrue(state.editing, "Esc with dialog open must not cancel editing")
        XCTAssertEqual(state.cancels, 0, "Cancel callback must not fire")
        XCTAssertEqual(state.commits, 0, "Commit callback must not fire")
        XCTAssertEqual(state.draft, expectedText, "Unsaved text must remain intact")
        XCTAssertEqual(textView.string, expectedText)
        XCTAssertTrue(window.firstResponder === textView, "Editor must keep focus after dialog closes")
        XCTAssertEqual(textView.selectedRange(), caret, "Caret position must be preserved")

        // Continued editing after dialog closes inserts at the preserved caret position.
        textView.insertText(" (draft)", replacementRange: textView.selectedRange())
        XCTAssertEqual(state.draft, "Initial description (draft) with unsaved notes")
        XCTAssertEqual(textView.string, "Initial description (draft) with unsaved notes")
    }

    /// ⌘Return while a dialog is open does not commit/close the description editor
    /// and does not send a comment in the new-comment field.
    func testCommandReturnWithDialogOpenDoesNotCommitDescriptionOrSendComment() throws {
        let db = try MeetDatabase(url: nil)
        let controller = MeetingRecording(database: db, settings: recordingSettings())

        // 1. In-place description editor.
        let editState = DialogEditorTestState()
        let (editWindow, editHost) = makeWindow(rootView: RecordingErrorEditorHarness(state: editState, controller: controller))
        defer { tearDownWindow(editWindow) }

        let editor = try XCTUnwrap(findSubview(of: MeetInPlaceTextView.TextView.self, in: editWindow.contentView))
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        editor.insertText(" unsaved", replacementRange: editor.selectedRange())
        let caret = editor.selectedRange()

        controller.problem = "Couldn’t update the recording in Meet"
        editHost.layoutSubtreeIfNeeded()
        drain()

        for keyCode in [UInt16(36), UInt16(76)] {
            try sendKeyDown(keyCode: keyCode, characters: "\r", modifiers: .command, to: editWindow)
            drain()
            XCTAssertNotNil(controller.problem, "⌘Return must not dismiss dialog")
            XCTAssertTrue(editState.editing, "⌘Return with dialog open must not end editing")
            XCTAssertEqual(editState.commits, 0, "⌘Return with dialog open must not commit")
            XCTAssertEqual(editState.draft, "Initial description unsaved")
            XCTAssertEqual(editor.string, "Initial description unsaved")
            XCTAssertTrue(editWindow.firstResponder === editor)
            XCTAssertEqual(editor.selectedRange(), caret)
        }
        controller.problem = nil
        editHost.layoutSubtreeIfNeeded()
        drain()

        // 2. New comment composer field.
        let commentState = DialogEditorTestState()
        commentState.commentFocused = true
        let (commentWindow, commentHost) = makeWindow(rootView: CommentComposerDialogHarness(state: commentState, controller: controller))
        defer { tearDownWindow(commentWindow) }

        let commentView = try XCTUnwrap(findSubview(of: MeetCommentTextView.TextView.self, in: commentWindow.contentView))
        commentWindow.makeFirstResponder(commentView)
        drain()
        XCTAssertTrue(commentWindow.firstResponder === commentView)

        controller.problem = "Couldn’t update the recording in Meet"
        commentHost.layoutSubtreeIfNeeded()
        drain()

        try sendKeyDown(keyCode: 36, characters: "\r", modifiers: .command, to: commentWindow)
        drain()
        XCTAssertEqual(commentState.commentSubmits, [], "⌘Return with dialog open must not send comment")
        XCTAssertEqual(commentState.commentDraft, "Draft comment")
        XCTAssertEqual(commentView.string, "Draft comment")
        XCTAssertTrue(commentWindow.firstResponder === commentView)

        // Esc closes dialog and keeps comment field focused with its draft intact.
        try sendKeyDown(keyCode: 53, characters: "\u{1b}", to: commentWindow)
        drain()
        XCTAssertNil(controller.problem)
        XCTAssertEqual(commentState.commentDraft, "Draft comment")
        XCTAssertTrue(commentWindow.firstResponder === commentView)

        // After dialog closes, typing and ⌘Return work normally.
        commentView.setSelectedRange(NSRange(location: (commentView.string as NSString).length, length: 0))
        commentView.insertText(" ready", replacementRange: commentView.selectedRange())
        try sendKeyDown(keyCode: 36, characters: "\r", modifiers: .command, to: commentWindow)
        drain()
        XCTAssertEqual(commentState.commentSubmits, ["Draft comment ready"])
    }

    /// Without an open dialog, Esc cancels editing, ⌘Return saves description,
    /// Return saves title, and Esc in the comment field leaves the field.
    func testWithoutDialogEscapeCommandReturnAndReturnWorkAsBefore() throws {
        let db = try MeetDatabase(url: nil)
        let controller = MeetingRecording(database: db, settings: recordingSettings())

        // Description: Esc cancels.
        let cancelState = DialogEditorTestState()
        let (cancelWindow, _) = makeWindow(rootView: RecordingErrorEditorHarness(state: cancelState, controller: controller, multiline: true))
        defer { tearDownWindow(cancelWindow) }
        let cancelEditor = try XCTUnwrap(findSubview(of: MeetInPlaceTextView.TextView.self, in: cancelWindow.contentView))
        cancelEditor.insertText("!", replacementRange: NSRange(location: 0, length: 0))
        try sendKeyDown(keyCode: 53, characters: "\u{1b}", to: cancelWindow)
        drain()
        XCTAssertFalse(cancelState.editing)
        XCTAssertEqual(cancelState.cancels, 1)
        XCTAssertEqual(cancelState.commits, 0)

        // Description: ⌘Return commits.
        let commitState = DialogEditorTestState()
        let (commitWindow, _) = makeWindow(rootView: RecordingErrorEditorHarness(state: commitState, controller: controller, multiline: true))
        defer { tearDownWindow(commitWindow) }
        let commitEditor = try XCTUnwrap(findSubview(of: MeetInPlaceTextView.TextView.self, in: commitWindow.contentView))
        commitEditor.setSelectedRange(NSRange(location: (commitEditor.string as NSString).length, length: 0))
        commitEditor.insertText(" saved", replacementRange: commitEditor.selectedRange())
        try sendKeyDown(keyCode: 36, characters: "\r", modifiers: .command, to: commitWindow)
        drain()
        XCTAssertFalse(commitState.editing)
        XCTAssertEqual(commitState.commits, 1)
        XCTAssertEqual(commitState.draft, "Initial description saved")

        // Title (single-line): Return commits.
        let titleState = DialogEditorTestState()
        titleState.draft = "Original title"
        let (titleWindow, _) = makeWindow(rootView: RecordingErrorEditorHarness(state: titleState, controller: controller, multiline: false))
        defer { tearDownWindow(titleWindow) }
        let titleEditor = try XCTUnwrap(findSubview(of: MeetInPlaceTextView.TextView.self, in: titleWindow.contentView))
        titleEditor.setSelectedRange(NSRange(location: (titleEditor.string as NSString).length, length: 0))
        titleEditor.insertText(" updated", replacementRange: titleEditor.selectedRange())
        try sendWindowKeyDown(keyCode: 36, characters: "\r", to: titleWindow)
        drain()
        XCTAssertFalse(titleState.editing)
        XCTAssertEqual(titleState.commits, 1)
        XCTAssertEqual(titleState.draft, "Original title updated")

        // Comment field: Esc resigns focus without dialog.
        let commentState = DialogEditorTestState()
        commentState.commentFocused = true
        let (commentWindow, _) = makeWindow(rootView: CommentComposerDialogHarness(state: commentState, controller: controller))
        defer { tearDownWindow(commentWindow) }
        let commentView = try XCTUnwrap(findSubview(of: MeetCommentTextView.TextView.self, in: commentWindow.contentView))
        commentWindow.makeFirstResponder(commentView)
        drain()
        try sendKeyDown(keyCode: 53, characters: "\u{1b}", to: commentWindow)
        drain()
        XCTAssertFalse(commentWindow.firstResponder === commentView)
        XCTAssertEqual(commentState.commentDraft, "Draft comment")
    }

    /// Contract: inside the promise modal window, Esc with a dialog open closes only the
    /// dialog (keeping both the modal and edit open); without a dialog, Esc cancels only
    /// the edit (keeping the promise modal open).
    func testPromiseModalEditingWithAndWithoutRecordingErrorDialog() throws {
        let db = try MeetDatabase(url: nil)
        let controller = MeetingRecording(database: db, settings: recordingSettings())
        let state = DialogEditorTestState()

        let (window, host) = makeWindow(rootView: PromiseModalWithDialogHarness(state: state, controller: controller))
        defer { tearDownWindow(window) }

        let editor = try XCTUnwrap(findSubview(of: MeetInPlaceTextView.TextView.self, in: window.contentView))
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        editor.insertText(" in modal", replacementRange: editor.selectedRange())
        XCTAssertTrue(window.firstResponder === editor)

        controller.problem = "Couldn’t update the recording in Meet"
        host.layoutSubtreeIfNeeded()
        drain()

        // First Esc closes only RecordingErrorDialog; promise modal and editor stay open.
        try sendKeyDown(keyCode: 53, characters: "\u{1b}", to: window)
        drain()
        XCTAssertNil(controller.problem)
        XCTAssertTrue(state.modalOpen, "Esc for dialog must not close the promise modal")
        XCTAssertTrue(state.editing)
        XCTAssertEqual(state.draft, "Initial description in modal")
        XCTAssertTrue(window.firstResponder === editor)

        // Second Esc (no dialog) cancels editing and keeps the promise modal open.
        try sendKeyDown(keyCode: 53, characters: "\u{1b}", to: window)
        drain()
        XCTAssertFalse(state.editing)
        XCTAssertEqual(state.cancels, 1)
        XCTAssertTrue(state.modalOpen, "Esc canceling an edit must not close the promise modal")

        // Third Esc closes the promise modal itself.
        try sendWindowKeyDown(keyCode: 53, characters: "\u{1b}", to: window)
        drain()
        XCTAssertFalse(state.modalOpen, "Second Esc after editing ends must close the promise modal")
    }

    /// Every other in-window MeetDialog (recording delete, meeting reset, document delete,
    /// space delete, company delete, label delete, status delete) closes on Esc without
    /// canceling or modifying the underlying editor, ignores ⌘Return, and still supports ⌘⌫.
    func testAllInWindowMeetDialogsCloseOnEscapeWithoutTouchingEditor() throws {
        let state = DialogEditorTestState()
        let (window, host) = makeWindow(rootView: AllDialogsEditorHarness(state: state))
        defer { tearDownWindow(window) }

        let editor = try XCTUnwrap(findSubview(of: MeetInPlaceTextView.TextView.self, in: window.contentView))
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        editor.insertText(" kept across dialogs", replacementRange: editor.selectedRange())
        let expectedText = "Initial description kept across dialogs"
        let caret = NSRange(location: 12, length: 0)
        editor.setSelectedRange(caret)

        for kind in DialogEditorTestState.DialogKind.allCases {
            state.activeDialog = kind
            host.layoutSubtreeIfNeeded()
            drain()

            // ⌘Return does not save or close editor.
            try sendKeyDown(keyCode: 36, characters: "\r", modifiers: .command, to: window)
            drain()
            XCTAssertEqual(state.activeDialog, kind, "⌘Return must not dismiss \(kind)")
            XCTAssertEqual(state.commits, 0, "⌘Return must not commit under \(kind)")

            // Esc closes dialog without canceling edit or losing text/caret/focus.
            let before = state.dialogDismisses
            try sendKeyDown(keyCode: 53, characters: "\u{1b}", to: window)
            drain()
            XCTAssertNil(state.activeDialog, "Esc must dismiss \(kind)")
            XCTAssertEqual(state.dialogDismisses - before, 1, "Esc must fire cancel action once for \(kind)")
            XCTAssertEqual(state.dialogConfirms, 0, "Esc must not confirm \(kind)")
            XCTAssertTrue(state.editing, "Edit must stay active after \(kind)")
            XCTAssertEqual(state.cancels, 0, "Cancel must not fire for \(kind)")
            XCTAssertEqual(state.draft, expectedText, "Draft must survive \(kind)")
            XCTAssertEqual(editor.string, expectedText, "Text view string must survive \(kind)")
            XCTAssertTrue(window.firstResponder === editor, "Focus must survive \(kind)")
            XCTAssertEqual(editor.selectedRange(), caret, "Caret must survive \(kind)")
        }

        // Verify Return does not confirm deletion, while ⌘⌫ still confirms a MeetConfirmDialog.
        state.activeDialog = .spaceDelete
        host.layoutSubtreeIfNeeded()
        drain()
        try sendWindowKeyDown(keyCode: 36, characters: "\r", to: window)
        drain()
        XCTAssertEqual(state.activeDialog, .spaceDelete, "Return must not confirm delete dialog")
        XCTAssertEqual(state.dialogConfirms, 0)
        try sendWindowKeyDown(keyCode: 51, characters: "\u{8}", modifiers: .command, to: window)
        drain()
        XCTAssertNil(state.activeDialog, "⌘⌫ must confirm delete dialog")
        XCTAssertEqual(state.dialogConfirms, 1)
    }

    /// Standalone RecordingQuitPanel over the Meet window closes on Esc (whether
    /// dispatched to the quit panel or to the host window) without losing unsaved text,
    /// focus, or caret in the underlying editor.
    func testRecordingQuitPanelEscapeAndCommandReturnPreserveEditor() throws {
        let state = DialogEditorTestState()
        let db = try MeetDatabase(url: nil)
        let controller = MeetingRecording(database: db, settings: recordingSettings())
        let (window, _) = makeWindow(rootView: RecordingErrorEditorHarness(state: state, controller: controller))
        defer { tearDownWindow(window) }

        let editor = try XCTUnwrap(findSubview(of: MeetInPlaceTextView.TextView.self, in: window.contentView))
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        editor.insertText(" before quit prompt", replacementRange: editor.selectedRange())
        let expectedText = "Initial description before quit prompt"
        let caret = NSRange(location: 10, length: 0)
        editor.setSelectedRange(caret)

        let quitController = RecordingQuitPanelController(
            mainWindow: { window },
            activateApp: {}
        )
        defer { quitController.dismiss() }

        var cancelled = 0
        var confirmed = 0

        // Case 1: Esc delivered to the quit panel itself.
        quitController.present(
            onCancel: { cancelled += 1; quitController.dismiss() },
            onConfirm: { confirmed += 1; quitController.dismiss() }
        )
        drain()
        let panel = try XCTUnwrap(quitController.panel)
        XCTAssertTrue(panel.isVisible)

        // ⌘Return on the quit panel does not commit the editor underneath.
        try sendKeyDown(keyCode: 36, characters: "\r", modifiers: .command, to: panel)
        drain()
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(state.commits, 0)

        try sendKeyDown(keyCode: 53, characters: "\u{1b}", to: panel)
        drain()
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(confirmed, 0)
        XCTAssertTrue(state.editing)
        XCTAssertEqual(state.cancels, 0)
        XCTAssertEqual(state.draft, expectedText)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange(), caret)

        // Case 2: Esc and ⌘Return delivered to the host window while quit panel covers it.
        quitController.present(
            onCancel: { cancelled += 1; quitController.dismiss() },
            onConfirm: { confirmed += 1; quitController.dismiss() }
        )
        drain()
        XCTAssertTrue(panel.isVisible)

        try sendKeyDown(keyCode: 36, characters: "\r", modifiers: .command, to: window)
        drain()
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(state.commits, 0)

        try sendKeyDown(keyCode: 53, characters: "\u{1b}", to: window)
        drain()
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(cancelled, 2)
        XCTAssertEqual(confirmed, 0)
        XCTAssertTrue(state.editing)
        XCTAssertEqual(state.cancels, 0)
        XCTAssertEqual(state.draft, expectedText)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange(), caret)

        // Continued editing after quit panel closes.
        editor.insertText("!", replacementRange: editor.selectedRange())
        XCTAssertEqual(state.draft, "Initial de!scription before quit prompt")
    }

    /// Contract: Active IME composition (marked text) owns Esc even when a dialog is open;
    /// once composition ends, Esc dismisses the dialog.
    func testEscapeDuringIMECompositionDoesNotDismissDialogOrCancelEdit() throws {
        let db = try MeetDatabase(url: nil)
        let controller = MeetingRecording(database: db, settings: recordingSettings())
        let state = DialogEditorTestState()

        let (window, host) = makeWindow(rootView: RecordingErrorEditorHarness(state: state, controller: controller))
        defer { tearDownWindow(window) }

        let editor = try XCTUnwrap(findSubview(of: MeetInPlaceTextView.TextView.self, in: window.contentView))
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())

        controller.problem = "Couldn’t update the recording in Meet"
        host.layoutSubtreeIfNeeded()
        drain()

        // While marked text is active, neither the dialog nor the editor steals Esc;
        // MeetOpenDialogs routes Esc straight to the first responder and consumes it
        // so the dialog's .cancelAction shortcut cannot fire ahead of IME.
        let imeEscape = try makeKeyDownEvent(keyCode: 53, characters: "\u{1b}", window: window)
        XCTAssertNil(MeetOpenDialogs.handleKeyDown(imeEscape), "Esc during IME must be consumed by responder routing")
        try sendKeyDown(keyCode: 53, characters: "\u{1b}", to: window)
        drain()
        XCTAssertNotNil(controller.problem, "Esc while IME has marked text must not close dialog")
        XCTAssertTrue(state.editing, "Esc while IME has marked text must not cancel editing")
        XCTAssertEqual(state.cancels, 0)

        // After composition finishes, Esc closes the dialog while preserving the edit.
        editor.unmarkText()
        XCTAssertFalse(editor.hasMarkedText())
        try sendKeyDown(keyCode: 53, characters: "\u{1b}", to: window)
        drain()
        XCTAssertNil(controller.problem, "Esc after IME finishes must close dialog")
        XCTAssertTrue(state.editing)
        XCTAssertEqual(state.cancels, 0)
        XCTAssertTrue(window.firstResponder === editor)
    }

    /// Defense-in-depth: direct AppKit cancelOperation(_:) dispatch while a dialog is open
    /// dismisses the dialog instead of canceling the in-place editor or comment field.
    func testDirectCancelOperationDismissesDialogInsteadOfEditor() throws {
        let db = try MeetDatabase(url: nil)
        let controller = MeetingRecording(database: db, settings: recordingSettings())
        let state = DialogEditorTestState()

        let (window, host) = makeWindow(rootView: RecordingErrorEditorHarness(state: state, controller: controller))
        defer { tearDownWindow(window) }

        let editor = try XCTUnwrap(findSubview(of: MeetInPlaceTextView.TextView.self, in: window.contentView))
        controller.problem = "Couldn’t update the recording in Meet"
        host.layoutSubtreeIfNeeded()
        drain()

        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        drain()
        XCTAssertNil(controller.problem)
        XCTAssertTrue(state.editing)
        XCTAssertEqual(state.cancels, 0)
        XCTAssertTrue(window.firstResponder === editor)

        // Same defense-in-depth for MeetCommentTextView.
        let commentState = DialogEditorTestState()
        commentState.commentFocused = true
        let (commentWindow, commentHost) = makeWindow(rootView: CommentComposerDialogHarness(state: commentState, controller: controller))
        defer { tearDownWindow(commentWindow) }
        let commentView = try XCTUnwrap(findSubview(of: MeetCommentTextView.TextView.self, in: commentWindow.contentView))
        commentWindow.makeFirstResponder(commentView)
        drain()
        controller.problem = "Couldn’t update the recording in Meet"
        commentHost.layoutSubtreeIfNeeded()
        drain()
        commentView.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        drain()
        XCTAssertNil(controller.problem)
        XCTAssertTrue(commentWindow.firstResponder === commentView)
        XCTAssertEqual(commentState.commentDraft, "Draft comment")
    }

    /// Contract: clicking outside the editor (such as on the dialog scrim or a button)
    /// continues to commit the in-place edit.
    func testClickOutsideEditorWhileDialogOpenStillCommitsEdit() throws {
        let db = try MeetDatabase(url: nil)
        let controller = MeetingRecording(database: db, settings: recordingSettings())
        let state = DialogEditorTestState()

        let (window, host) = makeWindow(rootView: RecordingErrorEditorHarness(state: state, controller: controller))
        defer { tearDownWindow(window) }

        let editor = try XCTUnwrap(findSubview(of: MeetInPlaceTextView.TextView.self, in: window.contentView))
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        editor.insertText(" committed by click", replacementRange: editor.selectedRange())

        controller.problem = "Couldn’t update the recording in Meet"
        host.layoutSubtreeIfNeeded()
        drain()

        // Click at the bottom-right corner, well outside the top-left editor bounds.
        try sendMouseDown(at: NSPoint(x: 680, y: 40), to: window)
        drain()

        XCTAssertEqual(state.commits, 1)
        XCTAssertEqual(state.cancels, 0)
        XCTAssertFalse(state.editing)
        XCTAssertEqual(state.draft, "Initial description committed by click")
    }

    // MARK: - Dialog keyboard isolation, primary Return, and Search blocking

    func testRecordingErrorDialogBlocksEditingKeysAndReturnActivatesOKOrRetryOnce() throws {
        let db = try MeetDatabase(url: nil)
        let controller = MeetingRecording(database: db, settings: recordingSettings())

        // 1) Over in-place promise description editor (OK primary action).
        let editState = DialogEditorTestState()
        let (window, host) = makeWindow(rootView: RecordingErrorEditorHarness(state: editState, controller: controller))
        defer { tearDownWindow(window) }

        let editor = try XCTUnwrap(findSubview(of: MeetInPlaceTextView.TextView.self, in: window.contentView))
        let expectedText = "Initial description"
        let caret = NSRange(location: 7, length: 0)
        editor.setSelectedRange(caret)

        controller.problem = "Couldn’t update the recording in Meet"
        host.layoutSubtreeIfNeeded()
        drain()

        // Letters, digits, space, Backspace, ⌘V, ⌘X, ⌘⌫ (and Cyrillic layout equivalents) are blocked.
        let blockedEvents: [(UInt16, String, NSEvent.ModifierFlags)] = [
            (0, "a", []), (23, "5", []), (49, " ", []), (51, "\u{8}", []),
            (9, "v", .command), (7, "x", .command), (9, "м", .command), (7, "ч", .command), (51, "\u{8}", .command),
            (6, "z", .command), (6, "z", [.command, .shift]), (0, "a", .command), (8, "c", .command),
            (123, "\u{F702}", .command), (124, "\u{F703}", .command), (126, "\u{F700}", .command),
            (123, "\u{F702}", [.command, .shift]), (11, "b", .command), (2, "d", .command)
        ]
        for (keyCode, chars, mods) in blockedEvents {
            let probe = try makeKeyDownEvent(keyCode: keyCode, characters: chars, modifiers: mods, window: window)
            XCTAssertNil(MeetOpenDialogs.handleKeyDown(probe), "Must block keyCode=\(keyCode) chars=\(chars) mods=\(mods)")
            try sendKeyDown(keyCode: keyCode, characters: chars, modifiers: mods, to: window)
            drain(0.01)
            XCTAssertEqual(editState.draft, expectedText)
            XCTAssertEqual(editor.string, expectedText)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(editor.selectedRange(), caret)
            XCTAssertNotNil(controller.problem)
        }

        // App and window commands remain unblocked, including Russian layout.
        let allowedCommands: [(UInt16, String, NSEvent.ModifierFlags)] = [
            (43, ",", .command), (12, "q", .command), (13, "w", .command), (4, "h", .command),
            (4, "h", [.command, .option]), (46, "m", .command), (50, "`", .command),
            (3, "f", [.command, .control]), (12, "й", .command), (13, "ц", .command),
            (4, "р", .command), (46, "ь", .command)
        ]
        for (keyCode, chars, mods) in allowedCommands {
            XCTAssertNotNil(MeetOpenDialogs.handleKeyDown(try makeKeyDownEvent(keyCode: keyCode, characters: chars, modifiers: mods, window: window)),
                            "Allowed command keyCode=\(keyCode) chars=\(chars) mods=\(mods) must pass")
        }

        // Repeating Return held from before dialog appeared does not dismiss or edit.
        try sendKeyDown(keyCode: 36, characters: "\r", isARepeat: true, to: window)
        drain(0.02)
        XCTAssertNotNil(controller.problem, "Held Return repeat must not activate primary button")
        XCTAssertEqual(editState.draft, expectedText)

        // Active IME composition owns Esc and Return only; letters, space, and Backspace stay blocked.
        editor.setMarkedText("ka", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        let markedText = editor.string
        for (keyCode, chars) in [(UInt16(0), "a"), (UInt16(49), " "), (UInt16(51), "\u{8}")] {
            XCTAssertNil(MeetOpenDialogs.handleKeyDown(try makeKeyDownEvent(keyCode: keyCode, characters: chars, window: window)),
                         "IME composition must not pass keyCode=\(keyCode) to editor under dialog")
            try sendKeyDown(keyCode: keyCode, characters: chars, to: window)
            drain(0.01)
            XCTAssertTrue(editor.hasMarkedText())
            XCTAssertEqual(editor.string, markedText)
        }
        let imeReturn = try makeKeyDownEvent(keyCode: 36, characters: "\r", window: window)
        XCTAssertNotNil(MeetOpenDialogs.handleKeyDown(imeReturn), "Return during IME must pass to IME")
        XCTAssertNotNil(controller.problem)
        editor.unmarkText()
        editState.draft = expectedText
        editor.string = expectedText
        editor.setSelectedRange(caret)

        // Fresh Return activates OK once and leaves editor text, focus, and caret intact.
        try sendKeyDown(keyCode: 36, characters: "\r", to: window)
        drain()
        XCTAssertNil(controller.problem, "Return must activate OK on RecordingErrorDialog")
        XCTAssertEqual(editState.draft, expectedText)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange(), caret)

        // Typing immediately resumes at the preserved caret after Return closes the dialog.
        editor.insertText(" edited", replacementRange: editor.selectedRange())
        XCTAssertEqual(editState.draft, "Initial edited description")

        // 2) Over new comment composer: editing keys blocked and keypad Enter triggers Retry once.
        let commentState = DialogEditorTestState()
        commentState.commentFocused = true
        var retries = 0
        var dismisses = 0
        let (commentWindow, _) = makeWindow(rootView: ZStack {
            MeetCommentField(text: Bindable(commentState).commentDraft, placeholder: "Leave a comment…",
                             accessibilityName: "Comment", focused: Bindable(commentState).commentFocused,
                             submit: { commentState.commentSubmits.append(commentState.commentDraft) })
                .padding(24)
        }.overlay {
            RecordingErrorDialog(message: "Failed", retry: { retries += 1 }, openSettings: {}, dismiss: { dismisses += 1 })
        }.frame(width: 720, height: 480))
        defer { tearDownWindow(commentWindow) }

        let commentView = try XCTUnwrap(findSubview(of: MeetCommentTextView.TextView.self, in: commentWindow.contentView))
        commentWindow.makeFirstResponder(commentView)
        let commentCaret = NSRange(location: 5, length: 0)
        commentView.setSelectedRange(commentCaret)
        drain()

        for (keyCode, chars, mods) in blockedEvents {
            try sendKeyDown(keyCode: keyCode, characters: chars, modifiers: mods, to: commentWindow)
            drain(0.01)
            XCTAssertEqual(commentState.commentDraft, "Draft comment")
            XCTAssertEqual(commentView.string, "Draft comment")
            XCTAssertTrue(commentWindow.firstResponder === commentView)
            XCTAssertEqual(commentView.selectedRange(), commentCaret)
        }

        // Keypad Enter activates Retry once (not OK).
        try sendKeyDown(keyCode: 76, characters: "\u{3}", to: commentWindow)
        drain()
        XCTAssertEqual(retries, 1, "Enter must invoke Retry once when Retry is present")
        XCTAssertEqual(dismisses, 0, "Enter must invoke Retry instead of OK when Retry is present")
        XCTAssertEqual(commentState.commentDraft, "Draft comment")
        XCTAssertTrue(commentWindow.firstResponder === commentView)
        XCTAssertEqual(commentView.selectedRange(), commentCaret)

        // Space passes through when a button inside the dialog has keyboard focus.
        let focusTracker = MeetDialogFocusTracker()
        let focusOwner = NSObject()
        let focusID = UUID()
        MeetOpenDialogs.register(owner: focusOwner, in: commentWindow, dismiss: {}, focusTracker: focusTracker)
        defer { MeetOpenDialogs.unregister(owner: focusOwner) }
        let spaceEvent = try makeKeyDownEvent(keyCode: 49, characters: " ", window: commentWindow)
        XCTAssertNil(MeetOpenDialogs.handleKeyDown(spaceEvent), "Space is blocked while editor underneath is focused")
        focusTracker.setFocused(true, id: focusID)
        XCTAssertNotNil(MeetOpenDialogs.handleKeyDown(spaceEvent), "Space activates a keyboard-focused dialog button")
        focusTracker.setFocused(false, id: focusID)
        XCTAssertNil(MeetOpenDialogs.handleKeyDown(spaceEvent))
    }

    func testEveryDeleteDialogIgnoresReturnAndEnterWhileCommandDeleteConfirms() throws {
        let state = DialogEditorTestState()
        let (window, host) = makeWindow(rootView: AllDialogsEditorHarness(state: state))
        defer { tearDownWindow(window) }

        let editor = try XCTUnwrap(findSubview(of: MeetInPlaceTextView.TextView.self, in: window.contentView))
        let caret = NSRange(location: 5, length: 0)
        editor.setSelectedRange(caret)

        for kind in DialogEditorTestState.DialogKind.allCases {
            state.activeDialog = kind
            host.layoutSubtreeIfNeeded()
            drain()

            let confirmsBefore = state.dialogConfirms
            for (keyCode, chars) in [(UInt16(36), "\r"), (UInt16(76), "\u{3}")] {
                try sendKeyDown(keyCode: keyCode, characters: chars, to: window)
                drain(0.02)
                XCTAssertEqual(state.activeDialog, kind, "Return/Enter must not close \(kind)")
                XCTAssertEqual(state.dialogConfirms, confirmsBefore, "Return/Enter must not confirm \(kind)")
                XCTAssertEqual(state.draft, "Initial description")
                XCTAssertEqual(editor.selectedRange(), caret)
            }

            try sendKeyDown(keyCode: 51, characters: "\u{8}", modifiers: .command, to: window)
            drain()
            XCTAssertNil(state.activeDialog, "⌘⌫ must close \(kind)")
            XCTAssertEqual(state.dialogConfirms, confirmsBefore + 1, "⌘⌫ must confirm \(kind)")
        }
    }

    func testRecordingQuitDialogIgnoresReturnEnterAndCommandDelete() throws {
        let state = DialogEditorTestState()
        let db = try MeetDatabase(url: nil)
        let controller = MeetingRecording(database: db, settings: recordingSettings())
        let (window, _) = makeWindow(rootView: RecordingErrorEditorHarness(state: state, controller: controller))
        defer { tearDownWindow(window) }

        let quitController = RecordingQuitPanelController(mainWindow: { window }, activateApp: {})
        defer { quitController.dismiss() }

        var cancelled = 0
        var confirmed = 0
        quitController.present(
            onCancel: { cancelled += 1; quitController.dismiss() },
            onConfirm: { confirmed += 1; quitController.dismiss() }
        )
        drain()
        let panel = try XCTUnwrap(quitController.panel)

        for target in [panel, window] {
            for (keyCode, chars, mods) in [(UInt16(36), "\r", NSEvent.ModifierFlags()),
                                           (UInt16(76), "\u{3}", NSEvent.ModifierFlags()),
                                           (UInt16(51), "\u{8}", NSEvent.ModifierFlags.command)] {
                try sendKeyDown(keyCode: keyCode, characters: chars, modifiers: mods, to: target)
                drain(0.02)
                XCTAssertTrue(panel.isVisible, "Return/Enter/⌘⌫ must not close quit prompt")
                XCTAssertEqual(confirmed, 0, "Return/Enter/⌘⌫ must never confirm quit")
                XCTAssertEqual(cancelled, 0)
            }
        }
        XCTAssertEqual(state.draft, "Initial description")

        // Closed-window (standalone panel) mode also ignores Return and Enter.
        quitController.dismiss()
        let standalone = RecordingQuitPanelController(mainWindow: { nil }, activateApp: {})
        defer { standalone.dismiss() }
        standalone.present(onCancel: { cancelled += 1; standalone.dismiss() }, onConfirm: { confirmed += 1; standalone.dismiss() })
        drain()
        let standalonePanel = try XCTUnwrap(standalone.panel)
        try sendKeyDown(keyCode: 36, characters: "\r", to: standalonePanel)
        try sendKeyDown(keyCode: 76, characters: "\u{3}", to: standalonePanel)
        drain(0.02)
        XCTAssertTrue(standalonePanel.isVisible)
        XCTAssertEqual(confirmed, 0)
    }

    func testSearchCannotOpenOrToggleWhileDialogOpenAndWorksAfterClose() throws {
        let db = try MeetDatabase(url: nil)
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(Date()))
        let controller = MeetingRecording(database: db, settings: recordingSettings())
        let state = DialogEditorTestState()
        let (window, host) = makeWindow(rootView: RecordingErrorEditorHarness(state: state, controller: controller))
        defer { tearDownWindow(window) }

        XCTAssertTrue(model.canSearch)

        controller.problem = "Couldn’t update the recording in Meet"
        host.layoutSubtreeIfNeeded()
        drain()

        XCTAssertFalse(model.canSearch, "Search must be disabled while a dialog is open")
        XCTAssertNil(MeetOpenDialogs.handleKeyDown(try makeKeyDownEvent(keyCode: 40, characters: "k", modifiers: .command, window: window)),
                     "⌘K must be consumed while a dialog is open")
        XCTAssertNil(MeetOpenDialogs.handleKeyDown(try makeKeyDownEvent(keyCode: 40, characters: "л", modifiers: .command, window: window)),
                     "Russian layout ⌘K must be consumed while a dialog is open")
        model.openSearch()
        model.toggleSearch()
        drain()
        XCTAssertFalse(model.searchPresented, "Search must not open while a dialog is open")

        // Close dialog: Search opens normally again.
        try sendKeyDown(keyCode: 53, characters: "\u{1b}", to: window)
        drain()
        XCTAssertNil(controller.problem)
        XCTAssertTrue(model.canSearch)
        model.toggleSearch()
        drain()
        XCTAssertTrue(model.searchPresented, "Search must open once the dialog closes")

        // If a dialog opens over an already-open Search, ⌘K / Search command must not close Search.
        controller.problem = "Couldn’t update the recording in Meet"
        host.layoutSubtreeIfNeeded()
        drain()
        XCTAssertFalse(model.canSearch)
        XCTAssertNil(MeetOpenDialogs.handleKeyDown(try makeKeyDownEvent(keyCode: 40, characters: "k", modifiers: .command, window: window)))
        model.toggleSearch()
        drain()
        XCTAssertTrue(model.searchPresented, "⌘K while dialog is over open Search must not close Search")

        controller.problem = nil
        host.layoutSubtreeIfNeeded()
        drain()
        XCTAssertTrue(model.canSearch)
        model.toggleSearch()
        drain()
        XCTAssertFalse(model.searchPresented)
    }

    func testDeleteStatusDialogSpaceSelectsFocusedStatusAndIgnoresEditorFocus() throws {
        let state = DialogEditorTestState(), others = PromiseStatus.defaults.filter { $0.id != PromiseStatus.inProgress.id }
        var deletedTarget: PromiseStatus?
        let focusTracker = MeetDialogFocusTracker()
        let (window, _) = makeWindow(rootView: ZStack {
            MeetInPlaceTextEditor(text: Bindable(state).draft, style: MeetType.docBody, color: .textBody, multiline: true, commit: {}, cancel: {}).padding(24)
        }.overlay {
            MeetPromiseStatusDeleteOverlay(status: .inProgress, count: 2, others: others, delete: { deletedTarget = $0 }).environment(\.meetDialogFocus, focusTracker)
        }.frame(width: 720, height: 480))
        defer { tearDownWindow(window) }
        let editor = try XCTUnwrap(findSubview(of: MeetInPlaceTextView.TextView.self, in: window.contentView))
        XCTAssertNil(MeetOpenDialogs.handleKeyDown(try makeKeyDownEvent(keyCode: 49, characters: " ", window: window)))
        try sendKeyDown(keyCode: 49, characters: " ", to: window); drain(0.02)
        XCTAssertEqual(editor.string, "Initial description"); XCTAssertNil(deletedTarget)

        let (window2, _) = makeWindow(rootView: MeetPromiseStatusDeleteOverlay(
            status: .inProgress, count: 2, others: others, delete: { deletedTarget = $0 }
        ).environment(\.meetDialogFocus, focusTracker).frame(width: 720, height: 480))
        defer { tearDownWindow(window2) }
        for _ in 0..<(try XCTUnwrap(others.firstIndex { $0.id == PromiseStatus.done.id })) { window2.selectNextKeyView(nil); drain(0.02) }
        XCTAssertTrue(focusTracker.hasFocusedControl)
        let space = try makeKeyDownEvent(keyCode: 49, characters: " ", window: window2)
        XCTAssertNotNil(MeetOpenDialogs.handleKeyDown(space))
        window2.sendEvent(space); drain()
        try sendKeyDown(keyCode: 51, characters: "\u{8}", modifiers: .command, to: window2); drain()
        XCTAssertEqual(deletedTarget?.id, PromiseStatus.done.id)
    }

    func testSheetUndoAndMeetingTitleSaveOnSheetOpen() throws {
        let state = DialogEditorTestState(), db = try MeetDatabase(url: nil)
        let (modalWin, _) = makeWindow(rootView: PromiseModalWithDialogHarness(state: state, controller: MeetingRecording(database: db, settings: recordingSettings())))
        defer { tearDownWindow(modalWin) }
        let modalEditor = try XCTUnwrap(findSubview(of: MeetInPlaceTextView.TextView.self, in: modalWin.contentView))
        modalEditor.undoManager?.beginUndoGrouping()
        modalEditor.insertText(" extra", replacementRange: NSRange(location: (modalEditor.string as NSString).length, length: 0))
        modalEditor.undoManager?.endUndoGrouping()
        XCTAssertNotNil(MeetOpenDialogs.handleKeyDown(try makeKeyDownEvent(keyCode: 6, characters: "z", modifiers: .command, window: modalWin)))
        modalEditor.undoManager?.undo(); XCTAssertEqual(state.draft, "Initial description")

        let promises = PromisesPreview.model(); promises.startNew()
        let (newWin, _) = makeWindow(rootView: NewPromiseSheet(promises: promises).frame(width: 840, height: 520), width: 840, height: 520)
        defer { tearDownWindow(newWin) }
        let titleField = try XCTUnwrap(findSubview(of: NSTextField.self, in: newWin.contentView))
        newWin.makeFirstResponder(titleField); drain(0.02)
        let fieldEditor = try XCTUnwrap(titleField.currentEditor() as? NSTextView)
        fieldEditor.undoManager?.beginUndoGrouping()
        fieldEditor.insertText("Send contract", replacementRange: NSRange(location: 0, length: 0))
        fieldEditor.undoManager?.endUndoGrouping()
        XCTAssertNotNil(MeetOpenDialogs.handleKeyDown(try makeKeyDownEvent(keyCode: 6, characters: "z", modifiers: .command, window: newWin)))
        fieldEditor.undoManager?.undo(); XCTAssertEqual(fieldEditor.string, "")

        let note = try XCTUnwrap(db.save(recording: syntheticRecord("sheet-title", "2026-11-17T08:00:00"), transcript: "Hi"))
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(Date()))
        model.refreshFeed(now: Date(), timeZone: .gmt); model.selectedID = note.id; model.beginRenaming()
        let spaces = SpacesPreview.model()
        let (titleWin, titleHost) = makeWindow(rootView: ZStack {
            if model.renamingNoteID == note.id {
                MeetInPlaceTextEditor(text: Bindable(model).titleDraft, style: MeetType.docTitle, color: .textPrimary, placeholder: note.title,
                                      tryCommit: { _, kind in model.finishTitleEditing(for: note.id, session: model.titleEditSession, kind: kind) },
                                      cancel: { model.cancelTitleEditing(for: note.id, session: model.titleEditSession) }).padding(24)
            }
        }.overlay { SpacesOverlays(spaces: spaces) }.frame(width: 840, height: 520), width: 840, height: 520)
        defer { tearDownWindow(titleWin) }
        let titleEditor = try XCTUnwrap(findSubview(of: MeetInPlaceTextView.TextView.self, in: titleWin.contentView))
        titleEditor.insertText("Renamed sync", replacementRange: NSRange(location: 0, length: (titleEditor.string as NSString).length))
        spaces.startNewSpace(); titleHost.layoutSubtreeIfNeeded(); drain()
        XCTAssertNil(model.renamingNoteID)
        let spaceField = try XCTUnwrap(findSubview(of: NSTextField.self, in: titleWin.contentView))
        titleWin.makeFirstResponder(spaceField); drain(0.02)
        (spaceField.currentEditor() as? NSTextView)?.insertText("Operations", replacementRange: NSRange(location: 0, length: 0))
        drain(0.02); XCTAssertEqual(model.selectedNote?.title, "Renamed sync")
    }
}
