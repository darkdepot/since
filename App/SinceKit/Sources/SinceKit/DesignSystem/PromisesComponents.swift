import AppKit
import SwiftUI

// Promises components (Wonder page «Promises ✓», approved 2026-11-21).

enum DSPromisesMetrics {
    /// View Bar tabs, Display and toolbar pills: Wonder size/control/xs.
    static let pill: CGFloat = 28
    static let viewBar: CGFloat = 44
    static let groupHeader: CGFloat = 36
    static let row: CGFloat = 40
    static let rowLeading: CGFloat = 28
    /// A compact row's status glyph (meeting and person tabs): the row's 10, the button's −4, the glyph's 3 in its slot.
    static let compactGlyph: CGFloat = DSSpace.s125 - DSSpace.s050 + (DSSize.iconLg - DSSize.iconSm) / 2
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
    static let chipText = DSDocumentType(size: 12, lineHeight: 16, weight: DSWeight.regular, tracking: 0)
    static let chipTextStrong = DSDocumentType(size: 12, lineHeight: 16, weight: DSWeight.medium, tracking: 0)
    static let composerTitle = DSDocumentType(size: 18, lineHeight: 26, weight: DSWeight.semibold, tracking: -0.25)
    static let avatarInitials = DSDocumentType(size: 11, lineHeight: 16, weight: DSWeight.semibold, tracking: 0)
}

/// Linear-style issue colours (`color/{light|dark}/issue/*`) and the group header fill.
enum DSPromiseColor {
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
        let light = DSColor.nsColor(hex: pair.light), dark = DSColor.nsColor(hex: pair.dark)
        return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light })
    }
    /// A stored status colour as drawn: the one place the stored yellow becomes `started`.
    static func color(hex: String) -> Color {
        hex.lowercased() == storedYellow ? started.color : Color(nsColor: DSColor.nsColor(hex: hex))
    }
}

extension PromiseStage {
    /// The stage colour of a status without its own; Completed = accent (issue/done aliases accent/default).
    var color: Color {
        switch self {
        case .triage: DSPromiseColor.triage.color
        case .backlog: DSPromiseColor.backlog.color
        case .unstarted: DSPromiseColor.todo.color
        case .started: DSPromiseColor.started.color
        case .completed: DSColor.accentDefault.color
        case .canceled: DSPromiseColor.canceled.color
        }
    }
}

extension PromiseStatus {
    /// Its own colour (Settings › Promise statuses), else the stage colour.
    var color: Color { hex.isEmpty ? stage.color : DSPromiseColor.color(hex: hex) }
}

// MARK: - Glyphs (Linear sprite geometry, 16 pt box; Lucide geometry, 24 pt box)

/// Vector parts of the status, navigation and bot glyphs.
struct DSPromiseGlyphShape: Shape {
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
struct DSPromiseStatusGlyph: View {
    let status: PromiseStatus
    var size: CGFloat = DSSize.iconSm
    var body: some View {
        let unit = size / 16
        ZStack {
            switch status.stage {
            case .unstarted:
                DSPromiseGlyphShape(part: .ring).fill(style: FillStyle(eoFill: true))
            case .started:
                DSPromiseGlyphShape(part: .ring).fill(style: FillStyle(eoFill: true))
                DSPromiseGlyphShape(part: .rightHalf)
            case .backlog:
                Circle().inset(by: 2 * unit)
                    .stroke(style: StrokeStyle(lineWidth: 2 * unit, dash: [1.5708 * unit, 1.5708 * unit], dashPhase: 0.7854 * unit))
            case .completed:
                DSPromiseGlyphShape(part: .disc)
                DSPromiseGlyphShape(part: .check)
                    .stroke(style: StrokeStyle(lineWidth: 1.7 * unit, lineCap: .round, lineJoin: .round)).blendMode(.destinationOut)
            case .canceled:
                DSPromiseGlyphShape(part: .disc)
                DSPromiseGlyphShape(part: .cross)
                    .stroke(style: StrokeStyle(lineWidth: 1.5 * unit, lineCap: .round)).blendMode(.destinationOut)
            case .triage:
                DSPromiseGlyphShape(part: .disc)
                DSPromiseGlyphShape(part: .triageArrows).blendMode(.destinationOut)
            }
        }
        .foregroundStyle(status.color)
        .frame(width: size, height: size).compositingGroup()
        .accessibilityHidden(true)
    }
}

/// Sidebar Promises glyph (Wonder nav/actions-status): ring with the right half filled.
struct DSPromisesNavGlyph: View {
    var size: CGFloat = DSSize.iconMd
    var body: some View {
        let unit = size / 24
        ZStack {
            Circle().inset(by: 2.5 * unit).stroke(lineWidth: 2 * unit)
            DSPromiseGlyphShape(part: .navRingHalf, unit: 24)
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

/// Lucide `bot`: the agent in Activity and the close card.
struct DSBotGlyph: View {
    var size: CGFloat = DSSize.iconXs
    var body: some View {
        let style = StrokeStyle(lineWidth: 2 * size / 24, lineCap: .round, lineJoin: .round)
        ZStack {
            DSPromiseGlyphShape(part: .botHead, unit: 24).stroke(style: style)
            DSPromiseGlyphShape(part: .botLines, unit: 24).stroke(style: style)
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

// MARK: - Avatars

/// Owner avatar: the profile photo, else avatar/self colours and the initial.
struct DSPromiseSelfAvatar: View {
    let initials: String
    var size: CGFloat = DSPromisesMetrics.avatar
    @Environment(\.ownerContext) private var owner
    var body: some View {
        if let image = owner?.image {
            Image(nsImage: image).resizable().scaledToFill().frame(width: size, height: size).clipShape(Circle()).accessibilityHidden(true)
        } else {
            initial
        }
    }
    private var initial: some View {
        Text(NameInitials.fit(initials, size: size)).dsDocumentText(DSPersonAvatarText.style(size))
            .foregroundStyle(DSColor.avatarSelfFg.color).lineLimit(1).fixedSize()
            .frame(width: size, height: size).background(DSColor.avatarSelfBg.color, in: Circle())
            .accessibilityHidden(true)
    }
}

/// The agent: bot glyph on bg/hover.
struct DSPromiseAgentAvatar: View {
    var size: CGFloat = DSPromisesMetrics.avatar
    var body: some View {
        DSBotGlyph(size: DSSize.iconXs).foregroundStyle(DSColor.textSecondary.color)
            .frame(width: size, height: size).background(DSColor.bgHover.color, in: Circle())
            .accessibilityHidden(true)
    }
}

enum DSPersonAvatarText {
    /// Avatar initial sizes: 18 → micro 11 (rows, Properties, Activity), 16 and 20 → initials 9.
    static func fontSize(_ size: CGFloat) -> CGFloat {
        size <= 14 ? 8 : size == DSPromisesMetrics.avatar ? 11 : DSPersonAvatar.initialsSize(size)
    }
    static func style(_ size: CGFloat) -> DSDocumentType {
        let font = fontSize(size)
        return DSDocumentType(size: font, lineHeight: ceil(font * 1.3), weight: DSWeight.semibold, tracking: 0)
    }
}

/// The other side: delegates to the shared person avatar.
struct DSPromiseCounterpartAvatar: View {
    let counterpart: PromiseCounterpart
    var size: CGFloat = DSPromisesMetrics.avatar
    var body: some View {
        DSPersonAvatar(name: counterpart.name, person: counterpart.person, size: size,
                         fontSize: DSPersonAvatarText.fontSize(size))
    }
}

/// Utterance speaker: the owner in avatar/self, others through the shared person avatar.
struct DSPromiseSpeakerAvatar: View {
    let speaker: String
    var person: Person? = nil
    let isOwner: Bool
    var size: CGFloat = DSPromisesMetrics.quoteAvatar
    var body: some View {
        if isOwner { DSPromiseSelfAvatar(initials: NameInitials.of(speaker), size: size) }
        else { DSPersonAvatar(name: speaker, person: person, size: size) }
    }
}

// MARK: - List

/// Linear 24 pt pill: 0.5 border/strong, 12 pt text/secondary.
struct DSPromisePill<Glyph: View>: View {
    let title: String
    @ViewBuilder var glyph: Glyph
    var body: some View {
        HStack(spacing: DSSpace.s050) {
            glyph
            Text(title).dsDocumentText(DSPromisesMetrics.chipText).foregroundStyle(DSColor.textSecondary.color)
                .lineLimit(1).truncationMode(.tail)
        }.padding(.leading, DSSpace.s075).padding(.trailing, DSSpace.s100)
            .frame(height: DSPromisesMetrics.chip)
            .overlay(Capsule().strokeBorder(DSColor.borderStrong.color, lineWidth: DSBorder.hairline))
    }
}

/// Due date chip: calendar glyph in urgency colour (Linear).
struct DSPromiseDueChip: View {
    let text: String
    var urgency: PromiseDueUrgency = .later
    var body: some View {
        DSPromisePill(title: text) {
            DSPromiseDueGlyph(color: urgency == .overdue ? .statusError : urgency == .soon ? .statusWarning : .textSecondary)
        }.fixedSize().accessibilityElement(children: .ignore).accessibilityLabel("Due " + text)
    }
}

/// Meeting chip: Linear project chip (emoji or icon 16 + name).
struct DSPromiseMeetingChip: View {
    let meeting: PromiseMeeting
    var body: some View {
        DSPromisePill(title: meeting.title) {
            DSBreadcrumbTile(title: meeting.title, icon: meeting.icon, tileColor: meeting.tileColor)
        }.accessibilityElement(children: .ignore).accessibilityLabel("Meeting " + meeting.title)
    }
}

/// View Bar: direction All · I owe · Owed to me on the left, status
/// Open · Closed on the right (closed hidden by default, as in Linear); no counts or Display.
struct DSPromisesViewBar: View {
    @Binding var tab: PromiseTab
    @Binding var status: PromiseStatusFilter
    var body: some View {
        HStack(spacing: DSSpace.s050) {
            ForEach(PromiseTab.directions) { item in
                DSPromisesTab(title: item.title, selected: tab == item) { tab = item }
                    .accessibilityIdentifier("promises-tab-\(item.rawValue)")
            }
                .accessibilityElement(children: .contain).accessibilityLabel("Direction")
            Spacer(minLength: 0)
            ForEach(PromiseStatusFilter.allCases) { item in
                DSPromisesTab(title: item.title, selected: status == item) { status = item }
                    .accessibilityIdentifier("promises-filter-\(item.rawValue)")
            }
        }.padding(.horizontal, DSSpace.s050).frame(height: DSPromisesMetrics.viewBar)
            .dsShellMeasurement("promises-view-bar")
    }
}

struct DSPromisesTab: View {
    let title: String
    var selected = false
    var action: () -> Void = {}
    @State private var hover = false
    @FocusState private var focus: Bool
    var body: some View {
        Button(action: action) {
            Text(title).dsText(.captionStrong).lineLimit(1)
                .foregroundStyle((selected || hover ? DSColor.textPrimary : .textSecondary).color)
                .padding(.horizontal, DSSpace.s150).frame(height: DSPromisesMetrics.pill)
                .background((selected ? DSColor.bgActive : hover ? .bgHover : .bgSurface).color, in: Capsule())
                .overlay(Capsule().strokeBorder(DSColor.borderStrong.color, lineWidth: DSBorder.hairline))
                .contentShape(Capsule())
        }.buttonStyle(.plain).dsHover($hover).focused($focus).focusEffectDisabled().dsFocus(focus)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 28 pt filled pill with a glyph: New promise, Display, Open page.
struct DSPromisesPillButton: View {
    let title: String
    var icon: DSIcon? = nil
    var lucide: String? = nil
    var height = DSPromisesMetrics.pill
    var active = false
    var action: () -> Void
    @State private var hover = false
    @FocusState private var focus: Bool
    var body: some View {
        Button(action: action) {
            HStack(spacing: DSSpace.s075) {
                Group {
                    if let lucide { DSLucideIcon(name: lucide, size: DSSize.iconSm) }
                    else if let icon { DSIconView(icon: icon, size: DSSize.iconSm) }
                }.foregroundStyle(DSColor.textSecondary.color)
                Text(title).dsText(.captionStrong).foregroundStyle((hover || active ? DSColor.textPrimary : .textBody).color).lineLimit(1)
            }.padding(.leading, DSSpace.s100).padding(.trailing, DSSpace.s150).frame(height: height)
                .background((active ? DSColor.bgActive : hover ? .bgHover : .bgSurface).color, in: Capsule())
                .overlay(Capsule().strokeBorder((hover ? DSColor.borderTertiary : .borderStrong).color, lineWidth: DSBorder.hairline))
                .contentShape(Capsule())
        }.buttonStyle(.plain).dsHover($hover).focused($focus).focusEffectDisabled().dsFocus(focus)
            .accessibilityLabel(title)
    }
}

/// Promises page toolbar: title, New promise at the right (A5 toolbar).
struct DSPromisesToolbar: View {
    var collapsed = false
    var fullScreen = false
    var shortcutEnabled = true
    var newPromise: () -> Void = {}
    private var shortcutActive: Bool { shortcutEnabled && DSOpenDialogs.isPageOnTop() }
    var body: some View {
        DSPageBar(id: "promises-toolbar", collapsed: collapsed, fullScreen: fullScreen, divider: true) {
            Text("Promises").dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color)
        } trailing: {
            DSPromisesPillButton(title: "New promise", lucide: "plus", action: newPromise)
                .keyboardShortcut(shortcutActive ? KeyboardShortcut("n", modifiers: [.command, .shift]) : nil)
        }
    }
}

/// Group header: chevron, direction glyph, name, count, «+».
struct DSPromiseGroupHeader: View {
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
    @Environment(\.dsPreviewState) private var preview
    var body: some View {
        // Only the collapsible header answers hover; border/strong shows on its gray in both themes.
        let lit = showsChevron && (hover || preview == .hover)
        // The header's button takes the whole header; «+» is its own button drawn over it.
        Button(action: { if showsChevron { toggle() } }) {
            HStack(spacing: DSSpace.s100) {
                if showsChevron {
                    DSIconView(icon: .chevronRight, size: DSSize.iconXs).rotationEffect(.degrees(collapsed ? 0 : 90))
                        .foregroundStyle(DSColor.textTertiary.color)
                    DSLucideIcon(name: direction == .owe ? "user" : "users").foregroundStyle(DSColor.textSecondary.color)
                }
                Text(title ?? direction.title).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color)
                    .dsShellMeasurement("promise-group-title")
                Text("\(count)").dsText(.footnote).foregroundStyle(DSColor.textTertiary.color)
                Spacer(minLength: 0)
                Color.clear.frame(width: DSSize.iconLg)
            }.padding(.leading, showsChevron ? DSSpace.s075 : DSPromisesMetrics.compactGlyph).padding(.trailing, DSSpace.s150)
                .frame(height: DSPromisesMetrics.groupHeader).contentShape(Rectangle())
        }.buttonStyle(.plain).dsHover($hover).accessibilityLabel("\(title ?? direction.title), \(count)")
            .accessibilityHint(showsChevron ? (collapsed ? "Expand group" : "Collapse group") : "")
            .overlay(alignment: .trailing) {
                DSIconButton(label: "New promise in " + (title ?? direction.title), slot: DSSize.iconLg, backdrop: .header, help: "New promise", action: add) {
                    DSLucideIcon(name: "plus")
                }.dsShellMeasurement("promise-group-add").padding(.trailing, DSSpace.s150)
            }
            .background(lit ? DSColor.borderStrong.color : DSPromiseColor.groupHeader.color, in: RoundedRectangle(cornerRadius: DSRadius.item))
            .dsShellMeasurement("promise-group-header")
    }
}

/// Promise row: status, title … due chip, meeting chip in a fixed 150 column, avatar.
/// Done rows are the same plain row with a secondary title.
struct DSPromiseRow: View {
    /// «Title, Status, due Fri, Meeting, Person»: trimmed parts, empty ones left out (no stray spaces).
    static func spokenLabel(title: String, status: String, due: String?, meeting: String?, counterpart: String) -> String {
        DSSpoken.label([title, status, due.map { "due " + $0 }, meeting, counterpart])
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
    @Environment(\.dsPreviewState) private var preview
    var body: some View {
        let leading = compact ? DSSpace.s125 : DSPromisesMetrics.rowLeading
        // The row's button takes the whole lit row; the status glyph is its own button drawn over it.
        Button(action: open) {
            HStack(spacing: DSSpace.s125) {
                Color.clear.frame(width: DSSize.iconLg - 2 * DSSpace.s050)
                Text(promise.title).dsText(.footnoteStrong)
                    .foregroundStyle((promise.status.isClosed ? DSColor.textSecondary : .textPrimary).color)
                    .lineLimit(1).truncationMode(.tail).dsShellMeasurement("promise-row-title")
                Spacer(minLength: DSSpace.s100)
                if let due { DSPromiseDueChip(text: due, urgency: urgency) }
                if showsMeeting {
                    HStack(spacing: .zero) {
                        Spacer(minLength: 0)
                        if let meeting { DSPromiseMeetingChip(meeting: meeting) }
                    }.frame(width: DSPromisesMetrics.meetingColumn)
                }
                if showsAvatar { DSPromiseCounterpartAvatar(counterpart: counterpart).help(counterpart.displayName) }
            }.padding(.leading, leading).padding(.trailing, DSSpace.s150)
                .frame(height: DSPromisesMetrics.row).contentShape(Rectangle())
        }.buttonStyle(.plain).focused($focus).focusEffectDisabled()
            .accessibilityLabel(Self.spokenLabel(title: promise.title, status: promise.status.title, due: due,
                                                 meeting: meeting?.title, counterpart: counterpart.displayName))
            .accessibilityIdentifier("promise-row-\(promise.id.uuidString)")
        .overlay(alignment: .leading) {
            DSIconButton(label: "Status " + promise.status.title, slot: DSSize.iconLg, backdrop: .raised, active: statusMenu,
                           help: "Change status", action: { statusMenu.toggle() }) { DSPromiseStatusGlyph(status: promise.status) }
                .accessibilityIdentifier("promise-status-\(promise.id.uuidString)")
                .padding(.horizontal, -DSSpace.s050).dsShellMeasurement("promise-status-button")
                .dsPopover(isPresented: $statusMenu, constrainToWindow: true) {
                    DSPromiseStatusMenu(current: promise.status, statuses: statuses) { status in statusMenu = false; setStatus(status) }
                }
                .padding(.leading, leading)
        }
        .background(hover || statusMenu || preview == .hover ? DSColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.item))
        .dsFocus(focus, radius: DSRadius.item)
        .dsHover($hover)
        .dsShellMeasurement("promise-row")
    }
}

/// Status menu: the statuses in Settings order (stage, then position),
/// the first nine with keys 1–9.
struct DSPromiseStatusMenu: View {
    var current: PromiseStatus?
    var statuses: [PromiseStatus] = PromiseStatus.defaults
    var choose: (PromiseStatus) -> Void
    @State private var query = ""
    @StateObject private var picker = DSPickerController()
    private var shown: [PromiseStatus] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? statuses : statuses.filter { $0.name.localizedCaseInsensitiveContains(text) }
    }
    private func key(_ status: PromiseStatus) -> Int? {
        statuses.firstIndex { $0.id == status.id }.flatMap { $0 < 9 ? $0 + 1 : nil }
    }
    var body: some View {
        let shown = shown
        let entries = shown.map { status in DSPickerEntry(status.id) { choose(status) } }
        let active = picker.activeHighlight(in: entries.map(\.id), initial: current?.id, filter: query)
        DSPickerSurface(width: DSPromisesMetrics.statusMenuWidth, label: "Status") {
            DSPickerSearch(query: $query, prompt: DSPickerCopy.prompt("status", hasValue: current != nil))
            DSPickerList(picker: picker) {
                ForEach(shown) { status in
                    DSPickerRow(title: status.name, detail: key(status).map { "\($0)" } ?? "",
                                  selected: status.id == current?.id,
                                  highlighted: active == AnyHashable(status.id),
                                  onHighlight: { picker.hover(status.id) }) {
                        DSPromiseStatusGlyph(status: status)
                    } action: { choose(status) }
                        .accessibilityIdentifier("promise-status-option-\(status.id)")
                        .id(status.id)
                }
                if shown.isEmpty { DSPickerEmptyRow() }
            }
        }.dsPicker(picker, entries: entries, initial: current?.id, filter: query, keyPress: { event in
            guard query.isEmpty,
                  let digit = (event.characters?.first ?? DSGlassMenuController.asciiCharacter(for: event)?.first)?.wholeNumberValue,
                  digit >= 1, digit <= min(9, statuses.count) else { return false }
            choose(statuses[digit - 1]); return true
        })
    }
}

/// Person picker: people met most recently first, email-only contacts captioned,
/// typed text that is not a card becomes a name-only side.
struct DSPromisePersonPicker: View {
    private enum RowID: Hashable { case person(UUID), useName }
    var current: PromiseCounterpart?
    let people: (String) -> [Person]
    var choosePerson: (Person) -> Void
    var chooseName: (String) -> Void
    @State private var query = ""
    @StateObject private var picker = DSPickerController()
    var body: some View {
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = Array(people(query).prefix(PromisePersonPickerRows.limit))
        let canUseTyped = !typed.isEmpty && !matches.contains { $0.displayName.caseInsensitiveCompare(typed) == .orderedSame }
        let hasValue = current.map { !$0.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        let initial = current?.person.map { AnyHashable(RowID.person($0.id)) }
        let entries = matches.map { person in DSPickerEntry(RowID.person(person.id)) { choosePerson(person) } }
            + (canUseTyped ? [DSPickerEntry(RowID.useName) { chooseName(typed) }] : [])
        let active = picker.activeHighlight(in: entries.map(\.id), initial: initial, filter: query)
        DSPickerSurface(label: "Person") {
            DSPickerSearch(query: $query, prompt: DSPickerCopy.prompt("person", hasValue: hasValue))
            DSPickerList(picker: picker) {
                ForEach(matches) { person in
                    let id = RowID.person(person.id)
                    DSPickerRow(title: person.displayName, detail: PromisePersonPickerRows.detail(person),
                                  selected: current?.person?.id == person.id,
                                  highlighted: active == AnyHashable(id),
                                  onHighlight: { picker.hover(id) }) {
                        DSPromiseCounterpartAvatar(counterpart: PromiseCounterpart(person: person, name: person.displayName))
                    } action: { choosePerson(person) }.id(id)
                }
                if canUseTyped {
                    DSPickerRow(title: "Use “\(typed)”", detail: "Name only",
                                  highlighted: active == AnyHashable(RowID.useName),
                                  onHighlight: { picker.hover(RowID.useName) }, secondary: true) {
                        DSPromiseCounterpartAvatar(counterpart: PromiseCounterpart(person: nil, name: typed))
                    } action: { chooseName(typed) }.id(RowID.useName)
                }
                if matches.isEmpty && typed.isEmpty { DSPickerEmptyRow(text: "Type a name") }
            }
        }.dsPicker(picker, entries: entries, initial: initial, filter: query)
    }
}

/// How many people the picker lists and how a contact without a name is captioned.
enum PromisePersonPickerRows {
    static let limit = 8
    static func detail(_ person: Person) -> String? { person.hasName ? nil : "Email only" }
}

/// Meeting picker: recent meeting cards, then «No meeting».
struct DSPromiseMeetingPicker: View {
    private enum RowID: Hashable { case meeting(UUID), none }
    var current: UUID?
    let meetings: [PromiseMeeting]
    let date: (PromiseMeeting) -> String
    var choose: (UUID?) -> Void
    @State private var query = ""
    @StateObject private var picker = DSPickerController()
    var body: some View {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = Array((text.isEmpty ? meetings : meetings.filter { $0.title.localizedCaseInsensitiveContains(text) }).prefix(8))
        let showsNone = current != nil && text.isEmpty
        let initial = current.map { AnyHashable(RowID.meeting($0)) }
        let entries = matches.map { meeting in DSPickerEntry(RowID.meeting(meeting.id)) { choose(meeting.id) } }
            + (showsNone ? [DSPickerEntry(RowID.none) { choose(nil) }] : [])
        let active = picker.activeHighlight(in: entries.map(\.id), initial: initial, filter: query)
        DSPickerSurface(width: DSPromisesMetrics.pickerWidth + DSSpace.s400, label: "Meeting") {
            DSPickerSearch(query: $query, prompt: DSPickerCopy.prompt("meeting", hasValue: current != nil))
            DSPickerList(picker: picker) {
                ForEach(matches) { meeting in
                    let id = RowID.meeting(meeting.id)
                    DSPickerRow(title: meeting.title, detail: date(meeting), selected: meeting.id == current,
                                  highlighted: active == AnyHashable(id),
                                  onHighlight: { picker.hover(id) }) {
                        DSBreadcrumbTile(title: meeting.title, icon: meeting.icon, tileColor: meeting.tileColor)
                    } action: { choose(meeting.id) }.id(id)
                }
                if matches.isEmpty { DSPickerEmptyRow(text: "No meetings") }
            }
            if showsNone {
                DSPickerSeparator()
                DSPickerRow(title: "No meeting", highlighted: active == AnyHashable(RowID.none),
                              onHighlight: { picker.hover(RowID.none) }, secondary: true) {
                    DSIconView(icon: .objectCalendar, size: DSSize.iconSm).foregroundStyle(DSColor.textTertiary.color)
                } action: { choose(nil) }
            }
        }.dsPicker(picker, entries: entries, initial: initial, filter: query)
    }
}

/// Due date picker: presets, a calendar, «Remove due date».
struct DSPromiseDuePicker: View {
    private enum RowID: Hashable { case preset(String), remove }
    var current: Date?
    let presets: [(title: String, date: Date)]
    let detail: (Date) -> String
    var choose: (Date?) -> Void
    /// Starts at the current due date (or today) without choosing it: setting it in
    /// `onAppear` fired `onChange`, so opening the picker on an undated promise saved today.
    @State private var picked: Date
    @StateObject private var picker = DSPickerController()
    @Environment(\.dsNativeControls) private var nativeControls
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
        let entries = presets.map { preset in DSPickerEntry(RowID.preset(preset.title)) { pick(preset.date) } }
            + (current != nil ? [DSPickerEntry(RowID.remove) { choose(nil) }] : [])
        let active = picker.activeHighlight(in: entries.map(\.id), initial: initial, filter: "")
        DSPickerSurface(width: DSPromisesMetrics.pickerWidth, label: "Due date") {
            ForEach(presets, id: \.title) { preset in
                let id = RowID.preset(preset.title)
                DSPickerRow(title: preset.title, detail: detail(preset.date), selected: preset.title == currentTitle,
                              highlighted: active == AnyHashable(id), onHighlight: { picker.hover(id) }) {
                    DSPromiseDueGlyph()
                } action: { pick(preset.date) }
            }
            if nativeControls {
                DSPickerSeparator()
                DatePicker("", selection: $picked, displayedComponents: .date).datePickerStyle(.graphical).labelsHidden()
                    .frame(maxWidth: .infinity).onChange(of: picked) { _, value in choose(value) }
            }
            if current != nil {
                DSPickerSeparator()
                DSPickerRow(title: "Remove due date", highlighted: active == AnyHashable(RowID.remove),
                              onHighlight: { picker.hover(RowID.remove) }, secondary: true) {
                    DSIconView(icon: .actionClose, size: DSSize.iconSm).foregroundStyle(DSColor.textTertiary.color)
                } action: { choose(nil) }
            }
        }.dsPicker(picker, entries: entries, initial: initial)
    }
}

/// The due date's own glyph (Lucide calendar-clock), so it never reads as a meeting,
/// which keeps the feed's calendar icon.
struct DSPromiseDueGlyph: View {
    var color: DSColor = .textSecondary
    var size: CGFloat = DSSize.iconSm
    var body: some View { DSLucideIcon(name: "calendar-clock", size: size).foregroundStyle(color.color) }
}

/// Wrapping row of chips.
struct DSPromiseFlow: Layout {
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
struct DSPromiseQuoteBody: View {
    let quote: PromiseQuote
    let ownerName: String
    /// «Restore until …» opens the source meeting's trimmed pieces list.
    var onRestore: (() -> Void)? = nil
    var body: some View {
        HStack(alignment: .top, spacing: DSSpace.s125) {
            Capsule().fill(DSColor.borderTertiary.color).frame(width: DSPromisesMetrics.quoteBar)
            if quote.state.isVisible {
                VStack(alignment: .leading, spacing: DSSpace.s075) {
                    HStack(spacing: DSSpace.s100) {
                        DSPromiseSpeakerAvatar(speaker: quote.speaker, person: quote.person, isOwner: Self.isOwner(quote.speaker, ownerName))
                        Text(quote.speaker).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color).lineLimit(1)
                        if let time = quote.time { Text(time).dsText(.caption).monospacedDigit().foregroundStyle(DSColor.textTertiary.color) }
                    }.frame(height: DSSize.iconLg)
                    Text(quote.text).dsDocumentText(DSType.docBody).foregroundStyle(DSColor.textBody.color)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
            } else {
                VStack(alignment: .leading, spacing: DSSpace.s050) {
                    if let headline = quote.cutHeadline {
                        Text(headline).dsDocumentText(DSType.docBody, italic: true)
                            .foregroundStyle(DSColor.textSecondary.color)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let detail = quote.cutDetail {
                        switch quote.state {
                        case .cut:
                            if let onRestore {
                                Button(action: onRestore) {
                                    Text(detail).underline().dsText(.footnote)
                                        .foregroundStyle(DSColor.textPrimary.color)
                                }.buttonStyle(.plain)
                            } else {
                                Text(detail).underline().dsText(.footnote)
                                    .foregroundStyle(DSColor.textPrimary.color)
                            }
                        case .deleted:
                            Text(detail).dsText(.footnote)
                                .foregroundStyle(DSColor.textSecondary.color)
                        case .visible:
                            EmptyView()
                        }
                    }
                }
                .dsShellMeasurement("promise-quote-cut")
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
struct DSPromiseQuoteCard<Header: View>: View {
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
        VStack(alignment: .leading, spacing: DSSpace.s125) {
            header
            if let meeting = quote.meeting {
                meetingLine(meeting)
            }
            DSPromiseQuoteBody(quote: quote, ownerName: ownerName, onRestore: onRestore)
            if let link { DSPromiseClosureLink(url: link) }
        }
        .padding(DSSpace.s150)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DSColor.bgSurface.color, in: RoundedRectangle(cornerRadius: DSRadius.panel))
        .overlay(RoundedRectangle(cornerRadius: DSRadius.panel).strokeBorder(DSColor.borderSubtle.color, lineWidth: DSBorder.hairline))
    }
    @ViewBuilder private func meetingLine(_ meeting: PromiseMeeting) -> some View {
        let line = HStack(spacing: DSSpace.s075) {
            DSBreadcrumbTile(title: meeting.title, icon: meeting.icon, tileColor: meeting.tileColor)
            Text(meeting.title).dsText(.footnoteStrong)
                .foregroundStyle((hover && showInTranscript != nil ? DSColor.textPrimary : .textBody).color).lineLimit(1)
            if hover, showInTranscript != nil {
                DSIconView(icon: .arrowUpRight, size: DSSize.iconXs).foregroundStyle(DSColor.textTertiary.color)
            }
            Spacer(minLength: 0)
            if let meetingDate { Text(meetingDate).dsText(.caption).foregroundStyle(DSColor.textTertiary.color) }
        }.frame(height: DSPromisesMetrics.chip).contentShape(Rectangle())
        if let showInTranscript {
            Button(action: showInTranscript) { line }.buttonStyle(.plain).dsHover($hover)
                .help("Show in transcript").accessibilityLabel("Show in transcript, " + meeting.title)
        } else {
            line
        }
    }
}
/// The link an agent closed a promise with, on the close card: the Linear mark or the
/// site icon, the issue id and the address, like the Linear card's row.
struct DSPromiseClosureLink: View {
    let url: String
    @State private var hover = false
    var body: some View {
        let link = PromiseLink(promiseID: UUID(), url: url)
        let address = URL(string: url)
        Button { if let address { NSWorkspace.shared.open(address) } } label: {
            HStack(spacing: DSSpace.s075) {
                Group {
                    if link.isLinear {
                        Image("brand-linear", bundle: .module).renderingMode(.template).resizable().scaledToFit()
                            .frame(width: DSSize.iconSm, height: DSSize.iconSm).foregroundStyle(DSColor.accentDefault.color)
                    } else if let address {
                        DSLinkIconView(url: address).frame(width: DSSize.iconSm, height: DSSize.iconSm)
                    }
                }.frame(width: DSSize.iconMd, height: DSSize.iconMd)
                if let identifier = link.linearIdentifier {
                    Text(identifier).dsText(.footnote).foregroundStyle(DSColor.textSecondary.color).fixedSize()
                }
                Text(url).dsText(.footnote).foregroundStyle((hover ? DSColor.textPrimary : .textBody).color)
                    .lineLimit(1).truncationMode(.middle)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).dsHover($hover).modifier(DSLinkPointer())
            .help(url)
            .contextMenu {
                Button("Copy link") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(url, forType: .string) }
            }
            .accessibilityLabel("Link, " + ([link.linearIdentifier ?? "", url].filter { !$0.isEmpty }.joined(separator: " ")))
            .dsShellMeasurement("promise-closure-link")
    }
}
/// A real URL link gets the pointing hand; controls keep the arrow.
struct DSLinkPointer: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15, *) { content.pointerStyle(.link) } else { content }
    }
}
extension DSPromiseQuoteCard where Header == EmptyView {
    init(quote: PromiseQuote, ownerName: String, meetingDate: String? = nil, showInTranscript: (() -> Void)? = nil,
         onRestore: (() -> Void)? = nil) {
        self.init(quote: quote, ownerName: ownerName, meetingDate: meetingDate, showInTranscript: showInTranscript,
                  onRestore: onRestore) { EmptyView() }
    }
}

/// A promise under its transcript line is a plain extra line:
/// status glyph + title in meta 13 text/secondary, no fill, no border, no «Promise» word.
struct DSTranscriptPromiseLine: View {
    let promise: Promise
    var open: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: open) {
            HStack(spacing: DSSpace.s075) {
                DSPromiseStatusGlyph(status: promise.status, size: DSSize.iconXs)
                Text(promise.title).dsText(.footnote)
                    .foregroundStyle((hover ? DSColor.textPrimary : .textSecondary).color).lineLimit(1).truncationMode(.tail)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).dsHover($hover)
            .padding(.leading, DSSize.avatar + DSSpace.s150)
            .help("Open promise").accessibilityLabel("Promise " + promise.title + ", " + promise.status.title)
            .dsShellMeasurement("transcript-promise-line")
    }
}

/// Close card header: «Dot closed this promise · Nov 19» and Reopen.
struct DSPromiseClosureHeader: View {
    let closure: PromiseCloseCard
    var reopen: () -> Void
    @State private var hover = false
    var body: some View {
        HStack(spacing: DSSpace.s100) {
            DSPromiseAgentAvatar()
            Text(closure.agent + (closure.status.stage == .canceled ? " canceled this promise" : " closed this promise"))
                .dsText(.captionStrong).foregroundStyle(DSColor.textBody.color).lineLimit(1)
            Text("· " + closure.date).dsText(.caption).foregroundStyle(DSColor.textTertiary.color).lineLimit(1)
            Spacer(minLength: 0)
            Button(action: reopen) {
                HStack(spacing: DSSpace.s050) {
                    DSLucideIcon(name: "rotate-cw", size: DSSize.iconXs).scaleEffect(x: -1, y: 1)
                    Text("Reopen").dsText(.captionStrong)
                }.foregroundStyle((hover ? DSColor.textPrimary : .textSecondary).color).contentShape(Rectangle())
            }.buttonStyle(.plain).dsHover($hover).accessibilityLabel("Reopen")
        }.frame(height: DSSize.iconLg)
    }
}

/// Activity line: avatar 18, actor 13 medium, text 13 secondary, «· Nov 14» tertiary.
struct DSPromiseActivityRow: View {
    let activity: PromiseActivity
    let ownerInitials: String
    let ownerName: String
    var onRestore: (() -> Void)? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpace.s050) {
            HStack(spacing: DSSpace.s100) {
                if activity.isAgent { DSPromiseAgentAvatar() } else { DSPromiseSelfAvatar(initials: ownerInitials) }
                Text(activity.actor).dsText(.captionStrong).foregroundStyle(DSColor.textBody.color).lineLimit(1).fixedSize()
                Text(activity.text).dsText(.caption).foregroundStyle(DSColor.textSecondary.color).lineLimit(1).truncationMode(.tail)
                Text("· " + activity.date).dsText(.caption).foregroundStyle(DSColor.textTertiary.color).lineLimit(1).fixedSize()
                    .help(activity.exactDate)
            }.frame(height: DSPromisesMetrics.activityRow)
                // One sentence: a combined row joined the texts with commas («to Todo, · Nov 23»).
                .accessibilityElement(children: .ignore).accessibilityLabel(activity.accessibilityLabel)
            if let quote = activity.quote {
                DSPromiseQuoteBody(quote: quote, ownerName: ownerName, onRestore: onRestore)
                    .padding(.leading, DSPromisesMetrics.activityQuoteIndent).padding(.top, DSSpace.s050).padding(.bottom, DSSpace.s075)
            }
        }.accessibilityElement(children: .combine)
    }
}

/// Linear link row: logo in brand colour, issue key, title.
struct DSPromiseLinkRow: View {
    let link: PromiseLink
    var remove: () -> Void = {}
    @State private var hover = false
    var body: some View {
        Button { if let url = URL(string: link.url) { NSWorkspace.shared.open(url) } } label: {
            HStack(spacing: DSSpace.s100) {
                Group {
                    if link.isLinear {
                        Image("brand-linear", bundle: .module).renderingMode(.template).resizable().scaledToFit()
                            .frame(width: DSSize.iconSm, height: DSSize.iconSm)
                            .foregroundStyle(DSColor.accentDefault.color)
                    } else if let url = URL(string: link.url) {
                        DSLinkIconView(url: url).frame(width: DSSize.iconSm, height: DSSize.iconSm)
                    }
                }.frame(width: DSSize.iconMd, height: DSSize.iconMd)
                if let identifier = link.linearIdentifier {
                    Text(identifier).dsText(.footnote).foregroundStyle(DSColor.textSecondary.color).fixedSize()
                }
                Text(link.shownTitle ?? URL(string: link.url)?.host ?? link.url).dsText(.footnote)
                    .foregroundStyle((hover ? DSColor.textPrimary : .textBody).color).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }.padding(.horizontal, DSSpace.s150).frame(height: DSNoteSidebarMetrics.row)
                .dsCardRow(hover).contentShape(Rectangle())
        }.buttonStyle(.plain).dsHover($hover)
            .contextMenu {
                Button("Copy link") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(link.url, forType: .string) }
                Button("Remove link", action: remove)
            }
            .accessibilityLabel([link.linearIdentifier ?? "", link.shownTitle ?? link.url].filter { !$0.isEmpty }.joined(separator: " "))
            .accessibilityAction(named: "Remove link", remove)
    }
}

/// Top bar of the promise page: crumbs «Promises › title» left; … and the panel toggle right.
struct DSPromiseTopBar: View {
    let title: String
    var collapsed = false
    var fullScreen = false
    var back: () -> Void = {}
    var menu: [DSGlassMenuItem] = []
    @AppStorage(DSNoteSidebarMetrics.storageKey) private var sidebarVisible = true
    @State private var crumbHover = false
    @State private var moreOpen = false
    var body: some View {
        DSPageBar(id: "promise-top-bar", collapsed: collapsed, fullScreen: fullScreen, spacing: DSSpace.s050) {
            Button(action: back) {
                HStack(spacing: DSSpace.s075) {
                    DSPromisesNavGlyph(size: DSSize.iconSm).frame(width: DSSize.iconMd, height: DSSize.iconMd)
                        .foregroundStyle(DSColor.textSecondary.color)
                    Text("Promises").dsText(.footnote).foregroundStyle((crumbHover ? DSColor.textPrimary : .textSecondary).color)
                }.padding(.horizontal, DSSpace.s075).frame(height: DSDocumentMetrics.crumbHeight)
                    .background(crumbHover ? DSColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.item))
                    .contentShape(RoundedRectangle(cornerRadius: DSRadius.item))
            }.buttonStyle(.plain).dsHover($crumbHover).accessibilityLabel("Promises").accessibilityHint("Back to the list")
            DSIconView(icon: .chevronRight, size: DSSize.iconSm).foregroundStyle(DSColor.textTertiary.color)
                .frame(width: DSSize.iconMd, height: DSSize.iconMd)
            Text(title).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color).lineLimit(1).truncationMode(.tail)
                .padding(.horizontal, DSSpace.s075)
        } trailing: {
            if !menu.isEmpty {
                DSButton(variant: .ghost, size: .sm, icon: .actionMore, active: moreOpen) { moreOpen.toggle() }
                    .accessibilityLabel("More")
                    .dsGlassMenu(isPresented: $moreOpen, width: DSGlassMenuMetrics.noteWidth, items: menu)
            }
            DSNoteSidebarToggle(visible: $sidebarVisible, subject: "details")
        }
    }
}

/// Hugs its child's vertical size while capping it at `maxHeight`, keeping one live view tree.
private struct DSMaxHeightLayout: Layout {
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
struct DSPromiseSheet<Content: View>: View {
    var width: CGFloat
    var top: CGFloat
    var fill: DSColor = .glassSheet
    var isCreateForm = false
    var dismiss: () -> Void
    @ViewBuilder var content: Content
    var body: some View {
        GeometryReader { window in
            let maxHeight = max(0, window.size.height - top - DSSpace.s300)
            ZStack(alignment: .top) {
                DSScrim(action: dismiss)
                Group {
                    if isCreateForm {
                        DSMaxHeightLayout(maxHeight: maxHeight) {
                            content.dsShellMeasurement("promise-sheet-content")
                        }
                    } else {
                        // Hugs its content; a taller one (the promise window) scrolls inside the window height.
                        ViewThatFits(in: .vertical) {
                            content.fixedSize(horizontal: false, vertical: true)
                            content.frame(height: maxHeight, alignment: .top)
                        }
                    }
                }
                    .frame(width: min(width, max(0, window.size.width - 2 * DSSpace.s300)))
                    .dsShellMeasurement("promise-sheet-card")
                    .background(fill.color, in: RoundedRectangle(cornerRadius: DSRadius.popover))
                    .clipShape(RoundedRectangle(cornerRadius: DSRadius.popover))
                    .overlay(RoundedRectangle(cornerRadius: DSRadius.popover).strokeBorder(DSColor.borderCard.color, lineWidth: DSBorder.hairline))
                    .compositingGroup()
                    .shadow(color: DSColor.shadowPopoverKey.color, radius: DSSpace.s100, y: DSSpace.s100)
                    .shadow(color: DSColor.shadowPopover.color, radius: DSLayout.shadowRadius / 2, y: DSSpace.s300)
                    .background {
                        DSDialogHost(kind: .sheet, dismiss: dismiss, escapeDismisses: isCreateForm, focusFirstField: isCreateForm)
                            .allowsHitTesting(false)
                    }
                    .padding(.top, top).padding(.bottom, DSSpace.s300)
                    .environment(\.dsSurface, fill)
                    .dsModalExit {
                        guard !isCreateForm, !DSOpenPopovers.hasOpenPopover(), !DSOpenDialogs.hasOpenDialog else { return }
                        dismiss()
                    }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }
}

/// New promise chip: 32 pt filled pill; placeholder text in secondary.
struct DSPromiseComposerChip<Glyph: View>: View {
    let title: String
    var placeholder = false
    var open = false
    var action: () -> Void
    @ViewBuilder var glyph: Glyph
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: DSSpace.s075) {
                glyph
                Text(title).dsText(.captionStrong).foregroundStyle((placeholder ? DSColor.textSecondary : .textBody).color).lineLimit(1)
            }.padding(.horizontal, DSSpace.s150).frame(height: DSPromisesMetrics.composerChip)
                .background((hover || open ? DSColor.bgActive : .bgHover).color, in: Capsule())
                .overlay(Capsule().strokeBorder(DSColor.borderStrong.color, lineWidth: DSBorder.hairline))
                .contentShape(Capsule())
        }.buttonStyle(.plain).dsHover($hover).accessibilityLabel(title)
    }
}

/// I owe / Owed to me switch in the New promise header.
struct DSPromiseDirectionSwitch: View {
    @Binding var direction: PromiseDirection
    var body: some View {
        HStack(spacing: DSSpace.s025) {
            ForEach(PromiseDirection.allCases) { option in
                Button { direction = option } label: {
                    Text(option.title).dsText(.captionStrong)
                        .foregroundStyle((direction == option ? DSColor.textPrimary : .textSecondary).color)
                        .padding(.horizontal, DSSpace.s125).frame(maxHeight: .infinity)
                        .background(direction == option ? DSColor.bgActive.color : .clear, in: Capsule())
                        .contentShape(Capsule())
                }.buttonStyle(.plain).accessibilityAddTraits(direction == option ? .isSelected : [])
            }
        }.padding(DSSpace.s025).frame(height: DSPromisesMetrics.pill)
            .background(DSColor.bgSurface.color, in: Capsule())
            .overlay(Capsule().strokeBorder(DSColor.borderSubtle.color, lineWidth: DSBorder.hairline))
            .accessibilityElement(children: .contain).accessibilityLabel("Direction")
    }
}

/// Round 28/32 icon button (close, more) on sheets.
struct DSPromiseIconButton: View {
    let icon: DSIcon
    var size = DSPromisesMetrics.pill
    let label: String
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            DSIconView(icon: icon, size: DSSize.iconMd).foregroundStyle((hover ? DSColor.textPrimary : .textSecondary).color)
                .frame(width: size, height: size).background(hover ? DSColor.bgHover.color : .clear, in: Circle()).contentShape(Circle())
        }.buttonStyle(.plain).dsHover($hover).help(label).accessibilityLabel(label)
    }
}

/// Empty state when there are no promises at all (no tabs): Todo glyph in a ring, title, line, New promise.
struct DSPromisesEmptyState: View {
    /// The meeting's Promises tab says where its promises come from.
    var detail = "Your agent adds promises after each meeting. You can also add one yourself."
    var measurement = "promises-empty"
    var action: () -> Void = {}
    var body: some View {
        DSEmptyState(title: "No promises yet", detail: detail, layout: .stacked,
            glyph: AnyView(DSPromiseStatusGlyph(status: .todo, size: DSSize.iconSm)
                .frame(width: DSSize.controlSm, height: DSSize.controlSm)
                .background(DSColor.bgSurface.color, in: Circle())
                .overlay(Circle().strokeBorder(DSColor.borderStrong.color, lineWidth: DSBorder.hairline))),
            accessory: AnyView(DSPromisesPillButton(title: "New promise", lucide: "plus", height: DSSize.controlSm, action: action)
                .padding(.top, DSSpace.s050)))
            .dsShellMeasurement(measurement)
    }
}
