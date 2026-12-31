import AppKit
import SwiftUI
import CoreText

/// The built app paints an atlas image. CoreText is only the no-resource fallback.
@MainActor final class PreparedEmojiGlyph {
    let image: CGImage?
    private let sourceRect: CGRect?
    private let line: CTLine?
    private let origin: CGPoint
    private var fallbackLayerImage: CGImage?
    init(image: CGImage, sourceRect: CGRect? = nil) {
        self.image = image; self.sourceRect = sourceRect; line = nil; origin = .zero
    }
    init(_ emoji: String) {
        image = nil
        sourceRect = nil
        let font = CTFontCreateWithName("AppleColorEmoji" as CFString, MeetSize.iconLg, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: emoji,
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
        self.line = line
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        origin = CGPoint(x: (MeetIconPickerMetrics.cell - width) / 2,
                         y: (MeetIconPickerMetrics.cell - ascent - descent) / 2 + descent)
    }
    func draw(in context: CGContext) {
        context.saveGState()
        if let image {
            // Software snapshots still crop; the live layer path below shares
            // one atlas image and changes only its texture coordinates.
            let cropped = sourceRect.flatMap { image.cropping(to: $0) } ?? image
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: MeetIconPickerMetrics.cell, height: MeetIconPickerMetrics.cell))
        } else if let line {
            context.textMatrix = .identity; context.textPosition = origin
            CTLineDraw(line, context)
        }
        context.restoreGState()
    }
    func imageForLayer() -> CGImage? {
        if let image { return image }
        if let fallbackLayerImage { return fallbackLayerImage }
        let scale = CGFloat(EmojiAtlasManifest.scale), side = EmojiAtlasManifest.cellPixels
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale); draw(in: context)
        fallbackLayerImage = context.makeImage()
        return fallbackLayerImage
    }
    var contentsRect: CGRect {
        guard let image, let sourceRect else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        return CGRect(x: sourceRect.minX / CGFloat(image.width), y: sourceRect.minY / CGFloat(image.height),
            width: sourceRect.width / CGFloat(image.width), height: sourceRect.height / CGFloat(image.height))
    }
}

/// A hard-bounded cache owned by one open picker. No global images or font renderer.
@MainActor final class EmojiGlyphCache {
    let capacity: Int
    private var glyphs: [String: PreparedEmojiGlyph] = [:]
    private var order: [String] = []
    private(set) var preparationCount = 0
    private(set) var atlas: EmojiAtlas?
    private var loadedAtlas = false
    private let atlasSource: () -> EmojiAtlas?
    private let fallback: (String) -> PreparedEmojiGlyph
    var count: Int { glyphs.count }
    init(capacity: Int = 256, atlasSource: (() -> EmojiAtlas?)? = nil,
         fallback: ((String) -> PreparedEmojiGlyph)? = nil) {
        self.capacity = min(256, max(1, capacity))
        // Product rendering receives the decoded atlas from background preparation.
        self.atlasSource = atlasSource ?? { nil }
        self.fallback = fallback ?? { PreparedEmojiGlyph($0) }
    }
    func usePreparedAtlas(_ atlas: EmojiAtlas?) {
        guard !loadedAtlas || self.atlas !== atlas else { return }
        removeAll()
        self.atlas = atlas; loadedAtlas = true
    }
    private func loadAtlasIfNeeded() {
        guard !loadedAtlas else { return }
        loadedAtlas = true; atlas = atlasSource()
    }
    func canRender(_ emoji: String) -> Bool {
        loadAtlasIfNeeded()
        return atlas?.contains(emoji) ?? true
    }
    func glyph(for emoji: String) -> PreparedEmojiGlyph? {
        if let glyph = glyphs[emoji] { return glyph }
        loadAtlasIfNeeded()
        let glyph: PreparedEmojiGlyph
        if let atlas {
            // A new macOS emoji appears after the next app build, never as a live font draw.
            guard let rect = atlas.sourceRect(for: emoji) else { return nil }
            glyph = PreparedEmojiGlyph(image: atlas.image, sourceRect: rect)
        } else { glyph = fallback(emoji) }
        preparationCount += 1
        if order.count == capacity { glyphs.removeValue(forKey: order.removeFirst()) }
        glyphs[emoji] = glyph; order.append(emoji)
        return glyph
    }
    func removeAll() {
        glyphs.removeAll(keepingCapacity: false); order.removeAll(keepingCapacity: false)
        atlas = nil; loadedAtlas = false
    }
}

struct NativeIconCollection: NSViewRepresentable {
    private enum Content {
        case emojis([IconPickerSection<CatalogEmoji>], EmojiAtlas?, (CatalogEmoji) -> Void)
        case icons([IconPickerSection<LucideIcon>], NoteIconColor, (LucideIcon) -> Void)
    }
    private let content: Content
    let revision: UUID
    let currentIcon: String?
    init(sections: [IconPickerSection<CatalogEmoji>], revision: UUID, currentIcon: String?, atlas: EmojiAtlas? = nil,
         activate: @escaping (CatalogEmoji) -> Void) {
        content = .emojis(sections, atlas, activate); self.revision = revision; self.currentIcon = currentIcon
    }
    init(iconSections: [IconPickerSection<LucideIcon>], revision: UUID, currentIcon: String?, color: NoteIconColor,
         activate: @escaping (LucideIcon) -> Void) {
        content = .icons(iconSections, color, activate); self.revision = revision; self.currentIcon = currentIcon
    }

    func makeCoordinator() -> IconPickerCollectionController { IconPickerCollectionController() }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.makeScrollView() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? MeetIconPickerMetrics.width,
               height: min(proposal.height ?? MeetIconPickerMetrics.contentHeight, MeetIconPickerMetrics.contentHeight))
    }
    func updateNSView(_ view: NSScrollView, context: Context) {
        switch content {
        case let .emojis(sections, atlas, activate):
            context.coordinator.cache.usePreparedAtlas(atlas)
            context.coordinator.update(sections: sections, revision: revision, currentIcon: currentIcon, activate: activate)
        case let .icons(sections, color, activate):
            context.coordinator.updateIcons(sections: sections, revision: revision, currentIcon: currentIcon, color: color, activate: activate)
        }
    }
    static func dismantleNSView(_ view: NSScrollView, coordinator: IconPickerCollectionController) {
        coordinator.close()
        view.documentView = nil
    }
}

@MainActor final class IconPickerCollectionController: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
    let cache: EmojiGlyphCache
    let iconCache = LucideGlyphCache()
    // Created for an open view only. A retained SwiftUI coordinator must not
    // retain a closed collection's layout, reuse pool or layer backing stores.
    private(set) var collection: IconPickerCollection!
    private weak var scrollView: NSScrollView?
    private(set) var sections: [IconPickerSection<CatalogEmoji>] = []
    private(set) var iconSections: [IconPickerSection<LucideIcon>] = []
    private var layoutSections: [(title: String?, count: Int)] = []
    private var iconColor: NoteIconColor?
    private var activateIcon: ((LucideIcon) -> Void)?
    private(set) var reloadCount = 0
    private let cells = NSHashTable<IconPickerCellView>.weakObjects()
    private var revision: UUID?
    private var currentIcon: String?
    private var activate: ((CatalogEmoji) -> Void)?
    private var closeObserver: NSObjectProtocol?
    private weak var observedWindow: NSWindow?
    private static let itemID = NSUserInterfaceItemIdentifier("NoteIconCell")
    private static let headerID = NSUserInterfaceItemIdentifier("NoteIconHeader")

    init(cache: EmojiGlyphCache? = nil) { self.cache = cache ?? EmojiGlyphCache(); super.init() }
    func makeScrollView() -> NSScrollView {
        close()
        let collection = IconPickerCollection()
        self.collection = collection
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 28, height: 28)
        layout.minimumLineSpacing = 0; layout.minimumInteritemSpacing = 0
        layout.sectionHeadersPinToVisibleBounds = false
        collection.collectionViewLayout = layout
        collection.backgroundColors = [.clear]
        collection.isSelectable = true; collection.allowsMultipleSelection = false
        collection.register(IconPickerCollectionItem.self, forItemWithIdentifier: Self.itemID)
        collection.register(IconPickerSectionHeader.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
                            withIdentifier: Self.headerID)
        collection.dataSource = self; collection.delegate = self
        collection.activate = { [weak self] path in self?.activateItem(at: path) }
        collection.windowChanged = { [weak self] window in self?.observeClose(of: window) }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 412, height: 508))
        scroll.drawsBackground = false; scroll.contentView.drawsBackground = false
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        collection.frame = scroll.contentView.bounds
        collection.autoresizingMask = [.width]
        scroll.documentView = collection
        scrollView = scroll
        return scroll
    }
    func update(sections: [IconPickerSection<CatalogEmoji>], revision: UUID, currentIcon: String?,
                activate: @escaping (CatalogEmoji) -> Void) {
        guard let collection else { return }
        self.activate = activate
        let changed = self.revision != revision || iconColor != nil
        let selectionChanged = self.currentIcon != currentIcon
        if iconColor != nil {
            for cell in cells.allObjects { cell.clear() }
            iconCache.removeAll()
        }
        self.currentIcon = currentIcon
        iconColor = nil; activateIcon = nil; iconSections = []
        if changed {
            self.revision = revision
            self.sections = sections.map { section in
                IconPickerSection(id: section.id, title: section.title, items: section.items.filter { cache.canRender($0.emoji) })
            }.filter { !$0.items.isEmpty }
            layoutSections = self.sections.map { ($0.title, $0.items.count) }
            reload()
        } else if selectionChanged {
            for case let item as IconPickerCollectionItem in collection.visibleItems() {
                item.cell.current = item.cell.emoji.map { "emoji:\($0.emoji)" == currentIcon } ?? false
            }
        }
    }
    func updateIcons(sections: [IconPickerSection<LucideIcon>], revision: UUID, currentIcon: String?, color: NoteIconColor,
                     activate: @escaping (LucideIcon) -> Void) {
        guard let collection else { return }
        let changed = self.revision != revision || iconColor == nil
        if iconColor == nil {
            for cell in cells.allObjects { cell.clear() }
            cache.removeAll()
        }
        self.currentIcon = currentIcon; self.iconColor = color; activateIcon = activate
        self.activate = nil; self.sections = []
        if changed {
            self.revision = revision; iconSections = sections
            layoutSections = sections.map { ($0.title, $0.items.count) }
            reload()
        } else {
            for case let item as IconPickerCollectionItem in collection.visibleItems() {
                item.cell.current = item.cell.icon.map { currentIcon?.hasPrefix("lucide:\($0.name):") == true } ?? false
                item.cell.iconColor = color
            }
        }
    }
    private func reload() {
        guard let collection else { return }
        collection.cancelPendingPress(); collection.clearHover(); collection.selectionIndexPaths = []
        reloadCount += 1; collection.reloadData(); collection.scroll(.zero)
    }
    func numberOfSections(in collectionView: NSCollectionView) -> Int { layoutSections.count }
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { layoutSections[section].count }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: Self.itemID, for: indexPath) as! IconPickerCollectionItem
        configure(item, at: indexPath)
        return item
    }
    func configure(_ item: IconPickerCollectionItem, at path: IndexPath) {
        if let iconColor {
            guard let icon = icon(at: path), let glyph = iconCache.glyph(for: icon) else { item.cell.clear(); return }
            cells.add(item.cell)
            item.cell.configure(icon: icon, glyph: glyph, color: iconColor,
                current: currentIcon?.hasPrefix("lucide:\(icon.name):") == true) { [weak self] in self?.activateItem(at: path) }
            return
        }
        guard let emoji = emoji(at: path), let glyph = cache.glyph(for: emoji.emoji) else { item.cell.clear(); return }
        cells.add(item.cell)
        item.cell.configure(emoji: emoji, glyph: glyph, current: currentIcon == "emoji:\(emoji.emoji)") { [weak self] in
            self?.activateItem(at: path)
        }
    }
    func collectionView(_ collectionView: NSCollectionView, viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
                        at indexPath: IndexPath) -> NSView {
        let view = collectionView.makeSupplementaryView(ofKind: kind, withIdentifier: Self.headerID, for: indexPath) as! IconPickerSectionHeader
        view.configure(title: layoutSections[indexPath.section].title ?? "", top: indexPath.section == 0 ? 8 : 12)
        return view
    }
    func collectionView(_ collectionView: NSCollectionView, layout: NSCollectionViewLayout, referenceSizeForHeaderInSection section: Int) -> NSSize {
        NSSize(width: 412, height: layoutSections[section].title == nil ? 0 : section == 0 ? 32 : 36)
    }
    func collectionView(_ collectionView: NSCollectionView, layout: NSCollectionViewLayout, insetForSectionAt section: Int) -> NSEdgeInsets {
        NSEdgeInsets(top: layoutSections[section].title == nil ? 8 : 0, left: 10, bottom: section == layoutSections.count - 1 ? 8 : 0, right: 10)
    }
    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
                        forRepresentedObjectAt indexPath: IndexPath) { (item as? IconPickerCollectionItem)?.cell.clear() }
    func activateItem(at path: IndexPath) {
        if iconColor != nil { if let icon = icon(at: path) { activateIcon?(icon) } }
        else if let emoji = emoji(at: path) { activate?(emoji) }
    }
    private func icon(at path: IndexPath) -> LucideIcon? {
        guard iconSections.indices.contains(path.section), iconSections[path.section].items.indices.contains(path.item) else { return nil }
        return iconSections[path.section].items[path.item]
    }
    private func emoji(at path: IndexPath) -> CatalogEmoji? {
        guard sections.indices.contains(path.section), sections[path.section].items.indices.contains(path.item) else { return nil }
        return sections[path.section].items[path.item]
    }
    private func observeClose(of window: NSWindow?) {
        guard observedWindow !== window else { return }
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = nil; observedWindow = window
        if let window {
            closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.close() }
            }
        }
    }
    func close() {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }; closeObserver = nil; observedWindow = nil
        if let collection {
            collection.windowChanged = nil
            collection.cancelPendingPress(); collection.clearHover(); collection.stopTracking()
            collection.dataSource = nil; collection.prefetchDataSource = nil; collection.delegate = nil
            collection.activate = nil
            // Detach before destroying the backing hierarchy. No offscreen view
            // remains in a retained NSScrollView or coordinator after close.
            scrollView?.documentView = nil
            collection.collectionViewLayout = nil
            collection.removeFromSuperview()
            releaseBackingStores(of: collection)
            self.collection = nil
        }
        if let scrollView { releaseBackingStores(of: scrollView) }
        scrollView = nil
        for cell in cells.allObjects { cell.clear(); releaseBackingStores(of: cell) }; cells.removeAllObjects()
        sections = []; activate = nil; revision = nil; currentIcon = nil
        iconSections = []; layoutSections = []; iconColor = nil; activateIcon = nil
        cache.removeAll(); iconCache.removeAll()
    }

    private func releaseBackingStores(of view: NSView) {
        for child in view.subviews { releaseBackingStores(of: child) }
        view.layer?.removeAllAnimations(); view.layer?.contents = nil
        view.wantsLayer = false; view.layer = nil
    }
}

@MainActor final class IconPickerCollection: NSCollectionView {
    var activate: ((IndexPath) -> Void)?
    var windowChanged: ((NSWindow?) -> Void)?
    private var hoverArea: NSTrackingArea?
    private weak var hoveredCell: IconPickerCellView?
    private var pressedPath: IndexPath?
    override var isFlipped: Bool { true }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window?.acceptsMouseMovedEvents = true; windowChanged?(window) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas(); stopTracking()
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
                                  owner: self, userInfo: ["meetEmojiHover": true])
        addTrackingArea(area); hoverArea = area
    }
    func stopTracking() { if let hoverArea { removeTrackingArea(hoverArea) }; hoverArea = nil }
    func cancelPendingPress() { pressedPath = nil }
    func clearHover() { hoveredCell?.hovered = false; hoveredCell = nil }
    override func mouseMoved(with event: NSEvent) {
        let path = indexPathForItem(at: convert(event.locationInWindow, from: nil))
        let cell = path.flatMap { (item(at: $0) as? IconPickerCollectionItem)?.cell }
        if hoveredCell !== cell { clearHover(); hoveredCell = cell; cell?.hovered = true }
    }
    override func mouseExited(with event: NSEvent) { clearHover() }
    override func mouseDown(with event: NSEvent) {
        pressedPath = indexPathForItem(at: convert(event.locationInWindow, from: nil))
        if let pressedPath { selectionIndexPaths = [pressedPath] }
        window?.makeFirstResponder(self)
    }
    override func mouseUp(with event: NSEvent) {
        let path = indexPathForItem(at: convert(event.locationInWindow, from: nil))
        if let path, path == pressedPath { activate?(path) }
        pressedPath = nil

    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 49, let path = selectionIndexPaths.first { activate?(path) }
        else { super.keyDown(with: event) }
    }
}

@MainActor final class IconPickerCollectionItem: NSCollectionViewItem {
    var cell: IconPickerCellView { view as! IconPickerCellView }
    override func loadView() { view = IconPickerCellView(frame: NSRect(x: 0, y: 0, width: 28, height: 28)) }
    override func prepareForReuse() { super.prepareForReuse(); cell.clear() }
    override var isSelected: Bool { didSet { cell.keyboardSelected = isSelected } }
}

@MainActor final class IconPickerCellView: NSView {
    private(set) var glyph: PreparedEmojiGlyph?
    private(set) var emoji: CatalogEmoji?
    private(set) var icon: LucideIcon?
    private(set) var iconGlyph: PreparedLucideGlyph?
    var iconColor: NoteIconColor = .gray { didSet { if oldValue != iconColor { needsDisplay = true } } }
    private var press: (() -> Void)?
    var current = false { didSet { if oldValue != current { needsDisplay = true; setAccessibilitySelected(current) } } }
    var hovered = false { didSet { if oldValue != hovered { needsDisplay = true } } }
    var keyboardSelected = false { didSet { if oldValue != keyboardSelected { needsDisplay = true } } }
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance(); needsDisplay = true
    }
    override func updateLayer() {
        guard let layer else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.cornerRadius = 6
            layer.backgroundColor = current || hovered || keyboardSelected ? NSColor(MeetColor.bgActive.color).cgColor : NSColor.clear.cgColor
            layer.contentsGravity = .resize
            layer.contentsScale = CGFloat(EmojiAtlasManifest.scale)
            layer.contentsRect = glyph?.contentsRect ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            // The atlas is already rasterized. Reuse it directly instead
            // of allocating a second NSView backing bitmap on every scroll.
            if let glyph { layer.contents = glyph.imageForLayer() }
            else if let iconGlyph { layer.contents = iconGlyph.imageForLayer(color: NSColor(iconColor.color)) }
            else { layer.contents = nil }
        }
    }
    func configure(emoji: CatalogEmoji, glyph: PreparedEmojiGlyph, current: Bool, press: @escaping () -> Void) {
        icon = nil; iconGlyph = nil
        self.emoji = emoji; self.glyph = glyph; self.current = current; self.press = press
        setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel(emoji.englishName)
        needsDisplay = true
    }
    func configure(icon: LucideIcon, glyph: PreparedLucideGlyph, color: NoteIconColor, current: Bool, press: @escaping () -> Void) {
        emoji = nil; self.glyph = nil
        self.icon = icon; iconGlyph = glyph; iconColor = color; self.current = current; self.press = press
        setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel(icon.name)
        needsDisplay = true
    }
    func clear() {
        glyph = nil; emoji = nil; icon = nil; iconGlyph = nil; press = nil
        layer?.contents = nil
        current = false; hovered = false; keyboardSelected = false
        setAccessibilityLabel(nil); setAccessibilityElement(false)
    }
    override func accessibilityPerformPress() -> Bool { guard let press else { return false }; press(); return true }
    override func draw(_ dirtyRect: NSRect) {
        if current || hovered || keyboardSelected {
            NSColor(MeetColor.bgActive.color).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        if let context = NSGraphicsContext.current?.cgContext {
            context.saveGState(); context.translateBy(x: 0, y: bounds.height); context.scaleBy(x: 1, y: -1)
            glyph?.draw(in: context)
            iconGlyph?.draw(in: context, color: NSColor(iconColor.color))
            context.restoreGState()
        }
    }
}

@MainActor final class IconPickerSectionHeader: NSView {
    private var text = NSAttributedString()
    private var top: CGFloat = 8
    override var isFlipped: Bool { true }
    func configure(title: String, top: CGFloat) {
        self.top = top
        let paragraph = NSMutableParagraphStyle(); paragraph.minimumLineHeight = 20; paragraph.maximumLineHeight = 20
        text = NSAttributedString(string: title, attributes: [.font: MeetTypography.font(size: 14, weight: MeetWeight.regular) as NSFont,
            .foregroundColor: NSColor(MeetColor.textSecondary.color), .kern: MeetType.footnote.tracking, .paragraphStyle: paragraph])
        setAccessibilityElement(true); setAccessibilityRole(.staticText); setAccessibilityLabel(title)
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) { text.draw(in: NSRect(x: 14, y: top, width: max(0, bounds.width - 28), height: 20)) }
}
