import AppKit

/// Optional layout for a display-only extension block. The parser owns all
/// ranges; the extension supplies values within its own fenced block only.
public struct MarkdownBlockPresentation: @unchecked Sendable {
    public var font: NSFont
    public var foregroundColor: NSColor
    public var lineHeight: CGFloat
    public var tracking: CGFloat
    public var spacingAfter: CGFloat
    public var label: MarkdownBlockLabel?
    public var rule: MarkdownBlockRule?
    public var placeholder: MarkdownBlockPlaceholder?
    public var trailingImage: NSImage?
    public var trailingImageSize: CGFloat

    public init(font: NSFont, foregroundColor: NSColor, lineHeight: CGFloat,
                tracking: CGFloat, spacingAfter: CGFloat, label: MarkdownBlockLabel? = nil,
                rule: MarkdownBlockRule? = nil, placeholder: MarkdownBlockPlaceholder? = nil,
                trailingImage: NSImage? = nil, trailingImageSize: CGFloat = 0) {
        self.font = font; self.foregroundColor = foregroundColor; self.lineHeight = lineHeight
        self.tracking = tracking; self.spacingAfter = spacingAfter; self.label = label
        self.rule = rule; self.placeholder = placeholder
        self.trailingImage = trailingImage; self.trailingImageSize = trailingImageSize
    }
}

public struct MarkdownBlockLabel: @unchecked Sendable {
    public var text: String
    public var font: NSFont
    public var color: NSColor
    public var lineHeight: CGFloat
    public var columnWidth: CGFloat
    public var tracking: CGFloat
    public init(text: String, font: NSFont, color: NSColor, lineHeight: CGFloat, columnWidth: CGFloat, tracking: CGFloat = 0) {
        self.text = text; self.font = font; self.color = color
        self.lineHeight = lineHeight; self.columnWidth = columnWidth; self.tracking = tracking
    }
}

public struct MarkdownBlockRule: @unchecked Sendable {
    public var color: NSColor
    public var thickness: CGFloat
    public var spacingBefore: CGFloat
    public var spacingAfter: CGFloat
    public init(color: NSColor, thickness: CGFloat, spacingBefore: CGFloat, spacingAfter: CGFloat) {
        self.color = color; self.thickness = thickness
        self.spacingBefore = spacingBefore; self.spacingAfter = spacingAfter
    }
}

public struct MarkdownBlockPlaceholder: @unchecked Sendable {
    public var height: CGFloat
    public var fillColor: NSColor
    public var borderColor: NSColor
    public var borderWidth: CGFloat
    public var cornerRadius: CGFloat
    public var icon: NSImage?
    public var iconSize: CGFloat
    public var iconColor: NSColor
    public var captionGap: CGFloat
    public var link: String
    public init(height: CGFloat, fillColor: NSColor, borderColor: NSColor, borderWidth: CGFloat,
                cornerRadius: CGFloat, icon: NSImage?, iconSize: CGFloat, iconColor: NSColor,
                captionGap: CGFloat, link: String) {
        self.height = height; self.fillColor = fillColor; self.borderColor = borderColor
        self.borderWidth = borderWidth; self.cornerRadius = cornerRadius
        self.icon = icon.map { source in
            let tinted = NSImage(size: CGSize(width: iconSize, height: iconSize), flipped: true) { rect in
                source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                iconColor.setFill(); rect.fill(using: .sourceIn)
                return true
            }
            tinted.cacheMode = .never
            return tinted
        }
        self.iconSize = iconSize; self.iconColor = iconColor; self.captionGap = captionGap; self.link = link
    }
}

extension NSAttributedString.Key {
    static let markdownExtensionText = NSAttributedString.Key("MarkdownExtensionText")
    static let markdownExtensionRule = NSAttributedString.Key("MarkdownExtensionRule")
    static let markdownExtensionLabel = NSAttributedString.Key("MarkdownExtensionLabel")
    static let markdownExtensionPlaceholder = NSAttributedString.Key("MarkdownExtensionPlaceholder")
}

/// Pure values shared by extension styling, drawing, and frame hit-testing.
enum MarkdownExtensionGeometry {
    struct BlockMetrics {
        let openingHeight: CGFloat
        let spacingBefore: CGFloat
        let openingGap: CGFloat
        let textIndent: CGFloat
        let closingHeight: CGFloat
        let spacingAfter: CGFloat
    }
    static func block(presentation p: MarkdownBlockPresentation, hasContent: Bool, hiddenHeight: CGFloat) -> BlockMetrics {
        .init(openingHeight: p.placeholder?.height ?? p.rule?.thickness ?? hiddenHeight,
              spacingBefore: p.rule?.spacingBefore ?? 0,
              openingGap: p.placeholder.map { hasContent ? $0.captionGap : 0 } ?? p.rule?.spacingAfter ?? 0,
              textIndent: p.label?.columnWidth ?? 0, closingHeight: hiddenHeight, spacingAfter: p.spacingAfter)
    }
    static func placeholder(width: CGFloat, origin: CGPoint = .zero, style: MarkdownBlockPlaceholder) -> CGRect {
        CGRect(origin: origin, size: CGSize(width: max(0, width), height: style.height))
    }
    static func icon(in rect: CGRect, size: CGFloat) -> CGRect {
        CGRect(x: rect.midX - size / 2, y: rect.midY - size / 2, width: size, height: size)
    }
    static func label(line: CGRect, style: MarkdownBlockLabel) -> CGRect {
        CGRect(x: line.minX, y: line.minY, width: style.columnWidth, height: style.lineHeight)
    }
    static func trailingImage(size: CGFloat, font: NSFont) -> CGRect {
        CGRect(x: 0, y: (font.ascender + font.descender - size) / 2, width: size, height: size)
    }
}
