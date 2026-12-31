import SwiftUI

// Persisted preset IDs stay stable; their ink follows the current theme.
extension NoteTileColor {
    var color: Color { token.color }
    var displayName: String { self == .teal ? "Cyan" : rawValue.capitalized }
    var token: MeetColor {
        switch self {
        case .gray: .textSecondary
        case .slate: .avatarSlateBg
        case .indigo: .accentDefault
        case .blue: .statusInfo
        case .teal: .calendarCyan
        case .green: .calendarGreen
        case .yellow: .statusWarning
        case .purple: .calendarPurple
        case .red: .statusError
        }
    }
}

/// The stored selection is shared by the header and compact list surfaces.
struct NoteIconAppearance: Equatable {
    enum Glyph: Equatable { case letter(String), lucide(String), emoji(String), calendar }
    let glyph: Glyph
    let color: NoteIconColor
    var rowGlyph: Glyph { if case .letter = glyph { .calendar } else { glyph } }
    init(title: String, icon: String?, tileColor: NoteTileColor) {
        let parts = (icon ?? "").split(separator: ":", maxSplits: 2).map(String.init)
        if (parts.count == 2 || parts.count == 3), parts[0] == "lucide", IconCatalog.shared.containsIcon(parts[1]),
           let color = parts.count == 3 ? NoteIconColor(rawValue: parts[2]) : NoteIconColor(tileColor) {
            glyph = .lucide(parts[1]); self.color = color
        } else if parts.count >= 2, parts[0] == "emoji" {
            glyph = .emoji(String((icon ?? "").dropFirst("emoji:".count))); color = NoteIconColor(tileColor)
        } else {
            glyph = title.first(where: \.isLetter).map { .letter(String($0).uppercased()) } ?? .calendar
            color = NoteIconColor(tileColor)
        }
    }
}
struct MeetNoteIcon: View {
    enum Presentation { case header, row }
    let title: String
    var icon: String? = nil
    var tileColor: NoteTileColor = .gray
    var size = MeetSize.tile
    var presentation: Presentation = .header
    /// A Plaud recording without a calendar meeting: a row without its own icon shows the waveform.
    var recording = false
    var appearance: NoteIconAppearance { .init(title: title, icon: icon, tileColor: tileColor) }
    private var glyph: NoteIconAppearance.Glyph { presentation == .row ? appearance.rowGlyph : appearance.glyph }
    private var glyphSize: CGFloat { presentation == .row ? MeetHomeMetrics.icon : MeetSize.iconLg }
    private var slot: CGFloat { presentation == .row ? MeetHomeMetrics.iconSlot : size }
    var body: some View {
        Group {
            switch glyph {
            case .emoji(let value): Text(value).font(.system(size: glyphSize))
            case .lucide(let name):
                Image("lucide-" + name, bundle: .module).resizable().renderingMode(.template)
                    .frame(width: glyphSize, height: glyphSize).foregroundStyle(appearance.color.color)
            case .calendar:
                Image(recording ? "lucide-audio-lines" : "lucide-calendar", bundle: .module).resizable().renderingMode(.template)
                    .frame(width: glyphSize, height: glyphSize).foregroundStyle(MeetColor.textSecondary.color)
            case .letter(let value): Text(value).meetText(.bodyStrong).foregroundStyle(appearance.color.color)
            }
        }.meetShellMeasurement("note-icon-glyph")
            .frame(width: slot, height: slot)
            .background {
                if presentation == .header {
                    switch glyph {
                    case .letter, .lucide:
                        RoundedRectangle(cornerRadius: size == MeetSize.tile ? MeetRadius.card : MeetRadius.item)
                            .fill(appearance.color.color.opacity(MeetIconPickerMetrics.tileOpacity))
                    case .emoji, .calendar: Color.clear
                    }
                }
            }.accessibilityHidden(true)
    }
}
