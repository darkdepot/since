import SwiftUI

enum MeetMeetingMetrics {
    static let pickerWidth: CGFloat = 400
    static let pickerMaxHeight: CGFloat = 320
    static let pickerRowHeight: CGFloat = 54
    static let pickerTile: CGFloat = 24
}


struct MeetAvatarStack: View {
    let names: [String]
    var compact = false
    var ringColor: MeetColor = .bgMain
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
        var label: String { person?.displayName ?? MeetAvatarStack.displayName(name) }
    }
    // EventKit omits isCurrentUser; also hide a stored owner name in compact rows.
    var participants: [Entry] {
        let all = names.enumerated().map { Entry(name: $0.element, person: $0.offset < people.count ? people[$0.offset] : nil) }
        return compact ? all.filter { MeetAvatarTone.speaker($0.name) != .self } : all
    }
    var visible: [Entry] { visible(participants) }
    private func visible(_ entries: [Entry]) -> [Entry] { compact ? Array(entries.prefix(MeetHomeMetrics.avatarLimit)) : entries }
    @ViewBuilder var body: some View {
        // Entries once per body: each one computes the owner check and color.
        let entries = participants
        if !entries.isEmpty {
            stack(entries)
        }
    }
    private var size: CGFloat { compact ? MeetHomeMetrics.avatar : MeetSize.avatar }
    private func stack(_ entries: [Entry]) -> some View {
        let shown = visible(entries), overflow = entries.count - shown.count
        return HStack(spacing: -MeetSpace.s075) {
            ForEach(Array(shown.enumerated()), id: \.offset) { index, entry in
                avatar(entry).meetShellMeasurement(measurePrefix + "avatar-\(index)")
            }
            if overflow > 0 {
                Text("+\(overflow)").meetText(.initialsSm).foregroundStyle(MeetColor.textSecondary.color)
                    .frame(width: MeetHomeMetrics.avatar, height: MeetHomeMetrics.avatar)
                    .background(MeetColor.bgActive.color, in: Circle())
                    .overlay { Circle().strokeBorder(ringColor.color, lineWidth: MeetHomeMetrics.avatarRing) }
                    .accessibilityLabel(MeetCount.phrase(overflow, "more participant"))
                    .help(entries.dropFirst(shown.count).map(\.label).joined(separator: ", "))
                    .meetShellMeasurement(measurePrefix + "avatar-overflow")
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
            let face = MeetPersonAvatar(person: person, size: size)
                .overlay { if compact { Circle().strokeBorder(ringColor.color, lineWidth: MeetHomeMetrics.avatarRing) } }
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
                if MeetAvatarTone.speaker(entry.name) == .self {
                    MeetAvatar(initials: Self.initials(entry.name), tone: .self, size: size)
                } else {
                    MeetPersonAvatar(name: entry.name, size: size, initials: Self.initials(entry.name))
                }
            }
            .overlay { if compact { Circle().strokeBorder(ringColor.color, lineWidth: MeetHomeMetrics.avatarRing) } }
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
struct MeetMeetingOption: View {
    let event: CalendarEvent
    let detail: String
    var selected = false
    var highlight: () -> Void = {}
    var action: () -> Void = {}
    private var letter: String? { event.title.first(where: \.isLetter).map { String($0).uppercased() } }
    private var tone: MeetColor { letter == nil ? .textSecondary : CalendarTone.forIdentifier(event.calendarID).token }
    var body: some View {
        Button(action: action) {
            HStack(spacing: MeetSpace.s125) {
                Group {
                    if let letter { Text(letter).meetText(.footnoteStrong) }
                    else { MeetIconView(icon: .objectCalendar, size: MeetSize.iconSm) }
                }.foregroundStyle(tone.color).frame(width: MeetMeetingMetrics.pickerTile, height: MeetMeetingMetrics.pickerTile)
                    .background(tone.color.opacity(0.25), in: RoundedRectangle(cornerRadius: MeetRadius.sm))
                    .accessibilityHidden(true).meetShellMeasurement("meeting-option-tile")
                VStack(alignment: .leading, spacing: .zero) {
                    Text(event.title).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color)
                        .lineLimit(1).meetShellMeasurement("meeting-option-title")
                    Text(detail).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
                        .lineLimit(1).meetShellMeasurement("meeting-option-detail")
                }.frame(maxWidth: .infinity, alignment: .leading)
                MeetIconView(icon: .actionEnter, size: MeetSize.iconXs).foregroundStyle(MeetColor.calendarCyan.color)
                    .opacity(selected ? 1 : 0).accessibilityHidden(true)
            }.padding(.horizontal, MeetSpace.s125).padding(.vertical, MeetSpace.s100)
                .background(selected ? MeetColor.bgActive.color : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: MeetRadius.item))
        }.buttonStyle(.plain).focusable(false).onHover { if $0 { highlight() } }
            .accessibilityLabel(MeetNoteRow.spokenLabel(title: event.title, time: detail)).accessibilityAddTraits(selected ? .isSelected : [])
    }
}
struct MeetOption: View {
    let title: String
    var detail: String? = nil
    var color: CalendarTone? = nil
    var selected = false
    var highlighted = false
    var onHighlight: (() -> Void)? = nil
    var action: () -> Void = {}
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.meetPreviewState) private var preview
    var body: some View {
        let isHighlighted = onHighlight != nil ? highlighted : (hover || highlighted)
        Button(action: action) {
            HStack(spacing: MeetSpace.s100) {
                if let color { MeetCalendarBar(color: color).frame(height: MeetSize.iconSm) }
                Text(title).meetText(.footnote).foregroundStyle(MeetColor.textPrimary.color).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let detail { Text(detail).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color).lineLimit(1).fixedSize() }
            }.padding(.horizontal, MeetSpace.s150).frame(height: MeetSize.controlMd)
                .background(selected || preview == .selected ? MeetColor.accentTint.color : isHighlighted || preview == .hover ? MeetColor.bgActive.color : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: MeetRadius.item))
        }.buttonStyle(.plain).modifier(MeetPickerRowHover(onHighlight: onHighlight, hover: $hover))
            .focused($focus).focusEffectDisabled()
            .meetFocus(focus || preview == .focus, radius: MeetRadius.item)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
struct MeetMeetingPicker<Content: View>: View {
    @Binding var query: String
    var placeholder = "Find a meeting"
    var loading = false
    var message: String? = nil
    var rowCount = 3
    var rowHeight = MeetMeetingMetrics.pickerRowHeight
    var scrollTarget: AnyHashable? = nil
    var move: (Int) -> Void = { _ in }
    var open: () -> Void = {}
    var close: () -> Void = {}
    @ViewBuilder var content: Content
    var body: some View {
        MeetPopover {
            MeetSearchInput(query: $query, clear: { query = "" }, placeholder: placeholder, height: MeetSize.controlMd,
                            move: move, open: open, close: close, showsRule: false)
                .background(MeetColor.bgMain.color, in: Capsule())
            if loading { MeetSpinner().padding(MeetSpace.s200).frame(maxWidth: .infinity) }
            else if let message { Text(message).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color).padding(MeetSpace.s200) }
            else {
                ScrollViewReader { reader in
                    ScrollView {
                        // Lazy: the picker lists every calendar event, only ~6 rows are visible.
                        LazyVStack(alignment: .leading, spacing: MeetSpace.s025) { content }
                    }.frame(height: min(MeetMeetingMetrics.pickerMaxHeight,
                        CGFloat(max(3, rowCount)) * rowHeight + CGFloat(max(2, rowCount - 1)) * MeetSpace.s025))
                        .onChange(of: scrollTarget) { _, target in if let target { reader.scrollTo(target) } }
                        .meetShellMeasurement("meeting-picker-list")
                }
            }
        }.frame(width: MeetMeetingMetrics.pickerWidth)
    }
}
struct MeetNoRecordingState: View {
    let time: String
    var plaudEnabled = true
    var attach: () -> Void = {}
    var body: some View {
        MeetEmptyState(title: "No recording for this meeting",
            detail: plaudEnabled ? "A Plaud recording that starts around \(time) will appear here after the next sync." : "",
            icon: .objectMic, button: "Attach recording", action: attach)
    }
}
