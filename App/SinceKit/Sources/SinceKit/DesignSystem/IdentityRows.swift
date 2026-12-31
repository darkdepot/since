import SwiftUI

struct DSTile: View {
    var onHighlight = false
    var body: some View {
        DSIconView(icon: .objectWaveform, size: DSSize.iconSm).foregroundStyle(DSColor.textBody.color)
            .frame(width: DSSize.tile, height: DSSize.tile)
            .background((onHighlight ? DSColor.bgSurface : .bgHover).color, in: RoundedRectangle(cornerRadius: DSRadius.card))
    }
}
enum DSAvatarTone: String, CaseIterable {
    case `self`, unknown
    var background: DSColor {
        switch self { case .self: .avatarSelfBg; case .unknown: .avatarUnknownBg }
    }
    var foreground: DSColor {
        switch self { case .self: .avatarSelfFg; case .unknown: .textBody }
    }
    /// The owner's profile name (Settings › Profile), kept current by `OwnerProfileModel`.
    static func speaker(_ name: String, ownerName: () -> String = { OwnerContext.name }) -> Self? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return .unknown }
        let owner = ownerName().trimmingCharacters(in: .whitespacesAndNewlines)
        return !owner.isEmpty && name.caseInsensitiveCompare(owner) == .orderedSame ? .self : nil
    }
}
struct DSAvatar: View {
    var initials: String
    var tone: DSAvatarTone = .unknown
    var size: CGFloat = DSSize.avatar
    @Environment(\.ownerContext) private var owner
    var body: some View {
        Group {
            if tone == .self, let image = owner?.image {
                Image(nsImage: image).resizable().scaledToFill().frame(width: size, height: size).clipShape(Circle())
            } else if initials.isEmpty {
                Image("lucide-user", bundle: DSIcon.bundle).resizable().renderingMode(.template)
                    .frame(width: DSSize.iconXs, height: DSSize.iconXs)
                    .foregroundStyle(DSColor.textSecondary.color)
            } else {
                Text(NameInitials.fit(initials, size: size)).dsText(.initials).foregroundStyle(tone.foreground.color)
            }
        }
            .frame(width: size, height: size).background(tone.background.color, in: Circle())
            .accessibilityHidden(true)
    }
}
/// One VoiceOver label for a row: parts trimmed, empty ones left out, joined by «, »
/// so a title typed with a trailing space never reads «Sync , 21:00».
enum DSSpoken {
    static func label(_ parts: [String?]) -> String {
        parts.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

struct DSNoteRow: View {
    /// «Title, 12:30, Space, 10:00 – 11:00, summary»: trimmed parts joined by «, », empty ones left out.
    static func spokenLabel(title: String, detail: String? = nil, space: String? = nil, time: String, summary: String? = nil) -> String {
        DSSpoken.label([title, detail, space, time, summary])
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
    @Environment(\.dsPreviewState) private var preview
    @Environment(\.dsParticipantLink) private var link
    @Environment(\.dsSpaces) private var spaces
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
                HStack(spacing: DSHomeMetrics.rowGap) {
                    DSNoteIcon(title: title, icon: icon, tileColor: tileColor, presentation: .row, recording: recording)
                        .dsShellMeasurement("note-row-icon")
                    // The title takes the free width and truncates only before its neighbour.
                    HStack(spacing: DSSpace.s100) {
                        Text(title).dsText(.bodyStrong).foregroundStyle(DSColor.textPrimary.color)
                            .lineLimit(1).truncationMode(.tail)
                            .dsShellMeasurement("note-row-title")
                        if let detail {
                            Text(detail).dsText(.body).monospacedDigit().foregroundStyle(DSColor.textSecondary.color)
                                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    // The card's space as a Linear-style label, left of the avatars.
                    if let spaces, let cardID { DSSpaceFeedLabel(spaces: spaces, cardID: cardID) }
                    if !names.isEmpty {
                        if personLink != nil {
                            // Layout slot for the live stack drawn over the row.
                            DSAvatarStack(names: names, compact: true, people: linked, measurePrefix: "slot-")
                                .hidden().dsShellMeasurement("note-row-avatars")
                        } else {
                            DSAvatarStack(names: names, compact: true).dsShellMeasurement("note-row-avatars")
                        }
                    }
                    Text(time).dsText(.body).monospacedDigit().lineLimit(1).fixedSize(horizontal: true, vertical: false).foregroundStyle(DSColor.textSecondary.color)
                        .frame(width: DSSize.noteTime, alignment: .trailing)
                        .dsShellMeasurement("note-row-time")
                }.frame(height: DSSize.noteRow)
                if let summary {
                    Text(summary).dsText(.footnote).foregroundStyle(DSColor.textSecondary.color)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .dsShellMeasurement("note-row-summary")
                        .padding(.leading, DSHomeMetrics.iconSlot + DSHomeMetrics.rowGap)
                        .padding(.top, -DSSpace.s100).padding(.bottom, DSSpace.s150)
                }
            }
            // Keep the recommended constant 12 pt inset, extending the surface into the page gutter.
            .padding(.horizontal, DSSpace.s150)
            .background(hovered ? DSColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.card))
            .contentShape(RoundedRectangle(cornerRadius: DSRadius.card))
            .dsFocus(focused, radius: DSRadius.card)
            .padding(.horizontal, -DSSpace.s150)
        }.buttonStyle(.plain).focused($focus).focusEffectDisabled()
        // One spoken label: combining child elements left a stray space before a comma.
        .accessibilityLabel(Self.spokenLabel(title: title, detail: detail, space: cardID.flatMap { spaces?.space(forCard: $0)?.name },
                                             time: time, summary: summary))
        .dsAccessibilityIdentifier(cardID.map { "meeting-row-\($0.uuidString)" })
        .overlay(alignment: .topTrailing) {
            if let personLink {
                DSAvatarStack(names: names, compact: true, people: linked, open: personLink.open)
                    .frame(height: DSSize.noteRow)
                    .padding(.trailing, DSSize.noteTime + DSHomeMetrics.rowGap)
            }
        }
        .dsHover($hover)
    }
}
extension DSNoteRow {
    /// A meeting on a person, company or space page: the feed row with its summary.
    init(meeting: PersonMeeting, time: String, people: [Person]? = nil, action: @escaping () -> Void) {
        self.init(title: meeting.title, time: time, icon: meeting.icon, tileColor: meeting.tileColor, recording: meeting.recording,
                  detail: meeting.detail, summary: meeting.summary, people: people, action: action)
    }
}
struct DSGroupLabel: View {
    let title: String
    var body: some View {
        // Group label: 14 medium, secondary, a quiet day marker.
        Text(title).dsText(.footnoteStrong)
            .foregroundStyle(DSColor.textSecondary.color)
            .dsShellMeasurement("feed-group-label")
            .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, DSSpace.s075)
    }
}
struct DSTranscriptUtterance: View {
    let speaker: String
    let initials: String
    let timecode: String
    let text: String
    let accessibilityText: String
    /// Resolved once: nil for non-owner named speakers (drawn by `MeetPersonAvatar`).
    let tone: DSAvatarTone?
    /// Another line of the speaker above: no avatar or name; time and Copy on hover.
    let continuation: Bool
    @State private var hover = false
    @State private var copyFocused = false
    @Environment(\.dsPreviewState) private var preview
    init(speaker: String, initials: String, timecode: String, text: String, tone: DSAvatarTone? = nil,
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
        HStack(alignment: .top, spacing: DSSpace.s150) {
            if continuation {
                Color.clear.frame(width: DSSize.avatar, height: .zero)
            } else {
                Group {
                    if let tone {
                        DSAvatar(initials: initials, tone: tone)
                    } else {
                        DSPersonAvatar(name: speaker, size: DSSize.avatar, initials: initials)
                    }
                }.dsShellMeasurement("utterance-avatar").padding(.top, DSBorder.thin)
            }
            VStack(alignment: .leading, spacing: DSSpace.s050) {
                if !continuation {
                    HStack(spacing: DSSpace.s100) {
                        Text(speaker).dsText(.bodyStrong).foregroundStyle(DSColor.textPrimary.color)
                            .dsShellMeasurement("utterance-speaker")
                        Spacer(minLength: DSSpace.s100)
                        actions.opacity(revealed ? 1 : 0).accessibilityHidden(false)
                    }.frame(minHeight: DSSize.controlXs)
                }
                Text(text).dsText(.body).foregroundStyle(DSColor.textBody.color)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .dsShellMeasurement("utterance-text")
            }
        }
        // A continued line has no header: time and Copy float over its top right on hover.
        .overlay(alignment: .topTrailing) {
            if continuation {
                actions.padding(.leading, DSSpace.s100).background(DSColor.bgMain.color)
                    .opacity(revealed ? 1 : 0).accessibilityHidden(false)
            }
        }
        .contentShape(Rectangle()).dsHover($hover)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityAction(named: "Copy utterance") { copyAction.perform() }
    }
}
extension DSTranscriptUtterance {
    /// Time and Copy: in the speaker line, or over a continued line.
    fileprivate var actions: some View {
        HStack(spacing: DSSpace.s050) {
            Text(timecode).dsText(.captionTabular).foregroundStyle(DSColor.textSecondary.color)
                .dsShellMeasurement("utterance-time")
            DSButton(variant: .ghost, size: .xs, icon: .copy, iconSize: DSSize.iconSm, iconColor: .textSecondary,
                       onFocusChange: { copyFocused = $0 }) {
                copyAction.perform()
            }.accessibilityLabel("Copy utterance")
                .environment(\.dsPreviewState, nil)
                .dsShellMeasurement("utterance-copy")
        }.frame(minHeight: DSSize.controlXs)
    }
}
struct DSNoteHeader: View {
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
    var saveDescription: (DSInPlaceTextEditor.CommitKind) -> Bool = { _ in true }
    var cancelDescription: () -> Void = {}
    var renaming = false
    var titleDraft: Binding<String> = .constant("")
    var rename: (() -> Void)? = nil
    var saveTitle: (DSInPlaceTextEditor.CommitKind) -> Bool = { _ in true }
    var cancelTitle: () -> Void = {}
    var showMeetingProperties = false
    var meeting: CalendarMeeting? = nil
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
    var documents: [MeetingDocument] = []
    var documentActions = DSNoteDocumentActions()
    var shortcutsEnabled = true
    var body: some View {
        let _ = RenderProbe.hit("MeetNoteHeader")
        VStack(alignment: .leading, spacing: 0) {
            DSPageIconButton(label: "Change icon", open: iconPresented.wrappedValue, action: { iconPresented.wrappedValue.toggle() }) {
                DSNoteIcon(title: title, icon: icon, tileColor: tileColor, size: DSSize.controlMd)
            }
                .dsPopover(isPresented: iconPresented, constrainToWindow: true) { iconPickerContent }
                .dsShellMeasurement("note-icon")
                .padding(.bottom, DSSpace.s200)
            Group {
                if renaming {
                    DSInPlaceTextEditor(text: titleDraft, style: DSType.docTitle, color: .textPrimary,
                                          placeholder: title, limit: CardTextLimit.maximum, limitMode: .reject,
                                          accessibilityName: "Meeting title", tryCommit: { _, kind in saveTitle(kind) }, cancel: cancelTitle)
                } else {
                    Text(title).dsDocumentText(DSType.docTitle).foregroundStyle(DSColor.textPrimary.color)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("note-header-title")
                        .dsEditTrigger("Rename", enabled: rename != nil) { rename?() }
                }
            }.dsShellMeasurement("note-title")
            Group {
                if editingDescription {
                    DSInPlaceTextEditor(text: descriptionDraft, style: DSType.body.documentType, color: .textBody,
                                          placeholder: "Add a short description…", limit: CardTextLimit.maximum, limitMode: .reject,
                                          accessibilityName: "Meeting description", tryCommit: { _, kind in saveDescription(kind) }, cancel: cancelDescription)
                } else {
                    Text(description.isEmpty ? "Add a short description…" : description).dsText(.body)
                        .foregroundStyle((description.isEmpty ? DSColor.textTertiary : .textBody).color)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        .dsEditTrigger("Edit description", action: editDescription)
                }
            }.padding(.top, DSSpace.s050).dsShellMeasurement("note-description")
            // Wonder N1: resources sit 10 pt left so chip text aligns with the title.
            DSNoteLinksRow(cardID: cardID, links: links, documents: documents, documentActions: documentActions, save: saveLink, delete: deleteLink, shortcutsEnabled: shortcutsEnabled).padding(.leading, -DSSpace.s125).padding(.top, DSSpace.s200)
            DSNarrowPanelSlot()
            DSTabs(selection: selectedTab, promisesCount: promisesCount).dsShellMeasurement("note-tabs").padding(.top, DSSpace.s250)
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
struct DSTranscriptText: View {
    let text: String
    @State private var accessibility: TranscriptAccessibilityText
    init(text: String, accessibility: TranscriptAccessibilityText = TranscriptAccessibilityText()) {
        self.text = text
        _accessibility = State(initialValue: accessibility)
    }
    var accessibilityText: String { accessibility.value(for: text) }
    var body: some View {
        Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text))
            .dsText(.body).foregroundStyle(DSColor.textBody.color)
            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
    }
}
