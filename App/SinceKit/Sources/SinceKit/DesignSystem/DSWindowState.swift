import AppKit
import SwiftUI

private struct MeetFullScreenKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var meetFullScreen: Bool {
        get { self[MeetFullScreenKey.self] }
        set { self[MeetFullScreenKey.self] = newValue }
    }
}

/// Observe the owning window rather than NSApp.keyWindow, which may be a popover.
struct MeetWindowStateReader: NSViewRepresentable {
    @Binding var fullScreen: Bool
    let recordingPanel: RecordingPanelController
    func makeNSView(context: Context) -> WindowStateView {
        let view = WindowStateView { fullScreen = $0 }
        view.recordingPanel = recordingPanel
        return view
    }
    func updateNSView(_ view: WindowStateView, context: Context) {
        view.changed = { fullScreen = $0 }
    }
    static func dismantleNSView(_ view: WindowStateView, coordinator: ()) { view.stop() }

    final class WindowStateView: NSView {
        weak var recordingPanel: RecordingPanelController?
        var changed: (Bool) -> Void
        private var observers: [NSObjectProtocol] = []
        private var generation = 0
        init(changed: @escaping (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            recordingPanel?.attach(to: window)
            publish(window.styleMask.contains(.fullScreen))
            for (name, value) in [(NSWindow.didEnterFullScreenNotification, true),
                                  (NSWindow.didExitFullScreenNotification, false)] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    self?.publish(value)
                })
            }
        }
        private func publish(_ value: Bool) {
            let generation = generation
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation else { return }
                self.changed(value)
            }
        }
        func stop() {
            generation += 1
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
        }
        deinit { stop() }
    }
}
