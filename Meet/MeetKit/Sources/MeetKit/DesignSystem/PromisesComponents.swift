import AppKit
import SwiftUI

// Promises components (Wonder page «Promises ✓», approved 2026-11-21).

enum MeetPromisesMetrics {
    /// View Bar tabs, Display and toolbar pills: Wonder size/control/xs.
    static let pill: CGFloat = 28
    static let viewBar: CGFloat = 44
    static let groupHeader: CGFloat = 36
    static let row: CGFloat = 40
    static let rowLeading: CGFloat = 28
    /// A compact row's status glyph (meeting and person tabs): the row's 10, the button's −4, the glyph's 3 in its slot.
    static let compactGlyph: CGFloat = MeetSpace.s125 - MeetSpace.s050 + (MeetSize.iconLg - MeetSize.iconSm) / 2
    static let chip: CGFloat = 24
    /// The meeting chip sits in a fixed column at the right edge, so rows without a date stay aligned.
    static let meetingColumn: CGFloat = 150
    static let avatar: CGFloat = 18
    static let statusMenuWidth: CGFloat = 232
    static let pickerWidth: CGFloat = 264
    static let displayWidth: CGFloat = 340
    static let quoteBar: CGFloat = 2
    static let quoteAvatar: CGFloat = 20
    static let activityRow: CGFloat = 28
    static let activityQuoteIndent: CGFloat = 26
    static let sectionTop: CGFloat = 32
    static let activityTop: CGFloat = 40
    static let pageColumn: CGFloat = 700
    static let modalWidth: CGFloat = 1040
    static let modalTop: CGFloat = 64
    static let modalHeader: CGFloat = 44
    static let modalSidebar: CGFloat = 320
    static let modalGutter: CGFloat = 40
    static let composerWidth: CGFloat = 800
    static let composerTop: CGFloat = 120
    static let composerHeader: CGFloat = 48
    static let composerFooter: CGFloat = 56
    static let composerChip: CGFloat = 32
    static let chipText = MeetDocumentType(size: 12, lineHeight: 16, weight: MeetWeight.regular, tracking: 0)
    static let chipTextStrong = MeetDocumentType(size: 12, lineHeight: 16, weight: MeetWeight.medium, tracking: 0)
    static let composerTitle = MeetDocumentType(size: 18, lineHeight: 26, weight: MeetWeight.semibold, tracking: -0.25)
    static let avatarInitials = MeetDocumentType(size: 11, lineHeight: 16, weight: MeetWeight.semibold, tracking: 0)
}

/// Linear-style issue colours (`color/{light|dark}/issue/*`) and the group header fill.
enum MeetPromiseColor {
    case triage, todo, started, backlog, canceled, groupHeader
    /// Linear's yellow as stored (database, picker, agent replies); drawn as `started`,
    /// darker on light backgrounds, where `#f0bf00` reads at 1.73 on white.
    static let storedYellow = "#f0bf00"
    private var pair: (light: String, dark: String) {
        switch self {
        case .triage: ("#fc7840", "#fc7840")
        case .todo: ("#8a8f98", "#8a8f98")
        case .started: ("#ab8800", Self.storedYellow)
        case .backlog, .canceled: ("#9c9da1", "#9c9da1")
        case .groupHeader: ("#f0f0f2", "#1a1a1b")
        }
    }
    var color: Color {
        let light = MeetColor.nsColor(hex: pair.light), dark = MeetColor.nsColor(hex: pair.dark)
        return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light })
    }
    /// A stored status colour as drawn: the one place the stored yellow becomes `started`.
    static func color(hex: String) -> Color {
        hex.lowercased() == storedYellow ? started.color : Color(nsColor: MeetColor.nsColor(hex: hex))
    }
}

extension PromiseStage {
    /// The stage colour of a status without its own; Completed = accent (issue/done aliases accent/default).
    var color: Color {
        switch self {
        case .triage: MeetPromiseColor.triage.color
        case .backlog: MeetPromiseColor.backlog.color
        case .unstarted: MeetPromiseColor.todo.color
        case .started: MeetPromiseColor.started.color
        case .completed: MeetColor.accentDefault.color
        case .canceled: MeetPromiseColor.canceled.color
        }
    }
}

extension PromiseStatus {
    /// Its own colour (Settings › Promise statuses), else the stage colour.
    var color: Color { hex.isEmpty ? stage.color : MeetPromiseColor.color(hex: hex) }
}

// MARK: - Glyphs (Linear sprite geometry, 16 pt box; Lucide geometry, 24 pt box)

/// Vector parts of the status, navigation and bot glyphs.
struct MeetPromiseGlyphShape: Shape {
    enum Part { case disc, ring, rightHalf, check, cross, triageArrows, navRingHalf, botHead, botLines }
    let part: Part
    var unit: CGFloat = 16
    func path(in rect: CGRect) -> Path {
        var path = Path()
        switch part {
        case .disc: path.addEllipse(in: CGRect(x: 1, y: 1, width: 14, height: 14))
        case .ring:
            path.addEllipse(in: CGRect(x: 1, y: 1, width: 14, height: 14))
            path.addEllipse(in: CGRect(x: 2.5, y: 2.5, width: 11, height: 11))
        case .rightHalf:
            path.move(to: CGPoint(x: 8, y: 4))
            path.addArc(center: CGPoint(x: 8, y: 8), radius: 4, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
            path.closeSubpath()
        case .check:
            path.move(to: CGPoint(x: 4.5, y: 8.5)); path.addLine(to: CGPoint(x: 6.5, y: 10.5)); path.addLine(to: CGPoint(x: 11.5, y: 5.5))
        case .cross:
            path.move(to: CGPoint(x: 5.5, y: 5.5)); path.addLine(to: CGPoint(x: 10.5, y: 10.5))
            path.move(to: CGPoint(x: 10.5, y: 5.5)); path.addLine(to: CGPoint(x: 5.5, y: 10.5))
        case .triageArrows:
            let points: [CGPoint] = [(3.1, 8), (6.99, 4.95), (6.99, 7.02), (9.01, 7.02), (9.01, 4.95), (12.9, 8),
                                     (9.01, 11.05), (9.01, 8.98), (6.99, 8.98), (6.99, 11.05)].map { CGPoint(x: $0.0, y: $0.1) }
            path.addLines(points); path.closeSubpath()
        case .navRingHalf:
            path.move(to: CGPoint(x: 12, y: 6.5))
            path.addArc(center: CGPoint(x: 12, y: 12), radius: 5.5, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
            path.closeSubpath()
        case .botHead:
            path.addRoundedRect(in: CGRect(x: 4, y: 8, width: 16, height: 12), cornerSize: CGSize(width: 2, height: 2))
        case .botLines:
            path.move(to: CGPoint(x: 12, y: 8)); path.addLine(to: CGPoint(x: 12, y: 4)); path.addLine(to: CGPoint(x: 8, y: 4))
            for (from, to) in [((2.0, 14.0), (4.0, 14.0)), ((20, 14), (22, 14)), ((15, 13), (15, 15)), ((9, 13), (9, 15))] {
                path.move(to: CGPoint(x: from.0, y: from.1)); path.addLine(to: CGPoint(x: to.0, y: to.1))
            }
        }
        return path.applying(CGAffineTransform(scaleX: rect.width / unit, y: rect.height / unit))
    }
}

/// Linear issue status glyph in its colour (14 pt in rows, as in Linear).
struct MeetPromiseStatusGlyph: View {
    let status: PromiseStatus
    var size: CGFloat = MeetSize.iconSm
    var body: some View {
        let unit = size / 16
        ZStack {
            switch status.stage {
            case .unstarted:
                MeetPromiseGlyphShape(part: .ring).fill(style: FillStyle(eoFill: true))
            case .started:
                MeetPromiseGlyphShape(part: .ring).fill(style: FillStyle(eoFill: true))
                MeetPromiseGlyphShape(part: .rightHalf)
            case .backlog:
                Circle().inset(by: 2 * unit)
                    .stroke(style: StrokeStyle(lineWidth: 2 * unit, dash: [1.5708 * unit, 1.5708 * unit], dashPhase: 0.7854 * unit))
            case .completed:
                MeetPromiseGlyphShape(part: .disc)
                MeetPromiseGlyphShape(part: .check)
                    .stroke(style: StrokeStyle(lineWidth: 1.7 * unit, lineCap: .round, lineJoin: .round)).blendMode(.destinationOut)
            case .canceled:
                MeetPromiseGlyphShape(part: .disc)
                MeetPromiseGlyphShape(part: .cross)
                    .stroke(style: StrokeStyle(lineWidth: 1.5 * unit, lineCap: .round)).blendMode(.destinationOut)
            case .triage:
                MeetPromiseGlyphShape(part: .disc)
                MeetPromiseGlyphShape(part: .triageArrows).blendMode(.destinationOut)
            }
        }
        .foregroundStyle(status.color)
        .frame(width: size, height: size).compositingGroup()
        .accessibilityHidden(true)
    }
}

/// Sidebar Promises glyph (Wonder nav/actions-status): ring with the right half filled.
struct MeetPromisesNavGlyph: View {
    var size: CGFloat = MeetSize.iconMd
    var body: some View {
        let unit = size / 24
        ZStack {
            Circle().inset(by: 2.5 * unit).stroke(lineWidth: 2 * unit)
            MeetPromiseGlyphShape(part: .navRingHalf, unit: 24)
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

/// Lucide `bot`: the agent in Activity and the close card.
struct MeetBotGlyph: View {
    var size: CGFloat = MeetSize.iconXs
    var body: some View {
        let style = StrokeStyle(lineWidth: 2 * size / 24, lineCap: .round, lineJoin: .round)
        ZStack {
            MeetPromiseGlyphShape(part: .botHead, unit: 24).stroke(style: style)
            MeetPromiseGlyphShape(part: .botLines, unit: 24).stroke(style: style)
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

// MARK: - Avatars

/// Owner avatar: the profile photo, else avatar/self colours and the initial.
struct MeetPromiseSelfAvatar: View {
    let initials: String
    var size: CGFloat = MeetPromisesMetrics.avatar
    @Environment(\.meetOwner) private var owner
    var body: some View {
        if let image = owner?.image {
            Image(nsImage: image).resizable().scaledToFill().frame(width: size, height: size).clipShape(Circle()).accessibilityHidden(true)
        } else {
            initial
        }
    }
    private var initial: some View {
        Text(MeetInitials.fit(initials, size: size)).meetDocumentText(MeetPersonAvatarText.style(size))
            .foregroundStyle(MeetColor.avatarSelfFg.color).lineLimit(1).fixedSize()
            .frame(width: size, height: size).background(MeetColor.avatarSelfBg.color, in: Circle())
            .accessibilityHidden(true)
    }
}

/// The agent: bot glyph on bg/hover.
struct MeetPromiseAgentAvatar: View {
    var size: CGFloat = MeetPromisesMetrics.avatar
    var body: some View {
        MeetBotGlyph(size: MeetSize.iconXs).foregroundStyle(MeetColor.textSecondary.color)
            .frame(width: size, height: size).background(MeetColor.bgHover.color, in: Circle())
            .accessibilityHidden(true)
    }
}

enum MeetPersonAvatarText {
    /// Avatar initial sizes: 18 → micro 11 (rows, Properties, Activity), 16 and 20 → initials 9.
    static func fontSize(_ size: CGFloat) -> CGFloat {
        size <= 14 ? 8 : size == MeetPromisesMetrics.avatar ? 11 : MeetPersonAvatar.initialsSize(size)
    }
    static func style(_ size: CGFloat) -> MeetDocumentType {
        let font = fontSize(size)
        return MeetDocumentType(size: font, lineHeight: ceil(font * 1.3), weight: MeetWeight.semibold, tracking: 0)
    }
}

/// The other side: delegates to the shared person avatar.
struct MeetPromiseCounterpartAvatar: View {
    let counterpart: PromiseCounterpart
    var size: CGFloat = MeetPromisesMetrics.avatar
    var body: some View {
        MeetPersonAvatar(name: counterpart.name, person: counterpart.person, size: size,
                         fontSize: MeetPersonAvatarText.fontSize(size))
    }
}

/// Utterance speaker: the owner in avatar/self, others through the shared person avatar.
struct MeetPromiseSpeakerAvatar: View {
    let speaker: String
    var person: Person? = nil
    let isOwner: Bool
    var size: CGFloat = MeetPromisesMetrics.quoteAvatar
    var body: some View {
        if isOwner { MeetPromiseSelfAvatar(initials: MeetInitials.of(speaker), size: size) }
        else { MeetPersonAvatar(name: speaker, person: person, size: size) }
    }
}

// MARK: - List

/// Linear 24 pt pill: 0.5 border/strong, 12 pt text/secondary.
struct MeetPromisePill<Glyph: View>: View {
    let title: String
    @ViewBuilder var glyph: Glyph
    var body: some View {
        HStack(spacing: MeetSpace.s050) {
            glyph
            Text(title).meetDocumentText(MeetPromisesMetrics.chipText).foregroundStyle(MeetColor.textSecondary.color)
                .lineLimit(1).truncationMode(.tail)
        }.padding(.leading, MeetSpace.s075).padding(.trailing, MeetSpace.s100)
            .frame(height: MeetPromisesMetrics.chip)
            .overlay(Capsule().strokeBorder(MeetColor.borderStrong.color, lineWidth: MeetBorder.hairline))
    }
}

/// Due date chip: calendar glyph in urgency colour (Linear).
struct MeetPromiseDueChip: View {
    let text: String
    var urgency: PromiseDueUrgency = .later
    var body: some View {
        MeetPromisePill(title: text) {
            MeetPromiseDueGlyph(color: urgency == .overdue ? .statusError : urgency == .soon ? .statusWarning : .textSecondary)
        }.fixedSize().accessibilityElement(children: .ignore).accessibilityLabel("Due " + text)
    }
}

/// Meeting chip: Linear project chip (emoji or icon 16 + name).
struct MeetPromiseMeetingChip: View {
    let meeting: PromiseMeeting
    var body: some View {
        MeetPromisePill(title: meeting.title) {
            MeetBreadcrumbTile(title: meeting.title, icon: meeting.icon, tileColor: meeting.tileColor)
        }.accessibilityElement(children: .ignore).accessibilityLabel("Meeting " + meeting.title)
    }
}

/// View Bar: direction All · I owe · Owed to me on the left, status
/// Open · Closed on the right (closed hidden by default, as in Linear); no counts or Display.
struct MeetPromisesViewBar: View {
    @Binding var tab: PromiseTab
    @Binding var status: PromiseStatusFilter
    var body: some View {
        HStack(spacing: MeetSpace.s050) {
            ForEach(PromiseTab.directions) { item in
                MeetPromisesTab(title: item.title, selected: tab == item) { tab = item }
                    .accessibilityIdentifier("promises-tab-\(item.rawValue)")
            }
                .accessibilityElement(children: .contain).accessibilityLabel("Direction")
            Spacer(minLength: 0)
            ForEach(PromiseStatusFilter.allCases) { item in
                MeetPromisesTab(title: item.title, selected: status == item) { status = item }
                    .accessibilityIdentifier("promises-filter-\(item.rawValue)")
            }
        }.padding(.horizontal, MeetSpace.s050).frame(height: MeetPromisesMetrics.viewBar)
            .meetShellMeasurement("promises-view-bar")
    }
}

struct MeetPromisesTab: View {
    let title: String
    var selected = false
    var action: () -> Void = {}
    @State private var hover = false
    @FocusState private var focus: Bool
    var body: some View {
        Button(action: action) {
            Text(title).meetText(.captionStrong).lineLimit(1)
                .foregroundStyle((selected || hover ? MeetColor.textPrimary : .textSecondary).color)
                .padding(.horizontal, MeetSpace.s150).frame(height: MeetPromisesMetrics.pill)
                .background((selected ? MeetColor.bgActive : hover ? .bgHover : .bgSurface).color, in: Capsule())
                .overlay(Capsule().strokeBorder(MeetColor.borderStrong.color, lineWidth: MeetBorder.hairline))
                .contentShape(Capsule())
        }.buttonStyle(.plain).meetHover($hover).focused($focus).focusEffectDisabled().meetFocus(focus)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 28 pt filled pill with a glyph: New promise, Display, Open page.
struct MeetPromisesPillButton: View {
    let title: String
    var icon: MeetIcon? = nil
    var lucide: String? = nil
    var height = MeetPromisesMetrics.pill
    var active = false
    var action: () -> Void
    @State private var hover = false
    @FocusState private var focus: Bool
    var body: some View {
        Button(action: action) {
            HStack(spacing: MeetSpace.s075) {
                Group {
                    if let lucide { MeetLucideIcon(name: lucide, size: MeetSize.iconSm) }
                    else if let icon { MeetIconView(icon: icon, size: MeetSize.iconSm) }
                }.foregroundStyle(MeetColor.textSecondary.color)
                Text(title).meetText(.captionStrong).foregroundStyle((hover || active ? MeetColor.textPrimary : .textBody).color).lineLimit(1)
            }.padding(.leading, MeetSpace.s100).padding(.trailing, MeetSpace.s150).frame(height: height)
                .background((active ? MeetColor.bgActive : hover ? .bgHover : .bgSurface).color, in: Capsule())
                .overlay(Capsule().strokeBorder((hover ? MeetColor.borderTertiary : .borderStrong).color, lineWidth: MeetBorder.hairline))
                .contentShape(Capsule())
        }.buttonStyle(.plain).meetHover($hover).focused($focus).focusEffectDisabled().meetFocus(focus)
            .accessibilityLabel(title)
    }
}

/// Promises page toolbar: title, New promise at the right (A5 toolbar).
struct MeetPromisesToolbar: View {
    var collapsed = false
    var fullScreen = false
    var shortcutEnabled = true
    var newPromise: () -> Void = {}
    private var shortcutActive: Bool { shortcutEnabled && MeetOpenDialogs.isPageOnTop() }
    var body: some View {
        MeetPageBar(id: "promises-toolbar", collapsed: collapsed, fullScreen: fullScreen, divider: true) {
            Text("Promises").meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color)
        } trailing: {
            MeetPromisesPillButton(title: "New promise", lucide: "plus", action: newPromise)
                .keyboardShortcut(shortcutActive ? KeyboardShortcut("n", modifiers: [.command, .shift]) : nil)
        }
    }
}

/// Group header: chevron, direction glyph, name, count, «+».
struct MeetPromiseGroupHeader: View {
    let direction: PromiseDirection
    /// The person page names the sides: «You owe» / «Nolan owes».
    var title: String? = nil
    let count: Int
    /// The list's collapsible header; the meeting tab has a plain «I owe 2 … +», its title
    /// over the rows' status glyphs.
    var showsChevron = true
    var collapsed = false
    var toggle: () -> Void = {}
    var add: () -> Void = {}
    @State private var hover = false
    @Environment(\.meetPreviewState) private var preview
    var body: some View {
        // Only the collapsible header answers hover; border/strong shows on its gray in both themes.
        let lit = showsChevron && (hover || preview == .hover)
        // The header's button takes the whole header; «+» is its own button drawn over it.
        Button(action: { if showsChevron { toggle() } }) {
            HStack(spacing: MeetSpace.s100) {
                if showsChevron {
                    MeetIconView(icon: .chevronRight, size: MeetSize.iconXs).rotationEffect(.degrees(collapsed ? 0 : 90))
                        .foregroundStyle(MeetColor.textTertiary.color)
                    MeetLucideIcon(name: direction == .owe ? "user" : "users").foregroundStyle(MeetColor.textSecondary.color)
                }
                Text(title ?? direction.title).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color)
                    .meetShellMeasurement("promise-group-title")
                Text("\(count)").meetText(.footnote).foregroundStyle(MeetColor.textTertiary.color)
                Spacer(minLength: 0)
                Color.clear.frame(width: MeetSize.iconLg)
            }.padding(.leading, showsChevron ? MeetSpace.s075 : MeetPromisesMetrics.compactGlyph).padding(.trailing, MeetSpace.s150)
                .frame(height: MeetPromisesMetrics.groupHeader).contentShape(Rectangle())
        }.buttonStyle(.plain).meetHover($hover).accessibilityLabel("\(title ?? direction.title), \(count)")
            .accessibilityHint(showsChevron ? (collapsed ? "Expand group" : "Collapse group") : "")
            .overlay(alignment: .trailing) {
                MeetIconButton(label: "New promise in " + (title ?? direction.title), slot: MeetSize.iconLg, backdrop: .header, help: "New promise", action: add) {
                    MeetLucideIcon(name: "plus")
                }.meetShellMeasurement("promise-group-add").padding(.trailing, MeetSpace.s150)
            }
            .background(lit ? MeetColor.borderStrong.color : MeetPromiseColor.groupHeader.color, in: RoundedRectangle(cornerRadius: MeetRadius.item))
            .meetShellMeasurement("promise-group-header")
    }
}

/// Promise row: status, title … due chip, meeting chip in a fixed 150 column, avatar.
/// Done rows are the same plain row with a secondary title.
struct MeetPromiseRow: View {
    /// «Title, Status, due Fri, Meeting, Person»: trimmed parts, empty ones left out (no stray spaces).
    static func spokenLabel(title: String, status: String, due: String?, meeting: String?, counterpart: String) -> String {
        MeetSpoken.label([title, status, due.map { "due " + $0 }, meeting, counterpart])
    }
    let promise: Promise
    var due: String? = nil
    var urgency: PromiseDueUrgency = .later
    var meeting: PromiseMeeting? = nil
    var counterpart: PromiseCounterpart
    /// The meeting column; the meeting's own Promises tab leaves it out.
    var showsMeeting = true
    /// The meeting tab: rows start under the group title.
    var compact = false
    /// The person page leaves the avatar out: every row is with that person.
    var showsAvatar = true
    /// The status menu's statuses, in Settings order.
    var statuses: [PromiseStatus] = PromiseStatus.defaults
    var open: () -> Void = {}
    var setStatus: (PromiseStatus) -> Void = { _ in }
    @State private var hover = false
    @State private var statusMenu = false
    @FocusState private var focus: Bool
    @Environment(\.meetPreviewState) private var preview
    var body: some View {
        let leading = compact ? MeetSpace.s125 : MeetPromisesMetrics.rowLeading
        // The row's button takes the whole lit row; the status glyph is its own button drawn over it.
        Button(action: open) {
            HStack(spacing: MeetSpace.s125) {
                Color.clear.frame(width: MeetSize.iconLg - 2 * MeetSpace.s050)
                Text(promise.title).meetText(.footnoteStrong)
                    .foregroundStyle((promise.status.isClosed ? MeetColor.textSecondary : .textPrimary).color)
                    .lineLimit(1).truncationMode(.tail).meetShellMeasurement("promise-row-title")
                Spacer(minLength: MeetSpace.s100)
                if let due { MeetPromiseDueChip(text: due, urgency: urgency) }
                if showsMeeting {
                    HStack(spacing: .zero) {
                        Spacer(minLength: 0)
                        if let meeting { MeetPromiseMeetingChip(meeting: meeting) }
                    }.frame(width: MeetPromisesMetrics.meetingColumn)
                }
                if showsAvatar { MeetPromiseCounterpartAvatar(counterpart: counterpart).help(counterpart.displayName) }
            }.padding(.leading, leading).padding(.trailing, MeetSpace.s150)
                .frame(height: MeetPromisesMetrics.row).contentShape(Rectangle())
        }.buttonStyle(.plain).focused($focus).focusEffectDisabled()
            .accessibilityLabel(Self.spokenLabel(title: promise.title, status: promise.status.title, due: due,
                                                 meeting: meeting?.title, counterpart: counterpart.displayName))
            .accessibilityIdentifier("promise-row-\(promise.id.uuidString)")
        .overlay(alignment: .leading) {
            MeetIconButton(label: "Status " + promise.status.title, slot: MeetSize.iconLg, backdrop: .raised, active: statusMenu,
                           help: "Change status", action: { statusMenu.toggle() }) { MeetPromiseStatusGlyph(status: promise.status) }
                .accessibilityIdentifier("promise-status-\(promise.id.uuidString)")
                .padding(.horizontal, -MeetSpace.s050).meetShellMeasurement("promise-status-button")
                .meetPopover(isPresented: $statusMenu, constrainToWindow: true) {
                    MeetPromiseStatusMenu(current: promise.status, statuses: statuses) { status in statusMenu = false; setStatus(status) }
                }
                .padding(.leading, leading)
        }
        .background(hover || statusMenu || preview == .hover ? MeetColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.item))
        .meetFocus(focus, radius: MeetRadius.item)
        .meetHover($hover)
        .meetShellMeasurement("promise-row")
    }
}

/// Status menu: the statuses in Settings order (stage, then position),
/// the first nine with keys 1–9.
struct MeetPromiseStatusMenu: View {
    var current: PromiseStatus?
    var statuses: [PromiseStatus] = PromiseStatus.defaults
    var choose: (PromiseStatus) -> Void
    @State private var query = ""
    @StateObject private var picker = MeetPickerController()
    private var shown: [PromiseStatus] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? statuses : statuses.filter { $0.name.localizedCaseInsensitiveContains(text) }
    }
    private func key(_ status: PromiseStatus) -> Int? {
        statuses.firstIndex { $0.id == status.id }.flatMap { $0 < 9 ? $0 + 1 : nil }
    }
    var body: some View {
        let shown = shown
        let entries = shown.map { status in MeetPickerEntry(status.id) { choose(status) } }
        let active = picker.activeHighlight(in: entries.map(\.id), initial: current?.id, filter: query)
        MeetPickerSurface(width: MeetPromisesMetrics.statusMenuWidth, label: "Status") {
            MeetPickerSearch(query: $query, prompt: MeetPickerCopy.prompt("status", hasValue: current != nil))
            MeetPickerList(picker: picker) {
                ForEach(shown) { status in
                    MeetPickerRow(title: status.name, detail: key(status).map { "\($0)" } ?? "",
                                  selected: status.id == current?.id,
                                  highlighted: active == AnyHashable(status.id),
                                  onHighlight: { picker.hover(status.id) }) {
                        MeetPromiseStatusGlyph(status: status)
                    } action: { choose(status) }
                        .accessibilityIdentifier("promise-status-option-\(status.id)")
                        .id(status.id)
                }
                if shown.isEmpty { MeetPickerEmptyRow() }
            }
        }.meetPicker(picker, entries: entries, initial: current?.id, filter: query, keyPress: { event in
            guard query.isEmpty,
                  let digit = (event.characters?.first ?? MeetGlassMenuController.asciiCharacter(for: event)?.first)?.wholeNumberValue,
                  digit >= 1, digit <= min(9, statuses.count) else { return false }
            choose(statuses[digit - 1]); return true
        })
    }
}

/// Person picker: people met most recently first, email-only contacts captioned,
/// typed text that is not a card becomes a name-only side.
struct MeetPromisePersonPicker: View {
    private enum RowID: Hashable { case person(UUID), useName }
    var current: PromiseCounterpart?
    let people: (String) -> [Person]
    var choosePerson: (Person) -> Void
    var chooseName: (String) -> Void
    @State private var query = ""
    @StateObject private var picker = MeetPickerController()
    var body: some View {
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = Array(people(query).prefix(PromisePersonPickerRows.limit))
        let canUseTyped = !typed.isEmpty && !matches.contains { $0.displayName.caseInsensitiveCompare(typed) == .orderedSame }
        let hasValue = current.map { !$0.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        let initial = current?.person.map { AnyHashable(RowID.person($0.id)) }
        let entries = matches.map { person in MeetPickerEntry(RowID.person(person.id)) { choosePerson(person) } }
            + (canUseTyped ? [MeetPickerEntry(RowID.useName) { chooseName(typed) }] : [])
        let active = picker.activeHighlight(in: entries.map(\.id), initial: initial, filter: query)
        MeetPickerSurface(label: "Person") {
            MeetPickerSearch(query: $query, prompt: MeetPickerCopy.prompt("person", hasValue: hasValue))
            MeetPickerList(picker: picker) {
                ForEach(matches) { person in
                    let id = RowID.person(person.id)
                    MeetPickerRow(title: person.displayName, detail: PromisePersonPickerRows.detail(person),
                                  selected: current?.person?.id == person.id,
                                  highlighted: active == AnyHashable(id),
                                  onHighlight: { picker.hover(id) }) {
                        MeetPromiseCounterpartAvatar(counterpart: PromiseCounterpart(person: person, name: person.displayName))
                    } action: { choosePerson(person) }.id(id)
                }
                if canUseTyped {
                    MeetPickerRow(title: "Use “\(typed)”", detail: "Name only",
                                  highlighted: active == AnyHashable(RowID.useName),
                                  onHighlight: { picker.hover(RowID.useName) }, secondary: true) {
                        MeetPromiseCounterpartAvatar(counterpart: PromiseCounterpart(person: nil, name: typed))
                    } action: { chooseName(typed) }.id(RowID.useName)
                }
                if matches.isEmpty && typed.isEmpty { MeetPickerEmptyRow(text: "Type a name") }
            }
        }.meetPicker(picker, entries: entries, initial: initial, filter: query)
    }
}

/// How many people the picker lists and how a contact without a name is captioned.
enum PromisePersonPickerRows {
    static let limit = 8
    static func detail(_ person: Person) -> String? { person.hasName ? nil : "Email only" }
}

/// Meeting picker: recent meeting cards, then «No meeting».
struct MeetPromiseMeetingPicker: View {
    private enum RowID: Hashable { case meeting(UUID), none }
    var current: UUID?
    let meetings: [PromiseMeeting]
    let date: (PromiseMeeting) -> String
    var choose: (UUID?) -> Void
    @State private var query = ""
    @StateObject private var picker = MeetPickerController()
    var body: some View {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = Array((text.isEmpty ? meetings : meetings.filter { $0.title.localizedCaseInsensitiveContains(text) }).prefix(8))
        let showsNone = current != nil && text.isEmpty
        let initial = current.map { AnyHashable(RowID.meeting($0)) }
        let entries = matches.map { meeting in MeetPickerEntry(RowID.meeting(meeting.id)) { choose(meeting.id) } }
            + (showsNone ? [MeetPickerEntry(RowID.none) { choose(nil) }] : [])
        let active = picker.activeHighlight(in: entries.map(\.id), initial: initial, filter: query)
        MeetPickerSurface(width: MeetPromisesMetrics.pickerWidth + MeetSpace.s400, label: "Meeting") {
            MeetPickerSearch(query: $query, prompt: MeetPickerCopy.prompt("meeting", hasValue: current != nil))
            MeetPickerList(picker: picker) {
                ForEach(matches) { meeting in
                    let id = RowID.meeting(meeting.id)
                    MeetPickerRow(title: meeting.title, detail: date(meeting), selected: meeting.id == current,
                                  highlighted: active == AnyHashable(id),
                                  onHighlight: { picker.hover(id) }) {
                        MeetBreadcrumbTile(title: meeting.title, icon: meeting.icon, tileColor: meeting.tileColor)
                    } action: { choose(meeting.id) }.id(id)
                }
                if matches.isEmpty { MeetPickerEmptyRow(text: "No meetings") }
            }
            if showsNone {
                MeetPickerSeparator()
                MeetPickerRow(title: "No meeting", highlighted: active == AnyHashable(RowID.none),
                              onHighlight: { picker.hover(RowID.none) }, secondary: true) {
                    MeetIconView(icon: .objectCalendar, size: MeetSize.iconSm).foregroundStyle(MeetColor.textTertiary.color)
                } action: { choose(nil) }
            }
        }.meetPicker(picker, entries: entries, initial: initial, filter: query)
    }
}

/// Due date picker: presets, a calendar, «Remove due date».
struct MeetPromiseDuePicker: View {
    private enum RowID: Hashable { case preset(String), remove }
    var current: Date?
    let presets: [(title: String, date: Date)]
    let detail: (Date) -> String
    var choose: (Date?) -> Void
    /// Starts at the current due date (or today) without choosing it: setting it in
    /// `onAppear` fired `onChange`, so opening the picker on an undated promise saved today.
    @State private var picked: Date
    @StateObject private var picker = MeetPickerController()
    @Environment(\.meetNativeControls) private var nativeControls
    init(current: Date?, presets: [(title: String, date: Date)], detail: @escaping (Date) -> String, choose: @escaping (Date?) -> Void) {
        self.current = current; self.presets = presets; self.detail = detail; self.choose = choose
        _picked = State(initialValue: current ?? Date())
    }
    /// The current date only closes the picker: choosing it again would drop the due wording.
    private func pick(_ date: Date) { if date == current { picker.dismiss() } else { choose(date) } }
    /// Two presets can share a date (Tomorrow on a Thursday): only the first one is current.
    static func currentPreset(in presets: [(title: String, date: Date)], current: Date?) -> String? {
        presets.first { $0.date == current }?.title
    }
    var body: some View {
        let currentTitle = Self.currentPreset(in: presets, current: current)
        let initial = currentTitle.map { AnyHashable(RowID.preset($0)) }
        let entries = presets.map { preset in MeetPickerEntry(RowID.preset(preset.title)) { pick(preset.date) } }
            + (current != nil ? [MeetPickerEntry(RowID.remove) { choose(nil) }] : [])
        let active = picker.activeHighlight(in: entries.map(\.id), initial: initial, filter: "")
        MeetPickerSurface(width: MeetPromisesMetrics.pickerWidth, label: "Due date") {
            ForEach(presets, id: \.title) { preset in
                let id = RowID.preset(preset.title)
                MeetPickerRow(title: preset.title, detail: detail(preset.date), selected: preset.title == currentTitle,
                              highlighted: active == AnyHashable(id), onHighlight: { picker.hover(id) }) {
                    MeetPromiseDueGlyph()
                } action: { pick(preset.date) }
            }
            if nativeControls {
                MeetPickerSeparator()
                DatePicker("", selection: $picked, displayedComponents: .date).datePickerStyle(.graphical).labelsHidden()
                    .frame(maxWidth: .infinity).onChange(of: picked) { _, value in choose(value) }
            }
            if current != nil {
                MeetPickerSeparator()
                MeetPickerRow(title: "Remove due date", highlighted: active == AnyHashable(RowID.remove),
                              onHighlight: { picker.hover(RowID.remove) }, secondary: true) {
                    MeetIconView(icon: .actionClose, size: MeetSize.iconSm).foregroundStyle(MeetColor.textTertiary.color)
                } action: { choose(nil) }
            }
        }.meetPicker(picker, entries: entries, initial: initial)
    }
}

/// The due date's own glyph (Lucide calendar-clock), so it never reads as a meeting,
/// which keeps the feed's calendar icon.
struct MeetPromiseDueGlyph: View {
    var color: MeetColor = .textSecondary
    var size: CGFloat = MeetSize.iconSm
    var body: some View { MeetLucideIcon(name: "calendar-clock", size: size).foregroundStyle(color.color) }
}

/// Wrapping row of chips.
struct MeetPromiseFlow: Layout {
    var spacing: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .greatestFiniteMagnitude, subviews: subviews)
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0,
                      height: rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1)))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }
    private func arrange(width: CGFloat, subviews: Subviews) -> [(items: [Int], width: CGFloat, height: CGFloat)] {
        var rows: [(items: [Int], width: CGFloat, height: CGFloat)] = []
        var current: (items: [Int], width: CGFloat, height: CGFloat) = ([], 0, 0)
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let next = current.items.isEmpty ? size.width : current.width + spacing + size.width
            if next > width, !current.items.isEmpty { rows.append(current); current = ([index], size.width, size.height) }
            else { current = (current.items + [index], next, max(current.height, size.height)) }
        }
        if !current.items.isEmpty { rows.append(current) }
        return rows
    }
}

// MARK: - Promise page

/// Utterance-style quote: bar on the left, avatar + name + time, no quote marks;
/// the card header has the meeting and its date on the right. Cut and deleted fragments render
/// screens 12–13: italic «Fragment cut in “…”» with «Restore until …» or «Deleted …».
struct MeetPromiseQuoteBody: View {
    let quote: PromiseQuote
    let ownerName: String
    /// «Restore until …» opens the source meeting's trimmed pieces list.
    var onRestore: (() -> Void)? = nil
    var body: some View {
        HStack(alignment: .top, spacing: MeetSpace.s125) {
            Capsule().fill(MeetColor.borderTertiary.color).frame(width: MeetPromisesMetrics.quoteBar)
            if quote.state.isVisible {
                VStack(alignment: .leading, spacing: MeetSpace.s075) {
                    HStack(spacing: MeetSpace.s100) {
                        MeetPromiseSpeakerAvatar(speaker: quote.speaker, person: quote.person, isOwner: Self.isOwner(quote.speaker, ownerName))
                        Text(quote.speaker).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color).lineLimit(1)
                        if let time = quote.time { Text(time).meetText(.caption).monospacedDigit().foregroundStyle(MeetColor.textTertiary.color) }
                    }.frame(height: MeetSize.iconLg)
                    Text(quote.text).meetDocumentText(MeetType.docBody).foregroundStyle(MeetColor.textBody.color)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
            } else {
                VStack(alignment: .leading, spacing: MeetSpace.s050) {
                    if let headline = quote.cutHeadline {
                        Text(headline).meetDocumentText(MeetType.docBody, italic: true)
                            .foregroundStyle(MeetColor.textSecondary.color)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let detail = quote.cutDetail {
                        switch quote.state {
                        case .cut:
                            if let onRestore {
                                Button(action: onRestore) {
                                    Text(detail).underline().meetText(.footnote)
                                        .foregroundStyle(MeetColor.textPrimary.color)
                                }.buttonStyle(.plain)
                            } else {
                                Text(detail).underline().meetText(.footnote)
                                    .foregroundStyle(MeetColor.textPrimary.color)
                            }
                        case .deleted:
                            Text(detail).meetText(.footnote)
                                .foregroundStyle(MeetColor.textSecondary.color)
                        case .visible:
                            EmptyView()
                        }
                    }
                }
                .meetShellMeasurement("promise-quote-cut")
            }
        }.fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
    }
    /// The owner speaks as their full name or its first word ("Robin Hart", "Robin").
    static func isOwner(_ speaker: String, _ owner: String) -> Bool {
        let speaker = speaker.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !speaker.isEmpty else { return false }
        if speaker.caseInsensitiveCompare(owner) == .orderedSame { return true }
        let first = owner.split(separator: " ").first.map(String.init) ?? owner
        return speaker.caseInsensitiveCompare(first) == .orderedSame
    }
}

/// «Said at the meeting» card: meeting chip line, then the quote.
struct MeetPromiseQuoteCard<Header: View>: View {
    let quote: PromiseQuote
    let ownerName: String
    var meetingDate: String? = nil
    /// «Said at the meeting»: the meeting line opens the transcript at this line.
    var showInTranscript: (() -> Void)? = nil
    /// The close card's link when the agent closed with a quote and a url.
    var link: String? = nil
    var onRestore: (() -> Void)? = nil
    var header: Header
    @State private var hover = false
    init(quote: PromiseQuote, ownerName: String, meetingDate: String? = nil, showInTranscript: (() -> Void)? = nil,
         link: String? = nil, onRestore: (() -> Void)? = nil, @ViewBuilder header: () -> Header) {
        self.quote = quote; self.ownerName = ownerName; self.meetingDate = meetingDate
        self.showInTranscript = showInTranscript; self.link = link; self.onRestore = onRestore; self.header = header()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s125) {
            header
            if let meeting = quote.meeting {
                meetingLine(meeting)
            }
            MeetPromiseQuoteBody(quote: quote, ownerName: ownerName, onRestore: onRestore)
            if let link { MeetPromiseClosureLink(url: link) }
        }
        .padding(MeetSpace.s150)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MeetColor.bgSurface.color, in: RoundedRectangle(cornerRadius: MeetRadius.panel))
        .overlay(RoundedRectangle(cornerRadius: MeetRadius.panel).strokeBorder(MeetColor.borderSubtle.color, lineWidth: MeetBorder.hairline))
    }
    @ViewBuilder private func meetingLine(_ meeting: PromiseMeeting) -> some View {
        let line = HStack(spacing: MeetSpace.s075) {
            MeetBreadcrumbTile(title: meeting.title, icon: meeting.icon, tileColor: meeting.tileColor)
            Text(meeting.title).meetText(.footnoteStrong)
                .foregroundStyle((hover && showInTranscript != nil ? MeetColor.textPrimary : .textBody).color).lineLimit(1)
            if hover, showInTranscript != nil {
                MeetIconView(icon: .arrowUpRight, size: MeetSize.iconXs).foregroundStyle(MeetColor.textTertiary.color)
            }
            Spacer(minLength: 0)
            if let meetingDate { Text(meetingDate).meetText(.caption).foregroundStyle(MeetColor.textTertiary.color) }
        }.frame(height: MeetPromisesMetrics.chip).contentShape(Rectangle())
        if let showInTranscript {
            Button(action: showInTranscript) { line }.buttonStyle(.plain).meetHover($hover)
                .help("Show in transcript").accessibilityLabel("Show in transcript, " + meeting.title)
        } else {
            line
        }
    }
}
/// The link an agent closed a promise with, on the close card: the Linear mark or the
/// site icon, the issue id and the address, like the Linear card's row.
struct MeetPromiseClosureLink: View {
    let url: String
    @State private var hover = false
    var body: some View {
        let link = PromiseLink(promiseID: UUID(), url: url)
        let address = URL(string: url)
        Button { if let address { NSWorkspace.shared.open(address) } } label: {
            HStack(spacing: MeetSpace.s075) {
                Group {
                    if link.isLinear {
                        Image("brand-linear", bundle: .module).renderingMode(.template).resizable().scaledToFit()
                            .frame(width: MeetSize.iconSm, height: MeetSize.iconSm).foregroundStyle(MeetColor.accentDefault.color)
                    } else if let address {
                        MeetLinkIconView(url: address).frame(width: MeetSize.iconSm, height: MeetSize.iconSm)
                    }
                }.frame(width: MeetSize.iconMd, height: MeetSize.iconMd)
                if let identifier = link.linearIdentifier {
                    Text(identifier).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color).fixedSize()
                }
                Text(url).meetText(.footnote).foregroundStyle((hover ? MeetColor.textPrimary : .textBody).color)
                    .lineLimit(1).truncationMode(.middle)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).meetHover($hover).modifier(MeetLinkPointer())
            .help(url)
            .contextMenu {
                Button("Copy link") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(url, forType: .string) }
            }
            .accessibilityLabel("Link, " + ([link.linearIdentifier ?? "", url].filter { !$0.isEmpty }.joined(separator: " ")))
            .meetShellMeasurement("promise-closure-link")
    }
}
/// A real URL link gets the pointing hand; controls keep the arrow.
struct MeetLinkPointer: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15, *) { content.pointerStyle(.link) } else { content }
    }
}
extension MeetPromiseQuoteCard where Header == EmptyView {
    init(quote: PromiseQuote, ownerName: String, meetingDate: String? = nil, showInTranscript: (() -> Void)? = nil,
         onRestore: (() -> Void)? = nil) {
        self.init(quote: quote, ownerName: ownerName, meetingDate: meetingDate, showInTranscript: showInTranscript,
                  onRestore: onRestore) { EmptyView() }
    }
}

/// A promise under its transcript line is a plain extra line:
/// status glyph + title in meta 13 text/secondary, no fill, no border, no «Promise» word.
struct MeetTranscriptPromiseLine: View {
    let promise: Promise
    var open: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: open) {
            HStack(spacing: MeetSpace.s075) {
                MeetPromiseStatusGlyph(status: promise.status, size: MeetSize.iconXs)
                Text(promise.title).meetText(.footnote)
                    .foregroundStyle((hover ? MeetColor.textPrimary : .textSecondary).color).lineLimit(1).truncationMode(.tail)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).meetHover($hover)
            .padding(.leading, MeetSize.avatar + MeetSpace.s150)
            .help("Open promise").accessibilityLabel("Promise " + promise.title + ", " + promise.status.title)
            .meetShellMeasurement("transcript-promise-line")
    }
}

/// Close card header: «Dot closed this promise · Nov 19» and Reopen.
struct MeetPromiseClosureHeader: View {
    let closure: PromiseCloseCard
    var reopen: () -> Void
    @State private var hover = false
    var body: some View {
        HStack(spacing: MeetSpace.s100) {
            MeetPromiseAgentAvatar()
            Text(closure.agent + (closure.status.stage == .canceled ? " canceled this promise" : " closed this promise"))
                .meetText(.captionStrong).foregroundStyle(MeetColor.textBody.color).lineLimit(1)
            Text("· " + closure.date).meetText(.caption).foregroundStyle(MeetColor.textTertiary.color).lineLimit(1)
            Spacer(minLength: 0)
            Button(action: reopen) {
                HStack(spacing: MeetSpace.s050) {
                    MeetLucideIcon(name: "rotate-cw", size: MeetSize.iconXs).scaleEffect(x: -1, y: 1)
                    Text("Reopen").meetText(.captionStrong)
                }.foregroundStyle((hover ? MeetColor.textPrimary : .textSecondary).color).contentShape(Rectangle())
            }.buttonStyle(.plain).meetHover($hover).accessibilityLabel("Reopen")
        }.frame(height: MeetSize.iconLg)
    }
}

/// Activity line: avatar 18, actor 13 medium, text 13 secondary, «· Nov 14» tertiary.
struct MeetPromiseActivityRow: View {
    let activity: PromiseActivity
    let ownerInitials: String
    let ownerName: String
    var onRestore: (() -> Void)? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s050) {
            HStack(spacing: MeetSpace.s100) {
                if activity.isAgent { MeetPromiseAgentAvatar() } else { MeetPromiseSelfAvatar(initials: ownerInitials) }
                Text(activity.actor).meetText(.captionStrong).foregroundStyle(MeetColor.textBody.color).lineLimit(1).fixedSize()
                Text(activity.text).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color).lineLimit(1).truncationMode(.tail)
                Text("· " + activity.date).meetText(.caption).foregroundStyle(MeetColor.textTertiary.color).lineLimit(1).fixedSize()
                    .help(activity.exactDate)
            }.frame(height: MeetPromisesMetrics.activityRow)
                // One sentence: a combined row joined the texts with commas («to Todo, · Nov 23»).
                .accessibilityElement(children: .ignore).accessibilityLabel(activity.accessibilityLabel)
            if let quote = activity.quote {
                MeetPromiseQuoteBody(quote: quote, ownerName: ownerName, onRestore: onRestore)
                    .padding(.leading, MeetPromisesMetrics.activityQuoteIndent).padding(.top, MeetSpace.s050).padding(.bottom, MeetSpace.s075)
            }
        }.accessibilityElement(children: .combine)
    }
}

/// Linear link row: logo in brand colour, issue key, title.
struct MeetPromiseLinkRow: View {
    let link: PromiseLink
    var remove: () -> Void = {}
    @State private var hover = false
    var body: some View {
        Button { if let url = URL(string: link.url) { NSWorkspace.shared.open(url) } } label: {
            HStack(spacing: MeetSpace.s100) {
                Group {
                    if link.isLinear {
                        Image("brand-linear", bundle: .module).renderingMode(.template).resizable().scaledToFit()
                            .frame(width: MeetSize.iconSm, height: MeetSize.iconSm)
                            .foregroundStyle(MeetColor.accentDefault.color)
                    } else if let url = URL(string: link.url) {
                        MeetLinkIconView(url: url).frame(width: MeetSize.iconSm, height: MeetSize.iconSm)
                    }
                }.frame(width: MeetSize.iconMd, height: MeetSize.iconMd)
                if let identifier = link.linearIdentifier {
                    Text(identifier).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color).fixedSize()
                }
                Text(link.shownTitle ?? URL(string: link.url)?.host ?? link.url).meetText(.footnote)
                    .foregroundStyle((hover ? MeetColor.textPrimary : .textBody).color).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }.padding(.horizontal, MeetSpace.s150).frame(height: MeetNoteSidebarMetrics.row)
                .meetCardRow(hover).contentShape(Rectangle())
        }.buttonStyle(.plain).meetHover($hover)
            .contextMenu {
                Button("Copy link") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(link.url, forType: .string) }
                Button("Remove link", action: remove)
            }
            .accessibilityLabel([link.linearIdentifier ?? "", link.shownTitle ?? link.url].filter { !$0.isEmpty }.joined(separator: " "))
            .accessibilityAction(named: "Remove link", remove)
    }
}

/// Top bar of the promise page: crumbs «Promises › title» left; … and the panel toggle right.
struct MeetPromiseTopBar: View {
    let title: String
    var collapsed = false
    var fullScreen = false
    var back: () -> Void = {}
    var menu: [MeetGlassMenuItem] = []
    @AppStorage(MeetNoteSidebarMetrics.storageKey) private var sidebarVisible = true
    @State private var crumbHover = false
    @State private var moreOpen = false
    var body: some View {
        MeetPageBar(id: "promise-top-bar", collapsed: collapsed, fullScreen: fullScreen, spacing: MeetSpace.s050) {
            Button(action: back) {
                HStack(spacing: MeetSpace.s075) {
                    MeetPromisesNavGlyph(size: MeetSize.iconSm).frame(width: MeetSize.iconMd, height: MeetSize.iconMd)
                        .foregroundStyle(MeetColor.textSecondary.color)
                    Text("Promises").meetText(.footnote).foregroundStyle((crumbHover ? MeetColor.textPrimary : .textSecondary).color)
                }.padding(.horizontal, MeetSpace.s075).frame(height: MeetDocumentMetrics.crumbHeight)
                    .background(crumbHover ? MeetColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.item))
                    .contentShape(RoundedRectangle(cornerRadius: MeetRadius.item))
            }.buttonStyle(.plain).meetHover($crumbHover).accessibilityLabel("Promises").accessibilityHint("Back to the list")
            MeetIconView(icon: .chevronRight, size: MeetSize.iconSm).foregroundStyle(MeetColor.textTertiary.color)
                .frame(width: MeetSize.iconMd, height: MeetSize.iconMd)
            Text(title).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color).lineLimit(1).truncationMode(.tail)
                .padding(.horizontal, MeetSpace.s075)
        } trailing: {
            if !menu.isEmpty {
                MeetButton(variant: .ghost, size: .sm, icon: .actionMore, active: moreOpen) { moreOpen.toggle() }
                    .accessibilityLabel("More")
                    .meetGlassMenu(isPresented: $moreOpen, width: MeetGlassMenuMetrics.noteWidth, items: menu)
            }
            MeetNoteSidebarToggle(visible: $sidebarVisible, subject: "details")
        }
    }
}

/// Hugs its child's vertical size while capping it at `maxHeight`, keeping one live view tree.
private struct MeetMaxHeightLayout: Layout {
    var maxHeight: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let height = ideal.height <= maxHeight ? ideal.height
            : min(child.sizeThatFits(ProposedViewSize(width: proposal.width, height: maxHeight)).height, maxHeight)
        return CGSize(width: proposal.width ?? ideal.width, height: height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

/// Scrim + centred sheet for the promise window and New promise.
struct MeetPromiseSheet<Content: View>: View {
    var width: CGFloat
    var top: CGFloat
    var fill: MeetColor = .glassSheet
    var isCreateForm = false
    var dismiss: () -> Void
    @ViewBuilder var content: Content
    var body: some View {
        GeometryReader { window in
            let maxHeight = max(0, window.size.height - top - MeetSpace.s300)
            ZStack(alignment: .top) {
                MeetScrim(action: dismiss)
                Group {
                    if isCreateForm {
                        MeetMaxHeightLayout(maxHeight: maxHeight) {
                            content.meetShellMeasurement("promise-sheet-content")
                        }
                    } else {
                        // Hugs its content; a taller one (the promise window) scrolls inside the window height.
                        ViewThatFits(in: .vertical) {
                            content.fixedSize(horizontal: false, vertical: true)
                            content.frame(height: maxHeight, alignment: .top)
                        }
                    }
                }
                    .frame(width: min(width, max(0, window.size.width - 2 * MeetSpace.s300)))
                    .meetShellMeasurement("promise-sheet-card")
                    .background(fill.color, in: RoundedRectangle(cornerRadius: MeetRadius.popover))
                    .clipShape(RoundedRectangle(cornerRadius: MeetRadius.popover))
                    .overlay(RoundedRectangle(cornerRadius: MeetRadius.popover).strokeBorder(MeetColor.borderCard.color, lineWidth: MeetBorder.hairline))
                    .compositingGroup()
                    .shadow(color: MeetColor.shadowPopoverKey.color, radius: MeetSpace.s100, y: MeetSpace.s100)
                    .shadow(color: MeetColor.shadowPopover.color, radius: MeetLayout.shadowRadius / 2, y: MeetSpace.s300)
                    .background {
                        MeetDialogHost(kind: .sheet, dismiss: dismiss, escapeDismisses: isCreateForm, focusFirstField: isCreateForm)
                            .allowsHitTesting(false)
                    }
                    .padding(.top, top).padding(.bottom, MeetSpace.s300)
                    .environment(\.meetSurface, fill)
                    .meetModalExit {
                        guard !isCreateForm, !MeetOpenPopovers.hasOpenPopover(), !MeetOpenDialogs.hasOpenDialog else { return }
                        dismiss()
                    }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }
}

/// New promise chip: 32 pt filled pill; placeholder text in secondary.
struct MeetPromiseComposerChip<Glyph: View>: View {
    let title: String
    var placeholder = false
    var open = false
    var action: () -> Void
    @ViewBuilder var glyph: Glyph
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: MeetSpace.s075) {
                glyph
                Text(title).meetText(.captionStrong).foregroundStyle((placeholder ? MeetColor.textSecondary : .textBody).color).lineLimit(1)
            }.padding(.horizontal, MeetSpace.s150).frame(height: MeetPromisesMetrics.composerChip)
                .background((hover || open ? MeetColor.bgActive : .bgHover).color, in: Capsule())
                .overlay(Capsule().strokeBorder(MeetColor.borderStrong.color, lineWidth: MeetBorder.hairline))
                .contentShape(Capsule())
        }.buttonStyle(.plain).meetHover($hover).accessibilityLabel(title)
    }
}

/// I owe / Owed to me switch in the New promise header.
struct MeetPromiseDirectionSwitch: View {
    @Binding var direction: PromiseDirection
    var body: some View {
        HStack(spacing: MeetSpace.s025) {
            ForEach(PromiseDirection.allCases) { option in
                Button { direction = option } label: {
                    Text(option.title).meetText(.captionStrong)
                        .foregroundStyle((direction == option ? MeetColor.textPrimary : .textSecondary).color)
                        .padding(.horizontal, MeetSpace.s125).frame(maxHeight: .infinity)
                        .background(direction == option ? MeetColor.bgActive.color : .clear, in: Capsule())
                        .contentShape(Capsule())
                }.buttonStyle(.plain).accessibilityAddTraits(direction == option ? .isSelected : [])
            }
        }.padding(MeetSpace.s025).frame(height: MeetPromisesMetrics.pill)
            .background(MeetColor.bgSurface.color, in: Capsule())
            .overlay(Capsule().strokeBorder(MeetColor.borderSubtle.color, lineWidth: MeetBorder.hairline))
            .accessibilityElement(children: .contain).accessibilityLabel("Direction")
    }
}

/// Round 28/32 icon button (close, more) on sheets.
struct MeetPromiseIconButton: View {
    let icon: MeetIcon
    var size = MeetPromisesMetrics.pill
    let label: String
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            MeetIconView(icon: icon, size: MeetSize.iconMd).foregroundStyle((hover ? MeetColor.textPrimary : .textSecondary).color)
                .frame(width: size, height: size).background(hover ? MeetColor.bgHover.color : .clear, in: Circle()).contentShape(Circle())
        }.buttonStyle(.plain).meetHover($hover).help(label).accessibilityLabel(label)
    }
}

/// Empty state when there are no promises at all (no tabs): Todo glyph in a ring, title, line, New promise.
struct MeetPromisesEmptyState: View {
    /// The meeting's Promises tab says where its promises come from.
    var detail = "Your agent adds promises after each meeting. You can also add one yourself."
    var measurement = "promises-empty"
    var action: () -> Void = {}
    var body: some View {
        MeetEmptyState(title: "No promises yet", detail: detail, layout: .stacked,
            glyph: AnyView(MeetPromiseStatusGlyph(status: .todo, size: MeetSize.iconSm)
                .frame(width: MeetSize.controlSm, height: MeetSize.controlSm)
                .background(MeetColor.bgSurface.color, in: Circle())
                .overlay(Circle().strokeBorder(MeetColor.borderStrong.color, lineWidth: MeetBorder.hairline))),
            accessory: AnyView(MeetPromisesPillButton(title: "New promise", lucide: "plus", height: MeetSize.controlSm, action: action)
                .padding(.top, MeetSpace.s050)))
            .meetShellMeasurement(measurement)
    }
}
