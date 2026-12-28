import AppKit
import SwiftUI

enum LinkDraftKey: Hashable, Sendable {
    case meeting(UUID)
    case noteLink(UUID)
    case promise(UUID)
    case space(UUID)
    case spaceResource(UUID)
}

/// Shared in-memory store for unfinished link forms across meetings, promises and spaces.
@MainActor final class LinkDraftStore {
    private var editors: [LinkDraftKey: NoteLinkEditor] = [:]

    func editor(for key: LinkDraftKey, link: NoteLink? = nil) -> NoteLinkEditor {
        editor(for: key, linkID: link?.id, url: link?.url ?? "", title: link?.title ?? "")
    }

    func editor(for key: LinkDraftKey, linkID: UUID? = nil, url: String = "", title: String = "") -> NoteLinkEditor {
        if let existing = editors[key] { return existing }
        let created = NoteLinkEditor(linkID: linkID, url: url, title: title)
        bind(created, to: key)
        return created
    }

    func move(from source: LinkDraftKey, to destination: LinkDraftKey) {
        guard source != destination, let editor = editors.removeValue(forKey: source) else { return }
        editors.removeValue(forKey: destination)?.onChange = nil
        bind(editor, to: destination)
        if editor.hasDraft { editors[destination] = editor }
    }

    func discard(for key: LinkDraftKey) {
        editors.removeValue(forKey: key)?.onChange = nil
    }

    func hasDraft(for key: LinkDraftKey) -> Bool {
        editors[key]?.hasDraft == true
    }

    private func bind(_ editor: NoteLinkEditor, to key: LinkDraftKey) {
        editor.onChange = { [weak self, weak editor] in
            guard let self, let editor else { return }
            self.sync(editor, for: key)
        }
    }

    private func sync(_ editor: NoteLinkEditor, for key: LinkDraftKey) {
        if editor.hasDraft {
            editors[key] = editor
        } else if editors[key] === editor {
            editors.removeValue(forKey: key)
        }
    }
}

private struct MeetLinkDraftsKey: EnvironmentKey { static let defaultValue: LinkDraftStore? = nil }
extension EnvironmentValues {
    var meetLinkDrafts: LinkDraftStore? {
        get { self[MeetLinkDraftsKey.self] }
        set { self[MeetLinkDraftsKey.self] = newValue }
    }
}

@MainActor final class NoteLinkEditor: ObservableObject {
    let linkID: UUID?
    private let savedURL: String?
    private let savedTitle: String
    @Published var url: String { didSet { saveError = nil; onChange?() } }
    @Published var title: String { didSet { saveError = nil; onChange?() } }
    @Published private(set) var saving = false
    @Published private(set) var saveError: String?
    var onChange: (() -> Void)?

    init(linkID: UUID? = nil, url: String = "", title: String = "") {
        self.linkID = linkID
        self.savedURL = linkID == nil ? nil : url
        self.savedTitle = linkID == nil ? "" : title
        self.url = url
        self.title = title
    }
    convenience init(link: NoteLink?) {
        self.init(linkID: link?.id, url: link?.url ?? "", title: link?.title ?? "")
    }
    var isBlank: Bool {
        url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var hasDraft: Bool {
        guard !isBlank else { return false }
        return url != (savedURL ?? "") || title != savedTitle
    }
    var canSubmit: Bool { !saving && (try? NormalizedNoteLink.normalize(url, title: title, savedURL: savedURL)) != nil }
    var error: String? {
        if let saveError { return saveError }
        guard !url.isEmpty else { return nil }
        do { _ = try NormalizedNoteLink.normalize(url, title: title, savedURL: savedURL); return nil }
        catch { return Self.message(for: error) }
    }
    @discardableResult func submit(save: (UUID?, String, String) async throws -> Void) async -> Bool {
        guard canSubmit else { return false }
        saving = true; saveError = nil
        defer { saving = false }
        do {
            // The T1 operation owns normalization and duplicate checking in its transaction.
            try await save(linkID, url, title)
            return true
        } catch { saveError = Self.message(for: error); return false }
    }
    static func message(for error: Error, fallback: String = "Could not save link. Try again.") -> String {
        switch error {
        case NoteLinkError.unsupportedScheme: return "Only http and https links can be added"
        case NoteLinkError.invalid: return "Enter a valid link"
        case NoteLinkError.invalidWebAddress: return "Enter a valid web address"
        case NoteLinkError.duplicate, NoteLinkError.exists: return "This link is already in this meeting"
        case NoteLinkError.urlTooLong: return "This link is too long"
        case NoteLinkError.titleTooLong: return "Keep the title to 200 characters or fewer"
        case NoteLinkError.titleNotOneLine: return "Keep the title to one line"
        case NoteLinkError.notFound: return "This link no longer exists"
        case let error as PromisesStoreError: return error.errorDescription ?? fallback
        default: return fallback
        }
    }
}

struct MeetLinkEditor: View {
    @ObservedObject var editor: NoteLinkEditor
    var cancel: () -> Void
    var save: () -> Void
    private enum Field { case url, title }
    @FocusState private var focused: Field?
    @State private var submitter = LinkPopoverSubmitter()
    @Environment(\.meetNativeControls) private var nativeControls
    @Environment(\.meetPreviewState) private var preview
    private func performSave() {
        submitter.submit(enabled: editor.canSubmit, action: save)
    }
    var body: some View {
        MeetPopover(padded: false) {
            VStack(alignment: .leading, spacing: MeetSpace.s150) {
                VStack(alignment: .leading, spacing: MeetSpace.s075) {
                    Text("Link").meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color)
                    field(text: $editor.url, placeholder: "Paste a link", link: true)
                        .meetShellMeasurement("link-editor-url")
                    if let error = editor.error {
                        Text(error).meetText(.caption).foregroundStyle(MeetColor.textError.color)
                            .fixedSize(horizontal: false, vertical: true)
                            .meetShellMeasurement("link-editor-error")
                    }
                }
                VStack(alignment: .leading, spacing: MeetSpace.s075) {
                    HStack(spacing: MeetSpace.s075) {
                        Text("Title").meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color)
                        Text("optional").meetText(.caption).foregroundStyle(MeetColor.textTertiary.color)
                    }
                    field(text: $editor.title, placeholder: "Shown instead of the link")
                        .meetShellMeasurement("link-editor-title")
                }
                HStack(spacing: MeetSpace.s100) {
                    Spacer()
                    MeetButton(title: "Cancel", variant: .secondary, action: cancel)
                        .keyboardShortcut(.cancelAction)
                    Button(editor.linkID == nil ? "Add" : "Save", action: performSave)
                        .buttonStyle(MeetLinkSubmitStyle())
                        .disabled(!editor.canSubmit).keyboardShortcut(.defaultAction)
                        .meetShellMeasurement("link-editor-submit")
                }
            }.padding(MeetSpace.s150).frame(width: MeetNoteLinkMetrics.popoverWidth)
        }.meetLinkSubmit(using: submitter, enabled: editor.canSubmit, action: save)
            .onAppear { focused = .url }.onExitCommand(perform: cancel)
    }
    private func field(text: Binding<String>, placeholder: String, link: Bool = false) -> some View {
        HStack(spacing: MeetSpace.s100) {
            if link {
                MeetIconView(icon: .link, size: MeetSize.iconMd)
                    .foregroundStyle(MeetColor.textTertiary.color).accessibilityHidden(true)
            }
            if nativeControls {
                TextField("", text: text, prompt: Text(placeholder).foregroundColor(MeetColor.textTertiary.color))
                    .textFieldStyle(.plain).meetText(.footnote)
                    .foregroundStyle(MeetColor.textPrimary.color)
                    .focused($focused, equals: link ? .url : .title)
                    .accessibilityLabel(link ? "Link" : "Title")
            } else {
                Text(text.wrappedValue.isEmpty ? placeholder : text.wrappedValue).meetText(.footnote)
                    .foregroundStyle((text.wrappedValue.isEmpty ? MeetColor.textTertiary : .textPrimary).color)
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(.horizontal, MeetSpace.s125).frame(height: MeetSize.controlMd)
            .background(MeetColor.bgMain.color, in: RoundedRectangle(cornerRadius: MeetRadius.item))
            .overlay(RoundedRectangle(cornerRadius: MeetRadius.item)
                .strokeBorder((link && editor.error != nil ? MeetColor.statusError
                    : focused == (link ? .url : .title) || (link && preview == .focus) ? .accentDefault : .borderSubtle).color,
                    lineWidth: MeetBorder.hairline))
            .disabled(editor.saving)
    }
}

/// Shared Return/Enter submit helper for link popovers (`MeetLinkEditor` and `MeetResourceEditor`).
/// Ignores Return during active IME composition and deduplicates field/default-button dispatch for one event.
@MainActor final class LinkPopoverSubmitter {
    fileprivate var suppressNextSubmit = false
    fileprivate var lastReturnTimestamp: TimeInterval?
    private var lastSubmittedTimestamp: TimeInterval?
    func submit(enabled: Bool, fromField: Bool = false, action: () -> Void) {
        if fromField, suppressNextSubmit { suppressNextSubmit = false; return }
        guard enabled else { return }
        if let event = NSApp.currentEvent, event.type == .keyDown,
           (event.window?.firstResponder as? any NSTextInputClient)?.hasMarkedText() == true { return }
        let timestamp = NSApp.currentEvent?.timestamp ?? (fromField ? lastReturnTimestamp : nil)
        if let timestamp, timestamp == lastSubmittedTimestamp { return }
        lastSubmittedTimestamp = timestamp
        action()
    }
}

private struct LinkSubmitKeyObserver: NSViewRepresentable {
    let submitter: LinkPopoverSubmitter
    func makeCoordinator() -> Coordinator { Coordinator(submitter: submitter) }
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero); context.coordinator.install(for: view); return view
    }
    func updateNSView(_ nsView: NSView, context: Context) { context.coordinator.submitter = submitter }
    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) { coordinator.remove() }
    @MainActor final class Coordinator {
        var submitter: LinkPopoverSubmitter
        private weak var view: NSView?
        private var monitor: Any?
        init(submitter: LinkPopoverSubmitter) { self.submitter = submitter }
        func install(for view: NSView) {
            self.view = view
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.view?.window, event.window === window,
                      event.keyCode == 36 || event.keyCode == 76 else { return event }
                self.submitter.lastReturnTimestamp = event.timestamp
                self.submitter.suppressNextSubmit = (window.firstResponder as? any NSTextInputClient)?.hasMarkedText() == true
                return event
            }
        }
        func remove() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil; view = nil }
    }
}

private struct MeetLinkSubmitModifier: ViewModifier {
    let submitter: LinkPopoverSubmitter, enabled: Bool, action: () -> Void
    @Environment(\.meetNativeControls) private var nativeControls
    func body(content: Content) -> some View {
        content.background { if nativeControls { LinkSubmitKeyObserver(submitter: submitter).allowsHitTesting(false) } }
            .onSubmit { submitter.submit(enabled: enabled, fromField: true, action: action) }
    }
}

extension View {
    func meetLinkSubmit(using submitter: LinkPopoverSubmitter, enabled: Bool, action: @escaping () -> Void) -> some View {
        modifier(MeetLinkSubmitModifier(submitter: submitter, enabled: enabled, action: action))
    }
}

private struct MeetLinkSubmitStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.meetText(.footnoteStrong)
            .foregroundStyle(MeetColor.buttonPrimaryFg.color)
            .padding(.horizontal, MeetSpace.s150).frame(height: MeetSize.controlMd)
            .background((enabled && (hover || configuration.isPressed) ? MeetColor.buttonPrimaryHover : .buttonPrimaryBg).color, in: Capsule())
            .contentShape(Capsule()).meetHover($hover)
            .opacity(enabled ? 1 : MeetMotion.disabledOpacity)
    }
}
