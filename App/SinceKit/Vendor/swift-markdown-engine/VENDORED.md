# Vendored swift-markdown-engine

Source: https://github.com/nodes-app/swift-markdown-engine, tag 0.15.0, revision f762ab7ec17472e6d3f3b652b97c747e507c66ec.
The upstream import copied `Sources/MarkdownEngine` and `LICENSE` unchanged. `Package.swift` contains only the core target (no CodeBlocks, Latex, or SwiftMath).

Why vendored: Since needs public style settings for tables, document typography, inline chips, display extensions, programmatic edits, and progressive layout for large documents that 0.15.0 does not expose.

## Local changes

All added settings are opt-in. Their defaults preserve the upstream colors, geometry, font selection, spacing factors, and natural line heights. The existing parser and renderer remain the only rendering path.

### Typography, tables, and base styling

- `Sources/MarkdownEngine/Configuration/MarkdownEditorConfiguration.swift`: expose table style, optional per-level heading metrics, first-block spacing suppression, absolute paragraph metrics, opt-in collapsing of source-only blank separators, `italicObliqueness`, `strongWeight`, and `strongTextColor`.
- `Sources/MarkdownEngine/Configuration/DocumentStyle.swift`: define public `TableStyle`, `HeadingTypography`, `ListStyle`, `TaskCheckboxStyle`, `InlineChipStyle`, `BlockquoteStyle`, `CodeBlockStyle`, `ThematicBreakStyle`, and related style types. Match explicit font weights by family so a PostScript name cannot pin the regular face of a variable font, keep variable-axis assignment separate from static italic fallback, and memoize derived document faces in a bounded integer-bucketed table so hash/equality discrepancies on system fonts only miss the cache instead of trapping during dictionary growth.
- `Sources/MarkdownEngine/Configuration/MarkdownEditorTheme.swift`: add optional `strikethroughTextColor` so `StrikethroughExtension` can color text alongside its line.
- `Sources/MarkdownEngine/Styling/HeadingHelpers.swift`: use an explicit heading size when sizing inline content within that heading.
- `Sources/MarkdownEngine/Styling/MarkdownASTStyler.swift`: apply optional heading metrics and separate top/bottom spacing; use absolute paragraph metrics in lists and quotes; collapse source-only blank separators when opted in while retaining active editing lines; keep code monospaced when body tracking is configured; synthesize italic via `NSFontDescriptor.matrix` shear when `italicObliqueness` is configured without doubling across nested emphasis or shearing native italic faces; apply `strongWeight`/`strongTextColor` on body paragraphs and unchecked list items.
- `Sources/MarkdownEngine/Styling/MarkdownStyler+Tables.swift`: apply body/header fills, rounded outer border, independent header/row/column rules, header font weight/color, tabular digits in explicitly right-aligned GFM columns, cell padding, tracking, before/after spacing, strong typography, inline-code sizing, optional `fillsAvailableWidth`, and `nonWrappingCharacterLimit` per-word minimum widths (keeping ordinary words unbroken while letting wide tokens wrap). Measure wrapped cells using the configured paragraph line height and include all raster inputs in the image-cache key.
- `Sources/MarkdownEngine/Styling/TextStylingService.swift`: apply optional absolute paragraph spacing, line height, and tracking to base/typing attributes.
- `Sources/MarkdownEngine/TextView/Coordinator/NativeTextViewCoordinator+Restyling.swift`: use those same base attributes for initial formatting and subsequent typing state.
- `Sources/MarkdownEngine/TextView/Coordinator/NativeTextViewCoordinator+TextDelegate.swift`: retain configured tracking when AppKit requests typing attributes.
- `Sources/MarkdownEngine/TextView/NativeTextViewWrapper.swift`: refresh added configuration fields when configuration changes while document text remains unchanged; apply the theme link color to AppKit link attributes and merge overrides to preserve AppKit/embedder attributes.

### Lists, checkboxes, code blocks, rules, and inline chips

- `ListStyle` and `DocumentListMetrics`: add optional item spacing and fixed marker columns; keep positional numbers and widths per ordered run (reusing block-only parses for list metadata, coalescing contiguous list/blank runs for undo scopes, and refreshing affected runs on structural edits and undo).
- `TaskCheckboxStyle` and `DocumentDecorationGeometry`: configure checkbox column, square, radius, border, fill, checkmark geometry, and checked text color; share square geometry between drawing and hit-testing.
- `BlockquoteStyle`: expose nesting indent, bar leading/width/color, and text inset.
- `CodeBlockStyle`: add optional `languageLabel` caption in the opening fence line (suppressed while actively editing) and optional rounded `card` chrome for inactive fenced blocks.
- `ThematicBreakStyle` and `DocumentBlockSpacing`: expose rule color, thickness, and visible spacing, applying replacement gaps after table raster anchors within the caller's restyle scopes.
- `InlineChipStyle`: configure optional inline-code and link chips drawn per occupied TextKit line from shaped glyph-run edges, reserving padding via hidden-character kerning without modifying storage. Link labels inherit emphasis and synthetic-italic matrices at body point size. When link chips are opted in, `NativeTextViewWrapper` removes forced foreground color and underline from AppKit link attributes, and the selection coordinator restyles bare links on caret entry/exit (reading active link ranges on both sides of the caret) and restyles affected chip paragraphs on undo.

### Display extensions and source selection copy

- `MarkdownExtension.blockPresentation(info:)` and `presentationFingerprint`: optionally describe a fenced block's typography, fixed label column, leading rule, decorative trailing attachment (replacing only a trailing U+FFFC supplied by the display preparer), or unloaded image placeholder, without fetching image URLs. `MarkdownExtensionGeometry`, `MarkdownTextLayoutFragment`, and `NativeTextView` share exact placeholder rectangles for drawing, cursor, and click hit-testing. Read-only extension link frames handle `mouseDown`/`mouseUp` directly to open their `.link` attribute on a stationary click while canceling on drag or state change.
- `MarkdownSourceStructure.topLevelParagraphs`: expose top-level block ranges via uncached `BlockParser.computeBlocks` so preparing display text does not overwrite the editor's parse memo.
- `MarkdownEditorConfiguration.selectionCopySource`, `NativeTextView`, and `MarkdownPasteboardWriter`: allow a configured `MarkdownSelectionCopySource` to map displayed selections back to original markdown before clipboard serialization (plain/raw-markdown, escaped HTML/web archive, and string-to-RTF), refusing stale/invalid mappings without falling back to display text.

### Editing shortcuts, undo boundaries, programmatic edits, and link activation

- `NativeTextView`: keep AppKit's native undo registration while adding typing boundaries after whitespace, a 750 ms pause (via an injectable monotonic clock), multiline/replacement insertion, and Enter; fence undo around paste operations.
- `MarkdownLists`: normalize a leading `[ ] `, `[x] `, or `[X] ` (with up to three leading spaces) to the corresponding GFM task prefix when the trailing space is typed.
- `TextView/Coordinator/NativeTextViewCoordinator+ProgrammaticEdit.swift`: add public `MarkdownTextReplacement`, `MarkdownProgrammaticEditRefusal`, `validateMarkdownReplacements(_:expectedText:)`, and `applyMarkdownReplacements(_:expectedText:actionName:)` for atomic back-to-front edits with full range validation, selection mapping, and refusal (`undoGroupOpen`) when the current event's undo group already holds actions.
- `Services/MarkdownEditorServices.swift` and `TextView/Coordinator/NativeTextViewCoordinator+TextDelegate.swift`: add optional `InlineLinkActivationHandler` (`linkActivation`) so an embedder can claim custom URL schemes synchronously and activate them on the next main-queue turn without falling through to `NSWorkspace`.

### Reading-width changes and large-document performance

- `TextView/NativeTextViewWrapper.swift`, `TextView/ClampedScrollView.swift`, and `TextView/NativeTextView/NativeTextView+FrameAndOverscroll.swift`: defer `readingWidth` updates during live resize via `pendingReadingWidth`; outside live resize, `applyReadingWidth(_:in:)` lays out only the visible rect immediately and defers table width restyling, full-document overscroll measurement (`recalcOverscroll`), and wide-table overlay reconciliation to the next run-loop turn (skipping superseded turns via `readingWidthMeasureGeneration`).
- `TextView/NativeTextView/NativeTextView+ProgressiveLayout.swift`: documents over 50,000 UTF-16 units lay out progressively from the top (visible rect plus one screen synchronously, then 8 ms slices), returning an extrapolated height estimate until layout completes and running exact measurement and wide-table overlays upon completion.
- `TextView/Coordinator/NativeTextViewCoordinator+DeferredStyling.swift` and `NativeTextViewCoordinator+Restyling.swift`: style the initial ~32 K UTF-16 units on load and restyle the remainder in paragraph-aligned slices; materialize contiguous UTF-8 before whole-document parsing and compare display text literally via `NSString.isEqual`.
- `TextView/NativeTextViewWrapper.swift` and `NativeTextViewCoordinator.swift`: store frame/bounds observer tokens on the coordinator and remove them in `dismantleNSView`, canceling deferred styling and progressive layout on teardown.
- `Parser/BlockParser.swift`: reject non-matching lines on the first visible character before trimming copies in `isBlank`, `isThematicBreak`, `isTableRow`, `isTableSeparator`, and `isBlockLatexOpen`.
- `Package.swift`: compile the engine target with `-O` in Debug as well as Release so large-document styling performance matches Release builds.
