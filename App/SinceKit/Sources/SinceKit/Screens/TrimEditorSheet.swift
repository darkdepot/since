import AppKit
import SwiftUI
import SinceCore

enum TrimEditorMetrics {
    /// Screens 02–07: the sheet is 1040 wide, the wave box 120 tall.
    static let width: CGFloat = 1040
    static let waveHeight: CGFloat = 120
    static let nudgeWidth: CGFloat = 136
    static let close: CGFloat = 32
    static let barWidth: CGFloat = 3
    static let minimumBar: CGFloat = 3
    /// No ruler time this close to the mark: the time badge may sit on the ruler.
    static let rulerClear: CGFloat = DSSpace.s600 + DSSpace.s200
}

/// «Trim or split» (screens 02–07): the wave of both tracks with the boundary, the lines at it,
/// listening on both sides and the three actions. The recording changes only on confirmation.
struct TrimEditorSheet: View {
    let editor: TrimEditorModel
    @State private var focusTracker = DSDialogFocusTracker()
    @State private var closeHover = false

    var body: some View {
        ZStack {
            DSScrim { editor.cancel() }
            card.padding(.horizontal, DSSpace.s300)
        }
        .background {
            DSDialogHost(dismiss: { editor.cancel() }, focusTracker: focusTracker, keyAction: key)
                .allowsHitTesting(false)
        }
        .dsModalExit { editor.cancel() }
    }

    /// ← → move the boundary by a second, ⌥← ⌥→ by a line.
    private func key(_ event: NSEvent) -> Bool {
        guard event.keyCode == 123 || event.keyCode == 124 else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let direction = event.keyCode == 124 ? 1 : -1
        if modifiers == .option { editor.step(lines: direction) }
        else if modifiers.isEmpty { editor.nudge(seconds: Int64(direction)) }
        else { return false }
        return true
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: .zero) {
            header.padding(.horizontal, DSSpace.s300).padding(.top, DSSpace.s250).padding(.bottom, DSSpace.s200)
            TrimWaveSection(editor: editor).padding(.horizontal, DSSpace.s300)
            cutCheck.padding(.horizontal, DSSpace.s300).padding(.top, DSSpace.s300)
            footer.padding(.horizontal, DSSpace.s300).padding(.top, DSSpace.s300).padding(.bottom, DSSpace.s250)
        }
        .environment(\.dsDialogFocus, focusTracker)
        // 1040 wide as on screens 02–07; narrower windows (down to 960) shrink it to fit.
        .frame(maxWidth: TrimEditorMetrics.width, alignment: .leading)
        .background(DSColor.bgSurface.color, in: RoundedRectangle(cornerRadius: DSRadius.popover))
        .overlay(RoundedRectangle(cornerRadius: DSRadius.popover).strokeBorder(DSColor.borderTertiary.color, lineWidth: DSBorder.hairline))
        .compositingGroup()
        .shadow(color: DSColor.shadowPopover.color, radius: DSLayout.shadowRadius, y: DSLayout.shadowY)
        .environment(\.dsSurface, .bgSurface)
        .accessibilityElement(children: .contain).accessibilityLabel("Trim or split")
        .accessibilityIdentifier("trim-editor")
    }

    private var header: some View {
        HStack(alignment: .top, spacing: DSSpace.s150) {
            VStack(alignment: .leading, spacing: DSSpace.s025) {
                Text("Trim or split").dsText(.title2).foregroundStyle(DSColor.textPrimary.color)
                Text(editor.title + " · " + TrimTime.text(editor.source.durationUS)).dsText(.footnote)
                    .foregroundStyle(DSColor.textSecondary.color).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            Button { editor.cancel() } label: {
                DSIconView(icon: .actionClose, size: DSSize.iconSm)
                    .foregroundStyle((closeHover ? DSColor.textPrimary : .textSecondary).color)
                    .frame(width: TrimEditorMetrics.close, height: TrimEditorMetrics.close)
                    .background((closeHover ? DSColor.bgActive : .bgHover).color, in: Circle())
                    .contentShape(Circle())
            }.buttonStyle(.plain).dsHover($closeHover).disabled(editor.working).help("Close").accessibilityLabel("Close")
        }
    }

    // MARK: Lines at the boundary

    private var cutCheck: some View {
        let content = TrimCards(editor: editor)
        return HStack(alignment: .center, spacing: DSSpace.s200) {
            TrimLineCard(card: content.before, side: .before, editor: editor)
            nudge
            TrimLineCard(card: content.after, side: .after, editor: editor)
        }.fixedSize(horizontal: false, vertical: true)
    }

    private var nudge: some View {
        VStack(spacing: DSSpace.s100) {
            HStack(spacing: DSSpace.s100) {
                TrimIconButton(lucide: "chevron-left", label: "Move back 1 second") { editor.nudge(seconds: -1) }
                    .disabled(editor.working)
                Text(TrimTime.text(editor.cutUS)).dsText(.body).monospacedDigit().fixedSize()
                    .foregroundStyle(DSColor.textPrimary.color).accessibilityLabel("Boundary at " + TrimTime.text(editor.cutUS))
                TrimIconButton(lucide: "chevron-right", label: "Move forward 1 second") { editor.nudge(seconds: 1) }
                    .disabled(editor.working)
            }
            Text("← → 1 s · ⌥ line").dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
        }
        .frame(width: TrimEditorMetrics.nudgeWidth)
        .accessibilityElement(children: .contain)
        .accessibilityAdjustableAction { direction in
            editor.nudge(seconds: direction == .increment ? 1 : -1)
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(alignment: .center, spacing: DSSpace.s100) {
            footerNote
            Spacer(minLength: DSSpace.s200)
            DSButton(title: "Cancel", variant: .ghost) { editor.cancel() }.disabled(editor.working)
            action(.cutBefore, title: "Cut everything before", working: "Trimming…")
            action(.cutAfter, title: "Cut everything after", working: "Trimming…")
            action(.split, title: "Split into two meetings", working: "Splitting…")
        }
    }

    @ViewBuilder private var footerNote: some View {
        switch editor.phase {
        case _ where editor.shownBlockedReason != nil && !editor.working:
            Text(editor.shownBlockedReason ?? "").dsText(.caption).foregroundStyle(DSColor.textError.color)
        case .failed(let action):
            VStack(alignment: .leading, spacing: DSSpace.s025) {
                HStack(spacing: DSSpace.s100) {
                    Text(action == .split ? TrimEditorModel.splitFailed : TrimEditorModel.trimFailed)
                        .dsText(.caption).foregroundStyle(DSColor.textError.color)
                    Button { Task { await editor.confirm(action) } } label: {
                        Text("Try again").dsText(.caption).underline().foregroundStyle(DSColor.textSecondary.color)
                    }.buttonStyle(.plain).accessibilityIdentifier("trim-try-again")
                }
                if action == .split {
                    Text(TrimEditorModel.splitFailedDetail).dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
                }
            }
        case .working(.split):
            note(TrimEditorModel.splitting)
        case .finishesLater:
            note(MeetingRecording.editFinishesLater)
        default:
            note(editor.wordsMissingHere ? TrimEditorModel.wordsMissing : editor.notice ?? TrimEditorModel.footer)
        }
    }

    private func note(_ text: String) -> some View {
        HStack(spacing: DSSpace.s075) {
            DSLucideIcon(name: "rotate-ccw", size: DSSize.iconSm)
            Text(text).dsText(.caption)
        }.foregroundStyle(DSColor.textSecondary.color)
    }

    @ViewBuilder private func action(_ action: TrimAction, title: String, working: String) -> some View {
        if editor.phase == .working(action) {
            DSButton(title: working, variant: .primary, icon: .statusLoader, iconSize: DSSize.iconSm) {}
                .accessibilityLabel(working)
        } else {
            DSButton(title: title, variant: editor.primary == action ? .primary : .secondary) {
                Task { await editor.confirm(action) }
            }
            .disabled(!editor.canConfirm(action))
            .accessibilityIdentifier("trim-" + title.lowercased().replacingOccurrences(of: " ", with: "-"))
        }
    }
}

/// The texts of both cards and the labels above the wave for the current layout (screens 02–05).
struct TrimCards: Equatable {
    struct Card: Equatable {
        var title: String
        var quote: String?
        var empty = false
        var tinted = false
    }
    struct Label: Equatable {
        var title: String
        var detail: String
        var struck = false
        var accent = false
    }
    let before: Card
    let after: Card
    let first: Label
    let second: Label

    @MainActor init(editor: TrimEditorModel) {
        let cut = editor.cutUS, end = editor.source.durationUS
        let last = editor.lastLineBefore, next = editor.firstLineAfter
        /// Where each card's part of its line starts: a line the boundary crosses starts, after it,
        /// at its first word there, and before it at the line's own start.
        func at(_ line: TrimEditorModel.Line?, after: Bool = false) -> String {
            guard let line else { return "" }
            let start = after ? (line.words.first { $0.startUS >= cut }?.startUS ?? line.startUS) : line.startUS
            return " · " + TrimTime.text(start)
        }
        let firstRange = TrimTime.text(0) + "–" + TrimTime.text(cut)
        let secondRange = TrimTime.text(cut) + "–" + TrimTime.text(end)
        func names(_ after: Bool) -> String {
            let list = editor.speakers(after: after)
            return list.isEmpty ? "" : " · " + list.joined(separator: ", ")
        }
        let kept = " · kept on this Mac for 30 days"
        switch editor.layout {
        case .split:
            before = Card(title: "Last line of meeting 1" + at(last), quote: editor.quoteBefore)
            after = Card(title: "First line of meeting 2" + at(next, after: true), quote: editor.quoteAfter, tinted: true)
            first = Label(title: "Meeting 1 · stays here", detail: firstRange + names(false))
            second = Label(title: "Meeting 2 · new", detail: secondRange + names(true), accent: true)
        case .cutBefore:
            before = Card(title: "Last line that goes" + at(last), quote: editor.quoteBefore)
            after = Card(title: "First line that stays" + at(next, after: true), quote: editor.quoteAfter, tinted: true)
            first = Label(title: "Cut", detail: firstRange + kept, struck: true)
            second = Label(title: "This meeting", detail: secondRange + " · will start at 0:00", accent: true)
        case .cutAfter:
            before = Card(title: "Last line that stays" + at(last), quote: editor.quoteBefore, tinted: true)
            after = Card(title: "First line that goes" + at(next, after: true), quote: editor.quoteAfter)
            first = Label(title: "This meeting", detail: firstRange + " · stays")
            second = Label(title: "Cut", detail: secondRange + kept, struck: true)
        case .blocked(let emptyAfter):
            if emptyAfter {
                before = Card(title: "Last line before the mark" + at(last), quote: editor.quoteBefore)
                after = Card(title: "After the mark · " + DurationFormat.text(microseconds: end - cut), quote: TrimEditorModel.noSpeech, empty: true)
                first = Label(title: "Meeting 1 · stays here", detail: firstRange + names(false))
                second = Label(title: "Meeting 2", detail: secondRange + " · no speech")
            } else {
                before = Card(title: "Before the mark · " + DurationFormat.text(microseconds: cut), quote: TrimEditorModel.noSpeech, empty: true)
                after = Card(title: "First line after the mark" + at(next, after: true), quote: editor.quoteAfter)
                first = Label(title: "Meeting 1", detail: firstRange + " · no speech")
                second = Label(title: "Meeting 2 · new", detail: secondRange + names(true))
            }
        }
    }
}

private struct TrimLineCard: View {
    let card: TrimCards.Card
    let side: TrimEditorModel.Side
    let editor: TrimEditorModel

    var body: some View {
        let playing = editor.playingSide == side.rawValue
        VStack(alignment: .leading, spacing: DSSpace.s100) {
            HStack(spacing: DSSpace.s100) {
                Text(card.title).dsText(.caption).foregroundStyle(DSColor.textSecondary.color).lineLimit(1)
                Spacer(minLength: DSSpace.s100)
                TrimListenPill(title: side == .before ? "5 s before" : "5 s after", playing: playing) { editor.play(side) }
                    .accessibilityLabel(playing ? "Stop playback" : side == .before ? "Play 5 seconds before" : "Play 5 seconds after")
            }
            if let quote = card.quote {
                Text(quote).dsText(.footnote)
                    .foregroundStyle((card.empty ? DSColor.textSecondary : .textPrimary).color)
                    .lineLimit(card.empty ? 2 : 1).truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = editor.playbackError, playing || editor.playingSide == nil {
                if side == .before { DSInlineError(message: error, style: .caption) }
            }
        }
        .padding(.horizontal, DSSpace.s150).padding(.vertical, DSSpace.s125)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background((card.tinted ? DSColor.accentTint : .bgSurface).color, in: RoundedRectangle(cornerRadius: DSRadius.card))
        .overlay(RoundedRectangle(cornerRadius: DSRadius.card)
            .strokeBorder(card.tinted ? .clear : DSColor.borderSubtle.color, lineWidth: DSBorder.hairline))
        .accessibilityElement(children: .contain)
    }
}

/// Part labels, the wave of both tracks with the boundary and the silence tags, and the time ruler.
private struct TrimWaveSection: View {
    let editor: TrimEditorModel

    var body: some View {
        let cards = TrimCards(editor: editor)
        let fraction = editor.source.durationUS > 0 ? CGFloat(editor.cutUS) / CGFloat(editor.source.durationUS) : 0.5
        VStack(alignment: .leading, spacing: DSSpace.s100) {
            TrimLabelsLayout(marker: fraction, drop: DSSpace.s100 + TrimEditorMetrics.waveHeight + DSSpace.s100 + DSSpace.s200 / 2) {
                label(cards.first)
                label(cards.second)
                handle.allowsHitTesting(false).accessibilityHidden(true)
            }
            .zIndex(1)
            GeometryReader { geometry in
                let width = geometry.size.width
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: DSRadius.card).fill(DSColor.bgNeutral.color)
                    bars(width: width)
                    ForEach(Array(silenceTags.enumerated()), id: \.offset) { _, tag in
                        Text(TrimTime.silence(tag)).dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
                            .padding(.horizontal, DSSpace.s075).padding(.vertical, DSSpace.s025)
                            .background(DSColor.bgNeutral.color, in: Capsule())
                            .fixedSize()
                            .position(x: x(tag.startUS + tag.durationUS / 2, width), y: DSSpace.s250)
                    }
                    Rectangle().fill(DSColor.textPrimary.color).frame(width: DSBorder.focus, height: TrimEditorMetrics.waveHeight)
                        .position(x: width * fraction, y: TrimEditorMetrics.waveHeight / 2)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in move(to: value.location.x, width: width) })
            }
            .frame(height: TrimEditorMetrics.waveHeight)
            .accessibilityElement().accessibilityLabel("Recording wave, boundary at " + TrimTime.text(editor.cutUS))
            GeometryReader { geometry in
                let width = geometry.size.width
                ForEach(0..<5, id: \.self) { index in
                    let us = editor.source.durationUS * Int64(index) / 4
                    let position = width * CGFloat(index) / 4
                    Text(TrimTime.text(us)).dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
                        .fixedSize()
                        .opacity(abs(position - width * fraction) < TrimEditorMetrics.rulerClear ? 0 : 1)
                        .position(x: min(max(position, 20), width - 24), y: DSSpace.s100)
                }
            }.frame(height: DSSpace.s200).accessibilityHidden(true)
        }
    }

    private var silenceTags: [Span] { editor.silences }

    private func x(_ us: Int64, _ width: CGFloat) -> CGFloat {
        editor.source.durationUS > 0 ? width * CGFloat(us) / CGFloat(editor.source.durationUS) : 0
    }

    private func move(to location: CGFloat, width: CGFloat) {
        guard width > 0, !editor.working else { return }
        let target = Int64((min(max(location, 0), width) / width) * CGFloat(editor.source.durationUS))
        editor.moveBoundary(to: target)
    }

    @ViewBuilder private func label(_ label: TrimCards.Label) -> some View {
        Text(label.title).dsText(.footnoteStrong).strikethrough(label.struck).lineLimit(1)
            .foregroundStyle((label.accent ? DSColor.accentDefault : label.struck ? .textSecondary : .textPrimary).color)
        Text(label.detail).dsText(.caption).foregroundStyle(DSColor.textSecondary.color).lineLimit(1).truncationMode(.tail)
    }

    private var handle: some View {
        HStack(spacing: DSSpace.s050) {
            DSLucideIcon(name: "scissors", size: DSSize.iconXs)
            Text(TrimTime.text(editor.cutUS)).dsText(.captionStrong).monospacedDigit()
        }
        .foregroundStyle(DSColor.bgSurface.color)
        .padding(.horizontal, DSSpace.s100).frame(height: DSSize.controlXs - DSSpace.s050)
        .background(DSColor.textPrimary.color, in: Capsule())
        .fixedSize()
    }

    /// Part 1 grey, part 2 accent; the side the leading cut removes is faded (screens 02–05).
    private func bars(width: CGFloat) -> some View {
        let peaks = editor.wave?.peaks ?? []
        let cut = editor.cutUS, duration = editor.source.durationUS
        let faded: Bool? = switch editor.primary {
        case .split: nil
        case .cutBefore: false
        case .cutAfter: true
        }
        return Canvas { context, size in
            guard !peaks.isEmpty else { return }
            let step = size.width / CGFloat(peaks.count)
            let middle = size.height / 2
            for (index, peak) in peaks.enumerated() {
                let centre = step * (CGFloat(index) + 0.5)
                let us = duration * Int64(index) / Int64(peaks.count)
                let second = us >= cut
                let db = peak > 0 ? 20 * log10(Double(peak)) : -90
                let level = CGFloat(min(1, max(0, (db + 60) / 60)))
                let height = max(TrimEditorMetrics.minimumBar, level * (size.height - DSSpace.s300))
                let rect = CGRect(x: centre - TrimEditorMetrics.barWidth / 2, y: middle - height / 2,
                                  width: TrimEditorMetrics.barWidth, height: height)
                var color = (second ? DSColor.accentDefault : .textTertiary).color
                if faded == second { color = color.opacity(0.35) }
                context.fill(Path(roundedRect: rect, cornerRadius: TrimEditorMetrics.barWidth / 2), with: .color(color))
            }
        }
        .overlay {
            if editor.wave == nil { DSSpinner(color: .textSecondary) }
        }
    }
}

/// A square glyph button for moving the boundary by a second.
struct TrimIconButton: View {
    let lucide: String
    let label: String
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            DSLucideIcon(name: lucide, size: DSSize.iconSm)
                .foregroundStyle((enabled ? DSColor.textPrimary : .textDisabled).color)
                .frame(width: DSSize.controlXs, height: DSSize.controlXs)
                .background((hover && enabled ? DSColor.bgHover : .bgSurface).color, in: RoundedRectangle(cornerRadius: DSRadius.sm))
                .overlay(RoundedRectangle(cornerRadius: DSRadius.sm).strokeBorder(DSColor.borderSubtle.color, lineWidth: DSBorder.hairline))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).dsHover($hover).help(label).accessibilityLabel(label)
    }
}

/// «5 s before» / «5 s after»: plays both tracks together, again to stop.
private struct TrimListenPill: View {
    let title: String
    let playing: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: DSSpace.s050) {
                DSLucideIcon(name: playing ? "square" : "play", size: DSSize.iconXs)
                Text(title).dsText(.captionStrong).monospacedDigit()
            }
            .foregroundStyle(DSColor.textPrimary.color)
            .padding(.horizontal, DSSpace.s100).frame(height: DSSize.controlXs)
            .background((hover ? DSColor.bgHover : .bgSurface).color, in: Capsule())
            .overlay(Capsule().strokeBorder(DSColor.borderSubtle.color, lineWidth: DSBorder.hairline))
            .contentShape(Capsule())
        }.buttonStyle(.plain).dsHover($hover)
    }
}

/// Part labels and the time badge above the wave, placed by `TrimLabelsPlacement`.
/// Subviews: title and detail of part 1, title and detail of part 2, the badge.
private struct TrimLabelsLayout: Layout {
    let marker: CGFloat
    /// From the bottom of the row to the middle of the ruler, where the badge goes when the row has no room.
    let drop: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let height = subviews.prefix(4).map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        return CGSize(width: proposal.width ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 5 else { return }
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let place = TrimLabelsPlacement.place(width: bounds.width, marker: marker,
                                              first: (sizes[0].width, sizes[1].width),
                                              second: (sizes[2].width, sizes[3].width), badge: sizes[4].width)
        for (index, slot) in [place.title1, place.detail1, place.title2, place.detail2].enumerated() {
            let height = sizes[index].height
            subviews[index].place(at: CGPoint(x: bounds.minX + slot.x, y: bounds.minY + (bounds.height - height) / 2),
                                  proposal: ProposedViewSize(width: slot.width, height: height))
        }
        subviews[4].place(at: CGPoint(x: bounds.minX + place.badgeX, y: place.badgeInRow ? bounds.midY : bounds.maxY + drop),
                          anchor: .center, proposal: ProposedViewSize(sizes[4]))
    }
}

/// Where the part labels and the time badge go (screens 02–05): part 1 at the left, part 2 just past the mark
/// or, near the end, before it, the badge over the mark between them. A label is never under the badge:
/// when the row has no room around the mark, the badge moves down onto the ruler.
struct TrimLabelsPlacement: Equatable {
    struct Slot: Equatable {
        var x: CGFloat
        var width: CGFloat
        var end: CGFloat { x + width }
    }
    var title1: Slot, detail1: Slot, title2: Slot, detail2: Slot
    /// The middle of the badge, over the mark.
    var badgeX: CGFloat
    var badgeInRow: Bool

    static let gap = DSSpace.s200, inner = DSSpace.s100, leastDetail = DSSpace.s300

    static func place(width: CGFloat, marker: CGFloat, first: (title: CGFloat, detail: CGFloat),
                      second: (title: CGFloat, detail: CGFloat), badge: CGFloat) -> Self {
        let half = badge / 2
        let centre = min(max(width * marker, half), width - half)
        let before = centre - half - gap, after = centre + half + gap
        let full1 = first.title + inner + first.detail, full2 = second.title + inner + second.detail
        let least1 = first.title + inner + min(first.detail, leastDetail)
        let least2 = second.title + inner + min(second.detail, leastDetail)
        func make(room1: CGFloat, x2: CGFloat, room2: CGFloat, inRow: Bool) -> Self {
            func slots(_ x: CGFloat, _ room: CGFloat, _ label: (title: CGFloat, detail: CGFloat)) -> (Slot, Slot) {
                let title = min(label.title, max(0, room))
                return (Slot(x: x, width: title), Slot(x: x + title + inner, width: max(0, min(label.detail, room - title - inner))))
            }
            let one = slots(0, room1, first), two = slots(x2, room2, second)
            return Self(title1: one.0, detail1: one.1, title2: two.0, detail2: two.1, badgeX: centre, badgeInRow: inRow)
        }
        // The approved look: both labels whole, the badge between them.
        if full1 <= before {
            if width - after >= full2 { return make(room1: before, x2: after, room2: width - after, inRow: true) }
            if full1 + gap + full2 <= before {
                // Near the end: part 2 before the mark, no further than the middle (screen 05).
                let x2 = max(full1 + gap, min(width * 0.55, before - full2))
                return make(room1: x2 - gap, x2: x2, room2: before - x2, inRow: true)
            }
        }
        let keep1 = min(full1, max(least1, width - gap - full2))
        let dropped = min(max(centre + gap, keep1 + gap), max(keep1 + gap, width - full2), width - least2)
        if full1 + gap + full2 <= width { return make(room1: dropped - gap, x2: dropped, room2: width - dropped, inRow: false) }
        // Labels longer than the row: shortened details, the badge in the row when the titles still fit around it.
        if least1 <= before, width - after >= least2 { return make(room1: before, x2: after, room2: width - after, inRow: true) }
        return make(room1: dropped - gap, x2: dropped, room2: width - dropped, inRow: false)
    }
}
