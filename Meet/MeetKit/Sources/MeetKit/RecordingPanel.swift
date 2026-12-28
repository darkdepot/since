import AppKit
import Combine
import Observation
import SwiftUI

enum RecordingIndicator {
    case none, window, capsule

    init(recording: Bool, windowVisible: Bool, appActive: Bool) {
        guard recording else { self = .none; return }
        self = windowVisible && appActive ? .window : .capsule
    }
}

/// The content supplies its size and actions. The panel owns the shared white surface.
struct RecordingPlate: Identifiable {
    let id: String
    let content: AnyView

    init(id: String, @ViewBuilder content: () -> some View) {
        self.id = id
        self.content = AnyView(content())
    }

    init(id: String, message: String) {
        self.init(id: id) {
            Text(message).meetText(.footnote)
                .foregroundStyle(MeetColor.textPrimary.color)
                .padding(MeetSpace.s150)
        }
    }
}

private struct PanelContent: View {
    let capsule: AnyView?
    let plates: [RecordingPlate]

    var body: some View {
        HStack(alignment: .top, spacing: MeetSpace.s100) {
            if !plates.isEmpty {
                VStack(alignment: .trailing, spacing: MeetSpace.s100) {
                    ForEach(plates) { plate in
                        let shape = RoundedRectangle(cornerRadius: MeetRadius.popover)
                        plate.content
                            .background(.white, in: shape)
                            .overlay(shape.strokeBorder(MeetColor.borderSubtle.color, lineWidth: MeetBorder.thin))
                    }
                }.environment(\.colorScheme, .light)
            }
            if let capsule {
                capsule.padding(.top, plates.isEmpty ? .zero : MeetSpace.s050)
            }
        }.fixedSize()
    }
}

private final class PanelHost: NSHostingView<PanelContent> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class RecordingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        canHide = false
        isExcludedFromWindowsMenu = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    func layout(capsule: AnyView?, plates: [RecordingPlate], in screen: NSRect) {
        let top = plates.isEmpty ? MeetSpace.s150 : MeetSpace.s100
        let content = PanelContent(capsule: capsule, plates: plates)
        let host: PanelHost
        if let current = contentView as? PanelHost {
            current.rootView = content
            host = current
        } else {
            host = PanelHost(rootView: content)
            contentView = host
        }
        let size = host.fittingSize
        let right = capsule == nil ? MeetSpace.s125 : MeetSpace.s050
        setFrame(NSRect(x: screen.maxX - size.width - right, y: screen.maxY - size.height - top,
                        width: size.width, height: size.height), display: true)
        invalidateShadow()
    }
}

private struct LiveCapsule: View {
    let controller: MeetingRecording
    let notes: () -> Void

    var body: some View {
        RecordingCapsule(progress: controller.progress,
                         pause: { Task { await controller.togglePause() } },
                         stop: { Task { await controller.stop() } },
                         notes: notes)
            .disabled(controller.busy)
    }
}

extension MeetModel {
    public func updateRecordingPanel(openMain: @escaping () -> Void) {
        recordingPanel.connect(model: self, openMain: openMain)
    }

    /// One plate about a meeting or a call at a time. Recording errors stay separate.
    enum PanelPlate: Equatable {
        case question
        case reminder(CalendarEvent)
        case hint(CallHint)
    }

    /// «Call ended» first, then the earliest meeting, then the call.
    static func panelPlate(question: Bool, reminders: [CalendarEvent], hints: [CallHint]) -> PanelPlate? {
        if question { return .question }
        if let event = reminders.min(by: { $0.start < $1.start }) { return .reminder(event) }
        return hints.first.map(PanelPlate.hint)
    }

    var panelPlate: PanelPlate? {
        Self.panelPlate(question: recordings?.question != nil && recordings?.activeNoteID != nil,
                        reminders: reminders, hints: callHints)
    }

    func callHintPlate(_ hint: CallHint) -> CallPlate? {
        guard let recordings, callHints.contains(hint) else { return nil }
        return CallPlate(controller: recordings, title: RecordingNote.callTitle(hint.application.name),
                         calendarID: nil, action: .hint(record: { [weak self] in
            guard let self, self.callHints.contains(hint) else { return }
            self.record(application: hint.application)
        }, dismiss: { [weak recordings] in recordings?.dismissCallHint(hint) }))
    }

    var callEndPlate: CallPlate? {
        guard let recordings, let question = recordings.question, let note = recordings.activeNoteID else { return nil }
        let card = storedCard(note)
        return CallPlate(controller: recordings, title: card?.title ?? recordings.initialTitle ?? "Call",
                         calendarID: (card?.meeting ?? recordings.activeMeeting)?.calendarID,
                         action: .question(question.id))
    }
}

/// The menu scene lives without a main window. Track only the window carrying MeetView,
/// never a key window that could be a menu, popover or the component gallery.
@MainActor @Observable final class RecordingPanelController {
    private(set) var showInWindow = true
    private let visibleFrame: () -> NSRect?
    @ObservationIgnored private weak var model: MeetModel?
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var openMain: (() -> Void)?
    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()
    @ObservationIgnored private var windowSubscriptions = Set<AnyCancellable>()
    @ObservationIgnored private(set) var panel: RecordingPanel?
    /// The plate the panel shows now, which can lag the model by one observation pass.
    @ObservationIgnored private(set) var shownPlate: MeetModel.PanelPlate?

    var visibleMainWindow: NSWindow? {
        guard let window, window.isVisible, !window.isMiniaturized, window.isOnActiveSpace else { return nil }
        return window
    }

    init(visibleFrame: @escaping () -> NSRect? = { (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame }) {
        self.visibleFrame = visibleFrame
    }

    func connect(model: MeetModel, openMain: @escaping () -> Void) {
        self.openMain = openMain
        guard self.model == nil else { refresh(); return }
        self.model = model
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                     NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                     NSApplication.didChangeScreenParametersNotification] {
            NotificationCenter.default.publisher(for: name)
                .sink { [weak self] _ in self?.refresh() }.store(in: &subscriptions)
        }
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }.store(in: &subscriptions)
        observeRecording()
    }

    func attach(to window: NSWindow) {
        guard self.window !== window else { return }
        self.window = window
        windowSubscriptions.removeAll()
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification, NSWindow.didChangeScreenNotification,
                     NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.publisher(for: name, object: window)
                .sink { [weak self] notice in
                    if notice.name == NSWindow.willCloseNotification {
                        self?.showOverlay(windowVisible: false)
                    } else {
                        self?.refresh()
                    }
                }.store(in: &windowSubscriptions)
        }
        DispatchQueue.main.async { [weak self] in self?.refresh() }
    }

    // Meter ticks update LiveCapsule only, not the window or the stack of plates.
    private func observeRecording() {
        withObservationTracking {
            _ = model?.recordings?.activeID
            _ = model?.recordings?.sourceWarning
            _ = model?.recordings?.startFailed
            _ = model?.recordings?.problem
            _ = model?.panelPlate
            _ = model?.callEndPlate
            _ = model?.recordings?.settings.preferences.stopAutomatically
            if let model, !model.reminders.isEmpty {
                _ = model.recordingTitle
                _ = model.displayTimeZone
                _ = model.timeFormat
                _ = model.recordings?.canRequestRecording
                _ = model.recordings?.busy
                _ = model.recordings?.resetting
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeRecording() }
        }
        refresh()
    }

    private func refresh() {
        let visible = window.map {
            $0.isVisible && !$0.isMiniaturized && $0.isOnActiveSpace && $0.occlusionState.contains(.visible)
        } ?? false
        showOverlay(windowVisible: visible)
    }

    private func showOverlay(windowVisible: Bool) {
        guard let model else { return }
        let indicator = RecordingIndicator(recording: model.recordings?.activeID != nil,
                                           windowVisible: windowVisible, appActive: NSApp.isActive && !NSApp.isHidden)
        showInWindow = indicator == .window || (indicator == .none && windowVisible && NSApp.isActive)
        var visiblePlates: [RecordingPlate] = []
        shownPlate = model.panelPlate
        switch shownPlate {
        case .question:
            if let plate = model.callEndPlate { visiblePlates.append(RecordingPlate(id: "call-end") { plate }) }
        case .reminder(let event):
            visiblePlates.append(reminderPlate(event, model: model))
        case .hint(let hint):
            if let plate = model.callHintPlate(hint) {
                visiblePlates.append(RecordingPlate(id: "call-hint-\(hint.id)") { plate })
            }
        case nil: break
        }
        if !showInWindow, let controller = model.recordings,
           indicator == .capsule || controller.startFailed, let problem = controller.problem {
            visiblePlates.append(RecordingPlate(id: "recording-problem", message: problem))
        }
        guard indicator == .capsule || !visiblePlates.isEmpty, let frame = visibleFrame() else {
            panel?.orderOut(nil)
            panel?.contentView = nil
            return
        }
        var capsule: AnyView?
        if indicator == .capsule, let controller = model.recordings {
            if let warning = controller.sourceWarning {
                visiblePlates.append(RecordingPlate(id: "recording-source", message: warning))
            }
            capsule = AnyView(LiveCapsule(controller: controller) { [weak self] in
                guard let self, self.model?.openRecordingNotes() == true else { return }
                self.openMain?()
            })
        }
        let overlay = panel ?? RecordingPanel()
        panel = overlay
        overlay.layout(capsule: capsule, plates: visiblePlates, in: frame)
        overlay.orderFrontRegardless()
    }

    private func reminderPlate(_ event: CalendarEvent, model: MeetModel) -> RecordingPlate {
        let controller = model.recordings
        let activeID = controller?.activeID
        let enabled = activeID == nil ? controller?.canRequestRecording == true
            : controller?.busy == false && controller?.resetting == false
        return RecordingPlate(id: "reminder-\(event.meetingID)") {
            MeetingReminderPlate(event: event, timeZone: model.displayTimeZone, timeFormat: model.timeFormat,
                                 recordingTitle: model.recordingTitle, canRecord: enabled) { [weak model] in
                Task { await model?.recordReminder(event, replacing: activeID) }
            } open: { [weak self] in
                guard let self, self.model?.openReminder(event) == true else { return }
                self.openMain?()
            } dismiss: { [weak model] in
                model?.dismissReminder(event)
            }
        }
    }
}
