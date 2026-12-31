import AppKit

/// Temporary, opt-in observation only. It never positions buttons or requests layout.
final class MeetWindowProbe {
    static let enabled = ProcessInfo.processInfo.environment["MEET_WINDOW_PROBE"] == "1"
    private static var currentRoute = "unknown"
    private static let routeNotification = Notification.Name("MeetWindowProbe.route")
    private static let buttons: [(String, NSWindow.ButtonType)] = [
        ("closeButton", .closeButton), ("miniaturizeButton", .miniaturizeButton), ("zoomButton", .zoomButton)
    ]
    private weak var view: NSView?
    private weak var observedWindow: NSWindow?
    private var windowObservers: [NSObjectProtocol] = []
    private var frameObservers: [NSObjectProtocol] = []
    private var frameViews: [(view: NSView, originallyPosted: Bool)] = []
    private var route = "unknown"
    private let emit: (String) -> Void

    init?(view: NSView, enabled: Bool = MeetWindowProbe.enabled,
          emit: @escaping (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }) {
        guard enabled else { return nil }
        self.view = view
        self.emit = emit
    }

    static func markRoute(_ route: String) {
        guard enabled else { return }
        currentRoute = route
        NotificationCenter.default.post(name: routeNotification, object: nil, userInfo: ["route": route])
    }

    func windowDidChange() {
        detach()
        guard let window = view?.window else { return }
        observedWindow = window
        route = Self.currentRoute
        let center = NotificationCenter.default
        for (name, event) in [
            (NSWindow.didResizeNotification, "didResize"),
            (NSWindow.didEndLiveResizeNotification, "didEndLiveResize"),
            (NSWindow.didBecomeKeyNotification, "didBecomeKey"),
            (NSWindow.didChangeScreenNotification, "didChangeScreen"),
            (NSWindow.didEnterFullScreenNotification, "didEnterFullScreen"),
            (NSWindow.didExitFullScreenNotification, "didExitFullScreen")
        ] {
            windowObservers.append(center.addObserver(forName: name, object: window, queue: nil) { [weak self] _ in
                self?.record(event)
            })
        }
        windowObservers.append(center.addObserver(forName: Self.routeNotification, object: nil, queue: nil) { [weak self] note in
            guard let self, let route = note.userInfo?["route"] as? String else { return }
            self.route = route
            self.record("routeChanged")
        })
        record("viewDidMoveToWindow")
    }

    func record(_ event: String) {
        guard let view, let window = observedWindow else { return }
        refreshFrameObservers(window: window)
        let snapshots: [[String: Any]] = Self.buttons.map { label, type in
            guard let button = window.standardWindowButton(type) else { return ["button": label, "missing": true] }
            var result: [String: Any] = ["button": label, "view": Self.identity(button),
                                         "frame": Self.rect(button.frame), "hidden": button.isHidden,
                                         "windowFrame": Self.rect(button.convert(button.bounds, to: nil))]
            if let parent = button.superview {
                result["parent"] = ["view": Self.identity(parent), "frame": Self.rect(parent.frame),
                                    "bounds": Self.rect(parent.bounds), "flipped": parent.isFlipped]
            }
            return result
        }
        let record: [String: Any] = [
            "probe": "MEET_WINDOW_PROBE", "timestamp": ISO8601DateFormatter().string(from: Date()),
            "uptime": ProcessInfo.processInfo.systemUptime, "event": event, "route": route,
            "window": window.windowNumber, "windowFrame": Self.rect(window.frame),
            "fullScreen": window.styleMask.contains(.fullScreen), "screen": window.screen?.localizedName ?? "none",
            "chromeFrame": Self.rect(view.frame), "chromeBounds": Self.rect(view.bounds), "buttons": snapshots
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return }
        emit(line)
    }

    private func refreshFrameObservers(window: NSWindow) {
        var views: [(String, NSView)] = []
        for (label, type) in Self.buttons {
            guard let button = window.standardWindowButton(type) else { continue }
            views.append((label, button))
            if let parent = button.superview, !views.contains(where: { $0.1 === parent }) {
                views.append((label + ".parent", parent))
            }
        }
        guard views.map({ ObjectIdentifier($0.1) }) != frameViews.map({ ObjectIdentifier($0.view) }) else { return }
        removeFrameObservers()
        for (label, frameView) in views {
            frameViews.append((frameView, frameView.postsFrameChangedNotifications))
            frameView.postsFrameChangedNotifications = true
            frameObservers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
                                                                          object: frameView, queue: nil) { [weak self] _ in
                self?.record("frameDidChange:" + label)
            })
        }
    }

    private func removeFrameObservers() {
        frameObservers.forEach { NotificationCenter.default.removeObserver($0) }
        frameObservers.removeAll()
        for item in frameViews { item.view.postsFrameChangedNotifications = item.originallyPosted }
        frameViews.removeAll()
    }

    private func detach() {
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowObservers.removeAll()
        removeFrameObservers()
        observedWindow = nil
    }

    func stop() { detach() }

    deinit { detach() }

    private static func identity(_ view: NSView) -> String { "\(type(of: view)):\(ObjectIdentifier(view))" }
    private static func rect(_ rect: CGRect) -> [CGFloat] { [rect.origin.x, rect.origin.y, rect.width, rect.height] }
}
