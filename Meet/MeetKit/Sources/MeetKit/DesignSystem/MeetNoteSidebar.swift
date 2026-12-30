import SwiftUI

/// Meeting sidebar: surface cards beside the note column.
/// Only data the app already has is shown (Properties and Participants).
private struct MeetReadingWidthKey: EnvironmentKey { static let defaultValue = MeetLayout.content }
extension EnvironmentValues {
    /// Width of the note column; Summary and Notes wrap their text to it.
    var meetReadingWidth: CGFloat {
        get { self[MeetReadingWidthKey.self] }
        set { self[MeetReadingWidthKey.self] = newValue }
    }
}

enum MeetNoteSidebarMetrics {
    /// Linear project details: 396 pt panel, 388 pt cards, 8 pt from the window edge.
    static let width: CGFloat = 396
    static let top: CGFloat = MeetSpace.s400
    static let trailing: CGFloat = MeetSpace.s100
    static let cardGap: CGFloat = MeetSpace.s150
    static let row: CGFloat = MeetSize.controlSm
    static let labelWidth: CGFloat = 76
    static let icon: CGFloat = 15
    static let avatar: CGFloat = 22
    /// Linear keeps the panel beside the page while the column stays at least
    /// 532 pt (content pane 1024 pt); narrower, the cards go under the content.
    static let inlineMinimumColumn: CGFloat = 532
    static let storageKey = "meetNoteSidebarVisible"
    /// Properties (4 rows) + gap + Participants (header + 2 people), card insets 4/6.
    static let gallerySampleHeight: CGFloat = 256
}

/// One recording row in the meeting sidebar's Recording property.
struct MeetSidebarRecording: Identifiable, Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case thisMac
        case anotherMac
        case plaud
    }

    let id: UUID
    let source: Source
    let length: String?
    let isCurrent: Bool
    var showPlaudName = true

    init(id: UUID, source: Source, length: String?, isCurrent: Bool, showPlaudName: Bool = true) {
        self.id = id
        self.source = source
        self.length = length
        self.isCurrent = isCurrent
        self.showPlaudName = showPlaudName
    }

    init(id: UUID, recordedHere: Bool, length: String?, isCurrent: Bool, showPlaudName: Bool = true) {
        self.init(id: id, source: recordedHere ? .thisMac : .plaud, length: length, isCurrent: isCurrent, showPlaudName: showPlaudName)
    }

    var label: String {
        switch source {
        case .thisMac:
            return length.map { "This Mac · " + $0 } ?? "This Mac"
        case .anotherMac:
            return length.map { "Another Mac · " + $0 } ?? "Another Mac"
        case .plaud:
            if !showPlaudName { return length ?? "Recording" }
            return length.map { "Plaud · " + $0 } ?? "Plaud"
        }
    }

    var icon: MeetIcon {
        switch source {
        case .thisMac, .anotherMac: .objectMic
        case .plaud: .objectWaveform
        }
    }
}

struct MeetNoteSidebar: View {
    let date: String
    var meeting: MeetMeeting? = nil
    var editable = true
    var chooseMeeting: () -> Void = {}
    var pickerPresented: Binding<Bool> = .constant(false)
    var pickerContent = AnyView(EmptyView())
    /// «Plaud · 1 h 50 min»: `MeetDuration`, matching the Inbox format.
    var recordingLength: String? = nil
    var recordedHere = false
    var recordingSource: MeetSidebarRecording.Source? = nil
    var plaudEnabled = true
    /// All recordings of this meeting, own recordings first. When empty, falls back to
    /// `recordingSource`, `recordedHere`, and `recordingLength` for single-recording callers and previews.
    var recordings: [MeetSidebarRecording] = []
    var openRecording: (UUID) -> Void = { _ in }
    var callApp: String? = nil
    var participants: [String] = []
    /// Card id (recording or calendar meeting): participants linked to people come from `meetingPeople`.
    var cardID: UUID? = nil
    var talks: [RecordingTranscript.Talk]? = nil
    @Environment(\.meetParticipantLink) private var link
    @Environment(\.meetSpaces) private var spaces
    private var displayedRecordings: [MeetSidebarRecording] {
        if !recordings.isEmpty { return recordings }
        if let recordingSource {
            return [MeetSidebarRecording(id: cardID ?? UUID(), source: recordingSource, length: recordingLength, isCurrent: true, showPlaudName: plaudEnabled)]
        }
        if recordedHere { return [MeetSidebarRecording(id: cardID ?? UUID(), source: .thisMac, length: recordingLength, isCurrent: true, showPlaudName: plaudEnabled)] }
        if let recordingLength { return [MeetSidebarRecording(id: cardID ?? UUID(), source: .plaud, length: recordingLength, isCurrent: true, showPlaudName: plaudEnabled)] }
        return []
    }
    static func duration(_ microseconds: Int64) -> String {
        if microseconds == 0 { return "—" }
        if microseconds < 1_000_000 { return "<1 sec" }
        if microseconds < 60_000_000 { return "\(microseconds / 1_000_000) sec" }
        return MeetDuration.text(microseconds: microseconds)
    }
    var body: some View {
        let _ = MeetRenderProbe.hit("MeetNoteSidebar")
        let linked = cardID.flatMap { id in link?.participants(id) } ?? []
        VStack(alignment: .leading, spacing: MeetNoteSidebarMetrics.cardGap) {
            MeetSidebarCard {
                MeetSidebarCardHeader(title: "Properties")
                // The meeting's space leads Properties once the owner has spaces.
                if let spaces, let cardID { MeetNoteSpaceRow(spaces: spaces, cardID: cardID) }
                MeetSidebarProperty(label: "Date") {
                    MeetIconView(icon: .objectCalendar, size: MeetNoteSidebarMetrics.icon)
                        .foregroundStyle(MeetColor.textSecondary.color)
                } value: {
                    Text(date).meetText(.footnote).foregroundStyle(MeetColor.textBody.color).lineLimit(1)
                }.meetShellMeasurement("sidebar-date")
                if let callApp, !callApp.isEmpty {
                    MeetSidebarProperty(label: "App") {
                        if callApp == "Telegram" {
                            MeetLucideIcon(name: "send", size: MeetSpace.s125)
                                .foregroundStyle(MeetColor.buttonPrimaryFg.color)
                                .frame(width: MeetSize.iconSm, height: MeetSize.iconSm)
                                .background(MeetColor.calendarBlue.color, in: Circle())
                        } else {
                            MeetLucideIcon(name: "phone", size: MeetSize.iconSm).foregroundStyle(MeetColor.textBody.color)
                        }
                    } value: {
                        Text(callApp).meetText(.footnote).foregroundStyle(MeetColor.textBody.color).lineLimit(1)
                    }.meetShellMeasurement("sidebar-app")
                }
                // An unlinked live call shows App in place of Event. Restore the picker after Stop.
                if meeting != nil || callApp == nil || recordingLength != nil {
                    MeetSidebarEventProperty(meeting: meeting, editable: editable, open: pickerPresented, action: chooseMeeting) { pickerContent }
                }
                if displayedRecordings.count == 1, let recording = displayedRecordings.first {
                    MeetSidebarProperty(label: "Recording") {
                        MeetIconView(icon: recording.icon, size: MeetSize.iconSm).foregroundStyle(MeetColor.textBody.color)
                    } value: {
                        Text(recording.label).meetText(.footnote).foregroundStyle(MeetColor.textBody.color).lineLimit(1)
                    }.meetShellMeasurement("sidebar-recording")
                } else if displayedRecordings.count > 1 {
                    VStack(alignment: .leading, spacing: .zero) {
                        ForEach(Array(displayedRecordings.enumerated()), id: \.element.id) { index, recording in
                            MeetPersonProperty(label: index == 0 ? "Recording" : "") {
                                if recording.isCurrent {
                                    HStack(spacing: MeetSpace.s100) {
                                        MeetIconView(icon: recording.icon, size: MeetSize.iconSm)
                                            .frame(width: MeetNoteSidebarMetrics.icon, height: MeetNoteSidebarMetrics.icon)
                                        Text(recording.label).meetText(.footnote).lineLimit(1)
                                    }.foregroundStyle(MeetColor.textBody.color)
                                        .accessibilityElement(children: .ignore)
                                        .accessibilityLabel("Recording")
                                        .accessibilityValue(recording.label)
                                        .meetShellMeasurement("sidebar-recording-\(index)")
                                } else {
                                    MeetInlineButton(action: { openRecording(recording.id) }) {
                                        HStack(spacing: MeetSpace.s100) {
                                            MeetIconView(icon: recording.icon, size: MeetSize.iconSm)
                                                .frame(width: MeetNoteSidebarMetrics.icon, height: MeetNoteSidebarMetrics.icon)
                                            Text(recording.label).meetText(.footnote).lineLimit(1)
                                        }.foregroundStyle(MeetColor.textSecondary.color)
                                    }
                                    .accessibilityLabel("Recording")
                                    .accessibilityValue(recording.label)
                                    .accessibilityHint("Open recording")
                                    .meetShellMeasurement("sidebar-recording-\(index)")
                                }
                            }
                        }
                    }.meetShellMeasurement("sidebar-recording")
                }
            }.meetShellMeasurement("sidebar-properties")
            if let talks, !talks.isEmpty {
                let guests = Set(linked.map { RecordingTranscript.SpeakerID.person($0.id) })
                let extra = talks.filter { !guests.contains($0.id) }
                MeetSidebarCard {
                    MeetSidebarCardHeader(title: "Participants", count: linked.count + extra.count, trailing: "Talk time")
                    ForEach(linked) { person in
                        let time = talks.first { $0.id == .person(person.id) }?.durationUS ?? 0
                        MeetParticipantRow(person: person, talkTime: Self.duration(time))
                    }
                    ForEach(extra) { talk in
                        if case .person(let id) = talk.id, let person = link?.directory?.person(id: id) {
                            MeetParticipantRow(person: person, talkTime: Self.duration(talk.durationUS))
                        } else {
                            MeetParticipantRow(name: talk.name, talkTime: Self.duration(talk.durationUS),
                                               owner: talk.id == .owner, neutral: talk.id != .owner)
                        }
                    }
                }.meetShellMeasurement("sidebar-participants")
            } else if !linked.isEmpty {
                MeetSidebarCard {
                    MeetSidebarCardHeader(title: "Participants", count: linked.count)
                    ForEach(linked) { person in MeetParticipantRow(person: person) }
                }.meetShellMeasurement("sidebar-participants")
            } else if !participants.isEmpty {
                MeetSidebarCard {
                    MeetSidebarCardHeader(title: "Participants", count: participants.count)
                    ForEach(Array(participants.enumerated()), id: \.offset) { _, name in
                        MeetParticipantRow(name: name)
                    }
                }.meetShellMeasurement("sidebar-participants")
            }
        }
        .frame(width: MeetNoteSidebarMetrics.width - MeetNoteSidebarMetrics.trailing, alignment: .topLeading)
        .meetShellMeasurement("note-sidebar")
    }
}

/// Shows the Space row only when spaces exist; reads the Spaces model in its own body.
private struct MeetNoteSpaceRow: View {
    let spaces: SpacesModel
    let cardID: UUID
    var body: some View {
        if spaces.hasSpaces { MeetNoteSpaceProperty(spaces: spaces, cardID: cardID) }
    }
}

/// A participant linked to a person (through `meetingPeople`) opens the person
/// page; a calendar name without a link stays plain text.
struct MeetParticipantRow: View {
    var person: Person? = nil
    var name: String = ""
    var talkTime: String?
    var owner = false
    /// Unlinked local recording voice: stays neutral without directory lookup.
    var neutral = false
    @Environment(\.meetParticipantLink) private var link
    @State private var hover = false
    @FocusState private var focus: Bool
    var body: some View {
        if let link, let person {
            Button { link.open(person) } label: {
                row(MeetPersonAvatar(person: person, size: MeetNoteSidebarMetrics.avatar), title: person.displayName)
                    .meetCardRow(hover).contentShape(Rectangle())
            }.buttonStyle(.plain).meetHover($hover).focused($focus).focusEffectDisabled().meetFocus(focus, radius: MeetRadius.card)
                .accessibilityLabel(MeetSpoken.label([person.displayName, talkTime])).accessibilityHint("Open person page")
                .meetShellMeasurement("participant-link")
        } else if let person {
            row(MeetPersonAvatar(person: person, size: MeetNoteSidebarMetrics.avatar), title: person.displayName)
                .accessibilityElement(children: .ignore).accessibilityLabel(MeetSpoken.label([person.displayName, talkTime]))
        } else {
            row(nameAvatar, title: MeetAvatarStack.displayName(name))
                .accessibilityElement(children: .ignore).accessibilityLabel(MeetSpoken.label([MeetAvatarStack.displayName(name), talkTime]))
        }
    }
    @ViewBuilder private var nameAvatar: some View {
        let initial = MeetAvatarStack.initials(name)
        if neutral {
            MeetAvatar(initials: initial, tone: .unknown, size: MeetNoteSidebarMetrics.avatar)
        } else if owner || MeetAvatarTone.speaker(name) == .self {
            MeetAvatar(initials: initial, tone: .self, size: MeetNoteSidebarMetrics.avatar)
        } else {
            MeetPersonAvatar(name: name, size: MeetNoteSidebarMetrics.avatar, initials: initial)
        }
    }
    private func row<Avatar: View>(_ avatar: Avatar, title: String) -> some View {
        HStack(spacing: MeetSpace.s100) {
            avatar
            Text(title).meetText(.footnote).foregroundStyle((hover ? MeetColor.textPrimary : .textBody).color)
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            if let talkTime { Text(talkTime).meetText(.captionTabular).foregroundStyle(MeetColor.textSecondary.color) }
        }.padding(.horizontal, MeetSpace.s150).frame(height: MeetNoteSidebarMetrics.row)
    }
}

struct MeetSidebarCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: .zero) { content }
            .padding(.top, MeetSpace.s050).padding(.bottom, MeetSpace.s075)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(MeetColor.bgSurface.color, in: RoundedRectangle(cornerRadius: MeetRadius.panel))
            .overlay(RoundedRectangle(cornerRadius: MeetRadius.panel).strokeBorder(MeetColor.borderSubtle.color, lineWidth: MeetBorder.hairline))
    }
}

struct MeetSidebarCardHeader: View {
    let title: String
    var count: Int? = nil
    var trailing: String? = nil
    var body: some View {
        HStack(spacing: MeetSpace.s075) {
            Text(title).meetText(.footnoteStrong).foregroundStyle(MeetColor.textSecondary.color)
            if let count { Text("\(count)").meetText(.caption).foregroundStyle(MeetColor.textTertiary.color) }
            Spacer(minLength: 0)
            if let trailing { Text(trailing).meetText(.caption).foregroundStyle(MeetColor.textTertiary.color) }
        }.padding(.horizontal, MeetSpace.s150).frame(height: MeetNoteSidebarMetrics.row)
            .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }
}

struct MeetSidebarProperty<Icon: View, Value: View>: View {
    let label: String
    @ViewBuilder var icon: Icon
    @ViewBuilder var value: Value
    var body: some View {
        HStack(spacing: MeetSpace.s100) {
            Text(label).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color)
                .frame(width: MeetNoteSidebarMetrics.labelWidth, alignment: .leading)
            icon.frame(width: MeetNoteSidebarMetrics.icon, height: MeetNoteSidebarMetrics.icon)
            value
            Spacer(minLength: 0)
        }.padding(.horizontal, MeetSpace.s150).frame(height: MeetNoteSidebarMetrics.row)
            .accessibilityElement(children: .combine)
    }
}

/// Event keeps the old Details chip action: the value opens the meeting picker.
struct MeetSidebarEventProperty<Picker: View>: View {
    var meeting: MeetMeeting? = nil
    var editable = true
    @Binding var open: Bool
    var action: () -> Void = {}
    @ViewBuilder var picker: Picker
    var body: some View {
        MeetProperty(label: "Event", editable: editable, spokenValue: meeting?.title ?? "No meeting",
                     hint: meeting == nil ? "Choose meeting" : "Change meeting", open: $open, action: action) {
            Group {
                if let meeting {
                    RoundedRectangle(cornerRadius: MeetRadius.xs).fill(CalendarTone.forIdentifier(meeting.calendarID).token.color)
                        .frame(width: MeetSpace.s150, height: MeetSpace.s150)
                } else {
                    MeetIconView(icon: .objectCalendar, size: MeetNoteSidebarMetrics.icon).foregroundStyle(MeetColor.textTertiary.color)
                }
            }.frame(width: MeetNoteSidebarMetrics.icon, height: MeetNoteSidebarMetrics.icon)
            Text(meeting?.title ?? "No meeting").meetText(.footnote)
                .foregroundStyle((meeting == nil ? MeetColor.textTertiary : .textBody).color)
                .lineLimit(1).truncationMode(.tail).meetShellMeasurement("sidebar-event-value")
        } picker: { picker }.meetShellMeasurement("sidebar-event")
    }
}

/// A property row (label 76, value) whose value opens its picker or runs `action`, with the
/// `MeetInlineButton` fill. Not `editable`: plain text that does not answer hover.
struct MeetProperty<Value: View, Picker: View>: View {
    let label: String
    var editable = true
    /// What VoiceOver reads after the label («Status, Done»).
    var spokenValue = ""
    var hint = ""
    @Binding var open: Bool
    var action: (() -> Void)? = nil
    @ViewBuilder var value: Value
    @ViewBuilder var picker: Picker
    var body: some View {
        MeetPersonProperty(label: label) {
            if editable {
                MeetInlineButton(open: open, action: action ?? { open.toggle() }) { HStack(spacing: MeetSpace.s100) { value } }
                    .meetPopover(isPresented: $open, constrainToWindow: true) { picker }
                    .accessibilityLabel(label).accessibilityValue(spokenValue).accessibilityHint(hint)
            } else {
                HStack(spacing: MeetSpace.s100) { value }
                    .accessibilityElement(children: .ignore).accessibilityLabel(label).accessibilityValue(spokenValue)
            }
        }
    }
}

/// One hover shape for the clickable rows of the right cards (participants, company people,
/// resources, promise links, «Add…»): bg/hover, radius 7, 4 pt in from the card edges. Only the
/// fill is inset: the row's text and icons stay where they are.
struct MeetCardRow: ViewModifier {
    let highlighted: Bool
    @Environment(\.meetPreviewState) private var preview
    func body(content: Content) -> some View {
        content.background {
            if highlighted || preview == .hover {
                RoundedRectangle(cornerRadius: MeetRadius.card).fill(MeetColor.bgHover.color).padding(.horizontal, MeetSpace.s050)
            }
        }
    }
}
extension View {
    func meetCardRow(_ highlighted: Bool) -> some View { modifier(MeetCardRow(highlighted: highlighted)) }
}

/// Top bar sidebar toggle: sm circle, bg/active when shown.
struct MeetNoteSidebarToggle: View {
    @Binding var visible: Bool
    /// What the panel holds: «meeting sidebar» on a meeting, «details» on a person or company page.
    var subject = "meeting sidebar"
    @State private var hover = false
    @FocusState private var focus: Bool
    var body: some View {
        Button { visible.toggle() } label: {
            MeetIconView(icon: .navSidebar, size: MeetSize.iconMd)
                .foregroundStyle((visible || hover ? MeetColor.textPrimary : .textSecondary).color)
                .frame(width: MeetSize.controlSm, height: MeetSize.controlSm)
                .background(visible ? MeetColor.bgActive.color : hover ? MeetColor.bgHover.color : .clear, in: Circle())
                .contentShape(Circle())
        }.buttonStyle(.plain).meetHover($hover).focused($focus).focusEffectDisabled().meetFocus(focus)
            .help(subject == "details" ? (visible ? "Hide details" : "Show details") : (visible ? "Hide sidebar" : "Show sidebar"))
            .accessibilityLabel((visible ? "Hide " : "Show ") + subject)
            .meetShellMeasurement("note-sidebar-toggle")
    }
}
