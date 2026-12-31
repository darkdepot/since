//
//  NativeTextView+Copy.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 09.07.26.
//
//  Copy override. Unconfigured storage holds RAW markdown styled in place, so the
//  default copy serializes junk (leaked syntax markers, raw caret line,
//  missing thematic breaks). Instead we hand the selected raw markdown to
//  `MarkdownPasteboardWriter`, which renders a clean HTML/RTF/web-archive set
//  and keeps the raw markdown as the plain-text flavor.
//

import AppKit

extension NativeTextView {
    override func copy(_ sender: Any?) {
        if configuration.selectionCopySource != nil {
            _ = writeMarkdownSelection(to: .general) // Invalid/stale maps leave the clipboard alone.
        } else if !writeMarkdownSelection(to: .general) { super.copy(sender) }
    }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        if configuration.selectionCopySource != nil {
            return MarkdownPasteboardWriter.representationTypes
        }
        return super.writablePasteboardTypes
    }

    override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard configuration.selectionCopySource != nil else { return super.writeSelection(to: pasteboard, type: type) }
        guard let data = markdownSelectionRepresentations()?[type] else { return false }
        return MarkdownPasteboardWriter.write(data, type: type, to: pasteboard)
    }

    override func writeSelection(to pasteboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        if configuration.selectionCopySource != nil {
            guard let representations = markdownSelectionRepresentations() else { return false }
            let requested = representations.filter { types.contains($0.key) }
            guard !requested.isEmpty else { return false }
            MarkdownPasteboardWriter.write(requested, to: pasteboard)
            return true
        }
        return super.writeSelection(to: pasteboard, types: types)
    }

    /// Shared by native Copy and the AppKit selection export entry points.
    @discardableResult
    func writeMarkdownSelection(to pasteboard: NSPasteboard) -> Bool {
        guard let representations = markdownSelectionRepresentations() else { return false }
        MarkdownPasteboardWriter.write(representations, to: pasteboard)
        return true
    }

    func markdownSelectionRepresentations() -> [NSPasteboard.PasteboardType: Data]? {
        let sel = selectedRange()
        guard sel.length > 0 else { return nil }
        if let source = configuration.selectionCopySource {
            guard let selected = source.markdown(for: string, selection: sel), !selected.isEmpty else { return nil }
            return MarkdownPasteboardWriter.sourceRepresentations(markdown: selected)
        }
        let raw = (string as NSString).substring(with: sel)
        return MarkdownPasteboardWriter.representations(markdown: raw, extensions: configuration.extensions,
                                                       directives: configuration.directives,
                                                       directiveSettings: configuration.directiveSettings)
    }
}
