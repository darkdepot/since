import SwiftUI
import AppKit

/// Places native window buttons in the coordinates used by the approved shell.
struct MeetWindowChrome: NSViewRepresentable {
    var searchPresented = false
    var layoutKind: MeetWindowLayout? = nil
    func makeNSView(context: Context) -> ChromeView {
        let view = ChromeView(searchPresented: searchPresented)
        view.layoutKind = layoutKind
        return view
    }
    func updateNSView(_ view: ChromeView, context: Context) {
        // Relayout only on a change: every MeetView update reached here.
        guard view.searchPresented != searchPresented || view.layoutKind != layoutKind else { return }
        view.searchPresented = searchPresented; view.layoutKind = layoutKind; view.needsLayout = true
    }

    static func trafficLightFrame(index: Int, size: CGSize, layout: MeetWindowLayout? = nil) -> CGRect {
        let origin = (layout ?? .home).trafficLightsOrigin
        let center = CGPoint(x: origin.x + MeetSize.iconXs / 2 + CGFloat(index) * (MeetSize.iconXs + MeetSpace.s100),
                             y: origin.y + MeetSize.iconXs / 2)
        return CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
    }

    final class ChromeView: NSView {
        var searchPresented: Bool
        var layoutKind: MeetWindowLayout?
        private var probe: MeetWindowProbe?
        private struct ButtonObservation {
            weak var button: NSButton?
            weak var parent: NSView?
            let originallyPosted: Bool
            let token: NSObjectProtocol
        }
        private var buttonObservations: [ButtonObservation] = []
        private var isPositioning = false
        private var frameUpdateScheduled = false
        private var observationGeneration = 0
        init(searchPresented: Bool = false) {
            self.searchPresented = searchPresented; super.init(frame: .zero)
            probe = MeetWindowProbe(view: self)
        }
        required init?(coder: NSCoder) { return nil }
        override var isFlipped: Bool { true }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            probe?.stop()
            removeButtonObservers()
            super.viewWillMove(toWindow: newWindow)
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            refreshButtonObservers()
            probe?.windowDidChange()
            needsLayout = true
        }
        override func layout() {
            probe?.record("layout:before")
            defer { probe?.record("layout:after") }
            super.layout()
            positionButtons()
        }

        private func positionButtons() {
            guard !isPositioning else { return }
            guard let window, bounds.width > 0, bounds.height > 0 else { return }
            refreshButtonObservers()
            isPositioning = true
            defer { isPositioning = false }
            let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
            // AppKit can reset all button frames when any button's visibility changes.
            // Finish those changes before placing even the first button.
            for type in buttons {
                guard let button = window.standardWindowButton(type) else { continue }
                if button.isHidden != searchPresented { button.isHidden = searchPresented }
            }
            for (index, type) in buttons.enumerated() {
                guard let button = window.standardWindowButton(type), let parent = button.superview else { continue }
                // Modal Search draws inert replicas below its full-window scrim.
                let frame = MeetWindowChrome.trafficLightFrame(index: index, size: button.frame.size, layout: layoutKind)
                let converted = convert(frame, to: parent)
                if button.frame != converted { button.frame = converted }
            }
        }

        private func refreshButtonObservers() {
            let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
                .compactMap { window?.standardWindowButton($0) }
            if buttons.count == buttonObservations.count,
               zip(buttons, buttonObservations).allSatisfy({ $0 === $1.button && $0.superview === $1.parent }) { return }
            removeButtonObservers()
            for button in buttons {
                let originallyPosted = button.postsFrameChangedNotifications
                button.postsFrameChangedNotifications = true
                let token = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
                                                                  object: button, queue: nil) { [weak self] _ in
                    self?.buttonFrameDidChange()
                }
                buttonObservations.append(ButtonObservation(button: button, parent: button.superview,
                                                             originallyPosted: originallyPosted, token: token))
            }
        }

        private func buttonFrameDidChange() {
            guard !isPositioning, !frameUpdateScheduled else { return }
            frameUpdateScheduled = true
            let generation = observationGeneration
            // AppKit can reset several buttons in one batch. Apply after that batch,
            // rather than fighting its layout from inside a frame notification.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.observationGeneration == generation else { return }
                self.frameUpdateScheduled = false
                self.positionButtons()
            }
        }

        private func removeButtonObservers() {
            observationGeneration += 1
            frameUpdateScheduled = false
            for observation in buttonObservations {
                NotificationCenter.default.removeObserver(observation.token)
                observation.button?.postsFrameChangedNotifications = observation.originallyPosted
            }
            buttonObservations.removeAll()
        }

        deinit {
            probe?.stop()
            removeButtonObservers()
        }
    }
}
