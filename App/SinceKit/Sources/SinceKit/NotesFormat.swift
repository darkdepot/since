import SwiftUI
import MarkdownEngine

public enum NotesFormatAction: String, CaseIterable, Identifiable {
    case bold = "Bold", italic = "Italic", strikethrough = "Strikethrough", code = "Code"
    case heading1 = "Heading 1", heading2 = "Heading 2", heading3 = "Heading 3"
    case bulletedList = "Bulleted list", numberedList = "Numbered list", quote = "Quote"
    public var id: Self { self }
    var heading: Int? {
        switch self { case .heading1: 1; case .heading2: 2; case .heading3: 3; default: nil }
    }
    var shortcut: KeyEquivalent {
        switch self {
        case .bold: "b"; case .italic: "i"; case .strikethrough: "x"
        case .code: "m"; case .heading1: "1"; case .heading2: "2"; case .heading3: "3"
        case .bulletedList: "7"; case .numberedList: "9"; case .quote: "'"
        }
    }
    var modifiers: EventModifiers {
        switch self {
        case .bold, .italic, .quote: .command
        case .heading1, .heading2, .heading3: [.command, .option]
        default: [.command, .shift]
        }
    }
}

/// A private bus per model prevents an offscreen editor consuming another card's command.
struct NotesFormatBus {
    private let prefix = "Since.Notes.Format.\(UUID().uuidString)."
    func name(for action: NotesFormatAction) -> Notification.Name {
        Notification.Name(prefix + (action.heading == nil ? action.rawValue : "Heading"))
    }
    var engine: MarkdownEditorBus {
        MarkdownEditorBus(applyBoldRequest: name(for: .bold), applyItalicRequest: name(for: .italic),
            applyHeadingRequest: name(for: .heading1), applyStrikethroughRequest: name(for: .strikethrough),
            applyInlineCodeRequest: name(for: .code), applyBlockquoteRequest: name(for: .quote),
            applyUnorderedListRequest: name(for: .bulletedList), applyOrderedListRequest: name(for: .numberedList))
    }
    func send(_ action: NotesFormatAction) {
        NotificationCenter.default.post(name: name(for: action), object: nil,
            userInfo: action.heading.map { ["level": $0] })
    }
}
private struct NotesEditorFocusKey: FocusedValueKey { typealias Value = NotesModel }
extension FocusedValues {
    var notesEditor: NotesModel? {
        get { self[NotesEditorFocusKey.self] }
        set { self[NotesEditorFocusKey.self] = newValue }
    }
}
/// SwiftUI supplies the focused editor, or nil while another field is focused.
/// Keep this selection shared by menu enablement and dispatch; the model still
/// validates the native responder before sending to its private engine bus.
@MainActor struct NotesFormatSelection {
    let editor: NotesModel?
    var isEnabled: Bool { editor != nil }
    @discardableResult func perform(_ action: NotesFormatAction) -> Bool {
        editor?.format(action) ?? false
    }
}
public struct NotesFormatCommands: Commands {
    @FocusedValue(\.notesEditor) private var editor
    public init() {}
    public var body: some Commands {
        let selection = NotesFormatSelection(editor: editor)
        CommandMenu("Format") {
            ForEach(NotesFormatAction.allCases) { action in
                Button(action.rawValue) { selection.perform(action) }
                    .keyboardShortcut(action.shortcut, modifiers: action.modifiers)
                    .disabled(!selection.isEnabled)
            }
        }
    }
}
