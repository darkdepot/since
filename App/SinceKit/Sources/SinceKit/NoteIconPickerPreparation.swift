import Foundation
import Combine

struct IconPickerSection<Item: Identifiable & Sendable>: Identifiable, Sendable {
    let id: String
    let title: String?
    let items: [Item]
}

/// Owns cancellable picker work; rendering only reads the prepared snapshot.
@MainActor final class NoteIconPickerPreparation: ObservableObject {
    struct SearchResults: Sendable {
        let query: String
        let icons: [LucideIcon]
        let emojis: [CatalogEmoji]
        let iconHint: String
    }
    struct State: Sendable {
        let revision = UUID()
        let query: String
        let icons: [LucideIcon]
        let emojis: [CatalogEmoji]?
        let renderableEmojiIDs: Set<String>?
        let iconHint: String
        let iconSections: [IconPickerSection<LucideIcon>]
        let emojiSections: [IconPickerSection<CatalogEmoji>]?
    }
    typealias SearchSource = @Sendable (String) throws -> SearchResults
    typealias EmojiSource = @Sendable () throws -> Set<String>
    typealias AtlasSource = @Sendable () throws -> EmojiAtlas?
    typealias SnapshotSource = @Sendable (SearchResults, Set<String>?, [String], [String]) throws -> State

    private struct PreparedEmojis: Sendable {
        let ids: Set<String>
        let atlas: EmojiAtlas?
    }

    @Published private(set) var state: State
    private(set) var atlas: EmojiAtlas?
    private var matches: SearchResults?
    private var emojiIDs: Set<String>?
    private var recentIcons: [String] = [], recentEmojis: [String] = []
    private let searchSource: SearchSource
    private let emojiSource: EmojiSource
    private let atlasSource: AtlasSource
    private let snapshotSource: SnapshotSource
    private var searchTask: Task<SearchResults, Error>?
    private var emojiTask: Task<PreparedEmojis, Error>?
    private var snapshotTask: Task<State, Error>?
    private var searchGeneration: UUID?, emojiGeneration: UUID?, snapshotGeneration: UUID?
    // The initial icon snapshot is shared across picker openings; emoji work stays off-main.
    nonisolated private static let initialIconSections = sections(IconCatalog.shared.icons, group: { $0.category })
    nonisolated private static let iconsByName = Dictionary(uniqueKeysWithValues: IconCatalog.shared.icons.map { ($0.name, $0) })
    nonisolated private static let emojisByID = Dictionary(uniqueKeysWithValues: IconCatalog.shared.emojis.map { ($0.emoji, $0) })

    init(searchSource: @escaping SearchSource = { try NoteIconPickerPreparation.search($0) },
         emojiSource: @escaping EmojiSource = { try NoteIconPickerPreparation.pickerRenderableIDs() },
         atlasSource: @escaping AtlasSource = { EmojiAtlas.bundled() },
         snapshotSource: @escaping SnapshotSource = { try NoteIconPickerPreparation.snapshot($0, $1, $2, $3) }) {
        self.searchSource = searchSource; self.emojiSource = emojiSource; self.atlasSource = atlasSource; self.snapshotSource = snapshotSource
        matches = SearchResults(query: "", icons: IconCatalog.shared.icons, emojis: IconCatalog.shared.emojis,
                                iconHint: IconCatalog.defaultIconSearchHint)
        state = State(query: "", icons: IconCatalog.shared.icons, emojis: nil, renderableEmojiIDs: nil, iconHint: IconCatalog.defaultIconSearchHint,
                      iconSections: Self.initialIconSections, emojiSections: nil)
    }

    func updateQuery(_ query: String) async {
        guard !Task.isCancelled else { return }
        loadIfNeeded()
        searchTask?.cancel(); searchTask = nil
        let generation = UUID(); searchGeneration = generation
        guard matches?.query != query else {
            if state.query != query { await publish() }
            return
        }
        let source = searchSource
        let task = Task.detached(priority: .userInitiated) { try source(query) }
        searchTask = task
        let result = await withTaskCancellationHandler { try? await task.value } onCancel: { task.cancel() }
        guard searchGeneration == generation else { return }
        searchTask = nil
        guard !Task.isCancelled, let result else { return }
        matches = result
        await publish()
    }

    func updateRecents(icons: [String], emojis: [String]) async {
        guard !Task.isCancelled else { return }
        loadIfNeeded()
        guard icons != recentIcons || emojis != recentEmojis else { return }
        recentIcons = icons; recentEmojis = emojis
        await publish()
    }

    func prepareEmojis() async {
        guard !Task.isCancelled else { return }
        loadIfNeeded()
        guard emojiIDs == nil else {
            if state.renderableEmojiIDs == nil { await publish() }
            return
        }
        emojiTask?.cancel()
        let generation = UUID(); emojiGeneration = generation
        let source = emojiSource, atlasSource = atlasSource
        let task = Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                let ids = try source()
                try Task.checkCancellation()
                let atlas = try atlasSource()
                try Task.checkCancellation()
                return PreparedEmojis(ids: ids, atlas: atlas)
            }
        }
        emojiTask = task
        let result = await withTaskCancellationHandler { try? await task.value } onCancel: { task.cancel() }
        guard emojiGeneration == generation else { return }
        emojiTask = nil
        guard !Task.isCancelled, let result else { return }
        emojiIDs = result.ids
        atlas = result.atlas
        await publish()
    }

    func cancel() {
        searchTask?.cancel(); emojiTask?.cancel(); snapshotTask?.cancel()
        searchTask = nil; emojiTask = nil; snapshotTask = nil
        searchGeneration = nil; emojiGeneration = nil; snapshotGeneration = nil
        matches = nil; emojiIDs = nil; atlas = nil; recentIcons = []; recentEmojis = []
        state = State(query: "", icons: [], emojis: nil, renderableEmojiIDs: nil,
            iconHint: IconCatalog.defaultIconSearchHint, iconSections: [], emojiSections: nil)
    }

    private func loadIfNeeded() {
        guard matches == nil else { return }
        matches = SearchResults(query: "", icons: IconCatalog.shared.icons, emojis: IconCatalog.shared.emojis,
            iconHint: IconCatalog.defaultIconSearchHint)
        state = State(query: "", icons: IconCatalog.shared.icons, emojis: nil, renderableEmojiIDs: nil,
            iconHint: IconCatalog.defaultIconSearchHint, iconSections: Self.initialIconSections, emojiSections: nil)
    }

    private func publish() async {
        guard let matches else { return }
        snapshotTask?.cancel()
        let generation = UUID(); snapshotGeneration = generation
        let source = snapshotSource, ids = emojiIDs, icons = recentIcons, emojis = recentEmojis
        let task = Task.detached(priority: .userInitiated) { try source(matches, ids, icons, emojis) }
        snapshotTask = task
        let result = await withTaskCancellationHandler { try? await task.value } onCancel: { task.cancel() }
        guard snapshotGeneration == generation else { return }
        snapshotTask = nil
        guard !Task.isCancelled, let result else { return }
        state = result
    }

    nonisolated static func snapshot(_ matches: SearchResults, _ ids: Set<String>?,
                                     _ recentIcons: [String], _ recentEmojis: [String]) throws -> State {
        try Task.checkCancellation()
        let searching = !matches.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let emojis = matches.emojis.isEmpty ? [] : ids.map { ids in matches.emojis.filter { ids.contains($0.emoji) } }
        var iconSections = searching ? [IconPickerSection(id: "results", title: nil, items: matches.icons)]
            : sections(matches.icons, group: { $0.category })
        var emojiSections = emojis.map { values in
            searching ? [IconPickerSection(id: "results", title: nil, items: values)] : sections(values, group: { groupTitle($0.group) })
        }
        if !searching {
            let icons = recentIcons.compactMap { iconsByName[$0] }
            if !icons.isEmpty { iconSections.insert(.init(id: "recent", title: "Frequently used", items: icons), at: 0) }
            let emojis = recentEmojis.compactMap { emojisByID[$0] }.filter { ids?.contains($0.emoji) == true }
            if !emojis.isEmpty { emojiSections?.insert(.init(id: "recent", title: "Frequently used", items: emojis), at: 0) }
        }
        try Task.checkCancellation()
        return State(query: matches.query, icons: matches.icons, emojis: emojis, renderableEmojiIDs: ids,
                     iconHint: matches.iconHint, iconSections: iconSections, emojiSections: emojiSections)
    }

    nonisolated private static func sections<Item: Identifiable & Sendable>(_ values: [Item], group: (Item) -> String) -> [IconPickerSection<Item>] {
        var names: [String] = [], buckets: [[Item]] = [], positions: [String: Int] = [:]
        for value in values {
            let title = group(value)
            if let index = positions[title] { buckets[index].append(value) }
            else { positions[title] = names.count; names.append(title); buckets.append([value]) }
        }
        return names.indices.map { IconPickerSection(id: names[$0], title: names[$0], items: buckets[$0]) }
    }
    nonisolated private static func groupTitle(_ group: String) -> String {
        switch group {
        case "Smileys & Emotion", "People & Body": "Smileys & People"
        default: group
        }
    }
    nonisolated private static func search(_ query: String) throws -> SearchResults {
        let catalog = IconCatalog.shared
        try Task.checkCancellation()
        let icons = catalog.searchIcons(query)
        try Task.checkCancellation()
        let emojis = catalog.searchEmojis(query)
        try Task.checkCancellation()
        return SearchResults(query: query, icons: icons, emojis: emojis,
                             iconHint: icons.isEmpty ? catalog.iconSearchHint(for: emojis) : IconCatalog.defaultIconSearchHint)
    }
    nonisolated static func pickerRenderableIDs(
        atlasDirectory: URL? = Bundle.main.resourceURL?.appendingPathComponent(EmojiAtlasManifest.resourceDirectory),
        fallback: () throws -> Set<String> = { try renderableIDs() }
    ) throws -> Set<String> {
        try Task.checkCancellation()
        if let directory = atlasDirectory, let ids = EmojiAtlasManifest.renderableIDs(directory: directory) { return ids }
        return try fallback()
    }

    nonisolated static func renderableIDs(_ emojis: [String] = IconCatalog.shared.emojis.map(\.emoji),
                                         isRenderable: (String) -> Bool = EmojiGlyphs.isRenderable) throws -> Set<String> {
        var ids = Set<String>()
        for emoji in emojis {
            try Task.checkCancellation()
            if isRenderable(emoji) { ids.insert(emoji) }
        }
        try Task.checkCancellation()
        return ids
    }
}
