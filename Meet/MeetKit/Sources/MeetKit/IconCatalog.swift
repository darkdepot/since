import Foundation

public struct LucideIcon: Decodable, Equatable, Sendable, Identifiable {
    public let name: String
    public let category: String
    public let tags: [String]
    public var id: String { name }
    public var assetName: String { "lucide-\(name)" }
}

public struct CatalogEmoji: Decodable, Equatable, Sendable, Identifiable {
    public let emoji: String
    public let group: String
    public let englishName: String
    public let englishWords: [String]
    public let russianName: String
    public let russianWords: [String]
    public var id: String { emoji }
    public init(from decoder: Decoder) throws {
        var row = try decoder.unkeyedContainer()
        emoji = try row.decode(String.self); group = try row.decode(String.self)
        englishName = try row.decode(String.self); englishWords = try row.decode([String].self)
        russianName = try row.decode(String.self); russianWords = try row.decode([String].self)
    }
}

/// The picker and agent share pinned data, independently of the OS emoji version.
public struct IconCatalog: Sendable {
    public static let shared = IconCatalog()
    public let icons: [LucideIcon]
    public let emojis: [CatalogEmoji]
    public let validEmojis: [String]
    private let iconNames: Set<String>
    private let fullEmoji: [String: String]

    private init() {
        // These resources are generated and verified together; a missing resource
        // is a packaging defect, never a reason to silently reject valid input.
        func data(_ name: String, _ ext: String) -> Data {
            try! Data(contentsOf: Bundle.module.url(forResource: name, withExtension: ext)!)
        }
        icons = try! JSONDecoder().decode([LucideIcon].self, from: data("lucide-icons", "json"))
        emojis = try! JSONDecoder().decode([CatalogEmoji].self, from: data("emoji", "json"))
        validEmojis = String(decoding: data("emoji-valid", "txt"), as: UTF8.self).split(separator: "\n").map(String.init)
        iconNames = Set(icons.map(\.name))
        fullEmoji = Dictionary(validEmojis.map { (Self.normalizedEmoji($0), $0) }, uniquingKeysWith: { first, _ in first })
    }
    public func containsIcon(_ name: String) -> Bool { iconNames.contains(name) }
    /// Returns the fully qualified form, including FE0F, or nil. Plain digits,
    /// letters and multiple clusters never become emoji through normalization.
    public func validatedEmoji(_ value: String) -> String? {
        guard value.count == 1 else { return nil }
        return fullEmoji[Self.normalizedEmoji(value)]
    }
    private static func normalizedEmoji(_ value: String) -> String {
        String(String.UnicodeScalarView(value.unicodeScalars.filter { $0.value != 0xFE0F }))
    }
    private static func words(_ value: String) -> [String] {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "ё", with: "е").split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
    /// The same four tiers serve both catalogs; each bucket retains catalog order.
    private static func ranked<Entry>(_ entries: [Entry], query: String,
                                      names: (Entry) -> [String], keywords: (Entry) -> [String]) -> [Entry] {
        let tokens = words(query)
        guard !tokens.isEmpty else {
            return query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? entries : []
        }
        var tiers = [[Entry]](repeating: [], count: 4)
        for entry in entries {
            let labels = names(entry).map(words), tags = keywords(entry).map(words)
            let nameWords = labels.flatMap { $0 }, allWords = nameWords + tags.flatMap { $0 }
            let tier: Int
            if labels.contains(tokens) { tier = 0 }
            else if tags.contains(tokens) { tier = 1 }
            else if tokens.allSatisfy({ nameWords.contains($0) }) { tier = 2 }
            else if tokens.allSatisfy({ token in allWords.contains { $0.hasPrefix(token) } }) { tier = 3 }
            else { continue }
            tiers[tier].append(entry)
        }
        return tiers.flatMap { $0 }
    }
    public func searchEmojis(_ query: String) -> [CatalogEmoji] {
        Self.ranked(emojis, query: query, names: { [$0.englishName, $0.russianName] }, keywords: { $0.englishWords + $0.russianWords })
    }
    public func searchIcons(_ query: String) -> [LucideIcon] {
        Self.ranked(icons, query: query, names: { [$0.name] }, keywords: { $0.tags })
    }
    /// Offer only a catalog-backed English name, never an unrelated fixed example.
    static let defaultIconSearchHint = "Icon names are in English."
    func iconSearchHint(_ query: String) -> String {
        iconSearchHint(for: searchEmojis(query))
    }
    func iconSearchHint(for matches: [CatalogEmoji]) -> String {
        let example = matches.lazy.flatMap { [$0.englishName] + $0.englishWords }.first { containsIcon($0) }
        return example.map { "Icon names are in English. Try “\($0)”." } ?? Self.defaultIconSearchHint
    }
    public func nearestIconNames(_ query: String, limit: Int = 8) -> [String] {
        let text = Self.words(query).joined(separator: " ")
        guard !text.isEmpty else { return [] }
        let exact = Set(searchIcons(query).map(\.name))
        let ranked: [(name: String, score: Int)] = icons.map { icon in
            let labels = [icon.name] + icon.tags
            let terms = labels + Self.words(labels.joined(separator: " "))
            let distance = terms.map { Self.distance(text, $0) }.min() ?? text.count
            return (name: icon.name, score: exact.contains(icon.name) ? -1 : distance)
        }
        return ranked.sorted { $0.score == $1.score ? $0.name < $1.name : $0.score < $1.score }
            .prefix(max(0, min(8, limit))).map(\.name)
    }
    private static func distance(_ a: String, _ b: String) -> Int {
        let target = Array(b)
        var previous = Array(0...target.count)
        for (i, letter) in a.enumerated() {
            var next = [i + 1]
            for (j, other) in target.enumerated() {
                next.append(min(next[j] + 1, previous[j + 1] + 1, previous[j] + (letter == other ? 0 : 1)))
            }
            previous = next
        }
        return previous[target.count]
    }
}

/// Parsed intent keeps omitted fields distinct from clears, and rejects null.
struct MeetingCardUpdate: Sendable {
    let meeting: String
    let date: String?
    let title: String?
    let description: String?
    let icon: CardIcon?
    /// Spaces: a space id or exact name; "" or none moves the card to the Inbox.
    let space: String?
    /// Spaces: a suggested space (id or name) with a short reason; the card stays in the Inbox.
    let proposeSpace: String?
    let proposeReason: String?
    var hasProfileFields: Bool { title != nil || description != nil || icon != nil }
    init(_ args: [String: Any], isEmojiRenderable: (String) -> Bool = EmojiGlyphs.isRenderable) throws {
        func string(_ key: String) throws -> String? {
            guard let value = args[key] else { return nil }
            guard let text = value as? String else { throw MeetReadError.invalid("Pass \(key) as a string; null is invalid.") }
            return text
        }
        guard let reference = try string("meeting"), !reference.isEmpty else { throw MeetReadError.invalid("Pass meeting: an id or exact meeting title.") }
        meeting = reference; date = try string("date")
        title = try string("title"); description = try string("description")
        if let title { _ = try CardTextLimit.validate(title, field: "title") }
        if let description { _ = try CardTextLimit.validate(description, field: "description") }
        let rawIcon = try string("icon"), rawColor = try string("iconColor")
        space = try string("space"); proposeSpace = try string("proposeSpace"); proposeReason = try string("proposeReason")
        guard title != nil || description != nil || rawIcon != nil || rawColor != nil || space != nil || proposeSpace != nil else {
            throw MeetReadError.invalid("Pass at least one field to change: title, description, icon, iconColor, space or proposeSpace.")
        }
        guard space == nil || proposeSpace == nil else { throw MeetReadError.invalid("Pass space or proposeSpace, not both.") }
        guard (proposeSpace == nil) == (proposeReason == nil) else { throw MeetReadError.invalid("Pass proposeSpace and proposeReason together.") }
        if let proposeSpace, proposeSpace.trimmingCharacters(in: .whitespaces).isEmpty { throw MeetReadError.invalid("Pass proposeSpace: a space id or name.") }
        if let proposeReason {
            let reason = proposeReason.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !reason.isEmpty, proposeReason.rangeOfCharacter(from: .newlines) == nil, reason.count <= SpaceFieldLimit.reason else {
                throw MeetReadError.invalid("proposeReason must be one line of at most \(SpaceFieldLimit.reason) characters.")
            }
        }
        // `iconColor` alone recolors the meeting's current Lucide icon.
        icon = try Self.icon(rawIcon, color: rawColor, recolor: true, isEmojiRenderable: isEmojiRenderable)
    }
    /// Shared by update_meeting and save_document: nil without icon, `.clear` for an empty icon.
    /// `recolor`: iconColor without icon recolors the current Lucide icon (update_meeting);
    /// otherwise iconColor needs icon. The color value is checked first.
    static func icon(_ rawIcon: String?, color rawColor: String?, recolor: Bool = false,
                     isEmojiRenderable: (String) -> Bool = EmojiGlyphs.isRenderable) throws -> CardIcon? {
        let color = try rawColor.map { value -> NoteIconColor in
            guard let color = NoteIconColor(rawValue: value) else {
                throw MeetReadError.invalid("Unknown iconColor \(value). Colors: \(NoteTileColor.allCases.map(\.rawValue).joined(separator: ", ")), or a hex value like #12ab34.")
            }
            return color
        }
        if let color, rawIcon == nil {
            guard recolor else { throw MeetReadError.invalid("Pass iconColor together with icon, a Lucide icon name.") }
            return .recolorLucide(color)
        }
        let icon: CardIcon?
        if let rawIcon {
            if rawIcon.isEmpty {
                guard rawColor == nil else { throw MeetReadError.invalid("Pass iconColor only with a Lucide icon name, not with an empty icon.") }
                icon = .clear
            } else if IconCatalog.shared.containsIcon(rawIcon) {
                icon = .lucide(rawIcon, color: color)
            } else if let emoji = IconCatalog.shared.validatedEmoji(rawIcon) {
                guard rawColor == nil else { throw MeetReadError.invalid("An emoji takes no iconColor: pass iconColor only with a Lucide icon.") }
                guard isEmojiRenderable(emoji) else { throw MeetReadError.invalid("This emoji can't be drawn on this Mac. Pass another emoji or a Lucide icon name.") }
                icon = .emoji(emoji)
            } else if rawIcon.first?.isLetter == true,
                      rawIcon.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }) {
                let nearest = IconCatalog.shared.nearestIconNames(rawIcon)
                throw MeetReadError.invalid("Unknown icon \(rawIcon). Closest names: \(nearest.joined(separator: ", ")). Pass a Lucide name or one emoji.")
            } else {
                throw MeetReadError.invalid("icon must be a Lucide name or exactly one RGI emoji; single digits and several emoji are not allowed.")
            }
        } else {
            icon = nil
        }
        return icon
    }
}
