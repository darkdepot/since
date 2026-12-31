import SwiftUI

struct MeetDateField: View {
    let value: String
    var open = false
    var action: () -> Void = {}
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.meetPreviewState) private var preview
    var body: some View {
        let disabled = !enabled || preview == .disabled
        let isOpen = open || preview == .open
        let hovered = hover || preview == .hover
        Button(action: action) {
            HStack(spacing: MeetSpace.s100) {
                MeetIconView(icon: .objectCalendar, size: MeetSize.iconSm).foregroundStyle((disabled ? MeetColor.textDisabled : .textSecondary).color)
                Text(value).meetText(.footnote).foregroundStyle((disabled ? MeetColor.textDisabled : .textPrimary).color).lineLimit(1)
            }.padding(.horizontal, MeetSpace.s150).frame(height: MeetSize.controlMd)
                .background((!disabled && (isOpen || hovered) ? MeetColor.bgActive : .bgHover).color, in: Capsule())
                .overlay(Capsule().strokeBorder((disabled ? MeetColor.borderSubtle : isOpen || hovered ? .borderTertiary : .borderStrong).color, lineWidth: MeetBorder.hairline))
        }.buttonStyle(.plain).meetHover($hover).focused($focus).focusEffectDisabled().meetFocus(focus || preview == .focus)
            .accessibilityLabel("Import period: " + value)
    }
}
struct MeetDateRangeField: View {
    @Binding var value: MeetDateRange
    var calendar = MeetRangeCalendar.current
    @State private var open = false
    var body: some View {
        MeetDateField(value: value.label(calendar: calendar), open: open, action: triggerAction(open: $open))
            .meetPopover(isPresented: $open) {
                MeetDateRangePicker(value: value, calendar: calendar, onApply: { value = $0; open = false }, onCancel: { open = false })
            }
    }
    func triggerAction(open: Binding<Bool>) -> () -> Void {
        { open.wrappedValue.toggle() }
    }
}
struct MeetDateRangePicker: View {
    @State private var state: MeetRangePickerState
    let onApply: (MeetDateRange) -> Void
    let onCancel: () -> Void
    init(value: MeetDateRange, now: Date = Date(), calendar: Calendar = MeetRangeCalendar.current,
         onApply: @escaping (MeetDateRange) -> Void, onCancel: @escaping () -> Void) {
        _state = State(initialValue: MeetRangePickerState(value: value, now: now, calendar: calendar))
        self.onApply = onApply; self.onCancel = onCancel
    }
    private var rightMonth: Date { state.calendar.date(byAdding: .month, value: 1, to: state.leftMonth)! }
    private var rows: Int { max(state.cells(month: state.leftMonth).count, state.cells(month: rightMonth).count) / 7 }
    var body: some View {
        MeetPopover(padded: false) {
            HStack(alignment: .top, spacing: 0) {
                // Plain rows, no checkmark slot: the selected preset is an accent-tint row (Mobbin pass, Wonder dsl).
                VStack(spacing: MeetSpace.s025) {
                    ForEach(MeetRangePreset.allCases, id: \.self) { preset in
                        MeetPresetItem(title: preset.rawValue, active: state.preset == preset) { state.select(preset) }
                    }
                    Spacer(minLength: 0)
                }.padding(MeetSpace.s100).frame(width: MeetSize.presets).frame(maxHeight: .infinity, alignment: .top)
                    .overlay(alignment: .trailing) { Rectangle().fill(MeetColor.borderSubtle.color).frame(width: MeetBorder.hairline) }
                VStack(spacing: 0) {
                    HStack(alignment: .top, spacing: MeetSpace.s200) {
                        month(state.leftMonth, leading: true)
                        month(rightMonth, leading: false)
                    }.padding(MeetSpace.s150)
                    HStack(spacing: MeetSpace.s150) {
                        Text(state.draft.label(calendar: state.calendar) + " · \(state.draft.days(calendar: state.calendar)) days")
                            .meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color).fixedSize()
                        Spacer(minLength: 0)
                        HStack(spacing: MeetSpace.s100) {
                            MeetButton(title: "Cancel", variant: .secondary, action: onCancel).keyboardShortcut(.cancelAction)
                            MeetButton(title: "Apply", variant: .primary) { onApply(state.apply()) }.keyboardShortcut(.defaultAction)
                        }
                    }.padding(.horizontal, MeetSpace.s150).padding(.vertical, MeetSpace.s125)
                        .overlay(alignment: .top) { Rectangle().fill(MeetColor.borderSubtle.color).frame(height: MeetBorder.hairline) }
                }
            }.fixedSize(horizontal: false, vertical: true)
        }.onExitCommand(perform: onCancel)
    }
    private func month(_ month: Date, leading: Bool) -> some View {
        VStack(spacing: MeetSpace.s100) {
            HStack(spacing: 0) {
                if leading { MeetMonthButton(forward: false) { state.moveMonth(-1) } }
                else { Color.clear.frame(width: MeetSize.controlSm, height: MeetSize.controlSm) }
                Spacer(minLength: 0)
                Text(monthTitle(month)).font(Font(MeetTypography.font(size: MeetType.footnote.size, weight: MeetWeight.semibold)))
                    .tracking(MeetType.footnote.tracking).foregroundStyle(MeetColor.textPrimary.color)
                Spacer(minLength: 0)
                if !leading { MeetMonthButton(forward: true) { state.moveMonth(1) } }
                else { Color.clear.frame(width: MeetSize.controlSm, height: MeetSize.controlSm) }
            }.frame(height: MeetSize.controlSm)
            HStack(spacing: 0) {
                ForEach(["Mo", "Tu", "We", "Th", "Fr", "Sa", "Su"], id: \.self) { name in
                    Text(name).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color).frame(width: MeetSize.day, height: MeetSize.weekday)
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(MeetSize.day), spacing: 0), count: 7), spacing: MeetSpace.s025) {
                ForEach(Array(state.cells(month: month, rows: rows).enumerated()), id: \.offset) { index, date in
                    if let date {
                        MeetCalendarDay(date: date, range: state.draft, calendar: state.calendar, column: index % 7, today: state.today) { state.select(day: date) }
                    } else { Color.clear.frame(width: MeetSize.day, height: MeetSize.day) }
                }
            }
        }.frame(width: MeetSize.month)
    }
    private func monthTitle(_ date: Date) -> String {
        let f = DateFormatter(); f.calendar = state.calendar; f.timeZone = state.calendar.timeZone
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "MMMM yyyy"; return f.string(from: date)
    }
}
struct MeetMonthButton: View {
    var forward: Bool
    var action: () -> Void
    var body: some View {
        MeetButton(variant: .ghost, size: .sm, icon: .navBack, iconSize: MeetSize.iconSm,
                   iconRotation: .degrees(forward ? 180 : 0), iconColor: .textSecondary, action: action)
            .accessibilityLabel(forward ? "Next month" : "Previous month")
    }
}
struct MeetPresetItem: View {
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
                Text(title).meetText(active ? .footnoteStrong : .footnote)
                Spacer(minLength: .zero)
            }.foregroundStyle((active ? MeetColor.textPrimary : .textBody).color)
                .padding(.horizontal, MeetSpace.s150).frame(height: MeetSize.controlMd)
                // bg/hover disappears on glass/sheet, so hover uses bg/active.
                .background(active ? MeetColor.accentTint.color : isHighlighted ? MeetColor.bgActive.color : .clear,
                            in: RoundedRectangle(cornerRadius: MeetRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: MeetRadius.item))
        }.buttonStyle(.plain).modifier(MeetPickerRowHover(onHighlight: onHighlight, hover: $hover))
            .focused($focus).focusEffectDisabled().meetFocus(focus, radius: MeetRadius.item)
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}
enum MeetRangeBand {
    static func ends(date: Date, range: MeetDateRange, calendar: Calendar, column: Int) -> (left: Bool, right: Bool) {
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: date)!
        return (date == range.from || column == 0 || calendar.component(.day, from: date) == 1,
                date == range.through || column == 6 || calendar.component(.day, from: tomorrow) == 1)
    }
}

struct MeetCalendarDay: View {
    let date: Date
    let range: MeetDateRange
    let calendar: Calendar
    let column: Int
    let today: Date
    let action: () -> Void
    @State private var hover = false
    @FocusState private var focus: Bool
    var body: some View {
        let endpoint = date == range.from || date == range.through
        let inRange = date >= range.from && date <= range.through
        let ends = MeetRangeBand.ends(date: date, range: range, calendar: calendar, column: column)
        Button(action: action) {
            Text(String(calendar.component(.day, from: date)))
                .meetText(endpoint ? .captionStrong : .caption)
                .foregroundStyle((endpoint ? MeetColor.buttonPrimaryFg : .textPrimary).color)
                .frame(width: MeetSize.day, height: MeetSize.day)
                .background(endpoint ? MeetColor.buttonPrimaryBg.color : hover && !inRange ? MeetColor.bgActive.color : .clear, in: Circle())
                .background {
                    UnevenRoundedRectangle(topLeadingRadius: ends.left ? MeetSize.day / 2 : 0, bottomLeadingRadius: ends.left ? MeetSize.day / 2 : 0,
                        bottomTrailingRadius: ends.right ? MeetSize.day / 2 : 0, topTrailingRadius: ends.right ? MeetSize.day / 2 : 0)
                        .fill(inRange ? MeetColor.accentTint.color : .clear)
                }
        }.buttonStyle(.plain).meetHover($hover).focused($focus).focusEffectDisabled().meetFocus(focus)
            .accessibilityLabel(date.formatted(.dateTime.day().month(.wide).year().locale(Locale(identifier: "en_US"))))
            .accessibilityValue(date == today ? "Today" : "")
            .accessibilityAddTraits(endpoint ? .isSelected : [])
    }
}
