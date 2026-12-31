import AppKit
import MarkdownEngine

/// Summary is the only consumer that registers private display constructs.
enum SummaryMarkdownTheme {
    static func configuration(copySource: (any MarkdownSelectionCopySource)? = nil) -> MarkdownEditorConfiguration {
        var configuration = DSMarkdownTheme.configuration()
        configuration.selectionCopySource = copySource
        configuration.extensions += [SummaryFootnoteReference(), SummaryFootnotes(), SummaryImage()]
        return configuration
    }
    static func font(_ type: DSDocumentType) -> NSFont {
        DSTypography.font(size: type.size, weight: type.weight) as NSFont
    }
    static func icon(_ icon: DSIcon, size: CGFloat, color: NSColor) -> NSImage? {
        guard let source = DSIcon.bundle.image(forResource: icon.rawValue) else { return nil }
        let image = NSImage(size: CGSize(width: size, height: size), flipped: true) { rect in
            source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            color.setFill(); rect.fill(using: .sourceIn)
            return true
        }
        image.cacheMode = .never
        return image
    }
}

/// Pure reference metrics, independent of TextKit/AppKit line layout.
enum SummaryDecorationGeometry {
    struct Reference {
        let fontSize: CGFloat
        let lineHeight: CGFloat
        let weight: CGFloat
        let baselineOffset: CGFloat
        let paragraphLineHeight: CGFloat
    }
    static func reference() -> Reference {
        .init(fontSize: DSType.micro.size, lineHeight: DSType.micro.lineHeight, weight: DSType.micro.weight,
              baselineOffset: DSSpace.docFootnoteBaseline, paragraphLineHeight: DSType.docBody.lineHeight)
    }
}

private struct SummaryFootnoteReference: MarkdownExtension {
    let id = "since-summary-reference"
    var inline: InlineSyntax? { .init(open: SummaryMarkup.refOpen, close: SummaryMarkup.refClose, parsesContent: false, rejectsOpenerRun: false) }
    func contentAttributes(theme: MarkdownEditorTheme) -> [NSAttributedString.Key: Any] {
        let metrics = SummaryDecorationGeometry.reference()
        return [.font: DSTypography.font(size: metrics.fontSize, weight: metrics.weight) as NSFont,
                .foregroundColor: NSColor(DSColor.textSecondary.color), .baselineOffset: metrics.baselineOffset, .kern: DSType.micro.tracking]
    }
    func html(childrenHTML: String) -> String { "<sup>\(childrenHTML)</sup>" }
}

private struct SummaryFootnotes: MarkdownExtension {
    let id = "since-summary-footnotes"
    var block: BlockSyntax? { .init(fence: SummaryMarkup.notesFence) }
    var presentationFingerprint: String { "wonder-footnotes-v1" }
    func contentAttributes(theme: MarkdownEditorTheme) -> [NSAttributedString.Key: Any] { [:] }
    func html(childrenHTML: String) -> String { "<div>\(childrenHTML)</div>" }
    func blockPresentation(info: String) -> MarkdownBlockPresentation? {
        let parts = info.split(separator: " ")
        guard let first = parts.first, let number = Int(first), number > 0 else { return nil }
        let secondary = NSColor(DSColor.textSecondary.color)
        return .init(font: SummaryMarkdownTheme.font(DSType.docLabel), foregroundColor: secondary,
            lineHeight: DSType.docLabel.lineHeight, tracking: DSType.docLabel.tracking,
            spacingAfter: parts.contains("last") ? 0 : DSSpace.docFootnoteGap,
            label: .init(text: String(number), font: DSTypography.font(size: DSType.caption.size, weight: DSType.caption.weight) as NSFont,
                color: NSColor(DSColor.textTertiary.color), lineHeight: DSType.caption.lineHeight, columnWidth: DSSpace.docFootnoteColumn, tracking: DSType.caption.tracking),
            rule: parts.contains("first") ? .init(color: NSColor(DSColor.borderSubtle.color), thickness: DSBorder.hairline,
                spacingBefore: DSSpace.docFootnoteTop, spacingAfter: DSSpace.docFootnoteRuleGap) : nil,
            trailingImage: SummaryMarkdownTheme.icon(.actionEnter, size: DSSize.iconSm, color: secondary), trailingImageSize: DSSize.iconSm)
    }
}

private struct SummaryImage: MarkdownExtension {
    let id = "since-summary-image"
    var block: BlockSyntax? { .init(fence: SummaryMarkup.imageFence) }
    var presentationFingerprint: String { "wonder-image-v1" }
    func contentAttributes(theme: MarkdownEditorTheme) -> [NSAttributedString.Key: Any] { [:] }
    func html(childrenHTML: String) -> String { "<figure>\(childrenHTML)</figure>" }
    func blockPresentation(info: String) -> MarkdownBlockPresentation? {
        guard let data = Data(base64Encoded: info), let address = String(data: data, encoding: .utf8),
              !address.isEmpty else { return nil }
        let tertiary = NSColor(DSColor.textTertiary.color)
        return .init(font: SummaryMarkdownTheme.font(DSType.docLabel), foregroundColor: tertiary,
            lineHeight: DSType.docLabel.lineHeight, tracking: DSType.docLabel.tracking, spacingAfter: DSSpace.docImageAfter,
            placeholder: .init(height: DSSize.docImageHeight, fillColor: NSColor(DSColor.bgSurface.color),
                borderColor: NSColor(DSColor.borderSubtle.color), borderWidth: DSBorder.hairline, cornerRadius: DSRadius.card,
                icon: DSIcon.bundle.image(forResource: DSIcon.objectImage.rawValue), iconSize: DSSize.iconXl,
                iconColor: tertiary, captionGap: DSSpace.docImageCaption, link: address))
    }
}
