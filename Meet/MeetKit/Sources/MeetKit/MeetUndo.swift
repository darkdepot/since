import Foundation
import Observation

// Linear-style undo. An owner action that is easy to get wrong
// (Inbox Accept and Decline, a status, Move to space, a label, a delete) registers its
// inverse on the window's UndoManager, so ⌘Z and Edit › Undo revert it, and shows one
// small toast at the bottom with «Undo». Every model shares the window's `MeetUndo`;
// `MeetUndoToast` draws it in one place (the motion pass animates it there).

/// Puts back what a delete removed: the same rows with the same ids and links.
public typealias MeetRestore = @MainActor () throws -> Void

@MainActor @Observable public final class MeetUndo {
    /// The toast at the bottom of the window; nil when none is shown.
    public struct Toast: Identifiable, Equatable {
        public let id = UUID()
        public let message: String
        /// The Edit menu name of the action it reverts («Move to Space»).
        public let name: String
        /// A long revert is running («Undoing…»): no Undo, no close, stays until `finish`.
        public var working = false
    }
    public private(set) var toast: Toast?
    /// The window's undo manager (`MeetView` passes `\.undoManager`); tests use their own.
    @ObservationIgnored public var manager: UndoManager? {
        didSet { if manager !== oldValue { hide(); observeUndoManager() } }
    }
    @ObservationIgnored private let fallback: UndoManager = { let manager = UndoManager(); manager.groupsByEvent = false; return manager }()
    @ObservationIgnored public var undoManager: UndoManager { manager ?? fallback }
    /// How long the toast stays (Linear keeps it a few seconds); nil keeps it until replaced.
    @ObservationIgnored var lifetime: Duration? = .seconds(6)
    @ObservationIgnored private var dismissal: Task<Void, Never>?
    @ObservationIgnored private var recording = false
    @ObservationIgnored private var ownGroupLevel = 0
    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    public init(manager: UndoManager? = nil) {
        self.manager = manager
        observeUndoManager()
    }
    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Registers `undo` (the inverse of what just happened) as Edit › Undo `name` and shows
    /// `message` with Undo. While ⌘Z or ⌘⇧Z runs, the inverse registers the redo
    /// instead and no new toast appears.
    public func record(_ message: String, name: String, undo: @escaping @MainActor () -> Void) {
        let manager = undoManager
        recording = true
        defer { recording = false }
        // A manager that does not group by event (tests, previews) gets one group per action.
        let grouped = !manager.groupsByEvent
        if grouped { manager.beginUndoGrouping() }
        manager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                target.hide()
                undo()
            }
        }
        manager.setActionName(name)
        if grouped { manager.endUndoGrouping() }
        guard !manager.isUndoing, !manager.isRedoing else { return }
        let wasShown = toast != nil
        toast = Toast(message: message, name: name)
        ownGroupLevel = manager.groupingLevel
        if !wasShown { holding = false }
        if holding { dismissal?.cancel(); dismissal = nil } else { scheduleDismissal() }
    }

    /// Shows `message` while a long revert runs; ⌘Z, the undo manager and the timer leave it in place.
    public func showWorking(_ message: String) -> UUID {
        clear()
        let shown = Toast(message: message, name: "", working: true)
        toast = shown
        return shown.id
    }
    /// The revert `showWorking` announced has ended.
    public func finish(_ id: UUID) {
        if toast?.id == id { clear() }
    }

    /// The pointer is on the toast: it stays while the owner reads or reaches for Undo, and
    /// gets a fresh lifetime when the pointer leaves (Sonner).
    public func hold(_ on: Bool) {
        guard toast != nil, on != holding else { return }
        holding = on
        if on { dismissal?.cancel(); dismissal = nil } else { scheduleDismissal() }
    }
    @ObservationIgnored private var holding = false
    private func scheduleDismissal() {
        dismissal?.cancel(); dismissal = nil
        guard let toast, let lifetime else { return }
        dismissal = Task { [weak self] in
            try? await Task.sleep(for: lifetime)
            guard !Task.isCancelled else { return }
            self?.dismiss(toast.id)
        }
    }

    /// The toast's Undo: the same as ⌘Z while the toast's action is still the latest one.
    public func undoToast() {
        let manager = undoManager
        guard let toast, manager.canUndo, manager.undoActionName == toast.name else { hide(); return }
        manager.undo()
        hide()
    }
    public func dismiss(_ id: UUID? = nil) {
        guard id == nil || toast?.id == id else { return }
        hide()
    }
    private func hide() {
        guard toast?.working != true else { return }
        clear()
    }
    private func clear() {
        dismissal?.cancel(); dismissal = nil
        holding = false
        ownGroupLevel = 0
        toast = nil
    }

    private func observeUndoManager() {
        observers.forEach(NotificationCenter.default.removeObserver)
        let manager = undoManager, center = NotificationCenter.default
        let names: [Notification.Name] = [.NSUndoManagerDidOpenUndoGroup, .NSUndoManagerDidCloseUndoGroup,
                                          .NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange]
        observers = names.map { name in
            center.addObserver(forName: name, object: manager, queue: nil) { [weak self] _ in
                if Thread.isMainThread { MainActor.assumeIsolated { self?.undoManagerChanged(name, manager: manager) } }
                else { Task { @MainActor [weak self] in self?.undoManagerChanged(name, manager: manager) } }
            }
        }
    }

    private func undoManagerChanged(_ name: Notification.Name, manager: UndoManager) {
        guard !recording, let toast, manager === undoManager else { return }
        if name == .NSUndoManagerDidCloseUndoGroup, ownGroupLevel > 0, manager.groupingLevel < ownGroupLevel {
            ownGroupLevel = manager.groupingLevel
            if !manager.canUndo || manager.undoActionName != toast.name { hide() }
            return
        }
        hide()
    }
}
