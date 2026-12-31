import SwiftUI

enum DSMeetingMetrics {
    static let pickerWidth: CGFloat = 400
    static let pickerMaxHeight: CGFloat = 320
    static let pickerRowHeight: CGFloat = 54
    static let pickerTile: CGFloat = 24
}


struct DSAvatarStack: View {
    let names: [String]
    var compact = false
    var ringColor: DSColor = .bgMain
    /// Feed avatars: the person linked to each name (aligned with `names`), drawn as on People.
    var people: [Person?] = []
    /// Opens a person's page from their avatar; nil keeps avatars inert.
    var open: ((Person) -> Void)? = nil
    /// Prefix for measurement ids, so a layout-only copy does not shadow the live stack.
    var measurePrefix = ""
    /// One avatar: the calendar name and, when linked, its person.
    struct Entry: Equatable {
        let name: String
        let person: Person?
        var label: String { person?.displayName ?? DSAvatarStack.displayName(name) }
    }
    // EventKit omits isCurrentUser; also hide a stored owner name in compact rows.
    var participants: [Entry] {
        let all = names.enumerated().map { Entry(name: $0.element, person: $0.offset < people.count ? people[$0.offset] : nil) }
        return compact ? all.filter { DSAvatarTone.speaker($0.name) != .self } : all
    }
    var visible: [Entry] { visible(participants) }
    private func visible(_ entries: [Entry]) -> [Entry] { compact ? Array(entries.prefix(DSHomeMetrics.avatarLimit)) : entries }
    @ViewBuilder var body: some View {
        // Entries once per body: each one computes the owner check and color.
        let entries = participants
        if !entries.isEmpty {
            stack(entries)
        }
    }
    private var size: CGFloat { compact ? DSHomeMetrics.avatar : DSSize.avatar }
    private func stack(_ entries: [Entry]) -> some View {
        let shown = visible(entries), overflow = entries.count - shown.count
        return HStack(spacing: -DSSpace.s075) {
            ForEach(Array(shown.enumerated()), id: \.offset) { index, entry in
                avatar(entry).dsShellMeasurement(measurePrefix + "avatar-\(index)")
            }
            if overflow > 0 {
                Text("+\(overflow)").dsText(.initialsSm).foregroundStyle(DSColor.textSecondary.color)
                    .frame(width: DSHomeMetrics.avatar, height: DSHomeMetrics.avatar)
                    .background(DSColor.bgActive.color, in: Circle())
                    .overlay { Circle().strokeBorder(ringColor.color, lineWidth: DSHomeMetrics.avatarRing) }
                    .accessibilityLabel(CountFormat.phrase(overflow, "more participant"))
                    .help(entries.dropFirst(shown.count).map(\.label).joined(separator: ", "))
                    .dsShellMeasurement(measurePrefix + "avatar-overflow")
            }
        }.fixedSize().modifier(StackLabel(label: open == nil ? entries.map(\.label).joined(separator: ", ") : nil))
    }
    /// An inert stack reads as one list; with person buttons each avatar keeps its own name.
    private struct StackLabel: ViewModifier {
        let label: String?
        func body(content: Content) -> some View {
            if let label { content.accessibilityLabel(label) } else { content.accessibilityElement(children: .contain) }
        }
    }
    @ViewBuilder private func avatar(_ entry: Entry) -> some View {
        if let person = entry.person {
            let face = DSPersonAvatar(person: person, size: size)
                .overlay { if compact { Circle().strokeBorder(ringColor.color, lineWidth: DSHomeMetrics.avatarRing) } }
            if let open {
                // Arrow cursor as on every control; the row behind keeps opening the meeting.
                Button { open(person) } label: { face.contentShape(Circle()) }
                    .buttonStyle(.plain).focusEffectDisabled()
                    .help(entry.label).accessibilityLabel(entry.label).accessibilityHint("Open person page")
            } else {
                face.accessibilityHidden(false).accessibilityLabel(entry.label).help(entry.label)
            }
        } else {
            Group {
                if DSAvatarTone.speaker(entry.name) == .self {
                    DSAvatar(initials: Self.initials(entry.name), tone: .self, size: size)
                } else {
                    DSPersonAvatar(name: entry.name, size: size, initials: Self.initials(entry.name))
                }
            }
            .overlay { if compact { Circle().strokeBorder(ringColor.color, lineWidth: DSHomeMetrics.avatarRing) } }
            .accessibilityHidden(false).accessibilityLabel(entry.label).help(entry.label)
        }
    }
    static func displayName(_ name: String) -> String {
        name
    }
    /// Participant surfaces show one letter: the first of the email's local
    /// part or the name, else its first digit.
    static func initials(_ name: String) -> String {
        let source = name.prefix(while: { $0 != "@" })
        if let letter = source.first(where: \.isLetter) {
            return String(String(letter).uppercased().prefix(1))
        }
        return source.first(where: \.isNumber).map(String.init) ?? ""
    }
}
/// N2a uses a two-line meeting option, independently of generic select menus.
struct DSMeetingOption: View {
    let event: CalendarEvent
    let detail: String
    var selected = false
    var highlight: () -> Void = {}
    var action: () -> Void = {}
    private var letter: String? { event.title.first(where: \.isLetter).map { String($0).uppercased() } }
    private var tone: DSColor { letter == nil ? .textSecondary : CalendarTone.forIdentifier(event.calendarID).token }
    var body: some View {
        Button(action: action) {
            HStack(spacing: DSSpace.s125) {
                Group {
                    if let letter { Text(letter).dsText(.footnoteStrong) }
                    else { DSIconView(icon: .objectCalendar, size: DSSize.iconSm) }
                }.foregroundStyle(tone.color).frame(width: DSMeetingMetrics.pickerTile, height: DSMeetingMetrics.pickerTile)
                    .background(tone.color.opacity(0.25), in: RoundedRectangle(cornerRadius: DSRadius.sm))
                    .accessibilityHidden(true).dsShellMeasurement("meeting-option-tile")
                VStack(alignment: .leading, spacing: .zero) {
                    Text(event.title).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color)
                        .lineLimit(1).dsShellMeasurement("meeting-option-title")
                    Text(detail).dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
                        .lineLimit(1).dsShellMeasurement("meeting-option-detail")
                }.frame(maxWidth: .infinity, alignment: .leading)
                DSIconView(icon: .actionEnter, size: DSSize.iconXs).foregroundStyle(DSColor.calendarCyan.color)
                    .opacity(selected ? 1 : 0).accessibilityHidden(true)
            }.padding(.horizontal, DSSpace.s125).padding(.vertical, DSSpace.s100)
                .background(selected ? DSColor.bgActive.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: DSRadius.item))
        }.buttonStyle(.plain).focusable(false).onHover { if $0 { highlight() } }
            .accessibilityLabel(DSNoteRow.spokenLabel(title: event.title, time: detail)).accessibilityAddTraits(selected ? .isSelected : [])
    }
}
struct DSOption: View {
    let title: String
    var detail: String? = nil
    var color: CalendarTone? = nil
    var selected = false
    var highlighted = false
    var onHighlight: (() -> Void)? = nil
    var action: () -> Void = {}
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.dsPreviewState) private var preview
    var body: some View {
        let isHighlighted = onHighlight != nil ? highlighted : (hover || highlighted)
        Button(action: action) {
            HStack(spacing: DSSpace.s100) {
                if let color { DSCalendarBar(color: color).frame(height: DSSize.iconSm) }
                Text(title).dsText(.footnote).foregroundStyle(DSColor.textPrimary.color).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let detail { Text(detail).dsText(.caption).foregroundStyle(DSColor.textSecondary.color).lineLimit(1).fixedSize() }
            }.padding(.horizontal, DSSpace.s150).frame(height: DSSize.controlMd)
                .background(selected || preview == .selected ? DSColor.accentTint.color : isHighlighted || preview == .hover ? DSColor.bgActive.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: DSRadius.item))
        }.buttonStyle(.plain).modifier(DSPickerRowHover(onHighlight: onHighlight, hover: $hover))
            .focused($focus).focusEffectDisabled()
            .dsFocus(focus || preview == .focus, radius: DSRadius.item)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
struct DSMeetingPicker<Content: View>: View {
    @Binding var query: String
    var placeholder = "Find a meeting"
    var loading = false
    var message: String? = nil
    var rowCount = 3
    var rowHeight = DSMeetingMetrics.pickerRowHeight
    var scrollTarget: AnyHashable? = nil
    var move: (Int) -> Void = { _ in }
    var open: () -> Void = {}
    var close: () -> Void = {}
    @ViewBuilder var content: Content
    var body: some View {
        DSPopover {
            DSSearchInput(query: $query, clear: { query = "" }, placeholder: placeholder, height: DSSize.controlMd,
                            move: move, open: open, close: close, showsRule: false)
                .background(DSColor.bgMain.color, in: Capsule())
            if loading { DSSpinner().padding(DSSpace.s200).frame(maxWidth: .infinity) }
            else if let message { Text(message).dsText(.footnote).foregroundStyle(DSColor.textSecondary.color).padding(DSSpace.s200) }
            else {
                ScrollViewReader { reader in
                    ScrollView {
                        // Lazy: the picker lists every calendar event, only ~6 rows are visible.
                        LazyVStack(alignment: .leading, spacing: DSSpace.s025) { content }
                    }.frame(height: min(DSMeetingMetrics.pickerMaxHeight,
                        CGFloat(max(3, rowCount)) * rowHeight + CGFloat(max(2, rowCount - 1)) * DSSpace.s025))
                        .onChange(of: scrollTarget) { _, target in if let target { reader.scrollTo(target) } }
                        .dsShellMeasurement("meeting-picker-list")
                }
            }
        }.frame(width: DSMeetingMetrics.pickerWidth)
    }
}
struct DSNoRecordingState: View {
    let time: String
    var plaudEnabled = true
    var attach: () -> Void = {}
    var body: some View {
        DSEmptyState(title: "No recording for this meeting",
            detail: plaudEnabled ? "A Plaud recording that starts around \(time) will appear here after the next sync." : "",
            icon: .objectMic, button: "Attach recording", action: attach)
    }
}
