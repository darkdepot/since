import AppKit
import SwiftUI

extension NoteIconColor {
    var color: Color {
        if let preset { return preset.color }
        return Color(nsColor: MeetColor.nsColor(hex: rawValue))
    }

    /// NSColorPanel may provide Display P3, grayscale, or a translucent color.
    /// Persist only rounded, clamped sRGB bytes; opacity is deliberately discarded.
    init?(nsColor: NSColor) {
        guard let rgb = nsColor.usingColorSpace(.sRGB) else { return nil }
        let components = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
        guard components.allSatisfy(\.isFinite) else { return nil }
        let bytes = components.map { Int((min(1, max(0, $0)) * 255).rounded()) }
        self.init(rawValue: String(format: "#%02x%02x%02x", bytes[0], bytes[1], bytes[2]))
    }

    func checkmarkColor(dark: Bool) -> NSColor {
        let background = MeetColor.nsColor(hex: preset?.token.hex(dark: dark) ?? rawValue)
        let preferred = MeetColor.nsColor(hex: MeetColor.bgMain.hex(dark: dark)!)
        if Self.contrast(preferred, background) >= 3 { return preferred }
        return Self.contrast(.black, background) >= Self.contrast(.white, background) ? .black : .white
    }

    private static func contrast(_ first: NSColor, _ second: NSColor) -> CGFloat {
        func luminance(_ color: NSColor) -> CGFloat {
            let rgb = color.usingColorSpace(.sRGB)!
            let linear = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map {
                $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4)
            }
            return linear[0] * 0.2126 + linear[1] * 0.7152 + linear[2] * 0.0722
        }
        let a = luminance(first), b = luminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}

struct NoteIconColorCheckmark: View {
    let color: NoteIconColor
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        MeetIconView(icon: .check, size: MeetSize.iconXs)
            .foregroundStyle(Color(nsColor: color.checkmarkColor(dark: scheme == .dark)))
    }
}

struct CustomIconColorSwatch: View {
    let color: NoteIconColor?
    var body: some View {
        Circle().fill(AngularGradient(colors: [.statusError, .statusWarning, .calendarGreen,
            .statusInfo, .accentDefault, .calendarPurple, .statusError].map { (role: MeetColor) in role.color }, center: .center))
            .overlay {
                if let color {
                    Circle().fill(color.color)
                    NoteIconColorCheckmark(color: color)
                }
            }.frame(width: MeetIconPickerMetrics.swatch, height: MeetIconPickerMetrics.swatch)
    }
}

/// The stored selection, including owner identity even when two notes share a color.
struct NoteIconColorPanelSelection: Equatable {
    let ownerID: UUID?
    let icon: String?
    let tileColor: NoteTileColor
    var color: NoteIconColor { NoteIconAppearance(title: "", icon: icon, tileColor: tileColor).color }
}

/// Bind the panel to the Custom swatch's hosting window, independent of key focus.
struct NoteIconColorPanelAnchor: NSViewRepresentable {
    let controller: NoteIconColorPanel
    let selection: NoteIconColorPanelSelection
    func makeNSView(context: Context) -> NoteIconColorAnchorView { NoteIconColorAnchorView(controller: controller) }
    func updateNSView(_ view: NoteIconColorAnchorView, context: Context) {
        view.controller = controller
        controller.attach(to: view.window)
        controller.synchronize(selection)
    }
    static func dismantleNSView(_ view: NoteIconColorAnchorView, coordinator: ()) {
        view.controller?.attach(to: nil)
        view.controller = nil
    }
}

final class NoteIconColorAnchorView: NSView {
    weak var controller: NoteIconColorPanel?
    init(controller: NoteIconColorPanel) { self.controller = controller; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); controller?.attach(to: window) }
}

/// The shared panel is attached to this picker only while it is open. Closing
/// either surface removes its target and observer, so it cannot write to an old note.
@MainActor final class NoteIconColorPanel: NSObject, ObservableObject {
    private(set) var panel: NSColorPanel?
    private weak var pickerWindow: NSWindow?
    private var observer: NSObjectProtocol?
    private var changed: ((NoteIconColor) -> Void)?
    private var selection: NoteIconColorPanelSelection?
    private var originalOptions: (alpha: Bool, continuous: Bool)?

    func attach(to window: NSWindow?) {
        if window == nil || pickerWindow !== window { close(); pickerWindow = window }
        if window == nil { selection = nil }
    }

    func synchronize(_ current: NoteIconColorPanelSelection) {
        guard current != selection else { return }
        if let selection, selection.ownerID != current.ownerID { close() }
        selection = current
        synchronizeColor(current.color)
    }

    /// Only presentation changes here. Setting NSColorPanel.color sends actions,
    /// so all programmatic synchronization must disconnect its target first.
    func synchronizeColor(_ color: NoteIconColor) {
        guard let panel else { return }
        panel.setTarget(nil)
        panel.setAction(nil)
        panel.color = NSColor(color.color).withAlphaComponent(1)
        panel.setTarget(self)
        panel.setAction(#selector(colorChanged(_:)))
    }

    func open(initial: NoteIconColor, changed: @escaping (NoteIconColor) -> Void) {
        guard let pickerWindow else { return }
        let colors = panel ?? NSColorPanel.shared
        // Programmatic color/options changes also send actions. Opening/reopening
        // must not save a color before the user completes a selection.
        colors.setTarget(nil)
        colors.setAction(nil)
        if panel == nil {
            originalOptions = (colors.showsAlpha, colors.isContinuous)
            panel = colors
            pickerWindow.addChildWindow(colors, ordered: .above)
            observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: colors, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.detach() }
            }
        }
        self.changed = changed
        colors.showsAlpha = false
        // AppKit sends the completed selection, rather than every intermediate drag sample.
        colors.isContinuous = false
        synchronizeColor(initial)
        colors.orderFront(nil)
    }

    @objc func colorChanged(_ sender: NSColorPanel) {
        guard sender === panel, let value = NoteIconColor(nsColor: sender.color) else { return }
        // Every intentional completion reaches the owner. Only the transaction
        // knows whether another writer has changed the stored color meanwhile.
        changed?(value)
    }

    func close() {
        let panel = panel
        detach()
        panel?.orderOut(nil)
    }
    private func detach() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.setTarget(nil)
            panel.setAction(nil)
            if let originalOptions {
                panel.showsAlpha = originalOptions.alpha
                panel.isContinuous = originalOptions.continuous
            }
        }
        panel = nil
        changed = nil
        originalOptions = nil
    }
    isolated deinit { close() }
}
