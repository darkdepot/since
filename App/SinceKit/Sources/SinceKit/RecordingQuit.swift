import AppKit
import Observation
import SwiftUI
import WhisprMeetings

@MainActor protocol RecordingQuitPresenter: AnyObject {
    func present(onCancel: @escaping () -> Void, onConfirm: @escaping () -> Void)
    func focus()
    func dismiss()
}

/// Decides whether app termination proceeds immediately, waits for an in-flight start
/// or stop, or asks for confirmation while recording (including while paused).
@MainActor @Observable final class RecordingQuitCoordinator {
    static let promptTitle = "Recording in progress. Stop and quit?"
    static let confirmTitle = "Stop and quit"
    static let cancelTitle = "Cancel"

    enum State: Equatable {
        case idle
        case starting
        case confirming
        case stopping
    }

    private(set) var state: State = .idle
    var isPromptPresented: Bool { state == .confirming }

    @ObservationIgnored private let recordings: () -> MeetingRecording?
    @ObservationIgnored private let presenter: any RecordingQuitPresenter
    @ObservationIgnored private var pendingReply: ((Bool) -> Void)?
    @ObservationIgnored private var stopTask: Task<Void, Never>?

    init(recordings: @escaping () -> MeetingRecording?, presenter: any RecordingQuitPresenter) {
        self.recordings = recordings
        self.presenter = presenter
    }

    func requestTermination(reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        switch state {
        case .confirming:
            presenter.focus()
            return .terminateLater
        case .starting, .stopping:
            return .terminateLater
        case .idle:
            guard let controller = recordings() else { return .terminateNow }
            if controller.isStopping {
                state = .stopping
                pendingReply = reply
                waitForInFlightStop(in: controller)
                return .terminateLater
            }
            if controller.activeID != nil {
                state = .confirming
                pendingReply = reply
                presentPrompt()
                return .terminateLater
            }
            if controller.busy {
                state = .starting
                pendingReply = reply
                waitForInFlightStart(in: controller)
                return .terminateLater
            }
            return .terminateNow
        }
    }

    func cancel() {
        guard state == .confirming else { return }
        state = .idle
        presenter.dismiss()
        finishTermination(shouldQuit: false)
    }

    func confirmStopAndQuit() {
        guard state == .confirming else { return }
        state = .stopping
        presenter.dismiss()
        guard let controller = recordings() else {
            state = .idle
            finishTermination(shouldQuit: true)
            return
        }
        if controller.isStopping {
            waitForInFlightStop(in: controller)
            return
        }
        stopTask = Task { [weak self] in
            let outcome = await controller.stopForQuit()
            guard let self, self.state == .stopping else { return }
            self.stopTask = nil
            self.resolveStop(outcome: outcome, controller: controller)
        }
    }

    func recordingStopStateChanged() {
        guard state == .confirming, let controller = recordings(),
              controller.activeID == nil, !controller.isStopping else { return }
        state = .idle
        presenter.dismiss()
        finishTermination(shouldQuit: false)
    }

    private func presentPrompt() {
        presenter.present(
            onCancel: { [weak self] in self?.cancel() },
            onConfirm: { [weak self] in self?.confirmStopAndQuit() }
        )
    }

    private func waitForInFlightStart(in controller: MeetingRecording) {
        let registered = controller.onCurrentBusyFinished { [weak self] in
            guard let self, self.state == .starting else { return }
            self.resolveStart()
        }
        if !registered {
            resolveStart()
        }
    }

    private func resolveStart() {
        guard let controller = recordings() else {
            state = .idle
            finishTermination(shouldQuit: true)
            return
        }
        if controller.isStopping {
            state = .stopping
            waitForInFlightStop(in: controller)
            return
        }
        if controller.activeID != nil {
            state = .confirming
            presentPrompt()
            return
        }
        state = .idle
        finishTermination(shouldQuit: true)
    }

    private func waitForInFlightStop(in controller: MeetingRecording) {
        let registered = controller.onCurrentStopFinished { [weak self] outcome in
            guard let self, self.state == .stopping else { return }
            self.resolveStop(outcome: outcome, controller: controller)
        }
        if !registered {
            resolveStop(outcome: controller.activeID == nil ? .saved : nil, controller: controller)
        }
    }

    private func resolveStop(outcome: RecordingOutcome?, controller: MeetingRecording) {
        let succeeded = outcome != nil && outcome != .recording && controller.activeID == nil
        state = .idle
        finishTermination(shouldQuit: succeeded)
    }

    private func finishTermination(shouldQuit: Bool) {
        let reply = pendingReply
        pendingReply = nil
        reply?(shouldQuit)
    }
}

struct RecordingQuitDialog: View {
    var showsScrim: Bool
    var cornerRadius: CGFloat = 0
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        let dialog = MeetConfirmDialog(
            title: RecordingQuitCoordinator.promptTitle,
            message: "",
            confirmTitle: RecordingQuitCoordinator.confirmTitle,
            label: "Stop recording and quit",
            identifier: "recording-quit",
            showsScrim: showsScrim,
            showsShadow: showsScrim,
            confirmShortcut: nil,
            cancel: cancel,
            confirm: confirm
        )
        if showsScrim && cornerRadius > 0 {
            dialog.clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            dialog
        }
    }
}

/// Modal-compatible borderless panel so the confirmation works during AppKit's
/// `.terminateLater` modalPanel runloop, both over Meet's window and when closed.
final class RecordingQuitPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hidesOnDeactivate = false
        canHide = false
        isExcludedFromWindowsMenu = true
        worksWhenModal = true
        level = .modalPanel
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 && flags.isEmpty {
            onCancel?()
            return true
        }
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            onCancel?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor final class RecordingQuitPanelController: NSObject, NSWindowDelegate, RecordingQuitPresenter {
    private let mainWindow: () -> NSWindow?
    private let visibleFrame: () -> NSRect?
    private let activateApp: () -> Void
    private(set) var panel: RecordingQuitPanel?
    private(set) var showsScrim = false
    private var dismissing = false
    private var standaloneFocusTracker: MeetDialogFocusTracker?

    init(mainWindow: @escaping @MainActor () -> NSWindow?,
         visibleFrame: @escaping @MainActor () -> NSRect? = { (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame },
         activateApp: @escaping @MainActor () -> Void = { NSApp.activate() }) {
        self.mainWindow = mainWindow
        self.visibleFrame = visibleFrame
        self.activateApp = activateApp
    }

    func present(onCancel: @escaping () -> Void, onConfirm: @escaping () -> Void) {
        _ = MeetTypography.registered
        let overlay = panel ?? RecordingQuitPanel()
        panel = overlay
        overlay.delegate = self
        overlay.appearance = NSApp.appearance
        overlay.onCancel = onCancel

        if let hostWindow = mainWindow() {
            standaloneFocusTracker = nil
            showsScrim = true
            let radius: CGFloat = hostWindow.styleMask.contains(.fullScreen) ? 0 : MeetRadius.window
            // Fades in by the shared window rule; an answer orders the panel out at once.
            let host = NSHostingView(rootView: MeetModal((), fadesInOnFirstShow: true) { RecordingQuitDialog(
                showsScrim: true, cornerRadius: radius, cancel: onCancel, confirm: onConfirm
            ) })
            overlay.contentView = host
            overlay.hasShadow = false
            overlay.setFrame(hostWindow.frame, display: true)
            MeetOpenDialogs.register(owner: self, in: hostWindow, dismiss: onCancel)
            activateApp()
            hostWindow.orderFront(nil)
            overlay.makeKeyAndOrderFront(nil)
        } else {
            showsScrim = false
            let focusTracker = MeetDialogFocusTracker()
            standaloneFocusTracker = focusTracker
            let host = NSHostingView(rootView: MeetModal((), fadesInOnFirstShow: true) { RecordingQuitDialog(
                showsScrim: false, cancel: onCancel, confirm: onConfirm
            ) }.environment(\.meetDialogFocus, focusTracker))
            overlay.contentView = host
            overlay.hasShadow = true
            let size = host.fittingSize
            let container = visibleFrame() ?? NSRect(x: 0, y: 0, width: MeetLayout.windowWidth, height: MeetLayout.windowHeight)
            let frame = NSRect(
                x: container.midX - size.width / 2,
                y: container.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
            overlay.setFrame(frame, display: true)
            overlay.invalidateShadow()
            MeetOpenDialogs.register(owner: self, in: overlay, dismiss: onCancel, focusTracker: focusTracker)
            activateApp()
            overlay.makeKeyAndOrderFront(nil)
        }
    }

    func focus() {
        activateApp()
        panel?.makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        dismissing = true
        defer { dismissing = false }
        standaloneFocusTracker = nil
        MeetOpenDialogs.unregister(owner: self)
        panel?.onCancel = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
    }

    func windowWillClose(_ notification: Notification) {
        guard !dismissing else { return }
        standaloneFocusTracker = nil
        MeetOpenDialogs.unregister(owner: self)
        let cancel = panel?.onCancel
        panel?.onCancel = nil
        cancel?()
    }
}
