import SwiftUI

/// App-level commands remain available while the native Notes editor has focus.
public struct MeetWindowCommands: Commands {
    @Bindable private var model: MeetModel
    @Environment(\.openWindow) private var openWindow
    public init(model: MeetModel) { self.model = model }
    public var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                if model.openSettings() { openWindow(id: "main") }
            }
            .keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(after: .textEditing) {
            Button("Search", action: model.toggleSearch)
                .keyboardShortcut("k", modifiers: .command)
                .disabled(!model.canSearch)
            // The meeting page's ⌘R and ⇧⌘C (its «…» menu lists them too). Menu commands keep
            // the shortcuts without hidden buttons in the window's Accessibility tree.
            Button("Rename Meeting") { model.beginRenaming() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!model.meetingPageCommandsEnabled)
            Button("Copy Transcript") { model.selectedTranscriptCopy.perform() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(!model.meetingPageCommandsEnabled || !model.selectedTranscriptCopy.isAvailable)
        }
    }
}
