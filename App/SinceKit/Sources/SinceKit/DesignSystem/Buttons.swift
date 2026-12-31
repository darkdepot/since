import SwiftUI

enum MeetButtonVariant: String, CaseIterable { case primary, secondary, outline, ghost, destructive, record }
enum MeetButtonSize: String, CaseIterable {
    case xs, sm, md, lg
    var height: CGFloat {
        switch self { case .xs: MeetSize.controlXs; case .sm: MeetSize.controlSm; case .md: MeetSize.controlMd; case .lg: MeetSize.controlLg }
    }
}
private struct MeasureToolbarGlyphsKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var meetMeasureToolbarGlyphs: Bool {
        get { self[MeasureToolbarGlyphsKey.self] }
        set { self[MeasureToolbarGlyphsKey.self] = newValue }
    }
}
/// Tests opt in to the actual glyph bounds of the two identified toolbar controls.
struct MeetButtonGlyphBounds: PreferenceKey {
    static var defaultValue: [MeetToolbarControl: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [MeetToolbarControl: Anchor<CGRect>], nextValue: () -> [MeetToolbarControl: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}
struct MeetButton: View {
    var title: String = ""
    var variant: MeetButtonVariant = .outline
    var size: MeetButtonSize = .md
    var icon: MeetIcon? = nil
    var secondIcon: MeetIcon? = nil
    var iconSize: CGFloat = MeetSize.iconMd
    var iconRotation: Angle = .zero
    var iconColor: MeetColor? = nil
    var horizontalPadding: CGFloat? = nil
    var contentGap: CGFloat? = nil
    var measuredToolbarControl: MeetToolbarControl? = nil
    // A presented menu keeps its trigger pressed while AppKit tracks selection.
    var active = false
    var onFocusChange: (Bool) -> Void = { _ in }
    var action: () -> Void
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.meetPreviewState) private var preview
    @Environment(\.meetMeasureToolbarGlyphs) private var measureToolbarGlyphs
    private var glyphColor: MeetColor? {
        if !enabled || preview == .disabled { return nil }
        return iconColor ?? (variant == .outline ? .textBody : nil)
    }
    @ViewBuilder private func glyph(_ icon: MeetIcon, rotation: Angle = .zero) -> some View {
        let image = MeetIconView(icon: icon, size: iconSize).rotationEffect(rotation).accessibilityHidden(true)
        if let glyphColor { measuredGlyph(image.foregroundStyle(glyphColor.color)) } else { measuredGlyph(image) }
    }
    @ViewBuilder private func measuredGlyph<Glyph: View>(_ glyph: Glyph) -> some View {
        if measureToolbarGlyphs, let measuredToolbarControl {
            glyph.anchorPreference(key: MeetButtonGlyphBounds.self, value: .bounds) { [measuredToolbarControl: $0] }
        } else {
            glyph
        }
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: contentGap ?? (secondIcon != nil || size == .sm || size == .xs ? MeetSpace.s075 : MeetSpace.s100)) {
                if let icon { glyph(icon, rotation: iconRotation) }
                if !title.isEmpty { Text(title).lineLimit(1) }
                if let secondIcon { glyph(secondIcon) }
            }
        }
        .buttonStyle(MeetButtonStyle(variant: variant, size: size, iconOnly: title.isEmpty && secondIcon == nil, focused: focused, active: active, horizontalPadding: horizontalPadding))
        .focused($focused).focusEffectDisabled()
        .onChange(of: focused, initial: true) { _, value in onFocusChange(value) }
        .meetDialogFocusable(focused)
    }
}
struct MeetButtonStyle: ButtonStyle {
    var variant: MeetButtonVariant
    var size: MeetButtonSize
    var iconOnly = false
    var focused = false
    var active = false
    var horizontalPadding: CGFloat? = nil
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.meetPreviewState) private var preview
    @Environment(\.meetSurface) private var surface
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        let state: MeetControlState = !enabled || preview == .disabled ? .disabled
            : preview == .focusHover ? .hover
            : preview ?? (configuration.isPressed || active ? .pressed : hovering ? .hover : .normal)
        let showFocus = state != .disabled && (focused || preview == .focus || preview == .focusHover)
        let palette = colors(state)
        configuration.label.meetText(size == .xs ? .captionStrong : .footnoteStrong)
            .foregroundStyle(palette.fg.color)
            .padding(.horizontal, iconOnly ? 0 : horizontalPadding ?? (size == .sm || size == .xs ? MeetSpace.s125 : MeetSpace.s150))
            .frame(width: iconOnly ? size.height : nil, height: size.height)
            .background(palette.bg?.color ?? .clear, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.border?.color ?? .clear, lineWidth: MeetBorder.hairline))
            .contentShape(Capsule()).meetHover($hovering).meetFocus(showFocus)
            // Press feedback: 0.97 on mouse-down, back on release (Reduce Motion: colour only).
            .scaleEffect(configuration.isPressed && enabled && preview == nil && !reduceMotion ? MeetMotion.pressScale : 1)
            .animation(configuration.isPressed ? MeetMotion.pressIn : MeetMotion.pressOut, value: configuration.isPressed)
    }
    func colors(_ state: MeetControlState) -> (bg: MeetColor?, fg: MeetColor, border: MeetColor?) {
        if state == .disabled {
            switch variant {
            case .primary, .destructive, .record: return (.bgActive, .textDisabled, .bgActive)
            case .secondary: return (.bgSurface, .textDisabled, .borderSubtle)
            case .outline: return (nil, .textDisabled, .borderSubtle)
            case .ghost: return (nil, .textDisabled, nil)
            }
        }
        switch variant {
        case .primary:
            let bg: MeetColor = state == .pressed || state == .hover ? .buttonPrimaryHover : .buttonPrimaryBg
            return (bg, .buttonPrimaryFg, bg)
        case .secondary:
            // bg/hover is invisible on glass/sheet, so popover buttons start one step up (Wonder rule).
            if surface == .glassSheet {
                return (state == .normal ? .bgActive : .borderTertiary, .textPrimary, .borderTertiary)
            }
            return (state == .pressed ? .bgNavActive : state == .hover ? .bgActive : .bgHover,
                    state == .pressed ? .textBody : .textPrimary, state == .hover ? .borderTertiary : .borderStrong)
        case .outline: return (state == .pressed ? .bgActive : state == .hover ? .bgHover : nil, .textPrimary, state == .pressed ? .borderTertiary : .borderStrong)
        case .ghost:
            // bg/hover is invisible on glass/sheet (#232325 on #212122); step up there.
            let hover: MeetColor = surface == .glassSheet ? .bgActive : .bgHover
            let pressed: MeetColor = surface == .glassSheet ? .borderTertiary : .bgActive
            return (state == .pressed ? pressed : state == .hover ? hover : nil, state == .hover || state == .pressed ? .textPrimary : .textBody, nil)
        case .destructive: return (.buttonDestructiveBg, .buttonPrimaryFg, .buttonDestructiveBg)
        case .record:
            let bg: MeetColor = state == .pressed || state == .hover ? .buttonRecordHover : .buttonRecordBg
            return (bg, .buttonRecordFg, bg)
        }
    }
}

/// The one app toggle: 34×20 in settings rows, 28×16 beside a caption («Create more»).
struct MeetToggle: View {
    enum Size { case regular, small }
    let label: String
    @Binding var isOn: Bool
    var size: Size = .regular
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.meetPreviewState) private var preview
    var body: some View {
        let disabled = !enabled || preview == .disabled
        Toggle(label, isOn: $isOn)
            .toggleStyle(Style(label: label, size: size, disabled: disabled, focused: focused || preview == .focus))
            .focused($focused).focusEffectDisabled()
    }
    private struct Style: ToggleStyle {
        let label: String
        let size: Size
        var disabled: Bool
        var focused: Bool
        func makeBody(configuration: Configuration) -> some View {
            let small = size == .small
            let knob = small ? MeetSize.toggleSmallKnob : MeetSize.toggleKnob
            Button { configuration.isOn.toggle() } label: {
                // Off track uses toggle/off with a white knob in both themes for >= 3:1 contrast.
                Capsule().fill((configuration.isOn ? MeetColor.toggleOn : disabled ? .bgNavActive : .toggleOff).color)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle().fill((disabled && !configuration.isOn ? MeetColor.textFaint : .toggleKnob).color)
                            .frame(width: knob, height: knob).padding(MeetSpace.s025)
                    }.frame(width: small ? MeetSize.toggleSmallWidth : MeetSize.toggleWidth,
                            height: small ? MeetSize.toggleSmallHeight : MeetSize.toggleHeight)
            }.buttonStyle(.plain).meetFocus(focused)
                .compositingGroup()
                .opacity(disabled && configuration.isOn ? MeetMotion.disabledOpacity : 1)
                .accessibilityLabel(label).accessibilityValue(configuration.isOn ? "On" : "Off")
                .animation(MeetMotion.toggle, value: configuration.isOn)
        }
    }
}

struct MeetTab: View {
    let title: String
    /// A count after the title in text/tertiary («Promises 4»).
    var detail: String? = nil
    var selected = false
    var action: () -> Void = {}
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.meetPreviewState) private var preview
    var body: some View {
        let disabled = !enabled || preview == .disabled
        let active = !disabled && (selected || preview == .selected)
        let hovering = !disabled && (hover || preview == .hover)
        Button(action: action) {
            HStack(spacing: MeetSpace.s050) {
                Text(title).meetText(.footnoteStrong).lineLimit(1)
                    .foregroundStyle((active || hovering ? MeetColor.textPrimary : .textSecondary).color)
                if let detail {
                    Text(detail).meetText(.footnote).foregroundStyle(MeetColor.textTertiary.color).lineLimit(1)
                        .contentTransition(.numericText()).animation(MeetMotion.count, value: detail)
                }
            }
                .padding(.horizontal, MeetSpace.s150).frame(height: MeetSize.controlSm)
                .background((!disabled && active ? MeetColor.bgActive : !disabled && hovering ? .bgHover : .bgSurface).color, in: Capsule())
                .overlay(Capsule().strokeBorder((!disabled && active ? MeetColor.borderTertiary : !disabled && hovering ? .borderStrong : .borderSubtle).color, lineWidth: MeetBorder.hairline))
                .opacity(disabled ? MeetMotion.disabledOpacity : 1)
        }.buttonStyle(.plain).meetHover($hover).focused($focus).focusEffectDisabled()
            .meetFocus(focus || preview == .focus).accessibilityAddTraits(active ? .isSelected : [])
    }
}
struct MeetTabs: View {
    @Binding var selection: NoteTab
    var notesEnabled: Bool
    /// The meeting's promises; nil hides the Promises tab (hosts without promises).
    var promisesCount: Int?
    init(selection: Binding<NoteTab> = .constant(.transcript), notesEnabled: Bool = NoteTab.notesEnabled, promisesCount: Int? = nil) {
        _selection = selection; self.notesEnabled = notesEnabled; self.promisesCount = promisesCount
    }
    var body: some View {
        HStack(spacing: MeetSpace.s050) {
            ForEach(NoteTab.allCases.filter { $0 != .promises || promisesCount != nil }, id: \.self) { tab in
                MeetTab(title: tab.rawValue, detail: tab == .promises ? promisesCount.flatMap { $0 > 0 ? "\($0)" : nil } : nil,
                        selected: selection == tab) { selection = tab }
                    .accessibilityIdentifier("note-tab-\(tab.rawValue.lowercased())")
                    .disabled(tab == .notes && !notesEnabled)
            }
        }
    }
}

/// Blur as a transition modifier (bridges a glyph swap).
struct MeetBlur: ViewModifier {
    let radius: CGFloat
    func body(content: Content) -> some View { content.blur(radius: radius) }
}

/// Secondary button that confirms a copy in place: the copy glyph springs into a
/// green check, the label cross-fades to «Copied» and the pill eases to the new
/// label width on the same spring. Reduce Motion keeps only the fade.
struct MeetCopyButton: View {
    var title: String
    var copiedTitle = "Copied"
    var copied: Bool
    var action: () -> Void
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var glyphTransition: AnyTransition {
        reduceMotion ? .opacity : .scale(scale: MeetMotion.confirmGlyphScale).combined(with: .opacity)
            .combined(with: .modifier(active: MeetBlur(radius: MeetMotion.confirmGlyphBlur), identity: MeetBlur(radius: 0)))
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: MeetSpace.s100) {
                ZStack {
                    if copied {
                        MeetIconView(icon: .check, size: MeetSize.iconMd)
                            .foregroundStyle(MeetColor.statusSuccess.color).transition(glyphTransition)
                    } else {
                        MeetIconView(icon: .copy, size: MeetSize.iconMd)
                            .foregroundStyle(MeetColor.textBody.color).transition(glyphTransition)
                    }
                }.frame(width: MeetSize.iconMd, height: MeetSize.iconMd).accessibilityHidden(true)
                Text(copied ? copiedTitle : title).lineLimit(1).fixedSize()
                    .id(copied).transition(.opacity)
            }
        }
        .buttonStyle(MeetButtonStyle(variant: .secondary, size: .md, focused: focused))
        // On the whole button, so the pill eases to the new label width.
        .animation(reduceMotion ? .easeInOut(duration: MeetMotion.fast) : MeetMotion.confirm, value: copied)
        .focused($focused).focusEffectDisabled()
        .accessibilityLabel(copied ? copiedTitle : title)
    }
}

/// The round icon button of the whole window: 24 in rows and card headers, 32 in bars, 28 for Send.
/// The size is both the hover circle and the click area; `slot` keeps an older 20 or 22 pt place,
/// so neighbours do not move. On a highlighted row (`.raised`) or the gray promise group header
/// (`.header`) the fill steps up: bg/hover on bg/hover is invisible (so does glass/sheet, as `MeetButton`).
struct MeetIconButton<Glyph: View>: View {
    enum Backdrop { case plain, raised, header }
    let label: String
    var size: CGFloat = MeetSize.controlXs
    var slot: CGFloat? = nil
    var backdrop = Backdrop.plain
    /// Send: the primary button's colours.
    var primary = false
    /// Its menu or picker is open (or the Inbox filter is on): the fill stays.
    var active = false
    /// False: drawn clear until hovered or focused (Reply, the sidebar «+»); VoiceOver and Tab still reach it.
    var revealed = true
    var help: String? = nil
    let action: () -> Void
    @ViewBuilder var glyph: Glyph
    @State private var hover = false
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.meetPreviewState) private var preview
    @Environment(\.meetSurface) private var surface
    var body: some View {
        let lit = enabled && (hover || active || preview == .hover)
        Button(action: action) {
            glyph.foregroundStyle(glyphColor(lit: lit))
                .frame(width: size, height: size)
                .background(fill(lit: lit)?.color ?? .clear, in: Circle())
                .contentShape(Circle())
        }.buttonStyle(.plain).meetHover($hover).focused($focused)
            .padding(slot.map { ($0 - size) / 2 } ?? 0)
            .help(help ?? label).accessibilityLabel(label)
    }
    private func glyphColor(lit: Bool) -> Color {
        if !enabled { return MeetColor.textDisabled.color }
        if primary { return MeetColor.buttonPrimaryFg.color }
        if !(revealed || lit || focused) { return .clear }
        return (lit ? MeetColor.textPrimary : .textSecondary).color
    }
    private func fill(lit: Bool) -> MeetColor? {
        if primary { return !enabled ? .bgHover : lit ? .buttonPrimaryHover : .buttonPrimaryBg }
        guard lit else { return nil }
        switch surface == .glassSheet && backdrop == .plain ? .raised : backdrop {
        case .plain: return active ? .bgActive : .bgHover
        case .raised: return .bgActive
        case .header: return .borderStrong
        }
    }
}

/// A value that opens a picker or starts an edit (properties, sort headers): bg/hover 24 high,
/// radius 6, on hover and while its picker is open. The fill reaches 6 pt past the content, so nothing moves.
struct MeetInlineButton<Label: View>: View {
    var open = false
    let action: () -> Void
    @ViewBuilder var label: Label
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.meetPreviewState) private var preview
    var body: some View {
        Button(action: action) {
            label.padding(.horizontal, MeetSpace.s075).frame(height: MeetSize.controlXs)
                .background(open || hover || preview == .hover ? MeetColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.sm))
                .contentShape(RoundedRectangle(cornerRadius: MeetRadius.sm))
        }.buttonStyle(.plain).meetHover($hover).focused($focus).focusEffectDisabled().meetFocus(focus, radius: MeetRadius.sm)
            .padding(.horizontal, -MeetSpace.s075)
    }
}

/// A page's own icon (space, meeting, document, photo, logo): bare at rest; hover and its open picker
/// show the bg/hover tile 8 pt around it, as the space header (F1a). The tile is drawn behind and
/// outside the icon's frame: nothing moves and a photo or logo keeps its colours.
struct MeetPageIconButton<Icon: View>: View {
    let label: String
    var open = false
    let action: () -> Void
    @ViewBuilder var icon: Icon
    @State private var hover = false
    @Environment(\.meetPreviewState) private var preview
    var body: some View {
        Button(action: action) {
            icon.padding(MeetSpace.s100)
                .background(open || hover || preview == .hover ? MeetColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.card))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).meetHover($hover).padding(-MeetSpace.s100).accessibilityLabel(label)
    }
}
