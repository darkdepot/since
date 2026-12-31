import SwiftUI

/// Meeting sidebar: surface cards beside the note column.
/// Only data the app already has is shown (Properties and Participants).
private struct DSReadingWidthKey: EnvironmentKey { static let defaultValue = DSLayout.content }
extension EnvironmentValues {
    /// Width of the note column; Summary and Notes wrap their text to it.
    var dsReadingWidth: CGFloat {
        get { self[DSReadingWidthKey.self] }
        set { self[DSReadingWidthKey.self] = newValue }
    }
}

enum DSNoteSidebarMetrics {
    /// Linear project details: 396 pt panel, 388 pt cards, 8 pt from the window edge.
    static let width: CGFloat = 396
    static let top: CGFloat = DSSpace.s400
    static let trailing: CGFloat = DSSpace.s100
    static let cardGap: CGFloat = DSSpace.s150
    static let row: CGFloat = DSSize.controlSm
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
struct DSSidebarRecording: Identifiable, Equatable, Sendable {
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

    var icon: DSIcon {
        switch source {
        case .thisMac, .anotherMac: .objectMic
        case .plaud: .objectWaveform
        }
    }
}

struct DSNoteSidebar: View {
    let date: String
    var meeting: CalendarMeeting? = nil
    var editable = true
    var chooseMeeting: () -> Void = {}
    var pickerPresented: Binding<Bool> = .constant(false)
    var pickerContent = AnyView(EmptyView())
    /// «Plaud · 1 h 50 min»: `MeetDuration`, matching the Inbox format.
    var recordingLength: String? = nil
    var recordedHere = false
    var plaudEnabled = true
    /// All recordings of this meeting, own recordings first. When empty, falls back to
    /// `recordedHere` and `recordingLength` for single-recording callers and previews.
    var recordings: [DSSidebarRecording] = []
    var openRecording: (UUID) -> Void = { _ in }
    var callApp: String? = nil
    var participants: [String] = []
    /// Card id (recording or calendar meeting): participants linked to people come from `meetingPeople`.
    var cardID: UUID? = nil
    var talks: [RecordingTranscript.Talk]? = nil
    @Environment(\.dsParticipantLink) private var link
    @Environment(\.dsSpaces) private var spaces
    private var displayedRecordings: [DSSidebarRecording] {
        if !recordings.isEmpty { return recordings }
        if recordedHere { return [DSSidebarRecording(id: cardID ?? UUID(), source: .thisMac, length: recordingLength, isCurrent: true, showPlaudName: plaudEnabled)] }
        if let recordingLength { return [DSSidebarRecording(id: cardID ?? UUID(), source: .plaud, length: recordingLength, isCurrent: true, showPlaudName: plaudEnabled)] }
        return []
    }
    static func duration(_ microseconds: Int64) -> String {
        if microseconds == 0 { return "—" }
        if microseconds < 1_000_000 { return "<1 sec" }
        if microseconds < 60_000_000 { return "\(microseconds / 1_000_000) sec" }
        return DurationFormat.text(microseconds: microseconds)
    }
    var body: some View {
        let _ = RenderProbe.hit("MeetNoteSidebar")
        let linked = cardID.flatMap { id in link?.participants(id) } ?? []
        VStack(alignment: .leading, spacing: DSNoteSidebarMetrics.cardGap) {
            DSSidebarCard {
                DSSidebarCardHeader(title: "Properties")
                // The meeting's space leads Properties once the owner has spaces.
                if let spaces, let cardID { DSNoteSpaceRow(spaces: spaces, cardID: cardID) }
                DSSidebarProperty(label: "Date") {
                    DSIconView(icon: .objectCalendar, size: DSNoteSidebarMetrics.icon)
                        .foregroundStyle(DSColor.textSecondary.color)
                } value: {
                    Text(date).dsText(.footnote).foregroundStyle(DSColor.textBody.color).lineLimit(1)
                }.dsShellMeasurement("sidebar-date")
                if let callApp, !callApp.isEmpty {
                    DSSidebarProperty(label: "App") {
                        if callApp == "Telegram" {
                            DSLucideIcon(name: "send", size: DSSpace.s125)
                                .foregroundStyle(DSColor.buttonPrimaryFg.color)
                                .frame(width: DSSize.iconSm, height: DSSize.iconSm)
                                .background(DSColor.calendarBlue.color, in: Circle())
                        } else {
                            DSLucideIcon(name: "phone", size: DSSize.iconSm).foregroundStyle(DSColor.textBody.color)
                        }
                    } value: {
                        Text(callApp).dsText(.footnote).foregroundStyle(DSColor.textBody.color).lineLimit(1)
                    }.dsShellMeasurement("sidebar-app")
                }
                // An unlinked live call shows App in place of Event. Restore the picker after Stop.
                if meeting != nil || callApp == nil || recordingLength != nil {
                    DSSidebarEventProperty(meeting: meeting, editable: editable, open: pickerPresented, action: chooseMeeting) { pickerContent }
                }
                if displayedRecordings.count == 1, let recording = displayedRecordings.first {
                    DSSidebarProperty(label: "Recording") {
                        DSIconView(icon: recording.icon, size: DSSize.iconSm).foregroundStyle(DSColor.textBody.color)
                    } value: {
                        Text(recording.label).dsText(.footnote).foregroundStyle(DSColor.textBody.color).lineLimit(1)
                    }.dsShellMeasurement("sidebar-recording")
                } else if displayedRecordings.count > 1 {
                    VStack(alignment: .leading, spacing: .zero) {
                        ForEach(Array(displayedRecordings.enumerated()), id: \.element.id) { index, recording in
                            DSPersonProperty(label: index == 0 ? "Recording" : "") {
                                if recording.isCurrent {
                                    HStack(spacing: DSSpace.s100) {
                                        DSIconView(icon: recording.icon, size: DSSize.iconSm)
                                            .frame(width: DSNoteSidebarMetrics.icon, height: DSNoteSidebarMetrics.icon)
                                        Text(recording.label).dsText(.footnote).lineLimit(1)
                                    }.foregroundStyle(DSColor.textBody.color)
                                        .accessibilityElement(children: .ignore)
                                        .accessibilityLabel("Recording")
                                        .accessibilityValue(recording.label)
                                        .dsShellMeasurement("sidebar-recording-\(index)")
                                } else {
                                    DSInlineButton(action: { openRecording(recording.id) }) {
                                        HStack(spacing: DSSpace.s100) {
                                            DSIconView(icon: recording.icon, size: DSSize.iconSm)
                                                .frame(width: DSNoteSidebarMetrics.icon, height: DSNoteSidebarMetrics.icon)
                                            Text(recording.label).dsText(.footnote).lineLimit(1)
                                        }.foregroundStyle(DSColor.textSecondary.color)
                                    }
                                    .accessibilityLabel("Recording")
                                    .accessibilityValue(recording.label)
                                    .accessibilityHint("Open recording")
                                    .dsShellMeasurement("sidebar-recording-\(index)")
                                }
                            }
                        }
                    }.dsShellMeasurement("sidebar-recording")
                }
            }.dsShellMeasurement("sidebar-properties")
            if let talks, !talks.isEmpty {
                let guests = Set(linked.map { RecordingTranscript.SpeakerID.person($0.id) })
                let extra = talks.filter { !guests.contains($0.id) }
                DSSidebarCard {
                    DSSidebarCardHeader(title: "Participants", count: linked.count + extra.count, trailing: "Talk time")
                    ForEach(linked) { person in
                        let time = talks.first { $0.id == .person(person.id) }?.durationUS ?? 0
                        DSParticipantRow(person: person, talkTime: Self.duration(time))
                    }
                    ForEach(extra) { talk in
                        if case .person(let id) = talk.id, let person = link?.directory?.person(id: id) {
                            DSParticipantRow(person: person, talkTime: Self.duration(talk.durationUS))
                        } else {
                            DSParticipantRow(name: talk.name, talkTime: Self.duration(talk.durationUS),
                                               owner: talk.id == .owner, neutral: talk.id != .owner)
                        }
                    }
                }.dsShellMeasurement("sidebar-participants")
            } else if !linked.isEmpty {
                DSSidebarCard {
                    DSSidebarCardHeader(title: "Participants", count: linked.count)
                    ForEach(linked) { person in DSParticipantRow(person: person) }
                }.dsShellMeasurement("sidebar-participants")
            } else if !participants.isEmpty {
                DSSidebarCard {
                    DSSidebarCardHeader(title: "Participants", count: participants.count)
                    ForEach(Array(participants.enumerated()), id: \.offset) { _, name in
                        DSParticipantRow(name: name)
                    }
                }.dsShellMeasurement("sidebar-participants")
            }
        }
        .frame(width: DSNoteSidebarMetrics.width - DSNoteSidebarMetrics.trailing, alignment: .topLeading)
        .dsShellMeasurement("note-sidebar")
    }
}

/// Shows the Space row only when spaces exist; reads the Spaces model in its own body.
private struct DSNoteSpaceRow: View {
    let spaces: SpacesModel
    let cardID: UUID
    var body: some View {
        if spaces.hasSpaces { DSNoteSpaceProperty(spaces: spaces, cardID: cardID) }
    }
}

/// A participant linked to a person (through `meetingPeople`) opens the person
/// page; a calendar name without a link stays plain text.
struct DSParticipantRow: View {
    var person: Person? = nil
    var name: String = ""
    var talkTime: String?
    var owner = false
    /// Unlinked local recording voice: stays neutral without directory lookup.
    var neutral = false
    @Environment(\.dsParticipantLink) private var link
    @State private var hover = false
    @FocusState private var focus: Bool
    var body: some View {
        if let link, let person {
            Button { link.open(person) } label: {
                row(DSPersonAvatar(person: person, size: DSNoteSidebarMetrics.avatar), title: person.displayName)
                    .dsCardRow(hover).contentShape(Rectangle())
            }.buttonStyle(.plain).dsHover($hover).focused($focus).focusEffectDisabled().dsFocus(focus, radius: DSRadius.card)
                .accessibilityLabel(DSSpoken.label([person.displayName, talkTime])).accessibilityHint("Open person page")
                .dsShellMeasurement("participant-link")
        } else if let person {
            row(DSPersonAvatar(person: person, size: DSNoteSidebarMetrics.avatar), title: person.displayName)
                .accessibilityElement(children: .ignore).accessibilityLabel(DSSpoken.label([person.displayName, talkTime]))
        } else {
            row(nameAvatar, title: DSAvatarStack.displayName(name))
                .accessibilityElement(children: .ignore).accessibilityLabel(DSSpoken.label([DSAvatarStack.displayName(name), talkTime]))
        }
    }
    @ViewBuilder private var nameAvatar: some View {
        let initial = DSAvatarStack.initials(name)
        if neutral {
            DSAvatar(initials: initial, tone: .unknown, size: DSNoteSidebarMetrics.avatar)
        } else if owner || DSAvatarTone.speaker(name) == .self {
            DSAvatar(initials: initial, tone: .self, size: DSNoteSidebarMetrics.avatar)
        } else {
            DSPersonAvatar(name: name, size: DSNoteSidebarMetrics.avatar, initials: initial)
        }
    }
    private func row<Avatar: View>(_ avatar: Avatar, title: String) -> some View {
        HStack(spacing: DSSpace.s100) {
            avatar
            Text(title).dsText(.footnote).foregroundStyle((hover ? DSColor.textPrimary : .textBody).color)
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            if let talkTime { Text(talkTime).dsText(.captionTabular).foregroundStyle(DSColor.textSecondary.color) }
        }.padding(.horizontal, DSSpace.s150).frame(height: DSNoteSidebarMetrics.row)
    }
}

struct DSSidebarCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: .zero) { content }
            .padding(.top, DSSpace.s050).padding(.bottom, DSSpace.s075)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DSColor.bgSurface.color, in: RoundedRectangle(cornerRadius: DSRadius.panel))
            .overlay(RoundedRectangle(cornerRadius: DSRadius.panel).strokeBorder(DSColor.borderSubtle.color, lineWidth: DSBorder.hairline))
    }
}

struct DSSidebarCardHeader: View {
    let title: String
    var count: Int? = nil
    var trailing: String? = nil
    var body: some View {
        HStack(spacing: DSSpace.s075) {
            Text(title).dsText(.footnoteStrong).foregroundStyle(DSColor.textSecondary.color)
            if let count { Text("\(count)").dsText(.caption).foregroundStyle(DSColor.textTertiary.color) }
            Spacer(minLength: 0)
            if let trailing { Text(trailing).dsText(.caption).foregroundStyle(DSColor.textTertiary.color) }
        }.padding(.horizontal, DSSpace.s150).frame(height: DSNoteSidebarMetrics.row)
            .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }
}

struct DSSidebarProperty<Icon: View, Value: View>: View {
    let label: String
    @ViewBuilder var icon: Icon
    @ViewBuilder var value: Value
    var body: some View {
        HStack(spacing: DSSpace.s100) {
            Text(label).dsText(.footnote).foregroundStyle(DSColor.textSecondary.color)
                .frame(width: DSNoteSidebarMetrics.labelWidth, alignment: .leading)
            icon.frame(width: DSNoteSidebarMetrics.icon, height: DSNoteSidebarMetrics.icon)
            value
            Spacer(minLength: 0)
        }.padding(.horizontal, DSSpace.s150).frame(height: DSNoteSidebarMetrics.row)
            .accessibilityElement(children: .combine)
    }
}

/// Event keeps the old Details chip action: the value opens the meeting picker.
struct DSSidebarEventProperty<Picker: View>: View {
    var meeting: CalendarMeeting? = nil
    var editable = true
    @Binding var open: Bool
    var action: () -> Void = {}
    @ViewBuilder var picker: Picker
    var body: some View {
        DSProperty(label: "Event", editable: editable, spokenValue: meeting?.title ?? "No meeting",
                     hint: meeting == nil ? "Choose meeting" : "Change meeting", open: $open, action: action) {
            Group {
                if let meeting {
                    RoundedRectangle(cornerRadius: DSRadius.xs).fill(CalendarTone.forIdentifier(meeting.calendarID).token.color)
                        .frame(width: DSSpace.s150, height: DSSpace.s150)
                } else {
                    DSIconView(icon: .objectCalendar, size: DSNoteSidebarMetrics.icon).foregroundStyle(DSColor.textTertiary.color)
                }
            }.frame(width: DSNoteSidebarMetrics.icon, height: DSNoteSidebarMetrics.icon)
            Text(meeting?.title ?? "No meeting").dsText(.footnote)
                .foregroundStyle((meeting == nil ? DSColor.textTertiary : .textBody).color)
                .lineLimit(1).truncationMode(.tail).dsShellMeasurement("sidebar-event-value")
        } picker: { picker }.dsShellMeasurement("sidebar-event")
    }
}

/// A property row (label 76, value) whose value opens its picker or runs `action`, with the
/// `MeetInlineButton` fill. Not `editable`: plain text that does not answer hover.
struct DSProperty<Value: View, Picker: View>: View {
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
        DSPersonProperty(label: label) {
            if editable {
                DSInlineButton(open: open, action: action ?? { open.toggle() }) { HStack(spacing: DSSpace.s100) { value } }
                    .dsPopover(isPresented: $open, constrainToWindow: true) { picker }
                    .accessibilityLabel(label).accessibilityValue(spokenValue).accessibilityHint(hint)
            } else {
                HStack(spacing: DSSpace.s100) { value }
                    .accessibilityElement(children: .ignore).accessibilityLabel(label).accessibilityValue(spokenValue)
            }
        }
    }
}

/// One hover shape for the clickable rows of the right cards (participants, company people,
/// resources, promise links, «Add…»): bg/hover, radius 7, 4 pt in from the card edges. Only the
/// fill is inset: the row's text and icons stay where they are.
struct DSCardRow: ViewModifier {
    let highlighted: Bool
    @Environment(\.dsPreviewState) private var preview
    func body(content: Content) -> some View {
        content.background {
            if highlighted || preview == .hover {
                RoundedRectangle(cornerRadius: DSRadius.card).fill(DSColor.bgHover.color).padding(.horizontal, DSSpace.s050)
            }
        }
    }
}
extension View {
    func dsCardRow(_ highlighted: Bool) -> some View { modifier(DSCardRow(highlighted: highlighted)) }
}

/// Top bar sidebar toggle: sm circle, bg/active when shown.
struct DSNoteSidebarToggle: View {
    @Binding var visible: Bool
    /// What the panel holds: «meeting sidebar» on a meeting, «details» on a person or company page.
    var subject = "meeting sidebar"
    @State private var hover = false
    @FocusState private var focus: Bool
    var body: some View {
        Button { visible.toggle() } label: {
            DSIconView(icon: .navSidebar, size: DSSize.iconMd)
                .foregroundStyle((visible || hover ? DSColor.textPrimary : .textSecondary).color)
                .frame(width: DSSize.controlSm, height: DSSize.controlSm)
                .background(visible ? DSColor.bgActive.color : hover ? DSColor.bgHover.color : .clear, in: Circle())
                .contentShape(Circle())
        }.buttonStyle(.plain).dsHover($hover).focused($focus).focusEffectDisabled().dsFocus(focus)
            .help(subject == "details" ? (visible ? "Hide details" : "Show details") : (visible ? "Hide sidebar" : "Show sidebar"))
            .accessibilityLabel((visible ? "Hide " : "Show ") + subject)
            .dsShellMeasurement("note-sidebar-toggle")
    }
}
