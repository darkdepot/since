import AppKit
import CoreText

/// Absolute heading metrics. Nil fields retain the 0.15.0 rendering behavior.
public struct HeadingTypography: Sendable, Equatable {
    public var fontSize: CGFloat?
    public var fontWeight: NSFont.Weight?
    public var lineHeight: CGFloat?
    public var tracking: CGFloat?
    public var topSpacing: CGFloat?
    public var bottomSpacing: CGFloat?
    public var foregroundColor: NSColor?
    public init(fontSize: CGFloat? = nil, fontWeight: NSFont.Weight? = nil, lineHeight: CGFloat? = nil,
                tracking: CGFloat? = nil, topSpacing: CGFloat? = nil, bottomSpacing: CGFloat? = nil,
                foregroundColor: NSColor? = nil) {
        self.fontSize = fontSize; self.fontWeight = fontWeight; self.lineHeight = lineHeight
        self.tracking = tracking; self.topSpacing = topSpacing; self.bottomSpacing = bottomSpacing
        self.foregroundColor = foregroundColor
    }
}

/// Appearance of the engine's existing GFM table renderer. Optional colors retain
/// upstream theme-derived colors. Numeric columns are explicitly right-aligned
/// GFM columns; this option does not guess a column's meaning from its contents.
public struct TableStyle: Sendable, Equatable {
    /// Keep short displayed values together, including spaces inside numbers.
    public var nonWrappingCharacterLimit: Int? = nil
    /// Expand short tables to the reading column. False retains natural widths.
    public var fillsAvailableWidth = false
    public var cellHorizontalPadding: CGFloat = 12
    public var cellVerticalPadding: CGFloat = 6
    public var tracking: CGFloat? = nil
    public var spacingBefore: CGFloat? = nil
    public var spacingAfter: CGFloat? = nil
    public var strongWeight: CGFloat? = nil
    public var strongTextColor: NSColor? = nil
    public var codeFont: NSFont? = nil
    public var italicObliqueness: CGFloat? = nil
    public var bodyFill: NSColor?
    public var borderColor: NSColor?
    public var borderWidth: CGFloat
    public var cornerRadius: CGFloat
    public var headerFill: NSColor?
    public var headerTextColor: NSColor?
    public var headerFontWeight: NSFont.Weight?
    public var headerRuleColor: NSColor?
    public var rowRuleColor: NSColor?
    public var columnRuleColor: NSColor?
    public var tabularDigitsInRightAlignedColumns: Bool
    /// 1 retains upstream table code sizing; embedders can share document code tokens.
    public var inlineCodeFontSizeScale: CGFloat
    public init(bodyFill: NSColor? = nil, borderColor: NSColor? = nil, borderWidth: CGFloat = 1,
                cornerRadius: CGFloat = 0, headerFill: NSColor? = nil, headerTextColor: NSColor? = nil,
                headerFontWeight: NSFont.Weight? = nil, headerRuleColor: NSColor? = nil,
                rowRuleColor: NSColor? = nil, columnRuleColor: NSColor? = nil,
                tabularDigitsInRightAlignedColumns: Bool = false, inlineCodeFontSizeScale: CGFloat = 1) {
        self.bodyFill = bodyFill; self.borderColor = borderColor; self.borderWidth = borderWidth
        self.cornerRadius = cornerRadius; self.headerFill = headerFill; self.headerTextColor = headerTextColor
        self.headerFontWeight = headerFontWeight; self.headerRuleColor = headerRuleColor
        self.rowRuleColor = rowRuleColor; self.columnRuleColor = columnRuleColor
        self.tabularDigitsInRightAlignedColumns = tabularDigitsInRightAlignedColumns
        self.inlineCodeFontSizeScale = inlineCodeFontSizeScale
    }
    public static let `default` = TableStyle()
}

// Preserve the family while selecting an explicit weight. Nil settings never
// call this helper, so upstream bold/regular selection remains unchanged.
func documentFont(_ font: NSFont, weight: NSFont.Weight) -> NSFont {
    DocumentFontCache.font(font, weight: weight.rawValue, kind: 2) { uncachedDocumentFont(font, weight: weight) }
}

private func uncachedDocumentFont(_ font: NSFont, weight: NSFont.Weight) -> NSFont {
    var attributes = font.fontDescriptor.fontAttributes
    // A PostScript name pins the original face and makes AppKit ignore weight.
    // Match the family instead so variable fonts and named weights both work.
    attributes.removeValue(forKey: .name)
    attributes[.family] = font.familyName
    var traits = attributes[.traits] as? [NSFontDescriptor.TraitKey: Any] ?? [:]
    traits[.weight] = weight.rawValue
    attributes[.traits] = traits
    return NSFont(descriptor: NSFontDescriptor(fontAttributes: attributes), size: font.pointSize) ?? font
}

/// Opt-in caption for a fenced block's language; nil on CodeBlockStyle preserves upstream rendering.
public struct CodeLanguageLabelStyle: Sendable, Equatable {
    public var lineHeight: CGFloat? = nil
    public var tracking: CGFloat = 0
    public var font: NSFont
    public var foregroundColor: NSColor
    public init(font: NSFont, foregroundColor: NSColor) {
        self.font = font; self.foregroundColor = foregroundColor
    }
}

/// Set a variable font's weight without asking AppKit for the symbolic 700 face.
/// Families without a wght axis retain their native bold face.
func documentStrongFont(_ font: NSFont, weight: CGFloat?) -> NSFont {
    // Local optimization: the styler asks for the same few strong faces once per bold span;
    // building each through Core Text dominated the styling of a 1 MB note.
    DocumentFontCache.font(font, weight: weight, kind: 0) {
        if let weight, let variable = documentVariableWeightFont(font, weight: weight) { return variable }
        return NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.bold)), size: font.pointSize) ?? font
    }
}

/// Memo for derived document fonts. A font and its parameters always
/// derive the same face, so a hit is exact; the table is small and bounded.
/// Entries are bucketed by a precomputed integer hash rather than keyed on
/// `NSFont` directly, so a font whose `hash` disagrees with `isEqual` only
/// misses the cache instead of trapping during `Dictionary` growth.
enum DocumentFontCache {
    struct Key: Equatable {
        let kind: Int
        let weight: CGFloat?
        let font: NSFont

        var bucketHash: Int {
            var hasher = Hasher()
            hasher.combine(kind)
            hasher.combine(weight)
            hasher.combine(font)
            return hasher.finalize()
        }
    }

    final class Storage<K: Equatable, V>: @unchecked Sendable {
        private struct Entry {
            let key: K
            var value: V
        }

        private let lock = NSLock()
        private var buckets: [Int: [Entry]] = [:]
        private var entryCount = 0
        let limit: Int

        init(limit: Int = 512) {
            self.limit = limit
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return entryCount
        }

        func value(for key: K, hash: Int, make: () -> V) -> V {
            lock.lock()
            if let entries = buckets[hash] {
                for entry in entries where entry.key == key {
                    lock.unlock()
                    return entry.value
                }
            }
            lock.unlock()

            let made = make()
            guard limit > 0 else { return made }

            lock.lock()
            if let index = buckets.index(forKey: hash),
               let existing = buckets.values[index].firstIndex(where: { $0.key == key }) {
                buckets.values[index][existing].value = made
            } else {
                if entryCount >= limit {
                    buckets.removeAll(keepingCapacity: true)
                    entryCount = 0
                }
                buckets[hash, default: []].append(Entry(key: key, value: made))
                entryCount += 1
            }
            lock.unlock()
            return made
        }
    }

    private static let storage = Storage<Key, NSFont?>(limit: 512)

    static var count: Int { storage.count }

    static func optionalFont(_ font: NSFont, weight: CGFloat?, kind: Int, make: () -> NSFont?) -> NSFont? {
        let key = Key(kind: kind, weight: weight, font: font)
        return storage.value(for: key, hash: key.bucketHash, make: make)
    }

    static func font(_ font: NSFont, weight: CGFloat?, kind: Int, make: () -> NSFont) -> NSFont {
        optionalFont(font, weight: weight, kind: kind, make: { Optional(make()) }) ?? font
    }
}

/// A weight-axis setter has no symbolic-trait fallback. A static resolved face
/// must keep its own traits when an inherited variable weight cannot apply.
func documentVariableWeightFont(_ font: NSFont, weight: CGFloat) -> NSFont? {
    DocumentFontCache.optionalFont(font, weight: weight, kind: 1) { uncachedVariableWeightFont(font, weight: weight) }
}

private func uncachedVariableWeightFont(_ font: NSFont, weight: CGFloat) -> NSFont? {
    guard let axes = CTFontCopyVariationAxes(font) as? [[CFString: Any]],
          axes.contains(where: { ($0[kCTFontVariationAxisIdentifierKey] as? NSNumber)?.uint32Value == 0x77676874 }) else { return nil }
    var variations = CTFontCopyVariation(font) as? [NSNumber: NSNumber] ?? [:]
    variations[NSNumber(value: UInt32(0x77676874))] = NSNumber(value: Double(weight))
    var matrix = CTFontGetMatrix(font)
    let descriptor = CTFontDescriptorCreateCopyWithAttributes(CTFontCopyFontDescriptor(font),
        [kCTFontVariationAttribute: variations] as CFDictionary)
    return CTFontCreateWithFontDescriptor(descriptor, font.pointSize, &matrix) as NSFont
}

/// Absolute metrics for an inactive fenced code card.
public struct CodeBlockCardStyle: Sendable, Equatable {
    public var cornerRadius: CGFloat
    public var borderWidth: CGFloat
    public var borderColor: NSColor
    public var horizontalPadding: CGFloat
    public var labelTop: CGFloat
    public var labelGap: CGFloat
    public var plainTop: CGFloat
    public var bottom: CGFloat
    public var lineHeight: CGFloat
    public var spacingAfter: CGFloat
    public init(cornerRadius: CGFloat, borderWidth: CGFloat, borderColor: NSColor,
                horizontalPadding: CGFloat, labelTop: CGFloat, labelGap: CGFloat,
                plainTop: CGFloat, bottom: CGFloat, lineHeight: CGFloat, spacingAfter: CGFloat) {
        self.cornerRadius = cornerRadius; self.borderWidth = borderWidth; self.borderColor = borderColor
        self.horizontalPadding = horizontalPadding; self.labelTop = labelTop; self.labelGap = labelGap
        self.plainTop = plainTop; self.bottom = bottom; self.lineHeight = lineHeight; self.spacingAfter = spacingAfter
    }
}
