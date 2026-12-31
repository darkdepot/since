import SwiftUI

enum DSButtonVariant: String, CaseIterable { case primary, secondary, outline, ghost, destructive, record }
enum DSButtonSize: String, CaseIterable {
    case xs, sm, md, lg
    var height: CGFloat {
        switch self { case .xs: DSSize.controlXs; case .sm: DSSize.controlSm; case .md: DSSize.controlMd; case .lg: DSSize.controlLg }
    }
}
private struct MeasureToolbarGlyphsKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var dsMeasureToolbarGlyphs: Bool {
        get { self[MeasureToolbarGlyphsKey.self] }
        set { self[MeasureToolbarGlyphsKey.self] = newValue }
    }
}
/// Tests opt in to the actual glyph bounds of the two identified toolbar controls.
struct DSButtonGlyphBounds: PreferenceKey {
    static var defaultValue: [DSToolbarControl: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [DSToolbarControl: Anchor<CGRect>], nextValue: () -> [DSToolbarControl: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}
struct DSButton: View {
    var title: String = ""
    var variant: DSButtonVariant = .outline
    var size: DSButtonSize = .md
    var icon: DSIcon? = nil
    var secondIcon: DSIcon? = nil
    var iconSize: CGFloat = DSSize.iconMd
    var iconRotation: Angle = .zero
    var iconColor: DSColor? = nil
    var horizontalPadding: CGFloat? = nil
    var contentGap: CGFloat? = nil
    var measuredToolbarControl: DSToolbarControl? = nil
    // A presented menu keeps its trigger pressed while AppKit tracks selection.
    var active = false
    var onFocusChange: (Bool) -> Void = { _ in }
    var action: () -> Void
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.dsPreviewState) private var preview
    @Environment(\.dsMeasureToolbarGlyphs) private var measureToolbarGlyphs
    private var glyphColor: DSColor? {
        if !enabled || preview == .disabled { return nil }
        return iconColor ?? (variant == .outline ? .textBody : nil)
    }
    @ViewBuilder private func glyph(_ icon: DSIcon, rotation: Angle = .zero) -> some View {
        let image = DSIconView(icon: icon, size: iconSize).rotationEffect(rotation).accessibilityHidden(true)
        if let glyphColor { measuredGlyph(image.foregroundStyle(glyphColor.color)) } else { measuredGlyph(image) }
    }
    @ViewBuilder private func measuredGlyph<Glyph: View>(_ glyph: Glyph) -> some View {
        if measureToolbarGlyphs, let measuredToolbarControl {
            glyph.anchorPreference(key: DSButtonGlyphBounds.self, value: .bounds) { [measuredToolbarControl: $0] }
        } else {
            glyph
        }
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: contentGap ?? (secondIcon != nil || size == .sm || size == .xs ? DSSpace.s075 : DSSpace.s100)) {
                if let icon { glyph(icon, rotation: iconRotation) }
                if !title.isEmpty { Text(title).lineLimit(1) }
                if let secondIcon { glyph(secondIcon) }
            }
        }
        .buttonStyle(DSButtonStyle(variant: variant, size: size, iconOnly: title.isEmpty && secondIcon == nil, focused: focused, active: active, horizontalPadding: horizontalPadding))
        .focused($focused).focusEffectDisabled()
        .onChange(of: focused, initial: true) { _, value in onFocusChange(value) }
        .dsDialogFocusable(focused)
    }
}
struct DSButtonStyle: ButtonStyle {
    var variant: DSButtonVariant
    var size: DSButtonSize
    var iconOnly = false
    var focused = false
    var active = false
    var horizontalPadding: CGFloat? = nil
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.dsPreviewState) private var preview
    @Environment(\.dsSurface) private var surface
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        let state: DSControlState = !enabled || preview == .disabled ? .disabled
            : preview == .focusHover ? .hover
            : preview ?? (configuration.isPressed || active ? .pressed : hovering ? .hover : .normal)
        let showFocus = state != .disabled && (focused || preview == .focus || preview == .focusHover)
        let palette = colors(state)
        configuration.label.dsText(size == .xs ? .captionStrong : .footnoteStrong)
            .foregroundStyle(palette.fg.color)
            .padding(.horizontal, iconOnly ? 0 : horizontalPadding ?? (size == .sm || size == .xs ? DSSpace.s125 : DSSpace.s150))
            .frame(width: iconOnly ? size.height : nil, height: size.height)
            .background(palette.bg?.color ?? .clear, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.border?.color ?? .clear, lineWidth: DSBorder.hairline))
            .contentShape(Capsule()).dsHover($hovering).dsFocus(showFocus)
            // Press feedback: 0.97 on mouse-down, back on release (Reduce Motion: colour only).
            .scaleEffect(configuration.isPressed && enabled && preview == nil && !reduceMotion ? DSMotion.pressScale : 1)
            .animation(configuration.isPressed ? DSMotion.pressIn : DSMotion.pressOut, value: configuration.isPressed)
    }
    func colors(_ state: DSControlState) -> (bg: DSColor?, fg: DSColor, border: DSColor?) {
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
            let bg: DSColor = state == .pressed || state == .hover ? .buttonPrimaryHover : .buttonPrimaryBg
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
            let hover: DSColor = surface == .glassSheet ? .bgActive : .bgHover
            let pressed: DSColor = surface == .glassSheet ? .borderTertiary : .bgActive
            return (state == .pressed ? pressed : state == .hover ? hover : nil, state == .hover || state == .pressed ? .textPrimary : .textBody, nil)
        case .destructive: return (.buttonDestructiveBg, .buttonPrimaryFg, .buttonDestructiveBg)
        case .record:
            let bg: DSColor = state == .pressed || state == .hover ? .buttonRecordHover : .buttonRecordBg
            return (bg, .buttonRecordFg, bg)
        }
    }
}

/// The one app toggle: 34×20 in settings rows, 28×16 beside a caption («Create more»).
struct DSToggle: View {
    enum Size { case regular, small }
    let label: String
    @Binding var isOn: Bool
    var size: Size = .regular
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.dsPreviewState) private var preview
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
            let knob = small ? DSSize.toggleSmallKnob : DSSize.toggleKnob
            Button { configuration.isOn.toggle() } label: {
                // Off track uses toggle/off with a white knob in both themes for >= 3:1 contrast.
                Capsule().fill((configuration.isOn ? DSColor.toggleOn : disabled ? .bgNavActive : .toggleOff).color)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle().fill((disabled && !configuration.isOn ? DSColor.textFaint : .toggleKnob).color)
                            .frame(width: knob, height: knob).padding(DSSpace.s025)
                    }.frame(width: small ? DSSize.toggleSmallWidth : DSSize.toggleWidth,
                            height: small ? DSSize.toggleSmallHeight : DSSize.toggleHeight)
            }.buttonStyle(.plain).dsFocus(focused)
                .compositingGroup()
                .opacity(disabled && configuration.isOn ? DSMotion.disabledOpacity : 1)
                .accessibilityLabel(label).accessibilityValue(configuration.isOn ? "On" : "Off")
                .animation(DSMotion.toggle, value: configuration.isOn)
        }
    }
}

struct DSTab: View {
    let title: String
    /// A count after the title in text/tertiary («Promises 4»).
    var detail: String? = nil
    var selected = false
    var action: () -> Void = {}
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.dsPreviewState) private var preview
    var body: some View {
        let disabled = !enabled || preview == .disabled
        let active = !disabled && (selected || preview == .selected)
        let hovering = !disabled && (hover || preview == .hover)
        Button(action: action) {
            HStack(spacing: DSSpace.s050) {
                Text(title).dsText(.footnoteStrong).lineLimit(1)
                    .foregroundStyle((active || hovering ? DSColor.textPrimary : .textSecondary).color)
                if let detail {
                    Text(detail).dsText(.footnote).foregroundStyle(DSColor.textTertiary.color).lineLimit(1)
                        .contentTransition(.numericText()).animation(DSMotion.count, value: detail)
                }
            }
                .padding(.horizontal, DSSpace.s150).frame(height: DSSize.controlSm)
                .background((!disabled && active ? DSColor.bgActive : !disabled && hovering ? .bgHover : .bgSurface).color, in: Capsule())
                .overlay(Capsule().strokeBorder((!disabled && active ? DSColor.borderTertiary : !disabled && hovering ? .borderStrong : .borderSubtle).color, lineWidth: DSBorder.hairline))
                .opacity(disabled ? DSMotion.disabledOpacity : 1)
        }.buttonStyle(.plain).dsHover($hover).focused($focus).focusEffectDisabled()
            .dsFocus(focus || preview == .focus).accessibilityAddTraits(active ? .isSelected : [])
    }
}
struct DSTabs: View {
    @Binding var selection: NoteTab
    var notesEnabled: Bool
    /// The meeting's promises; nil hides the Promises tab (hosts without promises).
    var promisesCount: Int?
    init(selection: Binding<NoteTab> = .constant(.transcript), notesEnabled: Bool = NoteTab.notesEnabled, promisesCount: Int? = nil) {
        _selection = selection; self.notesEnabled = notesEnabled; self.promisesCount = promisesCount
    }
    var body: some View {
        HStack(spacing: DSSpace.s050) {
            ForEach(NoteTab.allCases.filter { $0 != .promises || promisesCount != nil }, id: \.self) { tab in
                DSTab(title: tab.rawValue, detail: tab == .promises ? promisesCount.flatMap { $0 > 0 ? "\($0)" : nil } : nil,
                        selected: selection == tab) { selection = tab }
                    .accessibilityIdentifier("note-tab-\(tab.rawValue.lowercased())")
                    .disabled(tab == .notes && !notesEnabled)
            }
        }
    }
}

/// Blur as a transition modifier (bridges a glyph swap).
struct DSBlur: ViewModifier {
    let radius: CGFloat
    func body(content: Content) -> some View { content.blur(radius: radius) }
}

/// Secondary button that confirms a copy in place: the copy glyph springs into a
/// green check, the label cross-fades to «Copied» and the pill eases to the new
/// label width on the same spring. Reduce Motion keeps only the fade.
struct DSCopyButton: View {
    var title: String
    var copiedTitle = "Copied"
    var copied: Bool
    var action: () -> Void
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var glyphTransition: AnyTransition {
        reduceMotion ? .opacity : .scale(scale: DSMotion.confirmGlyphScale).combined(with: .opacity)
            .combined(with: .modifier(active: DSBlur(radius: DSMotion.confirmGlyphBlur), identity: DSBlur(radius: 0)))
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: DSSpace.s100) {
                ZStack {
                    if copied {
                        DSIconView(icon: .check, size: DSSize.iconMd)
                            .foregroundStyle(DSColor.statusSuccess.color).transition(glyphTransition)
                    } else {
                        DSIconView(icon: .copy, size: DSSize.iconMd)
                            .foregroundStyle(DSColor.textBody.color).transition(glyphTransition)
                    }
                }.frame(width: DSSize.iconMd, height: DSSize.iconMd).accessibilityHidden(true)
                Text(copied ? copiedTitle : title).lineLimit(1).fixedSize()
                    .id(copied).transition(.opacity)
            }
        }
        .buttonStyle(DSButtonStyle(variant: .secondary, size: .md, focused: focused))
        // On the whole button, so the pill eases to the new label width.
        .animation(reduceMotion ? .easeInOut(duration: DSMotion.fast) : DSMotion.confirm, value: copied)
        .focused($focused).focusEffectDisabled()
        .accessibilityLabel(copied ? copiedTitle : title)
    }
}

/// The round icon button of the whole window: 24 in rows and card headers, 32 in bars, 28 for Send.
/// The size is both the hover circle and the click area; `slot` keeps an older 20 or 22 pt place,
/// so neighbours do not move. On a highlighted row (`.raised`) or the gray promise group header
/// (`.header`) the fill steps up: bg/hover on bg/hover is invisible (so does glass/sheet, as `MeetButton`).
struct DSIconButton<Glyph: View>: View {
    enum Backdrop { case plain, raised, header }
    let label: String
    var size: CGFloat = DSSize.controlXs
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
    @Environment(\.dsPreviewState) private var preview
    @Environment(\.dsSurface) private var surface
    var body: some View {
        let lit = enabled && (hover || active || preview == .hover)
        Button(action: action) {
            glyph.foregroundStyle(glyphColor(lit: lit))
                .frame(width: size, height: size)
                .background(fill(lit: lit)?.color ?? .clear, in: Circle())
                .contentShape(Circle())
        }.buttonStyle(.plain).dsHover($hover).focused($focused)
            .padding(slot.map { ($0 - size) / 2 } ?? 0)
            .help(help ?? label).accessibilityLabel(label)
    }
    private func glyphColor(lit: Bool) -> Color {
        if !enabled { return DSColor.textDisabled.color }
        if primary { return DSColor.buttonPrimaryFg.color }
        if !(revealed || lit || focused) { return .clear }
        return (lit ? DSColor.textPrimary : .textSecondary).color
    }
    private func fill(lit: Bool) -> DSColor? {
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
struct DSInlineButton<Label: View>: View {
    var open = false
    let action: () -> Void
    @ViewBuilder var label: Label
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.dsPreviewState) private var preview
    var body: some View {
        Button(action: action) {
            label.padding(.horizontal, DSSpace.s075).frame(height: DSSize.controlXs)
                .background(open || hover || preview == .hover ? DSColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.sm))
                .contentShape(RoundedRectangle(cornerRadius: DSRadius.sm))
        }.buttonStyle(.plain).dsHover($hover).focused($focus).focusEffectDisabled().dsFocus(focus, radius: DSRadius.sm)
            .padding(.horizontal, -DSSpace.s075)
    }
}

/// A page's own icon (space, meeting, document, photo, logo): bare at rest; hover and its open picker
/// show the bg/hover tile 8 pt around it, as the space header (F1a). The tile is drawn behind and
/// outside the icon's frame: nothing moves and a photo or logo keeps its colours.
struct DSPageIconButton<Icon: View>: View {
    let label: String
    var open = false
    let action: () -> Void
    @ViewBuilder var icon: Icon
    @State private var hover = false
    @Environment(\.dsPreviewState) private var preview
    var body: some View {
        Button(action: action) {
            icon.padding(DSSpace.s100)
                .background(open || hover || preview == .hover ? DSColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.card))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).dsHover($hover).padding(-DSSpace.s100).accessibilityLabel(label)
    }
}
