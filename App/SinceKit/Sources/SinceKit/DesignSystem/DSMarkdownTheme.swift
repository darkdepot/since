import AppKit
import MarkdownEngine

/// Shared by Summary and the Notes editor. Editability belongs to the wrapper,
/// not this configuration; both screens use the same document styles.
enum DSMarkdownTheme {
    static func configuration() -> MarkdownEditorConfiguration {
        _ = DSTypography.registered
        return shared
    }
    private static let shared: MarkdownEditorConfiguration = {
        var c = MarkdownEditorConfiguration()
        c.theme = .init(bodyText: NSColor(DSColor.textBody.color), mutedText: NSColor(DSColor.textSecondary.color),
            disabledText: NSColor(DSColor.textTertiary.color), headingMarker: NSColor(DSColor.textSecondary.color),
            link: NSColor(DSColor.textAccent.color), incompleteLink: NSColor(DSColor.textAccent.color),
            strikethroughColor: NSColor(DSColor.textTertiary.color))
        let headings: [(DSDocumentType, CGFloat)] = [(DSType.docH1, DSSpace.docH1Top), (DSType.docH2, DSSpace.docH2Top)]
        // Levels 3–6 intentionally share the same type/doc/h3 token.
        c.headings.typography = (headings + Array(repeating: (DSType.docH3, DSSpace.docH3Top), count: 4)).enumerated().map { index, pair in
            let (type, top) = pair
            return HeadingTypography(fontSize: type.size, fontWeight: .semibold, lineHeight: type.lineHeight,
                tracking: type.tracking, topSpacing: top, bottomSpacing: DSSpace.docHeadingBottom,
                foregroundColor: NSColor((index == 5 ? DSColor.textSecondary : DSColor.textPrimary).color))
        }
        c.headings.omitTopSpacingForFirstBlock = true
        c.paragraph = .init(spacing: DSSpace.docParagraph, lineHeight: DSType.docBody.lineHeight, tracking: DSType.docBody.tracking, collapseBlankLines: true)
        c.table = .init(bodyFill: NSColor(DSColor.bgSurface.color), borderColor: NSColor(DSColor.borderStrong.color),
            borderWidth: DSBorder.hairline, cornerRadius: DSRadius.card, headerFill: NSColor(DSColor.bgHover.color),
            headerTextColor: NSColor(DSColor.textSecondary.color), headerFontWeight: .medium,
            headerRuleColor: NSColor(DSColor.borderStrong.color), rowRuleColor: NSColor(DSColor.borderSubtle.color),
            columnRuleColor: NSColor(DSColor.borderSubtle.color), tabularDigitsInRightAlignedColumns: true,
            inlineCodeFontSizeScale: DSType.docCode.size / DSType.docBody.size)
        c.table.fillsAvailableWidth = true
        c.table.nonWrappingCharacterLimit = 16
        c.table.cellHorizontalPadding = DSSpace.docTableHorizontal
        c.table.cellVerticalPadding = DSSpace.docTableVertical
        c.table.tracking = DSType.docCode.tracking
        c.table.spacingBefore = DSSpace.docTableBefore
        c.table.spacingAfter = DSSpace.docTableAfter
        c.table.strongWeight = DSType.docH3.weight
        c.table.strongTextColor = NSColor(DSColor.textPrimary.color)
        c.table.codeFont = DSTypography.monoFont(size: DSType.docCode.size)
        c.blockquote.indentPerLevel = DSSpace.docQuoteIndent
        c.blockquote.textInset = DSSpace.docQuoteInset
        c.blockquote.barLeading = DSSpace.docMarkerLeading
        c.blockquote.barWidth = DSBorder.thick
        c.blockquote.barColor = NSColor(DSColor.borderTertiary.color)
        c.thematicBreak.color = NSColor(DSColor.borderStrong.color)
        c.thematicBreak.thickness = DSBorder.thin
        c.thematicBreak.spacing = DSSpace.docRuleGap
        c.taskCheckbox.checkedFillColor = NSColor(DSColor.accentDefault.color)
        c.taskCheckbox.checkedMarkColor = NSColor(DSColor.textPrimary.color)
        c.codeBlock.languageLabel = .init(
            font: DSTypography.font(size: DSType.docCodeLabel.size, weight: DSType.docCodeLabel.weight) as NSFont,
            foregroundColor: NSColor(DSColor.textTertiary.color))
        c.strongWeight = DSType.docH3.weight
        c.strongTextColor = NSColor(DSColor.textPrimary.color)
        c.italicObliqueness = 0.2 // Font-matrix synthesis for Inter in both TextKit 2 consumers.
        c.lists.autoClosePairsEnabled = false
        c.codeBlock.fontSizeScale = DSType.docCode.size / DSType.docBody.size
        c.table.italicObliqueness = c.italicObliqueness
        c.codeBlock.horizontalIndent = DSSpace.docCodeHorizontal
        c.codeBlock.languageLabel?.lineHeight = DSType.docCodeLabel.lineHeight
        c.codeBlock.card = .init(cornerRadius: DSRadius.card, borderWidth: DSBorder.hairline,
            borderColor: NSColor(DSColor.borderSubtle.color), horizontalPadding: DSSpace.docCodeHorizontal,
            labelTop: DSSpace.docCodeLabelTop, labelGap: DSSpace.docCodeLabelGap,
            plainTop: DSSpace.docCodePlainTop, bottom: DSSpace.docCodeBottom,
            lineHeight: DSSize.docCodeLine, spacingAfter: DSSpace.docCodeAfter)
        c.inlineCode.fontSizeScale = c.codeBlock.fontSizeScale
        c.lists.indentPerLevel = DSSpace.docListIndent
        c.lists.extraLineHeight = 0
        c.lists.itemSpacing = DSSpace.docListItem
        c.lists.bulletColumnWidth = DSSpace.docBulletColumn
        c.lists.bulletDiameter = DSSize.docBullet
        c.lists.bulletLeading = DSSpace.docBulletLeading
        c.lists.bulletRingWidth = DSBorder.thin
        c.lists.markerColor = NSColor(DSColor.textSecondary.color)
        c.lists.orderedColumnWidth = DSSpace.docOrderedColumn
        c.lists.orderedGap = DSSpace.docMarkerGap
        c.taskCheckbox.columnWidth = DSSpace.docTaskColumn
        c.taskCheckbox.size = DSSize.docCheckbox
        c.taskCheckbox.leading = DSSpace.docMarkerLeading
        c.taskCheckbox.checkedBorderWidth = DSBorder.docChecked
        c.taskCheckbox.checkmarkSize = DSSize.docCheckmark
        c.taskCheckbox.checkmarkLineWidth = DSBorder.docCheckmark
        c.taskCheckbox.cornerRadius = DSRadius.xs
        c.taskCheckbox.borderWidth = DSBorder.thin
        c.taskCheckbox.borderColor = NSColor(DSColor.toggleOff.color) // Matches the off control colour for >= 3:1 contrast on page and card.
        c.taskCheckbox.checkedTextColor = NSColor(DSColor.textTertiary.color)
        // Linear-style inline code and mention chips.
        c.inlineCode.chip = .init(fillColor: NSColor(DSColor.codeBg.color), borderColor: .clear,
            borderWidth: 0, cornerRadius: DSRadius.code,
            horizontalPadding: DSSpace.docChipHorizontal, verticalPadding: DSSpace.docChipVertical,
            foregroundColor: NSColor(DSColor.textBody.color))
        c.link.chip = .init(fillColor: NSColor(DSColor.chipBg.color), borderColor: NSColor(DSColor.borderStrong.color),
            borderWidth: DSBorder.hairline, cornerRadius: DSRadius.xs,
            horizontalPadding: DSSpace.docLinkLeading, height: DSSize.docLinkChip,
            foregroundColor: NSColor(DSColor.textBody.color))
        c.link.chip?.trailingPadding = DSSpace.docLinkTrailing
        c.link.chip?.iconSize = DSSize.iconMd
        c.link.chip?.iconGap = DSSpace.docLinkIconGap
        c.link.chip?.hoverFillColor = NSColor(DSColor.chipHover.color)
        c.services.linkIcons = DSMarkdownLinkIcons()
        c.services.syntaxHighlighter = DSMarkdownCodeStyle()
        c.extensions = [StrikethroughExtension()]
        c.theme.strikethroughTextColor = NSColor(DSColor.textTertiary.color)
        c.readingWidth = DSLayout.content
        c.heightBehavior = .fitsContent
        c.overscroll = .init(percent: 0, maxPoints: 0, minPoints: 0)
        c.spellChecking = .init(continuousSpellChecking: false, grammarChecking: false,
            automaticSpellingCorrection: false, automaticQuoteSubstitution: false)
        return c
    }()
}
private struct DSMarkdownCodeStyle: SyntaxHighlighter {
    func codeFont(size: CGFloat) -> NSFont { DSTypography.monoFont(size: size) }
    func backgroundColor() -> NSColor { NSColor(DSColor.bgSurface.color) }
    func highlight(code: String, language: String?) -> NSAttributedString? { nil }
    var appearanceDidChangeNotification: Notification.Name? { nil }
}
