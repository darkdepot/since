import AppKit
import SwiftUI
import WhisprCore

/// The three trim entries of a transcript (screen 01): the line menu and the silence divider.
struct TranscriptTrim {
    var availability: TrimAvailability
    /// The window is open: a line playing here stops so only its excerpts are heard.
    var editorOpen = false
    var open: (TrimEntry) -> Void
}

struct RecordingTranscriptView: View {
    let transcript: RecordingTranscript
    let cardID: UUID
    let controller: MeetingRecording
    let marks: [Int: [Promise]]
    let openPromise: (UUID) -> Void
    var trim: TranscriptTrim? = nil
    @State private var player = RecordingPlayback()
    @State private var editError: (line: String, message: String)?
    @State private var playbackLine: String?
    @State private var silences: [Span] = []

    var body: some View {
        LazyVStack(alignment: .leading, spacing: MeetLayout.utteranceGap) {
            let silenceRows = Self.silenceRows(silences, lines: transcript.lines)
            // Line ids hold a word position on their track, so an edit can give an id to another line.
            // Rows follow their place, as the jump anchor `rowID(index)` does.
            ForEach(transcript.lines, id: \.index) { line in
                dividers(before: line.index)
                ForEach(silenceRows[line.index] ?? [], id: \.startUS) { silenceDivider($0) }
                VStack(alignment: .leading, spacing: MeetSpace.s050) {
                    RecordingLine(line: line, cardID: cardID, playing: player.playing == line.id,
                                  canUndo: transcript.review.canUndo, editing: controller.editingSpeaker,
                                  trim: trim?.availability.shown == true ? trim : nil,
                                  edit: { edit($0, line: line.id) }, play: {
                        playbackLine = line.id
                        player.toggle(line, in: transcript, controller: controller)
                    })
                    if let editError, editError.line == line.id {
                        MeetInlineError(message: editError.message, style: .caption)
                    }
                    if playbackLine == line.id, let error = player.error {
                        MeetInlineError(message: error, style: .caption)
                    }
                    ForEach(marks[line.index] ?? []) { promise in
                        MeetTranscriptPromiseLine(promise: promise) { openPromise(promise.id) }
                    }
                }
                .id(TranscriptScreenContent.rowID(line.index))
                .preference(key: ShownRows.self, value: [ShownRows.row(line)])
            }
            dividers(before: transcript.lines.count)
            ForEach(silenceRows[transcript.lines.count] ?? [], id: \.startUS) { silenceDivider($0) }
        }
        .textSelection(.enabled)
        .onChange(of: controller.settings.preferences.outputUID) { player.close() }
        .onDisappear { player.close() }
        .onChange(of: trim?.editorOpen == true) { _, open in if open { player.close() } }
        // A trim or split moves the timeline: silences are read again for each new version.
        .task(id: SilenceKey(shown: trim?.availability.shown == true, transcript: transcript, controller: controller)) {
            silences = []
            // Voice references have no entries and no divider.
            guard trim?.availability.shown == true, let store = controller.store else { silences = []; return }
            let found = (try? await store.longSilences(transcript.key.meetingID, minimumUS: TrimRules.silenceMinimumUS)) ?? []
            if !Task.isCancelled { silences = found }
        }
    }

    /// What each mounted row shows, in order; read only by tests of the open page.
    struct ShownRows: PreferenceKey {
        static let defaultValue: [String] = []
        static func reduce(value: inout [String], nextValue: () -> [String]) { value += nextValue() }
        static func row(_ line: RecordingTranscript.Line) -> String { line.turn.span.timestamp + " " + line.turn.text }
    }

    struct SilenceKey: Equatable {
        let shown: Bool
        let version: Int
        let revision: Int64

        @MainActor init(shown: Bool, transcript: RecordingTranscript, controller: MeetingRecording) {
            self.shown = shown
            version = controller.transcriptVersions[transcript.key.meetingID, default: 0]
            revision = transcript.revision
        }
    }

    /// Each long silence sits before the first line that starts after it begins; the rest after the last line.
    static func silenceRows(_ silences: [Span], lines: [RecordingTranscript.Line]) -> [Int: [Span]] {
        var rows: [Int: [Span]] = [:]
        for silence in silences.sorted(by: { $0.startUS < $1.startUS }) {
            let index = lines.first { $0.turn.span.startUS >= silence.startUS }?.index ?? lines.count
            rows[index, default: []].append(silence)
        }
        return rows
    }

    /// «17 min of silence» with its «Trim or split» chip (screen 01).
    private func silenceDivider(_ silence: Span) -> some View {
        HStack(spacing: MeetSpace.s150) {
            MeetCardDivider(inset: .zero, color: .borderTertiary)
            Text(TrimTime.silence(silence)).meetText(.caption).foregroundStyle(MeetColor.textTertiary.color)
                .fixedSize(horizontal: true, vertical: false)
            if let trim {
                TrimSilenceChip(availability: trim.availability) { trim.open(.silence(silence)) }
            }
            MeetCardDivider(inset: .zero, color: .borderTertiary)
        }
        .accessibilityElement(children: .contain)
    }

    private func dividers(before index: Int) -> some View {
        ForEach(transcript.gapsBeforeLine[index] ?? []) { gap in
            HStack(spacing: MeetSpace.s150) {
                MeetCardDivider(inset: .zero, color: .borderTertiary)
                Text(gap.label).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
                    .fixedSize(horizontal: true, vertical: false)
                MeetCardDivider(inset: .zero, color: .borderTertiary)
            }
        }
    }

    private func edit(_ action: MeetingRecording.NameEdit, line: String) {
        editError = nil
        Task {
            do { try await controller.edit(action, in: transcript) }
            catch PersonError.invalid { editError = (line, "Enter a name on one line of up to \(PersonFieldLimit.text) characters.") }
            catch PersonError.notFound { editError = (line, "This person is no longer available.") }
            catch MeetingRecording.AssignmentError.personCreated {
                editError = (line, "Person saved. Select them from People to try again.")
            }
            catch { editError = (line, "Couldn’t change the speaker. Reopen this meeting and try again.") }
        }
    }
}

struct RecordingLine: View {
    let line: RecordingTranscript.Line
    let cardID: UUID
    let playing: Bool
    let canUndo: Bool
    let editing: Bool
    var trim: TranscriptTrim? = nil
    let edit: (MeetingRecording.NameEdit) -> Void
    let play: () -> Void
    @Environment(\.meetParticipantLink) private var link
    @State private var menu = false
    @State private var hover = false
    @State private var copyFocus = false
    @State private var lineMenu = false
    @State private var rightClick = RightClickWatch()

    static let menuWidth: CGFloat = 248

    /// Screen 01: play, copy and speaker, then the three trim entries, grey with the reason on hover (O1).
    static func menuItems(line: RecordingTranscript.Line, trim: TranscriptTrim?, editing: Bool,
                          play: @escaping () -> Void, copy: @escaping () -> Void,
                          changeSpeaker: @escaping () -> Void) -> [MeetGlassMenuItem] {
        var items = [
            MeetGlassMenuItem(id: "line-play", title: "Play at \(line.turn.span.timestamp)", icon: .copy, lucide: "play", action: play),
            MeetGlassMenuItem(id: "line-copy", title: "Copy utterance", icon: .copy, action: copy),
        ]
        if line.editable {
            var item = MeetGlassMenuItem(id: "line-speaker", title: "Change speaker", icon: .copy, lucide: "user", action: changeSpeaker)
            item.submenu = true
            item.enabled = !editing
            items.append(item)
        }
        guard let trim, trim.availability.shown else { return items }
        let entries: [(String, String, String, TrimEntry)] = [
            ("line-new-meeting", "New meeting starts here", "scissors", .newMeeting(line: line.id)),
            ("line-cut-before", "Cut everything before", "arrow-left-to-line", .cutBefore(line: line.id)),
            ("line-cut-after", "Cut everything after", "arrow-right-to-line", .cutAfter(line: line.id)),
        ]
        for (offset, entry) in entries.enumerated() {
            var item = MeetGlassMenuItem(id: entry.0, title: entry.1, icon: .copy, lucide: entry.2,
                                         separated: offset == 0) { trim.open(entry.3) }
            if !trim.availability.enabled { item.enabled = false; item.reason = trim.availability.reason }
            items.append(item)
        }
        for index in items.indices { items[index].iconColor = .textPrimary }
        return items
    }

    private var copyAction: () -> Void {
        { TranscriptCopy(utterance: .init(id: line.index, speaker: line.name, timecode: line.turn.span.timestamp,
                                          content: line.turn.text)).perform() }
    }

    var body: some View {
        HStack(alignment: .top, spacing: MeetSpace.s150) {
            if case .person(let id) = line.speaker, let person = link?.directory?.person(id: id) {
                MeetPersonAvatar(person: person, size: MeetSize.avatar)
            } else {
                MeetAvatar(initials: MeetInitials.of(line.name), tone: line.speaker == .owner ? .self : .unknown)
            }
            VStack(alignment: .leading, spacing: MeetSpace.s050) {
                HStack(spacing: MeetSpace.s050) {
                    if line.editable {
                        Button { menu.toggle() } label: {
                            HStack(spacing: MeetSpace.s050) {
                                name
                                MeetLucideIcon(name: "chevron-right", size: MeetSize.iconSm).rotationEffect(.degrees(90))
                            }
                            .padding(.horizontal, MeetSpace.s075).frame(minHeight: MeetSize.controlXs)
                            .background(menu || hover ? MeetColor.bgActive.color : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.xs))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(editing)
                            .accessibilityLabel("Change speaker, \(line.name)")
                            .meetPopover(isPresented: $menu, constrainToWindow: true) {
                                SpeakerMenu(line: line, participants: link?.participants(cardID) ?? [],
                                            people: link?.directory?.allPeople() ?? [], canUndo: canUndo) { action in
                                    menu = false
                                    edit(action)
                                }
                            }
                            .padding(.leading, -MeetSpace.s075)
                    } else { name }
                    Spacer(minLength: MeetSpace.s100)
                    Button(action: play) {
                        HStack(spacing: MeetSpace.s075) {
                            MeetLucideIcon(name: playing ? "square" : "play", size: MeetSize.iconSm)
                            Text(line.turn.span.timestamp).meetText(.captionTabular)
                        }.foregroundStyle(MeetColor.textSecondary.color).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(playing ? "Stop playback" : "Play at \(line.turn.span.timestamp)")
                    MeetButton(variant: .ghost, size: .xs, icon: .copy, iconSize: MeetSize.iconSm,
                               iconColor: .textSecondary, onFocusChange: { copyFocus = $0 }, action: copyAction)
                        .accessibilityLabel("Copy utterance").opacity(hover || copyFocus ? 1 : 0)
                }.frame(minHeight: MeetSize.controlXs)
                Text(line.turn.text).meetText(.body).foregroundStyle(MeetColor.textBody.color)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    .simultaneousGesture(RecordingTextClick(play: play))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction(.default, play)
                    .accessibilityHint(playing ? "Stop playback" : "Play this line")
            }
        }.contentShape(Rectangle()).meetHover($hover)
            .background {
                if lineMenu {
                    RoundedRectangle(cornerRadius: MeetRadius.panel).fill(MeetColor.bgHover.color)
                        .padding(.horizontal, -MeetSpace.s125).padding(.vertical, -MeetSpace.s100)
                }
            }
            .onChange(of: hover) { _, inside in rightClick.watch(inside) { lineMenu = true } }
            .onDisappear { rightClick.watch(false) {} }
            .meetGlassMenu(isPresented: $lineMenu, width: Self.menuWidth,
                           items: Self.menuItems(line: line, trim: trim, editing: editing, play: play, copy: copyAction,
                                                 changeSpeaker: { DispatchQueue.main.async { menu = true } }),
                           label: "Line actions", gap: MeetSpace.s150)
            .accessibilityAction(named: "More actions") { lineMenu = true }
    }

    private var name: some View {
        Text(line.name).meetText(.bodyStrong).foregroundStyle(MeetColor.textPrimary.color).lineLimit(1)
    }
}

/// Let native selection handle drags, word clicks and paragraph clicks.
struct RecordingTextClick: Gesture {
    typealias Clicks = ExclusiveGesture<ExclusiveGesture<TapGesture, TapGesture>, TapGesture>
    let play: () -> Void
    let clicks = TapGesture(count: 3)
        .exclusively(before: TapGesture(count: 2))
        .exclusively(before: TapGesture(count: 1))

    var body: some Gesture {
        TapGesture().modifiers(.shift)
            .exclusively(before: clicks)
            .onEnded { result in
                if case .second(let click) = result { finish(click) }
            }
    }

    func finish(_ result: Clicks.Value) {
        if case .second = result { play() }
    }
}

struct SpeakerMenu: View {
    private enum RowID: Hashable { case person(UUID), notPerson, newPerson, undo, create }
    let line: RecordingTranscript.Line
    let participants: [Person]
    let people: [Person]
    let canUndo: Bool
    let edit: (MeetingRecording.NameEdit) -> Void
    @State private var onlyLine = false
    @State private var query = ""
    @State private var creating = false
    @StateObject private var picker = MeetPickerController()

    static func choices(participants: [Person], people: [Person], query: String) -> [Person] {
        let guests = Set(participants.map(\.id))
        let others = people.filter { !guests.contains($0.id) }.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return (participants + others).filter {
            text.isEmpty || $0.displayName.localizedCaseInsensitiveContains(text)
                || $0.contactEmail?.localizedCaseInsensitiveContains(text) == true
        }
    }

    private var currentPersonID: UUID? {
        if case .person(let id) = line.speaker { return id }
        return nil
    }

    private var rejectTarget: (voice: Int, personID: UUID)? {
        guard let voice = line.group, let personID = line.voiceNamedPerson else { return nil }
        return (voice, personID)
    }

    var body: some View {
        let choices = Self.choices(participants: participants, people: people, query: query)
        let names = Dictionary(grouping: choices, by: { $0.displayName.lowercased() })
        let initial = creating ? AnyHashable(RowID.create) : currentPersonID.map { AnyHashable(RowID.person($0)) }
        let entries: [MeetPickerEntry] = creating
            ? [MeetPickerEntry(RowID.create) { create() }]
            : choices.map { person in MeetPickerEntry(RowID.person(person.id)) { select(person) } }
                + (rejectTarget.map { target in [MeetPickerEntry(RowID.notPerson, autoSelect: false) { edit(.rejectVoice(target.voice, target.personID)) }] } ?? [])
                + [MeetPickerEntry(RowID.newPerson) { creating = true }]
                + (canUndo ? [MeetPickerEntry(RowID.undo) { edit(.undo) }] : [])
        let filter = creating ? "" : query
        let active = picker.activeHighlight(in: entries, initial: initial, filter: filter)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        MeetPickerSurface(width: 260, label: "Speaker") {
            if creating {
                MeetPickerSearch(query: $query, prompt: "Name").id("create-name")
                MeetPickerRow(title: "Create person", highlighted: !trimmed.isEmpty && active == AnyHashable(RowID.create),
                              onHighlight: { picker.hover(RowID.create) }) { plus } action: { create() }
                    .disabled(trimmed.isEmpty)
            } else {
                if people.count > 7 {
                    MeetPickerSearch(query: $query, prompt: "Find a person…")
                }
                MeetPickerList(picker: picker) {
                    ForEach(choices) { person in
                        let id = RowID.person(person.id)
                        let namesake = (names[person.displayName.lowercased()]?.count ?? 0) > 1
                        MeetPickerRow(title: person.displayName, detail: namesake ? person.contactEmail : nil,
                                      selected: line.speaker == .person(person.id),
                                      highlighted: active == AnyHashable(id), onHighlight: { picker.hover(id) }) {
                            MeetPersonAvatar(person: person, size: MeetSize.iconLg)
                        } action: { select(person) }.id(id)
                    }
                }
                if let target = rejectTarget {
                    MeetPickerRow(title: "Not \(line.name)", highlighted: active == AnyHashable(RowID.notPerson),
                                  onHighlight: { picker.hover(RowID.notPerson) }, secondary: true) {
                        MeetLucideIcon(name: "x", size: MeetSize.iconSm).foregroundStyle(MeetColor.textSecondary.color)
                    } action: { edit(.rejectVoice(target.voice, target.personID)) }
                }
                MeetPickerRow(title: "New person…", highlighted: active == AnyHashable(RowID.newPerson),
                              onHighlight: { picker.hover(RowID.newPerson) }, secondary: true) { plus } action: { creating = true }
                if canUndo {
                    MeetPickerRow(title: "Undo last name change", highlighted: active == AnyHashable(RowID.undo),
                                  onHighlight: { picker.hover(RowID.undo) }, secondary: true) {
                        MeetLucideIcon(name: "rotate-cw", size: MeetSize.iconSm).scaleEffect(x: -1, y: 1)
                    } action: { edit(.undo) }
                }
            }
            MeetPickerSeparator()
            HStack {
                Text("Only this line").meetText(.footnote).foregroundStyle(MeetColor.textPrimary.color)
                Spacer()
                MeetToggle(label: "Only this line", isOn: line.group == nil ? .constant(true) : $onlyLine)
                    .disabled(line.group == nil)
            }.padding(.horizontal, MeetSpace.s100).frame(height: MeetSize.controlMd)
        }.meetPicker(picker, entries: entries, initial: initial, filter: filter)
    }

    private var plus: some View {
        MeetLucideIcon(name: "plus", size: MeetSize.iconSm).foregroundStyle(MeetColor.textSecondary.color)
    }
    private func select(_ person: Person) {
        if let target = line.target(onlyLine: onlyLine) { edit(.assign(person.id, to: target)) }
    }
    private func create() {
        let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, let target = line.target(onlyLine: onlyLine) { edit(.create(name, for: target)) }
    }
}

/// «Trim or split» on the silence divider: grey with the reason on hover when unavailable (O1).
private struct TrimSilenceChip: View {
    let availability: TrimAvailability
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: MeetSpace.s050) {
                MeetLucideIcon(name: "scissors", size: MeetSize.iconXs)
                Text("Trim or split").meetText(.caption)
            }
            .foregroundStyle(MeetColor.textSecondary.color)
            .padding(.horizontal, MeetSpace.s100).frame(height: MeetSize.controlXs - MeetSpace.s025)
            .background(hover && availability.enabled ? MeetColor.bgHover.color : .clear, in: Capsule())
            .overlay(Capsule().strokeBorder(MeetColor.borderSubtle.color, lineWidth: MeetBorder.thin))
            .contentShape(Capsule())
            .opacity(availability.enabled ? 1 : MeetMotion.disabledOpacity)
        }
        .buttonStyle(.plain).disabled(!availability.enabled).meetHover($hover)
        .overlay { if let reason = availability.reason { Color.clear.contentShape(Capsule()).help(reason) } }
        .accessibilityLabel("Trim or split").accessibilityHint(availability.reason ?? "")
        .fixedSize()
    }
}

/// Opens a line's menu on a right click (or Control-click) while the pointer is over it; text selection
/// keeps its left clicks and the system text menu does not appear over the line.
@MainActor final class RightClickWatch {
    private var monitor: Any?

    func watch(_ inside: Bool, open: @escaping () -> Void) {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        guard inside else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { event in
            let secondary = event.type == .rightMouseDown
                || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            guard secondary else { return event }
            open()
            return nil
        }
    }
}
