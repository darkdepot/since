import AppKit
import MarkdownEngine

/// Shared by Summary and the Notes editor. Editability belongs to the wrapper,
/// not this configuration; both screens use the same document styles.
enum MeetMarkdownTheme {
    static func configuration() -> MarkdownEditorConfiguration {
        _ = MeetTypography.registered
        return shared
    }
    private static let shared: MarkdownEditorConfiguration = {
        var c = MarkdownEditorConfiguration()
        c.theme = .init(bodyText: NSColor(MeetColor.textBody.color), mutedText: NSColor(MeetColor.textSecondary.color),
            disabledText: NSColor(MeetColor.textTertiary.color), headingMarker: NSColor(MeetColor.textSecondary.color),
            link: NSColor(MeetColor.textAccent.color), incompleteLink: NSColor(MeetColor.textAccent.color),
            strikethroughColor: NSColor(MeetColor.textTertiary.color))
        let headings: [(MeetDocumentType, CGFloat)] = [(MeetType.docH1, MeetSpace.docH1Top), (MeetType.docH2, MeetSpace.docH2Top)]
        // Levels 3–6 intentionally share the same type/doc/h3 token.
        c.headings.typography = (headings + Array(repeating: (MeetType.docH3, MeetSpace.docH3Top), count: 4)).enumerated().map { index, pair in
            let (type, top) = pair
            return HeadingTypography(fontSize: type.size, fontWeight: .semibold, lineHeight: type.lineHeight,
                tracking: type.tracking, topSpacing: top, bottomSpacing: MeetSpace.docHeadingBottom,
                foregroundColor: NSColor((index == 5 ? MeetColor.textSecondary : MeetColor.textPrimary).color))
        }
        c.headings.omitTopSpacingForFirstBlock = true
        c.paragraph = .init(spacing: MeetSpace.docParagraph, lineHeight: MeetType.docBody.lineHeight, tracking: MeetType.docBody.tracking, collapseBlankLines: true)
        c.table = .init(bodyFill: NSColor(MeetColor.bgSurface.color), borderColor: NSColor(MeetColor.borderStrong.color),
            borderWidth: MeetBorder.hairline, cornerRadius: MeetRadius.card, headerFill: NSColor(MeetColor.bgHover.color),
            headerTextColor: NSColor(MeetColor.textSecondary.color), headerFontWeight: .medium,
            headerRuleColor: NSColor(MeetColor.borderStrong.color), rowRuleColor: NSColor(MeetColor.borderSubtle.color),
            columnRuleColor: NSColor(MeetColor.borderSubtle.color), tabularDigitsInRightAlignedColumns: true,
            inlineCodeFontSizeScale: MeetType.docCode.size / MeetType.docBody.size)
        c.table.fillsAvailableWidth = true
        c.table.nonWrappingCharacterLimit = 16
        c.table.cellHorizontalPadding = MeetSpace.docTableHorizontal
        c.table.cellVerticalPadding = MeetSpace.docTableVertical
        c.table.tracking = MeetType.docCode.tracking
        c.table.spacingBefore = MeetSpace.docTableBefore
        c.table.spacingAfter = MeetSpace.docTableAfter
        c.table.strongWeight = MeetType.docH3.weight
        c.table.strongTextColor = NSColor(MeetColor.textPrimary.color)
        c.table.codeFont = MeetTypography.monoFont(size: MeetType.docCode.size)
        c.blockquote.indentPerLevel = MeetSpace.docQuoteIndent
        c.blockquote.textInset = MeetSpace.docQuoteInset
        c.blockquote.barLeading = MeetSpace.docMarkerLeading
        c.blockquote.barWidth = MeetBorder.thick
        c.blockquote.barColor = NSColor(MeetColor.borderTertiary.color)
        c.thematicBreak.color = NSColor(MeetColor.borderStrong.color)
        c.thematicBreak.thickness = MeetBorder.thin
        c.thematicBreak.spacing = MeetSpace.docRuleGap
        c.taskCheckbox.checkedFillColor = NSColor(MeetColor.accentDefault.color)
        c.taskCheckbox.checkedMarkColor = NSColor(MeetColor.textPrimary.color)
        c.codeBlock.languageLabel = .init(
            font: MeetTypography.font(size: MeetType.docCodeLabel.size, weight: MeetType.docCodeLabel.weight) as NSFont,
            foregroundColor: NSColor(MeetColor.textTertiary.color))
        c.strongWeight = MeetType.docH3.weight
        c.strongTextColor = NSColor(MeetColor.textPrimary.color)
        c.italicObliqueness = 0.2 // Font-matrix synthesis for Inter in both TextKit 2 consumers.
        c.lists.autoClosePairsEnabled = false
        c.codeBlock.fontSizeScale = MeetType.docCode.size / MeetType.docBody.size
        c.table.italicObliqueness = c.italicObliqueness
        c.codeBlock.horizontalIndent = MeetSpace.docCodeHorizontal
        c.codeBlock.languageLabel?.lineHeight = MeetType.docCodeLabel.lineHeight
        c.codeBlock.card = .init(cornerRadius: MeetRadius.card, borderWidth: MeetBorder.hairline,
            borderColor: NSColor(MeetColor.borderSubtle.color), horizontalPadding: MeetSpace.docCodeHorizontal,
            labelTop: MeetSpace.docCodeLabelTop, labelGap: MeetSpace.docCodeLabelGap,
            plainTop: MeetSpace.docCodePlainTop, bottom: MeetSpace.docCodeBottom,
            lineHeight: MeetSize.docCodeLine, spacingAfter: MeetSpace.docCodeAfter)
        c.inlineCode.fontSizeScale = c.codeBlock.fontSizeScale
        c.lists.indentPerLevel = MeetSpace.docListIndent
        c.lists.extraLineHeight = 0
        c.lists.itemSpacing = MeetSpace.docListItem
        c.lists.bulletColumnWidth = MeetSpace.docBulletColumn
        c.lists.bulletDiameter = MeetSize.docBullet
        c.lists.bulletLeading = MeetSpace.docBulletLeading
        c.lists.bulletRingWidth = MeetBorder.thin
        c.lists.markerColor = NSColor(MeetColor.textSecondary.color)
        c.lists.orderedColumnWidth = MeetSpace.docOrderedColumn
        c.lists.orderedGap = MeetSpace.docMarkerGap
        c.taskCheckbox.columnWidth = MeetSpace.docTaskColumn
        c.taskCheckbox.size = MeetSize.docCheckbox
        c.taskCheckbox.leading = MeetSpace.docMarkerLeading
        c.taskCheckbox.checkedBorderWidth = MeetBorder.docChecked
        c.taskCheckbox.checkmarkSize = MeetSize.docCheckmark
        c.taskCheckbox.checkmarkLineWidth = MeetBorder.docCheckmark
        c.taskCheckbox.cornerRadius = MeetRadius.xs
        c.taskCheckbox.borderWidth = MeetBorder.thin
        c.taskCheckbox.borderColor = NSColor(MeetColor.toggleOff.color) // Matches the off control colour for >= 3:1 contrast on page and card.
        c.taskCheckbox.checkedTextColor = NSColor(MeetColor.textTertiary.color)
        // Linear-style inline code and mention chips.
        c.inlineCode.chip = .init(fillColor: NSColor(MeetColor.codeBg.color), borderColor: .clear,
            borderWidth: 0, cornerRadius: MeetRadius.code,
            horizontalPadding: MeetSpace.docChipHorizontal, verticalPadding: MeetSpace.docChipVertical,
            foregroundColor: NSColor(MeetColor.textBody.color))
        c.link.chip = .init(fillColor: NSColor(MeetColor.chipBg.color), borderColor: NSColor(MeetColor.borderStrong.color),
            borderWidth: MeetBorder.hairline, cornerRadius: MeetRadius.xs,
            horizontalPadding: MeetSpace.docLinkLeading, height: MeetSize.docLinkChip,
            foregroundColor: NSColor(MeetColor.textBody.color))
        c.link.chip?.trailingPadding = MeetSpace.docLinkTrailing
        c.link.chip?.iconSize = MeetSize.iconMd
        c.link.chip?.iconGap = MeetSpace.docLinkIconGap
        c.link.chip?.hoverFillColor = NSColor(MeetColor.chipHover.color)
        c.services.linkIcons = MeetMarkdownLinkIcons()
        c.services.syntaxHighlighter = MeetMarkdownCodeStyle()
        c.extensions = [StrikethroughExtension()]
        c.theme.strikethroughTextColor = NSColor(MeetColor.textTertiary.color)
        c.readingWidth = MeetLayout.content
        c.heightBehavior = .fitsContent
        c.overscroll = .init(percent: 0, maxPoints: 0, minPoints: 0)
        c.spellChecking = .init(continuousSpellChecking: false, grammarChecking: false,
            automaticSpellingCorrection: false, automaticQuoteSubstitution: false)
        return c
    }()
}
private struct MeetMarkdownCodeStyle: SyntaxHighlighter {
    func codeFont(size: CGFloat) -> NSFont { MeetTypography.monoFont(size: size) }
    func backgroundColor() -> NSColor { NSColor(MeetColor.bgSurface.color) }
    func highlight(code: String, language: String?) -> NSAttributedString? { nil }
    var appearanceDidChangeNotification: Notification.Name? { nil }
}
