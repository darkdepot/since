import AppKit
import ImageIO
import SwiftUI

// People components (Wonder page «People ✓», approved 2026-11-20).

enum DSPeopleMetrics {
    static let listAvatar: CGFloat = 28
    static let nameColumn: CGFloat = 200
    static let countColumn: CGFloat = 80
    static let lastMetColumn: CGFloat = 96
    static let headerRow: CGFloat = 32
    static let headerAvatar: CGFloat = 48
    static let crumbAvatar: CGFloat = 16
    static let labelHeight: CGFloat = 24
    static let labelDot: CGFloat = 9
    static let labelLeading: CGFloat = 11
    static let labelTrailing: CGFloat = 10
    static let typeMenuWidth: CGFloat = 220
    static let photoMenuWidth: CGFloat = 220
    static let headerToFeed: CGFloat = 40
    /// Wonder A: rows carry a summary, so day groups sit closer than on Meetings.
    static let feedGroupGap: CGFloat = DSSpace.s300
}

/// Avatar palette: lch(L 40|45, C 60, H every 10°), 72 tokens `color/light/avatar/lXX-hYYY`,
/// same values in dark. Light hues use L45 instead of L55 (where white initials fell to 3.26);
/// at L45 every colour keeps white at 4.5 or more. Hue order and indexes are unchanged.
enum DSAvatarPalette {
    static let lightness = [40, 45]
    static let hues = Array(stride(from: 0, to: 360, by: 10))
    static let hex: [String] = [
        // L40
        "#b01d61", "#b11e51", "#b02441", "#ac2d31", "#a63622", "#9e3f10", "#944800", "#895000", "#7c5700",
        "#6e5d00", "#5f6200", "#4e6700", "#3a6a00", "#1e6d00", "#006f13", "#007127", "#007239", "#00734b",
        "#00745c", "#00746e", "#00747e", "#00738e", "#00729d", "#0070a9", "#006eb4", "#006bbb", "#0067c0",
        "#0062c2", "#1e5cc0", "#4b56bc", "#674eb5", "#7c45ab", "#8d3c9f", "#9b3291", "#a52982", "#ac2172",
        // L45
        "#bf2f6d", "#c0305d", "#bf344c", "#bb3b3c", "#b5442d", "#ad4c1d", "#a35408", "#975c00", "#8a6300",
        "#7b6900", "#6c6e00", "#5a7300", "#477700", "#2e7a0a", "#007c21", "#007e33", "#008045", "#008057",
        "#008169", "#00817a", "#00818b", "#00809b", "#007faa", "#007db7", "#007bc1", "#0077c9", "#0073ce",
        "#006ed0", "#3468cf", "#5a62ca", "#745ac3", "#8a52b9", "#9b49ac", "#a9409e", "#b3388f", "#ba327e",
    ]
    /// Token name for an index, e.g. `avatar/l45-h050`.
    static func token(_ index: Int) -> String {
        String(format: "avatar/l%02d-h%03d", lightness[index / hues.count], hues[index % hues.count])
    }
    private static let colors: [Color] = hex.map { Color(nsColor: DSColor.nsColor(hex: $0)) }
    /// Stable FNV-1a over the key (the person's email), independent of Swift's Hasher.
    static func index(for key: String) -> Int {
        let hash = key.lowercased().utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return Int((hash ^ (hash >> 29)) % UInt64(hex.count))
    }
    static func color(for key: String) -> Color { colors[index(for: key)] }
}

/// Lucide glyph from the bundled catalog without a design-library MeetIcon case.
struct DSLucideIcon: View {
    /// Interface glyphs outside the curated picker catalog (Companies and Labels).
    static let interfaceGlyphs = ["building-2", "tag", "smile", "circle-dashed", "undo-2", "rotate-ccw", "arrow-left-to-line", "arrow-right-to-line"]
    let name: String
    var size: CGFloat = DSSize.iconMd
    var body: some View {
        Image("lucide-" + name, bundle: DSIcon.bundle).renderingMode(.template).resizable().scaledToFit()
            .frame(width: size, height: size).accessibilityHidden(true)
    }
}

/// Person photos decoded once per photo version and avatar pixel size, downsampled
/// off the main thread with ImageIO. Before: every avatar body compared and kept a
/// full-size NSImage, decoded lazily on the main thread at first draw.
@MainActor enum PersonPhotoImages {
    /// The photo bytes last seen per person and their version: a new photo gets a new key.
    private static var versions: [UUID: (data: Data, version: Int)] = [:]
    private static var nextVersion = 0
    private static let images: NSCache<NSString, NSImage> = { let cache = NSCache<NSString, NSImage>(); cache.countLimit = 600; return cache }()
    private static var loads: [NSString: Task<NSImage?, Never>] = [:]

    struct Request: Hashable {
        let key: NSString
        let data: Data
        let pixels: Int
        let points: CGFloat
        static func == (lhs: Request, rhs: Request) -> Bool { lhs.key == rhs.key }
        func hash(into hasher: inout Hasher) { hasher.combine(key) }
    }
    /// The cache key for the person's current photo at `points` × `scale`; nil without a photo.
    static func request(for person: Person, points: CGFloat, scale: CGFloat) -> Request? {
        guard let data = person.photo else { return nil }
        let version: Int
        if let seen = versions[person.id], seen.data == data { version = seen.version }
        else { nextVersion += 1; version = nextVersion; versions[person.id] = (data, version) }
        let pixels = max(1, Int((points * max(1, scale)).rounded(.up)))
        return Request(key: "\(person.id.uuidString)-\(version)-\(pixels)" as NSString, data: data, pixels: pixels, points: points)
    }
    static func cached(_ request: Request) -> NSImage? { images.object(forKey: request.key) }
    /// Decodes on a background thread; concurrent avatars of one person share the work.
    @discardableResult static func load(_ request: Request) async -> NSImage? {
        if let hit = images.object(forKey: request.key) { return hit }
        if let running = loads[request.key] { return await running.value }
        let task = Task<NSImage?, Never> {
            let data = request.data, pixels = request.pixels
            let decoded = await Task.detached(priority: .userInitiated) { DecodedPhoto(thumbnail(data, fillPixels: pixels)) }.value
            guard let image = decoded.image else { return nil }
            let result = NSImage(cgImage: image, size: NSSize(width: request.points, height: request.points))
            images.setObject(result, forKey: request.key)
            return result
        }
        loads[request.key] = task
        let result = await task.value
        loads[request.key] = nil
        return result
    }
    /// The avatar fills a square: the short side reaches `fillPixels`, never upscaled.
    nonisolated static func thumbnail(_ data: Data, fillPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        let long = max(width, height), short = min(width, height)
        let maxPixel = min(long, Int((Double(fillPixels) * Double(long) / Double(short)).rounded(.up)))
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
    private struct DecodedPhoto: @unchecked Sendable {
        let image: CGImage?
        init(_ image: CGImage?) { self.image = image }
    }
}
/// Photo, else initials on the person's palette color. Accepts a known person or a name
/// (resolved through `MeetParticipantLink.directory`). A photo not decoded yet shows the
/// initials for the frame or two its background decode takes.
struct DSPersonAvatar: View {
    let person: Person?
    let name: String
    var size: CGFloat = DSPeopleMetrics.listAvatar
    var initials: String? = nil
    var fontSize: CGFloat? = nil
    @Environment(\.dsParticipantLink) private var link
    @Environment(\.displayScale) private var scale
    @State private var loaded = 0
    init(person: Person, size: CGFloat = DSPeopleMetrics.listAvatar, fontSize: CGFloat? = nil) {
        self.init(name: person.displayName, person: person, size: size, fontSize: fontSize)
    }
    init(name: String, person: Person? = nil, size: CGFloat = DSPeopleMetrics.listAvatar, initials: String? = nil, fontSize: CGFloat? = nil) {
        self.person = person; self.name = name; self.size = size; self.initials = initials; self.fontSize = fontSize
    }
    var body: some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = person ?? (trimmed.isEmpty ? nil : link?.directory?.person(matching: trimmed))
        let request = resolved.flatMap { PersonPhotoImages.request(for: $0, points: size, scale: scale) }
        let _ = loaded // a finished decode redraws this avatar
        let glyphSize = fontSize ?? Self.initialsSize(size)
        Group {
            if let request, let image = PersonPhotoImages.cached(request) {
                Image(nsImage: image).resizable().scaledToFill().frame(width: size, height: size).clipShape(Circle())
            } else {
                let fill = resolved == nil && trimmed.isEmpty ? DSColor.avatarUnknownBg.color : DSAvatarPalette.color(for: resolved?.colorKey ?? trimmed)
                let label = NameInitials.fit(initials ?? resolved?.initials ?? NameInitials.of(trimmed), size: size)
                Group {
                    if label.isEmpty {
                        Image("lucide-user", bundle: DSIcon.bundle).resizable().renderingMode(.template)
                            .frame(width: DSSize.iconXs, height: DSSize.iconXs).foregroundStyle(DSColor.textSecondary.color)
                    } else {
                        Text(label).dsDocumentText(.init(size: glyphSize, lineHeight: ceil(glyphSize * 1.3), weight: DSWeight.semibold, tracking: 0))
                            .foregroundStyle(DSColor.avatarSandFg.color).lineLimit(1).fixedSize()
                    }
                }.frame(width: size, height: size).background(fill, in: Circle()).task(id: request) {
                    guard let request, await PersonPhotoImages.load(request) != nil, !Task.isCancelled else { return }
                    loaded &+= 1
                }
            }
        }.accessibilityHidden(true)
    }
    /// Wonder: 16 → 8, 22 → 9, 28 → 11 (micro), 48 → 18 (reading).
    static func initialsSize(_ size: CGFloat) -> CGFloat {
        size <= 16 ? 8 : size <= 22 ? 9 : size <= 28 ? 11 : 18
    }
}

/// Toolbar of a section list with the app sidebar (A5): title 14 medium, hairline below.
struct DSSectionToolbar: View {
    let title: String
    var collapsed = false
    var fullScreen = false
    var body: some View {
        DSPageBar(id: "section-toolbar", collapsed: collapsed, fullScreen: fullScreen, divider: true) {
            Text(title).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color)
        }
    }
}

/// People list column header: 13 medium, tertiary.
/// Column titles; Name, Meetings and Last met sort the list on click, the sorted one
/// in text/secondary with a chevron.
struct DSPeopleTableHeader: View {
    var sort: Binding<PeopleListSort>? = nil
    var body: some View {
        HStack(spacing: DSSpace.s150 + DSSpace.s025) {
            column("Name", .name, alignment: .leading)
                .frame(width: DSPeopleMetrics.listAvatar + DSSpace.s150 + DSSpace.s025 + DSPeopleMetrics.nameColumn, alignment: .leading)
            Text("Email").frame(maxWidth: .infinity, alignment: .leading)
            column("Meetings", .meetings, alignment: .trailing).frame(width: DSPeopleMetrics.countColumn, alignment: .trailing)
            column("Last met", .lastMet, alignment: .trailing).frame(width: DSPeopleMetrics.lastMetColumn, alignment: .trailing)
        }.dsText(.captionStrong).foregroundStyle(DSColor.textTertiary.color).lineLimit(1)
            .frame(height: DSPeopleMetrics.headerRow)
            .accessibilityElement(children: .contain).accessibilityAddTraits(.isHeader)
            .dsShellMeasurement("people-header")
    }
    @ViewBuilder private func column(_ title: String, _ order: PeopleListSort, alignment: HorizontalAlignment) -> some View {
        if let sort {
            DSSortColumnTitle(title: title, selected: sort.wrappedValue == order, trailing: alignment == .trailing,
                                id: "people-sort-\(order.rawValue)") { sort.wrappedValue = order }
        } else {
            Text(title)
        }
    }
}

/// A column title that sorts a table, in People and Companies. The chevron keeps its slot,
/// so the word stays put; a right-aligned column has it on the left, its word over the values.
struct DSSortColumnTitle: View {
    let title: String
    let selected: Bool
    var trailing = false
    /// Measurement id; the chevron adds «-chevron» while it shows.
    let id: String
    let action: () -> Void
    var body: some View {
        DSInlineButton(action: action) {
            HStack(spacing: DSSpace.s025) {
                if trailing { chevron }
                Text(title).dsShellMeasurement(id + "-title")
                if !trailing { chevron }
            }.foregroundStyle((selected ? DSColor.textSecondary : .textTertiary).color)
        }.help("Sort by " + title.lowercased())
            .accessibilityLabel(title).accessibilityHint("Sorts the list").accessibilityAddTraits(selected ? .isSelected : [])
            .dsShellMeasurement(id)
    }
    @ViewBuilder private var chevron: some View {
        if selected {
            DSChevronDown(size: DSSize.iconXs).dsShellMeasurement(id + "-chevron")
        } else {
            DSChevronDown(size: DSSize.iconXs).hidden()
        }
    }
}

/// Empty cell placeholder in People and Companies tables: secondary em dash visually, «None» for VoiceOver.
struct DSTableEmptyCell: View {
    static let dash = "—"
    static let spoken = "None"
    var body: some View {
        Text(Self.dash)
            .dsText(.caption)
            .foregroundStyle(DSColor.textSecondary.color)
            .lineLimit(1)
            .accessibilityLabel(Self.spoken)
    }
}

/// People list row: avatar 28, name 14 medium (200), email 13, count and last met right-aligned.
/// Without a name the email takes the name cell and the Email cell shows «—».
struct DSPersonListRow: View {
    static func spokenLabel(row: PeopleListRow, lastMet: String) -> String {
        let person = row.person
        let email = person.hasName ? person.contactEmail?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let spokenEmail = (email?.isEmpty == false) ? email! : DSTableEmptyCell.spoken
        let spokenMeetings = row.meetingCount > 0 ? CountFormat.meetings(row.meetingCount) : DSTableEmptyCell.spoken
        let trimmedLastMet = lastMet.trimmingCharacters(in: .whitespacesAndNewlines)
        let spokenLastMet = trimmedLastMet.isEmpty ? DSTableEmptyCell.spoken : "last met " + trimmedLastMet
        return DSSpoken.label([person.displayName, spokenEmail, spokenMeetings, spokenLastMet])
    }
    let row: PeopleListRow
    let lastMet: String
    /// The exact date behind the relative «Last met», on hover.
    var exactDate = ""
    var action: () -> Void = {}
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.dsPreviewState) private var preview
    var body: some View {
        let person = row.person
        let email = person.hasName ? person.contactEmail : nil
        Button(action: action) {
            HStack(spacing: DSSpace.s150 + DSSpace.s025) {
                DSPersonAvatar(person: person, size: DSPeopleMetrics.listAvatar)
                Text(person.displayName).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color)
                    .lineLimit(1).truncationMode(.tail).frame(width: DSPeopleMetrics.nameColumn, alignment: .leading)
                Group {
                    if let email, !email.isEmpty {
                        Text(email).dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
                            .lineLimit(1).truncationMode(.tail)
                    } else {
                        DSTableEmptyCell()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    if row.meetingCount > 0 {
                        Text("\(row.meetingCount)").dsText(.caption).monospacedDigit()
                            .foregroundStyle(DSColor.textSecondary.color)
                    } else {
                        DSTableEmptyCell()
                    }
                }.frame(width: DSPeopleMetrics.countColumn, alignment: .trailing)
                Group {
                    if !lastMet.isEmpty {
                        Text(lastMet).dsText(.caption).foregroundStyle(DSColor.textSecondary.color).lineLimit(1)
                    } else {
                        DSTableEmptyCell()
                    }
                }.frame(width: DSPeopleMetrics.lastMetColumn, alignment: .trailing).help(exactDate)
            }
            .padding(.horizontal, DSSpace.s150).frame(height: DSSize.noteRow)
            .background(hover || preview == .hover ? DSColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.card))
            .contentShape(RoundedRectangle(cornerRadius: DSRadius.card))
            .dsFocus(focus || preview == .focus, radius: DSRadius.card)
            .padding(.horizontal, -DSSpace.s150)
        }.buttonStyle(.plain).dsHover($hover).focused($focus).focusEffectDisabled()
            .accessibilityLabel(Self.spokenLabel(row: row, lastMet: lastMet))
            .dsShellMeasurement("person-row")
    }
}

/// Properties/Meetings card row: label 76, value. No icon column (Wonder A).
struct DSPersonProperty<Value: View>: View {
    let label: String
    @ViewBuilder var value: Value
    var body: some View {
        HStack(spacing: DSSpace.s100) {
            Text(label).dsText(.footnote).foregroundStyle(DSColor.textSecondary.color)
                .frame(width: DSNoteSidebarMetrics.labelWidth, alignment: .leading)
            value
            Spacer(minLength: 0)
        }.padding(.horizontal, DSSpace.s150).frame(height: DSNoteSidebarMetrics.row)
    }
}

/// Empty property: gray glyph + «Add label / Add role / Add company».
struct DSPersonEmptyValue<Glyph: View>: View {
    let title: String
    @ViewBuilder var glyph: Glyph
    var body: some View {
        HStack(spacing: DSSpace.s075) {
            glyph.frame(width: DSSize.iconMd, height: DSSize.iconMd)
            Text(title).dsText(.footnote).lineLimit(1)
        }.foregroundStyle(DSColor.textSecondary.color)
    }
}

/// Single-line in-place field for fixed-height property and Settings rows (role, domain,
/// profile name). Return or a click outside saves, Esc cancels.
struct DSInlineEditField: View {
    @Binding var text: String
    var style: DSType = .footnote
    var placeholder = ""
    /// Characters the field accepts: the data layer's limit, so a long paste is cut, not rejected.
    var limit = PersonFieldLimit.text
    var accessibilityName: String? = nil
    var commit: () -> Void
    var cancel: () -> Void
    @Environment(\.dsNativeControls) private var nativeControls
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpace.s050) {
            field
            // The limit shows before the field cuts the text.
            DSLimitCaption(count: text.count, limit: limit)
        }
    }
    private var field: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty { styled(Text(placeholder)).foregroundStyle(DSColor.textTertiary.color).allowsHitTesting(false).accessibilityHidden(true) }
            if nativeControls {
                DSTitleField(text: $text, commit: commit, escape: cancel, style: style,
                               placeholder: placeholder, accessibilityName: accessibilityName ?? placeholder, limit: limit)
            } else {
                // Offscreen renders (no AppKit field editor): the text and the caret.
                HStack(spacing: .zero) {
                    if !text.isEmpty { styled(Text(text)).foregroundStyle(DSColor.textPrimary.color) }
                    Rectangle().fill(DSColor.accentDefault.color)
                        .frame(width: DSBorder.thin, height: style.lineHeight)
                    Spacer(minLength: 0)
                }
            }
        }
    }
    private func styled(_ text: Text) -> some View {
        text.dsText(style).lineLimit(1)
    }
}

/// Top bar crumbs «People / Name» (Wonder A): People returns to the list.
struct DSPeopleBreadcrumb: View {
    let person: Person
    var back: () -> Void = {}
    @State private var hover = false
    var body: some View {
        HStack(spacing: DSSpace.s025) {
            Button(action: back) {
                HStack(spacing: DSSpace.s075) {
                    DSLucideIcon(name: "users", size: DSSize.iconSm).frame(width: DSSize.iconMd, height: DSSize.iconMd)
                        .foregroundStyle(DSColor.textSecondary.color)
                    Text("People").dsText(.footnote).foregroundStyle((hover ? DSColor.textPrimary : .textSecondary).color)
                }.padding(.horizontal, DSSpace.s075).frame(height: DSDocumentMetrics.crumbHeight)
                    .background(hover ? DSColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.item))
                    .contentShape(RoundedRectangle(cornerRadius: DSRadius.item))
            }.buttonStyle(.plain).dsHover($hover)
                .accessibilityLabel("People").accessibilityHint("Back to the list")
                .dsShellMeasurement("breadcrumb-people")
            DSIconView(icon: .chevronRight, size: DSSize.iconSm).foregroundStyle(DSColor.textTertiary.color)
                .frame(width: DSSize.iconMd, height: DSSize.iconMd)
            HStack(spacing: DSSpace.s075) {
                DSPersonAvatar(person: person, size: DSPeopleMetrics.crumbAvatar)
                Text(person.displayName).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color).lineLimit(1)
            }.padding(.horizontal, DSSpace.s075).frame(height: DSDocumentMetrics.crumbHeight)
                .accessibilityElement(children: .combine)
                .dsShellMeasurement("breadcrumb-person")
        }
    }
}

/// Person page top bar: crumbs, then the panel toggle. With the sidebar collapsed it leaves
/// room for the window's traffic lights and toolbar controls, as the Meetings toolbar does.
struct DSPersonTopBar: View {
    let person: Person
    var collapsed = false
    var fullScreen = false
    var back: () -> Void = {}
    @AppStorage(DSNoteSidebarMetrics.storageKey) private var sidebarVisible = true
    var body: some View {
        DSPageBar(id: "person-top-bar", collapsed: collapsed, fullScreen: fullScreen) {
            DSPeopleBreadcrumb(person: person, back: back)
        } trailing: {
            DSNoteSidebarToggle(visible: $sidebarVisible, subject: "details")
        }
    }
}

/// How a participants list opens a person page; set by the window, absent in previews.
/// Equal by `revision`: the closures are rebuilt on every MeetView update, and an
/// environment value SwiftUI can't compare redraws every row that reads it.
struct DSParticipantLink: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.revision == rhs.revision }
    /// People linked to the meeting card through `meetingPeople`; empty keeps the calendar names.
    let participants: (UUID) -> [Person]
    var directory: (any PeopleStore)? = nil
    /// Changes with every People change. The closures capture the same model, so without it
    /// SwiftUI sees an equal environment value and feed rows keep a renamed person's old name.
    var revision = 0
    let open: (Person) -> Void
    /// Feed row avatars: the card's linked people by id, else its calendar names.
    func avatars(card: UUID, names: [String]) -> (names: [String], people: [Person?]) {
        PersonAvatarMatch.avatars(names: names, linked: participants(card))
    }
}
private struct DSParticipantLinkKey: EnvironmentKey { static let defaultValue: DSParticipantLink? = nil }
extension EnvironmentValues {
    var dsParticipantLink: DSParticipantLink? {
        get { self[DSParticipantLinkKey.self] }
        set { self[DSParticipantLinkKey.self] = newValue }
    }
}
