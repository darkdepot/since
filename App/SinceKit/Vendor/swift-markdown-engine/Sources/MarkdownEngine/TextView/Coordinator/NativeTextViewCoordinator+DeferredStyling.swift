//
//  NativeTextViewCoordinator+DeferredStyling.swift
//  MarkdownEngine
//
//  Styling a whole 1 MB note (AST walk, NSDataDetector link scan,
//  attribute runs) cost close to a second on the main thread before the editor could
//  show anything. On load a large document styles its first screens only — the
//  same paragraph-scoped styling a keystroke uses — and keeps base attributes for
//  the rest, which is restyled in paragraph-aligned slices on later run-loop turns
//  through the ordinary `restyleParagraphs`. The parse still covers the whole
//  document, so tokens, lists and code blocks are the same as a full styling.
//

import AppKit

extension NativeTextViewCoordinator {
    /// UTF-16 units styled on load (several screens); also the slice size afterwards.
    static let deferredStylingSliceLength = 32_000

    /// End of the load-time styled prefix for this text (a paragraph end), or nil to
    /// style everything at once.
    func deferredStylingStart(in text: NSString) -> Int? {
        guard text.length > NativeTextView.progressiveLayoutThreshold else { return nil }
        let end = NSMaxRange(text.paragraphRange(for: NSRange(location: Self.deferredStylingSliceLength, length: 0)))
        return end < text.length ? end : nil
    }

    func cancelDeferredStyling() { deferredStylingGeneration &+= 1; deferredStylingPending = false }

    /// True while part of the document still has base attributes only.
    var isDeferredStylingActive: Bool { deferredStylingPending }

    func scheduleDeferredStyling(from start: Int, in textView: NSTextView) {
        deferredStylingGeneration &+= 1
        deferredStylingPending = true
        let generation = deferredStylingGeneration
        RunLoop.main.perform(inModes: [.default, .eventTracking]) { [weak self, weak textView] in
            MainActor.assumeIsolated {
                guard let self, let textView, self.deferredStylingGeneration == generation else { return }
                // Composing text and Writing Tools own their ranges; try next turn.
                if textView.hasMarkedText() || self.isRebuildingDocument || self.isWritingToolsActive {
                    self.scheduleDeferredStyling(from: start, in: textView)
                    return
                }
                let length = textView.textStorage?.length ?? 0
                guard start < length else { self.deferredStylingPending = false; return }
                let text = textView.string as NSString
                let last = min(start + Self.deferredStylingSliceLength, length)
                let slice = text.paragraphRange(for: NSRange(location: start, length: max(last - start, 0)))
                self.restyleParagraphs([slice], in: textView)
                let next = NSMaxRange(slice)
                guard next < length, self.deferredStylingGeneration == generation else {
                    self.deferredStylingPending = false
                    return
                }
                self.scheduleDeferredStyling(from: next, in: textView)
            }
        }
    }
}
