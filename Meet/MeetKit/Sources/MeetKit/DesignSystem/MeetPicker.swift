import AppKit
import SwiftUI

// Shared picker for every property: a filter line, rows, an empty-results
// line and a bounded list on one glass sheet. Presentation stays in `meetPopover`
// (MeetPopoverPresentation.swift), which also keeps a single picker open at a time.

/// The one copy rule for picker filter lines (Linear: «Change status…»):
/// «Change <property>…» when the item has a value, «Choose <property>…» when it has none.
enum MeetPickerCopy {
    static func prompt(_ property: String, hasValue: Bool) -> String {
        (hasValue ? "Change " : "Choose ") + property.lowercased() + "…"
    }
}

enum MeetPickerMetrics {
    /// Seven rows, then the list scrolls inside the sheet.
    static let listHeight: CGFloat = MeetSize.controlMd * 7
}

struct MeetPickerEntry {
    let id: AnyHashable
    let autoSelect: Bool
    let action: () -> Void
    init<ID: Hashable>(_ id: ID, autoSelect: Bool = true, action: @escaping () -> Void) {
        self.id = AnyHashable(id)
        self.autoSelect = autoSelect
        self.action = action
    }
}

/// Shared keyboard/pointer highlight for pickers, kept inside the popover so moving
/// the highlight never re-renders the page beneath it.
@MainActor final class MeetPickerController: ObservableObject, MeetPopoverKeyHandler {
    struct ScrollRequest: Equatable {
        let id: AnyHashable
        let token: UInt64
        let anchor: UnitPoint?
    }

    @Published private(set) var highlighted: AnyHashable?
    @Published private(set) var scrollRequest: ScrollRequest?
    var dismiss: () -> Void = {}
    var keyPress: ((NSEvent) -> Bool)? = nil
    var mouseLocation: () -> NSPoint = { NSEvent.mouseLocation }

    private var entries: [MeetPickerEntry] = []
    private var initialID: AnyHashable?
    private var pendingFilter = ""
    private var lastFilter: String?
    private var initialized = false
    private var keyboardMouseOrigin: NSPoint?
    private var scrollToken: UInt64 = 0

    func configure(entries: [MeetPickerEntry], initial: AnyHashable?, filter: String, keyPress: ((NSEvent) -> Bool)?) {
        self.entries = entries; initialID = initial; pendingFilter = filter; self.keyPress = keyPress
    }

    /// Pure highlight read during body evaluation (handles frame 0 and headless renders).
    func activeHighlight(in entries: [MeetPickerEntry], initial: AnyHashable?, filter: String) -> AnyHashable? {
        let ids = entries.map(\.id)
        let fallback = entries.first(where: \.autoSelect)?.id ?? ids.first
        return activeHighlight(in: ids, initial: initial, fallback: fallback, filter: filter)
    }

    func activeHighlight(in ids: [AnyHashable], initial: AnyHashable?, fallback: AnyHashable? = nil, filter: String) -> AnyHashable? {
        let defaultID = fallback.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
        if initialized, lastFilter != filter { return defaultID }
        if let highlighted, ids.contains(highlighted) { return highlighted }
        if !initialized, let initial, ids.contains(initial) { return initial }
        return defaultID
    }

    func sync(ids: [AnyHashable], initial: AnyHashable?, filter: String, initialOpen: Bool = false, filterChanged: Bool = false) {
        let defaultID = defaultTarget(in: ids)
        if !initialized || initialOpen {
            initialized = true; lastFilter = filter
            let target = initial.flatMap { ids.contains($0) ? $0 : nil } ?? defaultID
            setHighlighted(target, scroll: target != nil, anchor: .center)
        } else if filterChanged || lastFilter != filter {
            lastFilter = filter
            setHighlighted(defaultID, scroll: defaultID != nil, anchor: nil)
        } else if let current = highlighted, ids.contains(current) {
            return
        } else {
            setHighlighted(defaultID, scroll: defaultID != nil, anchor: nil)
        }
    }

    private func defaultTarget(in ids: [AnyHashable]) -> AnyHashable? {
        let skipped = Set(entries.filter { !$0.autoSelect }.map(\.id))
        return ids.first { !skipped.contains($0) } ?? ids.first
    }

    func hover(_ id: AnyHashable) {
        if let origin = keyboardMouseOrigin {
            let now = mouseLocation()
            if hypot(now.x - origin.x, now.y - origin.y) < 1 { return }
            keyboardMouseOrigin = nil
        }
        if !initialized { initialized = true; lastFilter = pendingFilter }
        if highlighted != id { highlighted = id }
    }

    func move(_ delta: Int) {
        ensureSynced()
        guard !entries.isEmpty else { highlighted = nil; return }
        keyboardMouseOrigin = mouseLocation()
        let current = highlighted.flatMap { id in entries.firstIndex { $0.id == id } }
        let next = current.map { min(max(0, $0 + delta), entries.count - 1) } ?? (delta >= 0 ? 0 : entries.count - 1)
        setHighlighted(entries[next].id, scroll: true, anchor: nil)
    }

    @discardableResult
    func activateHighlighted() -> Bool {
        ensureSynced()
        guard let highlighted, let entry = entries.first(where: { $0.id == highlighted }) else { return false }
        entry.action()
        return true
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
        switch event.keyCode {
        case 125: move(1); return true
        case 126: move(-1); return true
        case 36, 76: if !event.isARepeat { _ = activateHighlighted() }; return true
        case 53: if !event.isARepeat { dismiss() }; return true
        default: return keyPress?(event) ?? false
        }
    }

    private func ensureSynced() {
        let ids = entries.map(\.id)
        if !initialized { sync(ids: ids, initial: initialID, filter: pendingFilter, initialOpen: true) }
        else if lastFilter != pendingFilter { sync(ids: ids, initial: initialID, filter: pendingFilter, filterChanged: true) }
        else if let current = highlighted, !ids.contains(current) { sync(ids: ids, initial: initialID, filter: pendingFilter) }
    }

    private func setHighlighted(_ id: AnyHashable?, scroll: Bool, anchor: UnitPoint?) {
        if highlighted != id { highlighted = id }
        if scroll, let id { scrollToken &+= 1; scrollRequest = ScrollRequest(id: id, token: scrollToken, anchor: anchor) }
    }
}

private struct MeetPickerBinding: ViewModifier {
    @ObservedObject var controller: MeetPickerController
    let entries: [MeetPickerEntry]
    let initial: AnyHashable?
    let filter: String
    let dismiss: (() -> Void)?
    let keyPress: ((NSEvent) -> Bool)?
    private var ids: [AnyHashable] { entries.map(\.id) }
    private func apply(ids: [AnyHashable]? = nil, filter: String? = nil, initialOpen: Bool = false, filterChanged: Bool = false) {
        let activeFilter = filter ?? self.filter
        controller.configure(entries: entries, initial: initial, filter: activeFilter, keyPress: keyPress)
        controller.sync(ids: ids ?? self.ids, initial: initial, filter: activeFilter,
                        initialOpen: initialOpen, filterChanged: filterChanged)
    }
    func body(content: Content) -> some View {
        content
            .background(MeetPopoverKeyBridge(handler: controller, onUpdate: {
                controller.configure(entries: entries, initial: initial, filter: filter, keyPress: keyPress)
            }, onAttach: { panel in
                if let panel { controller.dismiss = { [weak panel] in panel?.dismissPopover() } }
                else if let dismiss { controller.dismiss = dismiss }
            }).allowsHitTesting(false))
            .onAppear { apply(initialOpen: true) }
            .onChange(of: filter) { _, newFilter in apply(filter: newFilter, filterChanged: true) }
            .onChange(of: ids) { _, newIDs in apply(ids: newIDs) }
    }
}

extension View {
    func meetPicker(_ controller: MeetPickerController, entries: [MeetPickerEntry], initial: AnyHashable? = nil,
                    filter: String = "", dismiss: (() -> Void)? = nil,
                    keyPress: ((NSEvent) -> Bool)? = nil) -> some View {
        modifier(MeetPickerBinding(controller: controller, entries: entries, initial: initial,
                                   filter: filter, dismiss: dismiss, keyPress: keyPress))
    }
}

/// Routes pointer hover to a shared picker highlight (leaving never clears it),
/// or falls back to local hover for standalone rows outside a picker.
struct MeetPickerRowHover: ViewModifier {
    let onHighlight: (() -> Void)?
    @Binding var hover: Bool
    func body(content: Content) -> some View {
        if let onHighlight {
            content.onContinuousHover { phase in
                if case .active = phase { onHighlight() }
            }
        } else {
            content.meetHover($hover)
        }
    }
}

/// A picker row: glyph, title, optional trailing caption. No checkmarks:
/// the current value is an accent-tint row; hover and the keyboard highlight are
/// bg/active, because bg/hover is invisible on glass/sheet.
struct MeetPickerRow<Glyph: View>: View {
    let title: String
    var detail: String? = nil
    var selected = false
    var highlighted = false
    var onHighlight: (() -> Void)? = nil
    var secondary = false
    @ViewBuilder var glyph: Glyph
    let action: () -> Void
    @State private var hover = false
    @FocusState private var focused: Bool
    var body: some View {
        let isHighlighted = onHighlight != nil ? highlighted : (hover || highlighted)
        Button(action: action) {
            HStack(spacing: MeetSpace.s125) {
                glyph.frame(width: MeetSize.iconMd, height: MeetSize.iconMd)
                Text(title).meetText(.footnote).foregroundStyle((secondary ? MeetColor.textSecondary : .textPrimary).color)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: MeetSpace.s100)
                if let detail { Text(detail).meetText(.caption).foregroundStyle(MeetColor.textTertiary.color).lineLimit(1) }
            }.padding(.horizontal, MeetSpace.s100).frame(height: MeetSize.controlMd)
                .background(MeetPickerRowFill.fill(selected: selected, hover: isHighlighted).color,
                            in: RoundedRectangle(cornerRadius: MeetRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: MeetRadius.item))
        }.buttonStyle(.plain).modifier(MeetPickerRowHover(onHighlight: onHighlight, hover: $hover))
            .focusable().focused($focused).meetDialogFocusable(focused)
            .onKeyPress(.space) { action(); return .handled }
            .accessibilityLabel(detail.map { title + ", " + $0 } ?? title).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Row fill on the glass sheet (memory: picker presets).
enum MeetPickerRowFill {
    static func fill(selected: Bool, hover: Bool) -> MeetColor {
        selected ? .accentTint : hover ? .bgActive : .glassSheet
    }
}

/// The glass sheet every picker and small popover sits on.
struct MeetPickerSheet: ViewModifier {
    let width: CGFloat
    let label: String
    func body(content: Content) -> some View {
        content.padding(MeetSpace.s075).frame(width: width, alignment: .leading)
            .background(MeetColor.glassSheet.color, in: RoundedRectangle(cornerRadius: MeetRadius.popover))
            .overlay(RoundedRectangle(cornerRadius: MeetRadius.popover).strokeBorder(MeetColor.borderTertiary.color, lineWidth: MeetBorder.hairline))
            .compositingGroup()
            .shadow(color: MeetColor.shadowPopover.color, radius: MeetLayout.shadowRadius, y: MeetLayout.shadowY)
            .environment(\.meetSurface, .glassSheet)
            .accessibilityElement(children: .contain).accessibilityLabel(label)
    }
}

/// A stack of picker parts on the sheet.
struct MeetPickerSurface<Content: View>: View {
    var width: CGFloat = MeetPromisesMetrics.pickerWidth
    var label: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: .zero) { content }.modifier(MeetPickerSheet(width: width, label: label))
    }
}

/// The filter line on top of a picker; a text-only fallback keeps headless snapshots stable.
struct MeetPickerSearch: View {
    @Binding var query: String
    let prompt: String
    @FocusState private var focused: Bool
    @Environment(\.meetNativeControls) private var nativeControls
    var body: some View {
        Group {
            if nativeControls {
                TextField("", text: $query, prompt: Text(prompt).foregroundStyle(MeetColor.textTertiary.color))
                    .textFieldStyle(.plain).meetText(.footnote).foregroundStyle(MeetColor.textPrimary.color)
                    .focused($focused)
                    .onAppear { focused = true }
                    .background(MeetPickerSearchFocus().allowsHitTesting(false))
                    .accessibilityLabel(prompt)
            } else {
                Text(query.isEmpty ? prompt : query).meetText(.footnote)
                    .foregroundStyle((query.isEmpty ? MeetColor.textTertiary : .textPrimary).color)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, MeetSpace.s100).frame(height: MeetSize.controlMd)
        .overlay(alignment: .bottom) { MeetColor.borderSubtle.color.frame(height: MeetBorder.hairline) }
        .padding(.bottom, MeetSpace.s050)
    }
}

/// Ensures the picker text field actually claims AppKit first responder when mounted dynamically
/// inside a popover (e.g., switching SpeakerMenu to «New person…»), where SwiftUI `@FocusState`
/// in `onAppear` can be dropped before the NSTextField enters the key window.
private struct MeetPickerSearchFocus: NSViewRepresentable {
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) { view.requestFocusIfNeeded() }

    final class Anchor: NSView {
        private var confirmed = false
        private var scheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            confirmed = false
            scheduled = false
            requestFocusIfNeeded()
        }

        func requestFocusIfNeeded() {
            guard !confirmed, !scheduled, window != nil else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                guard !self.confirmed, let window = self.window else { return }
                if self.claim(in: window) { self.confirmed = true }
            }
        }

        private func claim(in window: NSWindow) -> Bool {
            guard let root = window.contentView else { return false }
            root.layoutSubtreeIfNeeded()
            let rect = convert(bounds, to: nil)
            let fields = editableFields(in: root)
            guard let field = fields.first(where: { $0.convert($0.bounds, to: nil).intersects(rect) }) ?? fields.first else {
                return false
            }
            if window.firstResponder === field.currentEditor() { return true }
            guard window.makeFirstResponder(field) else { return false }
            if let editor = field.currentEditor() as? NSTextView {
                let end = (editor.string as NSString).length
                editor.setSelectedRange(NSRange(location: end, length: 0))
            }
            return window.firstResponder === field.currentEditor()
        }

        private func editableFields(in view: NSView) -> [NSTextField] {
            var result: [NSTextField] = []
            if let field = view as? NSTextField, field.isEditable, field.acceptsFirstResponder, !field.isHidden {
                result.append(field)
            }
            for subview in view.subviews {
                result.append(contentsOf: editableFields(in: subview))
            }
            return result
        }
    }
}

/// Rows that scroll after seven, so no picker grows past the window.
struct MeetPickerList<Content: View>: View {
    var picker: MeetPickerController? = nil
    @ViewBuilder var content: Content
    /// Headless snapshots and text checks draw the rows without a scroll view.
    @Environment(\.meetNativeControls) private var nativeControls
    var body: some View {
        if nativeControls {
            if let picker {
                MeetPickerScrollList(picker: picker) { content }
            } else {
                ScrollView { VStack(spacing: .zero) { content } }
                    .scrollBounceBehavior(.basedOnSize).scrollIndicators(.never)
                    .frame(maxHeight: MeetPickerMetrics.listHeight).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            VStack(spacing: .zero) { content }
        }
    }
}

private struct MeetPickerScrollList<Content: View>: View {
    @ObservedObject var picker: MeetPickerController
    @ViewBuilder var content: Content
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView { VStack(spacing: .zero) { content } }
                .scrollBounceBehavior(.basedOnSize).scrollIndicators(.never)
                .frame(maxHeight: MeetPickerMetrics.listHeight).fixedSize(horizontal: false, vertical: true)
                .onAppear {
                    if let target = picker.scrollRequest?.id ?? picker.highlighted {
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
                .onChange(of: picker.scrollRequest) { _, request in
                    if let request { proxy.scrollTo(request.id, anchor: request.anchor) }
                }
        }
    }
}

/// «No results» and similar: a quiet line where rows would be.
struct MeetPickerEmptyRow: View {
    var text = "No results"
    var body: some View {
        Text(text).meetText(.footnote).foregroundStyle(MeetColor.textTertiary.color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, MeetSpace.s100).frame(height: MeetSize.controlMd)
    }
}

struct MeetPickerSeparator: View {
    var body: some View {
        MeetColor.borderSubtle.color.frame(height: MeetBorder.thin).padding(.horizontal, MeetSpace.s100).padding(.vertical, MeetSpace.s075)
    }
}
