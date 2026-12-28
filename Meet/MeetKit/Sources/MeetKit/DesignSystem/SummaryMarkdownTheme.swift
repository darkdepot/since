import AppKit
import MarkdownEngine

/// Summary is the only consumer that registers private display constructs.
enum SummaryMarkdownTheme {
    static func configuration(copySource: (any MarkdownSelectionCopySource)? = nil) -> MarkdownEditorConfiguration {
        var configuration = MeetMarkdownTheme.configuration()
        configuration.selectionCopySource = copySource
        configuration.extensions += [SummaryFootnoteReference(), SummaryFootnotes(), SummaryImage()]
        return configuration
    }
    static func font(_ type: MeetDocumentType) -> NSFont {
        MeetTypography.font(size: type.size, weight: type.weight) as NSFont
    }
    static func icon(_ icon: MeetIcon, size: CGFloat, color: NSColor) -> NSImage? {
        guard let source = MeetIcon.bundle.image(forResource: icon.rawValue) else { return nil }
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
        .init(fontSize: MeetType.micro.size, lineHeight: MeetType.micro.lineHeight, weight: MeetType.micro.weight,
              baselineOffset: MeetSpace.docFootnoteBaseline, paragraphLineHeight: MeetType.docBody.lineHeight)
    }
}

private struct SummaryFootnoteReference: MarkdownExtension {
    let id = "meet-summary-reference"
    var inline: InlineSyntax? { .init(open: SummaryMarkup.refOpen, close: SummaryMarkup.refClose, parsesContent: false, rejectsOpenerRun: false) }
    func contentAttributes(theme: MarkdownEditorTheme) -> [NSAttributedString.Key: Any] {
        let metrics = SummaryDecorationGeometry.reference()
        return [.font: MeetTypography.font(size: metrics.fontSize, weight: metrics.weight) as NSFont,
                .foregroundColor: NSColor(MeetColor.textSecondary.color), .baselineOffset: metrics.baselineOffset, .kern: MeetType.micro.tracking]
    }
    func html(childrenHTML: String) -> String { "<sup>\(childrenHTML)</sup>" }
}

private struct SummaryFootnotes: MarkdownExtension {
    let id = "meet-summary-footnotes"
    var block: BlockSyntax? { .init(fence: SummaryMarkup.notesFence) }
    var presentationFingerprint: String { "wonder-footnotes-v1" }
    func contentAttributes(theme: MarkdownEditorTheme) -> [NSAttributedString.Key: Any] { [:] }
    func html(childrenHTML: String) -> String { "<div>\(childrenHTML)</div>" }
    func blockPresentation(info: String) -> MarkdownBlockPresentation? {
        let parts = info.split(separator: " ")
        guard let first = parts.first, let number = Int(first), number > 0 else { return nil }
        let secondary = NSColor(MeetColor.textSecondary.color)
        return .init(font: SummaryMarkdownTheme.font(MeetType.docLabel), foregroundColor: secondary,
            lineHeight: MeetType.docLabel.lineHeight, tracking: MeetType.docLabel.tracking,
            spacingAfter: parts.contains("last") ? 0 : MeetSpace.docFootnoteGap,
            label: .init(text: String(number), font: MeetTypography.font(size: MeetType.caption.size, weight: MeetType.caption.weight) as NSFont,
                color: NSColor(MeetColor.textTertiary.color), lineHeight: MeetType.caption.lineHeight, columnWidth: MeetSpace.docFootnoteColumn, tracking: MeetType.caption.tracking),
            rule: parts.contains("first") ? .init(color: NSColor(MeetColor.borderSubtle.color), thickness: MeetBorder.hairline,
                spacingBefore: MeetSpace.docFootnoteTop, spacingAfter: MeetSpace.docFootnoteRuleGap) : nil,
            trailingImage: SummaryMarkdownTheme.icon(.actionEnter, size: MeetSize.iconSm, color: secondary), trailingImageSize: MeetSize.iconSm)
    }
}

private struct SummaryImage: MarkdownExtension {
    let id = "meet-summary-image"
    var block: BlockSyntax? { .init(fence: SummaryMarkup.imageFence) }
    var presentationFingerprint: String { "wonder-image-v1" }
    func contentAttributes(theme: MarkdownEditorTheme) -> [NSAttributedString.Key: Any] { [:] }
    func html(childrenHTML: String) -> String { "<figure>\(childrenHTML)</figure>" }
    func blockPresentation(info: String) -> MarkdownBlockPresentation? {
        guard let data = Data(base64Encoded: info), let address = String(data: data, encoding: .utf8),
              !address.isEmpty else { return nil }
        let tertiary = NSColor(MeetColor.textTertiary.color)
        return .init(font: SummaryMarkdownTheme.font(MeetType.docLabel), foregroundColor: tertiary,
            lineHeight: MeetType.docLabel.lineHeight, tracking: MeetType.docLabel.tracking, spacingAfter: MeetSpace.docImageAfter,
            placeholder: .init(height: MeetSize.docImageHeight, fillColor: NSColor(MeetColor.bgSurface.color),
                borderColor: NSColor(MeetColor.borderSubtle.color), borderWidth: MeetBorder.hairline, cornerRadius: MeetRadius.card,
                icon: MeetIcon.bundle.image(forResource: MeetIcon.objectImage.rawValue), iconSize: MeetSize.iconXl,
                iconColor: tertiary, captionGap: MeetSpace.docImageCaption, link: address))
    }
}
