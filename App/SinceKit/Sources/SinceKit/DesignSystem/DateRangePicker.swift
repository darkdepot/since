import SwiftUI

struct DSDateField: View {
    let value: String
    var open = false
    var action: () -> Void = {}
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.dsPreviewState) private var preview
    var body: some View {
        let disabled = !enabled || preview == .disabled
        let isOpen = open || preview == .open
        let hovered = hover || preview == .hover
        Button(action: action) {
            HStack(spacing: DSSpace.s100) {
                DSIconView(icon: .objectCalendar, size: DSSize.iconSm).foregroundStyle((disabled ? DSColor.textDisabled : .textSecondary).color)
                Text(value).dsText(.footnote).foregroundStyle((disabled ? DSColor.textDisabled : .textPrimary).color).lineLimit(1)
            }.padding(.horizontal, DSSpace.s150).frame(height: DSSize.controlMd)
                .background((!disabled && (isOpen || hovered) ? DSColor.bgActive : .bgHover).color, in: Capsule())
                .overlay(Capsule().strokeBorder((disabled ? DSColor.borderSubtle : isOpen || hovered ? .borderTertiary : .borderStrong).color, lineWidth: DSBorder.hairline))
        }.buttonStyle(.plain).dsHover($hover).focused($focus).focusEffectDisabled().dsFocus(focus || preview == .focus)
            .accessibilityLabel("Import period: " + value)
    }
}
struct DSDateRangeField: View {
    @Binding var value: DSDateRange
    var calendar = DSRangeCalendar.current
    @State private var open = false
    var body: some View {
        DSDateField(value: value.label(calendar: calendar), open: open, action: triggerAction(open: $open))
            .dsPopover(isPresented: $open) {
                DSDateRangePicker(value: value, calendar: calendar, onApply: { value = $0; open = false }, onCancel: { open = false })
            }
    }
    func triggerAction(open: Binding<Bool>) -> () -> Void {
        { open.wrappedValue.toggle() }
    }
}
struct DSDateRangePicker: View {
    @State private var state: DSRangePickerState
    let onApply: (DSDateRange) -> Void
    let onCancel: () -> Void
    init(value: DSDateRange, now: Date = Date(), calendar: Calendar = DSRangeCalendar.current,
         onApply: @escaping (DSDateRange) -> Void, onCancel: @escaping () -> Void) {
        _state = State(initialValue: DSRangePickerState(value: value, now: now, calendar: calendar))
        self.onApply = onApply; self.onCancel = onCancel
    }
    private var rightMonth: Date { state.calendar.date(byAdding: .month, value: 1, to: state.leftMonth)! }
    private var rows: Int { max(state.cells(month: state.leftMonth).count, state.cells(month: rightMonth).count) / 7 }
    var body: some View {
        DSPopover(padded: false) {
            HStack(alignment: .top, spacing: 0) {
                // Plain rows, no checkmark slot: the selected preset is an accent-tint row (Mobbin pass, Wonder dsl).
                VStack(spacing: DSSpace.s025) {
                    ForEach(DSRangePreset.allCases, id: \.self) { preset in
                        DSPresetItem(title: preset.rawValue, active: state.preset == preset) { state.select(preset) }
                    }
                    Spacer(minLength: 0)
                }.padding(DSSpace.s100).frame(width: DSSize.presets).frame(maxHeight: .infinity, alignment: .top)
                    .overlay(alignment: .trailing) { Rectangle().fill(DSColor.borderSubtle.color).frame(width: DSBorder.hairline) }
                VStack(spacing: 0) {
                    HStack(alignment: .top, spacing: DSSpace.s200) {
                        month(state.leftMonth, leading: true)
                        month(rightMonth, leading: false)
                    }.padding(DSSpace.s150)
                    HStack(spacing: DSSpace.s150) {
                        Text(state.draft.label(calendar: state.calendar) + " · \(state.draft.days(calendar: state.calendar)) days")
                            .dsText(.footnote).foregroundStyle(DSColor.textSecondary.color).fixedSize()
                        Spacer(minLength: 0)
                        HStack(spacing: DSSpace.s100) {
                            DSButton(title: "Cancel", variant: .secondary, action: onCancel).keyboardShortcut(.cancelAction)
                            DSButton(title: "Apply", variant: .primary) { onApply(state.apply()) }.keyboardShortcut(.defaultAction)
                        }
                    }.padding(.horizontal, DSSpace.s150).padding(.vertical, DSSpace.s125)
                        .overlay(alignment: .top) { Rectangle().fill(DSColor.borderSubtle.color).frame(height: DSBorder.hairline) }
                }
            }.fixedSize(horizontal: false, vertical: true)
        }.onExitCommand(perform: onCancel)
    }
    private func month(_ month: Date, leading: Bool) -> some View {
        VStack(spacing: DSSpace.s100) {
            HStack(spacing: 0) {
                if leading { DSMonthButton(forward: false) { state.moveMonth(-1) } }
                else { Color.clear.frame(width: DSSize.controlSm, height: DSSize.controlSm) }
                Spacer(minLength: 0)
                Text(monthTitle(month)).font(Font(DSTypography.font(size: DSType.footnote.size, weight: DSWeight.semibold)))
                    .tracking(DSType.footnote.tracking).foregroundStyle(DSColor.textPrimary.color)
                Spacer(minLength: 0)
                if !leading { DSMonthButton(forward: true) { state.moveMonth(1) } }
                else { Color.clear.frame(width: DSSize.controlSm, height: DSSize.controlSm) }
            }.frame(height: DSSize.controlSm)
            HStack(spacing: 0) {
                ForEach(["Mo", "Tu", "We", "Th", "Fr", "Sa", "Su"], id: \.self) { name in
                    Text(name).dsText(.caption).foregroundStyle(DSColor.textSecondary.color).frame(width: DSSize.day, height: DSSize.weekday)
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(DSSize.day), spacing: 0), count: 7), spacing: DSSpace.s025) {
                ForEach(Array(state.cells(month: month, rows: rows).enumerated()), id: \.offset) { index, date in
                    if let date {
                        DSCalendarDay(date: date, range: state.draft, calendar: state.calendar, column: index % 7, today: state.today) { state.select(day: date) }
                    } else { Color.clear.frame(width: DSSize.day, height: DSSize.day) }
                }
            }
        }.frame(width: DSSize.month)
    }
    private func monthTitle(_ date: Date) -> String {
        let f = DateFormatter(); f.calendar = state.calendar; f.timeZone = state.calendar.timeZone
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "MMMM yyyy"; return f.string(from: date)
    }
}
struct DSMonthButton: View {
    var forward: Bool
    var action: () -> Void
    var body: some View {
        DSButton(variant: .ghost, size: .sm, icon: .navBack, iconSize: DSSize.iconSm,
                   iconRotation: .degrees(forward ? 180 : 0), iconColor: .textSecondary, action: action)
            .accessibilityLabel(forward ? "Next month" : "Previous month")
    }
}
struct DSPresetItem: View {
    let title: String
    let active: Bool
    var highlighted = false
    var onHighlight: (() -> Void)? = nil
    let action: () -> Void
    @State private var hover = false
    @FocusState private var focus: Bool
    var body: some View {
        let isHighlighted = onHighlight != nil ? highlighted : (hover || highlighted)
        Button(action: action) {
            HStack(spacing: 0) {
                Text(title).dsText(active ? .footnoteStrong : .footnote)
                Spacer(minLength: .zero)
            }.foregroundStyle((active ? DSColor.textPrimary : .textBody).color)
                .padding(.horizontal, DSSpace.s150).frame(height: DSSize.controlMd)
                // bg/hover disappears on glass/sheet, so hover uses bg/active.
                .background(active ? DSColor.accentTint.color : isHighlighted ? DSColor.bgActive.color : .clear,
                            in: RoundedRectangle(cornerRadius: DSRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: DSRadius.item))
        }.buttonStyle(.plain).modifier(DSPickerRowHover(onHighlight: onHighlight, hover: $hover))
            .focused($focus).focusEffectDisabled().dsFocus(focus, radius: DSRadius.item)
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}
enum DSRangeBand {
    static func ends(date: Date, range: DSDateRange, calendar: Calendar, column: Int) -> (left: Bool, right: Bool) {
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: date)!
        return (date == range.from || column == 0 || calendar.component(.day, from: date) == 1,
                date == range.through || column == 6 || calendar.component(.day, from: tomorrow) == 1)
    }
}

struct DSCalendarDay: View {
    let date: Date
    let range: DSDateRange
    let calendar: Calendar
    let column: Int
    let today: Date
    let action: () -> Void
    @State private var hover = false
    @FocusState private var focus: Bool
    var body: some View {
        let endpoint = date == range.from || date == range.through
        let inRange = date >= range.from && date <= range.through
        let ends = DSRangeBand.ends(date: date, range: range, calendar: calendar, column: column)
        Button(action: action) {
            Text(String(calendar.component(.day, from: date)))
                .dsText(endpoint ? .captionStrong : .caption)
                .foregroundStyle((endpoint ? DSColor.buttonPrimaryFg : .textPrimary).color)
                .frame(width: DSSize.day, height: DSSize.day)
                .background(endpoint ? DSColor.buttonPrimaryBg.color : hover && !inRange ? DSColor.bgActive.color : .clear, in: Circle())
                .background {
                    UnevenRoundedRectangle(topLeadingRadius: ends.left ? DSSize.day / 2 : 0, bottomLeadingRadius: ends.left ? DSSize.day / 2 : 0,
                        bottomTrailingRadius: ends.right ? DSSize.day / 2 : 0, topTrailingRadius: ends.right ? DSSize.day / 2 : 0)
                        .fill(inRange ? DSColor.accentTint.color : .clear)
                }
        }.buttonStyle(.plain).dsHover($hover).focused($focus).focusEffectDisabled().dsFocus(focus)
            .accessibilityLabel(date.formatted(.dateTime.day().month(.wide).year().locale(Locale(identifier: "en_US"))))
            .accessibilityValue(date == today ? "Today" : "")
            .accessibilityAddTraits(endpoint ? .isSelected : [])
    }
}
