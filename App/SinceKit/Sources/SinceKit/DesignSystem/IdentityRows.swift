import SwiftUI

struct MeetTile: View {
    var onHighlight = false
    var body: some View {
        MeetIconView(icon: .objectWaveform, size: MeetSize.iconSm).foregroundStyle(MeetColor.textBody.color)
            .frame(width: MeetSize.tile, height: MeetSize.tile)
            .background((onHighlight ? MeetColor.bgSurface : .bgHover).color, in: RoundedRectangle(cornerRadius: MeetRadius.card))
    }
}
enum MeetAvatarTone: String, CaseIterable {
    case `self`, unknown
    var background: MeetColor {
        switch self { case .self: .avatarSelfBg; case .unknown: .avatarUnknownBg }
    }
    var foreground: MeetColor {
        switch self { case .self: .avatarSelfFg; case .unknown: .textBody }
    }
    /// The owner's profile name (Settings › Profile), kept current by `OwnerProfileModel`.
    static func speaker(_ name: String, ownerName: () -> String = { MeetOwner.name }) -> Self? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return .unknown }
        let owner = ownerName().trimmingCharacters(in: .whitespacesAndNewlines)
        return !owner.isEmpty && name.caseInsensitiveCompare(owner) == .orderedSame ? .self : nil
    }
}
struct MeetAvatar: View {
    var initials: String
    var tone: MeetAvatarTone = .unknown
    var size: CGFloat = MeetSize.avatar
    @Environment(\.meetOwner) private var owner
    var body: some View {
        Group {
            if tone == .self, let image = owner?.image {
                Image(nsImage: image).resizable().scaledToFill().frame(width: size, height: size).clipShape(Circle())
            } else if initials.isEmpty {
                Image("lucide-user", bundle: MeetIcon.bundle).resizable().renderingMode(.template)
                    .frame(width: MeetSize.iconXs, height: MeetSize.iconXs)
                    .foregroundStyle(MeetColor.textSecondary.color)
            } else {
                Text(MeetInitials.fit(initials, size: size)).meetText(.initials).foregroundStyle(tone.foreground.color)
            }
        }
            .frame(width: size, height: size).background(tone.background.color, in: Circle())
            .accessibilityHidden(true)
    }
}
/// One VoiceOver label for a row: parts trimmed, empty ones left out, joined by «, »
/// so a title typed with a trailing space never reads «Sync , 21:00».
enum MeetSpoken {
    static func label(_ parts: [String?]) -> String {
        parts.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

struct MeetNoteRow: View {
    /// «Title, 12:30, Space, 10:00 – 11:00, summary»: trimmed parts joined by «, », empty ones left out.
    static func spokenLabel(title: String, detail: String? = nil, space: String? = nil, time: String, summary: String? = nil) -> String {
        MeetSpoken.label([title, detail, space, time, summary])
    }
    let title: String
    let time: String
    var icon: String? = nil
    var tileColor: NoteTileColor = .gray
    /// A recording without a calendar meeting (waveform when the card has no icon of its own).
    var recording = false
    var attendees: [String] = []
    /// Feed card (recording or calendar id): its linked people replace the attendee names.
    var cardID: UUID? = nil
    /// Secondary text after the title: a recording's length when its meeting has several.
    var detail: String? = nil
    /// People, company and space pages: up to two lines under the title.
    var summary: String? = nil
    /// Company and space pages: the people shown instead of the card's attendees.
    var people: [Person]? = nil
    var action: () -> Void = {}
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.meetPreviewState) private var preview
    @Environment(\.meetParticipantLink) private var link
    @Environment(\.meetSpaces) private var spaces
    var body: some View {
        let hovered = hover || preview == .hover
        let focused = focus || preview == .focus
        let avatars = people.map { PersonAvatarMatch.avatars(names: [], linked: $0) }
            ?? cardID.flatMap { id in link?.avatars(card: id, names: attendees) } ?? (names: attendees, people: [])
        let names = avatars.names, linked = avatars.people
        // Person avatars are their own buttons beside the row button (not nested), so a click
        // and AXPress on an avatar open the person and the rest of the row opens the meeting.
        let personLink = linked.contains { $0 != nil } ? link : nil
        Button(action: action) {
            VStack(alignment: .leading, spacing: .zero) {
                HStack(spacing: MeetHomeMetrics.rowGap) {
                    MeetNoteIcon(title: title, icon: icon, tileColor: tileColor, presentation: .row, recording: recording)
                        .meetShellMeasurement("note-row-icon")
                    // The title takes the free width and truncates only before its neighbour.
                    HStack(spacing: MeetSpace.s100) {
                        Text(title).meetText(.bodyStrong).foregroundStyle(MeetColor.textPrimary.color)
                            .lineLimit(1).truncationMode(.tail)
                            .meetShellMeasurement("note-row-title")
                        if let detail {
                            Text(detail).meetText(.body).monospacedDigit().foregroundStyle(MeetColor.textSecondary.color)
                                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    // The card's space as a Linear-style label, left of the avatars.
                    if let spaces, let cardID { MeetSpaceFeedLabel(spaces: spaces, cardID: cardID) }
                    if !names.isEmpty {
                        if personLink != nil {
                            // Layout slot for the live stack drawn over the row.
                            MeetAvatarStack(names: names, compact: true, people: linked, measurePrefix: "slot-")
                                .hidden().meetShellMeasurement("note-row-avatars")
                        } else {
                            MeetAvatarStack(names: names, compact: true).meetShellMeasurement("note-row-avatars")
                        }
                    }
                    Text(time).meetText(.body).monospacedDigit().lineLimit(1).fixedSize(horizontal: true, vertical: false).foregroundStyle(MeetColor.textSecondary.color)
                        .frame(width: MeetSize.noteTime, alignment: .trailing)
                        .meetShellMeasurement("note-row-time")
                }.frame(height: MeetSize.noteRow)
                if let summary {
                    Text(summary).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .meetShellMeasurement("note-row-summary")
                        .padding(.leading, MeetHomeMetrics.iconSlot + MeetHomeMetrics.rowGap)
                        .padding(.top, -MeetSpace.s100).padding(.bottom, MeetSpace.s150)
                }
            }
            // Keep the recommended constant 12 pt inset, extending the surface into the page gutter.
            .padding(.horizontal, MeetSpace.s150)
            .background(hovered ? MeetColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.card))
            .contentShape(RoundedRectangle(cornerRadius: MeetRadius.card))
            .meetFocus(focused, radius: MeetRadius.card)
            .padding(.horizontal, -MeetSpace.s150)
        }.buttonStyle(.plain).focused($focus).focusEffectDisabled()
        // One spoken label: combining child elements left a stray space before a comma.
        .accessibilityLabel(Self.spokenLabel(title: title, detail: detail, space: cardID.flatMap { spaces?.space(forCard: $0)?.name },
                                             time: time, summary: summary))
        .meetAccessibilityIdentifier(cardID.map { "meeting-row-\($0.uuidString)" })
        .overlay(alignment: .topTrailing) {
            if let personLink {
                MeetAvatarStack(names: names, compact: true, people: linked, open: personLink.open)
                    .frame(height: MeetSize.noteRow)
                    .padding(.trailing, MeetSize.noteTime + MeetHomeMetrics.rowGap)
            }
        }
        .meetHover($hover)
    }
}
extension MeetNoteRow {
    /// A meeting on a person, company or space page: the feed row with its summary.
    init(meeting: PersonMeeting, time: String, people: [Person]? = nil, action: @escaping () -> Void) {
        self.init(title: meeting.title, time: time, icon: meeting.icon, tileColor: meeting.tileColor, recording: meeting.recording,
                  detail: meeting.detail, summary: meeting.summary, people: people, action: action)
    }
}
struct MeetGroupLabel: View {
    let title: String
    var body: some View {
        // Group label: 14 medium, secondary, a quiet day marker.
        Text(title).meetText(.footnoteStrong)
            .foregroundStyle(MeetColor.textSecondary.color)
            .meetShellMeasurement("feed-group-label")
            .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, MeetSpace.s075)
    }
}
struct MeetTranscriptUtterance: View {
    let speaker: String
    let initials: String
    let timecode: String
    let text: String
    let accessibilityText: String
    /// Resolved once: nil for non-owner named speakers (drawn by `MeetPersonAvatar`).
    let tone: MeetAvatarTone?
    /// Another line of the speaker above: no avatar or name; time and Copy on hover.
    let continuation: Bool
    @State private var hover = false
    @State private var copyFocused = false
    @Environment(\.meetPreviewState) private var preview
    init(speaker: String, initials: String, timecode: String, text: String, tone: MeetAvatarTone? = nil,
         accessibilityText: String? = nil, continuation: Bool = false) {
        self.speaker = speaker; self.initials = initials; self.timecode = timecode; self.text = text; self.tone = tone ?? .speaker(speaker)
        self.continuation = continuation
        self.accessibilityText = accessibilityText ?? "\(speaker), \(timecode), \(SearchText(text).displayPlainText.text)"
    }
    var copyAction: TranscriptCopy {
        TranscriptCopy(utterance: .init(id: 0, speaker: speaker, timecode: timecode, content: text))
    }
    var body: some View {
        let revealed = hover || copyFocused || preview == .hover || preview == .focus
        HStack(alignment: .top, spacing: MeetSpace.s150) {
            if continuation {
                Color.clear.frame(width: MeetSize.avatar, height: .zero)
            } else {
                Group {
                    if let tone {
                        MeetAvatar(initials: initials, tone: tone)
                    } else {
                        MeetPersonAvatar(name: speaker, size: MeetSize.avatar, initials: initials)
                    }
                }.meetShellMeasurement("utterance-avatar").padding(.top, MeetBorder.thin)
            }
            VStack(alignment: .leading, spacing: MeetSpace.s050) {
                if !continuation {
                    HStack(spacing: MeetSpace.s100) {
                        Text(speaker).meetText(.bodyStrong).foregroundStyle(MeetColor.textPrimary.color)
                            .meetShellMeasurement("utterance-speaker")
                        Spacer(minLength: MeetSpace.s100)
                        actions.opacity(revealed ? 1 : 0).accessibilityHidden(false)
                    }.frame(minHeight: MeetSize.controlXs)
                }
                Text(text).meetText(.body).foregroundStyle(MeetColor.textBody.color)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .meetShellMeasurement("utterance-text")
            }
        }
        // A continued line has no header: time and Copy float over its top right on hover.
        .overlay(alignment: .topTrailing) {
            if continuation {
                actions.padding(.leading, MeetSpace.s100).background(MeetColor.bgMain.color)
                    .opacity(revealed ? 1 : 0).accessibilityHidden(false)
            }
        }
        .contentShape(Rectangle()).meetHover($hover)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityAction(named: "Copy utterance") { copyAction.perform() }
    }
}
extension MeetTranscriptUtterance {
    /// Time and Copy: in the speaker line, or over a continued line.
    fileprivate var actions: some View {
        HStack(spacing: MeetSpace.s050) {
            Text(timecode).meetText(.captionTabular).foregroundStyle(MeetColor.textSecondary.color)
                .meetShellMeasurement("utterance-time")
            MeetButton(variant: .ghost, size: .xs, icon: .copy, iconSize: MeetSize.iconSm, iconColor: .textSecondary,
                       onFocusChange: { copyFocused = $0 }) {
                copyAction.perform()
            }.accessibilityLabel("Copy utterance")
                .environment(\.meetPreviewState, nil)
                .meetShellMeasurement("utterance-copy")
        }.frame(minHeight: MeetSize.controlXs)
    }
}
struct MeetNoteHeader: View {
    let title: String
    let date: String
    var icon: String? = nil
    var tileColor: NoteTileColor = .gray
    var iconPresented: Binding<Bool> = .constant(false)
    var iconPickerContent = AnyView(EmptyView())
    var description = ""
    var editingDescription = false
    var descriptionDraft: Binding<String> = .constant("")
    var editDescription: () -> Void = {}
    var saveDescription: (MeetInPlaceTextEditor.CommitKind) -> Bool = { _ in true }
    var cancelDescription: () -> Void = {}
    var renaming = false
    var titleDraft: Binding<String> = .constant("")
    var rename: (() -> Void)? = nil
    var saveTitle: (MeetInPlaceTextEditor.CommitKind) -> Bool = { _ in true }
    var cancelTitle: () -> Void = {}
    var showMeetingProperties = false
    var meeting: MeetMeeting? = nil
    var editable = true
    var chooseMeeting: () -> Void = {}
    var pickerPresented: Binding<Bool> = .constant(false)
    var pickerContent = AnyView(EmptyView())
    var selectedTab: Binding<NoteTab> = .constant(.transcript)
    /// The Promises tab count; nil hides the tab.
    var promisesCount: Int? = nil
    var cardID: UUID? = nil
    var links: [NoteLink] = []
    var saveLink: (UUID?, String, String) async throws -> Void = { _, _, _ in }
    var deleteLink: (UUID) async throws -> Void = { _ in }
    var documents: [MeetDocument] = []
    var documentActions = MeetNoteDocumentActions()
    var shortcutsEnabled = true
    var body: some View {
        let _ = MeetRenderProbe.hit("MeetNoteHeader")
        VStack(alignment: .leading, spacing: 0) {
            MeetPageIconButton(label: "Change icon", open: iconPresented.wrappedValue, action: { iconPresented.wrappedValue.toggle() }) {
                MeetNoteIcon(title: title, icon: icon, tileColor: tileColor, size: MeetSize.controlMd)
            }
                .meetPopover(isPresented: iconPresented, constrainToWindow: true) { iconPickerContent }
                .meetShellMeasurement("note-icon")
                .padding(.bottom, MeetSpace.s200)
            Group {
                if renaming {
                    MeetInPlaceTextEditor(text: titleDraft, style: MeetType.docTitle, color: .textPrimary,
                                          placeholder: title, limit: CardTextLimit.maximum, limitMode: .reject,
                                          accessibilityName: "Meeting title", tryCommit: { _, kind in saveTitle(kind) }, cancel: cancelTitle)
                } else {
                    Text(title).meetDocumentText(MeetType.docTitle).foregroundStyle(MeetColor.textPrimary.color)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("note-header-title")
                        .meetEditTrigger("Rename", enabled: rename != nil) { rename?() }
                }
            }.meetShellMeasurement("note-title")
            Group {
                if editingDescription {
                    MeetInPlaceTextEditor(text: descriptionDraft, style: MeetType.body.documentType, color: .textBody,
                                          placeholder: "Add a short description…", limit: CardTextLimit.maximum, limitMode: .reject,
                                          accessibilityName: "Meeting description", tryCommit: { _, kind in saveDescription(kind) }, cancel: cancelDescription)
                } else {
                    Text(description.isEmpty ? "Add a short description…" : description).meetText(.body)
                        .foregroundStyle((description.isEmpty ? MeetColor.textTertiary : .textBody).color)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        .meetEditTrigger("Edit description", action: editDescription)
                }
            }.padding(.top, MeetSpace.s050).meetShellMeasurement("note-description")
            // Wonder N1: resources sit 10 pt left so chip text aligns with the title.
            MeetNoteLinksRow(cardID: cardID, links: links, documents: documents, documentActions: documentActions, save: saveLink, delete: deleteLink, shortcutsEnabled: shortcutsEnabled).padding(.leading, -MeetSpace.s125).padding(.top, MeetSpace.s200)
            MeetNarrowPanelSlot()
            MeetTabs(selection: selectedTab, promisesCount: promisesCount).meetShellMeasurement("note-tabs").padding(.top, MeetSpace.s250)
        }
    }
}
// One entry per view identity: parent re-renders reuse the label while the
// document text is unchanged, without retaining old versions of the transcript.
final class TranscriptAccessibilityText {
    private let prepare: (String) -> String
    private var cached: (source: String, label: String)?
    init(prepare: @escaping (String) -> String = { SearchText($0).displayPlainText.text }) { self.prepare = prepare }
    func value(for text: String) -> String {
        if let cached, cached.source == text { return cached.label }
        let label = prepare(text)
        cached = (text, label)
        return label
    }
}
struct MeetTranscriptText: View {
    let text: String
    @State private var accessibility: TranscriptAccessibilityText
    init(text: String, accessibility: TranscriptAccessibilityText = TranscriptAccessibilityText()) {
        self.text = text
        _accessibility = State(initialValue: accessibility)
    }
    var accessibilityText: String { accessibility.value(for: text) }
    var body: some View {
        Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text))
            .meetText(.body).foregroundStyle(MeetColor.textBody.color)
            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
    }
}
