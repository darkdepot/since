//
//  NativeTextViewCoordinator+ProgrammaticEdit.swift
//  MarkdownEngine
//
//  Local change: an embedder replaces a set of display ranges in the
//  open editor as one native undo step, following Find's Replace All path.
//

import AppKit

/// One replacement in DISPLAY (`NSTextView.string`) UTF-16 coordinates of the
/// expected text. Ranges of one command must not overlap.
public struct MarkdownTextReplacement: Equatable, Sendable {
    public var range: NSRange
    public var replacement: String
    public init(range: NSRange, replacement: String) {
        self.range = range
        self.replacement = replacement
    }
}

/// Why a programmatic edit was refused. A refusal never changes text,
/// selection or undo history.
public enum MarkdownProgrammaticEditRefusal: Error, Equatable, Sendable {
    /// The text view is not driven by this engine's coordinator.
    case noEngine
    case notEditable
    /// An input-method composition is in progress.
    case markedText
    /// The editor text differs from the text the ranges were computed against.
    case textChanged
    case noReplacements
    /// Out of bounds, or a boundary splits a composed character sequence.
    case invalidRange(NSRange)
    case overlappingRanges(NSRange, NSRange)
    /// Actions were already registered in the current event's undo group;
    /// joining it would make Undo remove them together with this edit.
    case undoGroupOpen
    /// AppKit declined the change after validation.
    case declined
}

public extension NSTextView {
    /// Checks a programmatic edit without changing anything.
    func validateMarkdownReplacements(_ replacements: [MarkdownTextReplacement], expectedText: String) throws {
        guard let coordinator = delegate as? NativeTextViewCoordinator else { throw MarkdownProgrammaticEditRefusal.noEngine }
        _ = try coordinator.validatedProgrammaticReplacements(replacements, expectedText: expectedText, in: self)
    }

    /// Applies every replacement as one undo group named `actionName`, or none.
    /// The owner's selection is mapped through the edit: positions after a
    /// replaced range shift by its length delta, positions inside move to its end.
    func applyMarkdownReplacements(_ replacements: [MarkdownTextReplacement], expectedText: String, actionName: String) throws {
        guard let coordinator = delegate as? NativeTextViewCoordinator else { throw MarkdownProgrammaticEditRefusal.noEngine }
        try coordinator.applyProgrammaticReplacements(replacements, expectedText: expectedText, actionName: actionName, in: self)
    }
}

extension NativeTextViewCoordinator {
    /// Validates every range before the first replacement and returns them in
    /// ascending order.
    func validatedProgrammaticReplacements(
        _ replacements: [MarkdownTextReplacement],
        expectedText: String,
        in textView: NSTextView
    ) throws -> [MarkdownTextReplacement] {
        guard textView.isEditable else { throw MarkdownProgrammaticEditRefusal.notEditable }
        guard !textView.hasMarkedText() else { throw MarkdownProgrammaticEditRefusal.markedText }
        guard textView.string == expectedText else { throw MarkdownProgrammaticEditRefusal.textChanged }
        guard !replacements.isEmpty else { throw MarkdownProgrammaticEditRefusal.noReplacements }
        if let undo = textView.undoManager, undo.groupingLevel > 0 {
            throw MarkdownProgrammaticEditRefusal.undoGroupOpen
        }
        let text = expectedText as NSString
        func isBoundary(_ location: Int) -> Bool {
            location == 0 || location == text.length
                || text.rangeOfComposedCharacterSequence(at: location).location == location
        }
        for item in replacements {
            let range = item.range
            guard range.location != NSNotFound, range.location >= 0, range.length >= 0,
                  NSMaxRange(range) <= text.length,
                  isBoundary(range.location), isBoundary(NSMaxRange(range)) else {
                throw MarkdownProgrammaticEditRefusal.invalidRange(range)
            }
        }
        let sorted = replacements.sorted {
            ($0.range.location, $0.range.length) < ($1.range.location, $1.range.length)
        }
        for (previous, next) in zip(sorted, sorted.dropFirst())
        where NSMaxRange(previous.range) > next.range.location || previous.range.location == next.range.location {
            throw MarkdownProgrammaticEditRefusal.overlappingRanges(previous.range, next.range)
        }
        return sorted
    }

    func applyProgrammaticReplacements(
        _ replacements: [MarkdownTextReplacement],
        expectedText: String,
        actionName: String,
        in textView: NSTextView
    ) throws {
        let sorted = try validatedProgrammaticReplacements(replacements, expectedText: expectedText, in: textView)
        guard let storage = textView.textStorage else { throw MarkdownProgrammaticEditRefusal.declined }
        let selection = textView.selectedRanges.map(\.rangeValue)
        let descending = sorted.reversed()
        let undo = textView.undoManager

        textView.breakUndoCoalescing()
        isProgrammaticEdit = true
        defer { isProgrammaticEdit = false }
        // The per-document manager groups by event: these registrations open the
        // event's group, which validation found empty, and AppKit closes it when
        // this run-loop pass ends. An explicit begin/end would nest inside that
        // same group (measured: level 0 -> 2), so it would add nothing. A manager
        // without event grouping gets the explicit group it needs.
        let explicitGroup = undo.map { !$0.groupsByEvent } ?? false
        if explicitGroup { undo?.beginUndoGrouping() }
        defer { if explicitGroup { undo?.endUndoGrouping() } }
        guard textView.shouldChangeText(
            inRanges: descending.map { NSValue(range: $0.range) },
            replacementStrings: descending.map(\.replacement)
        ) else { throw MarkdownProgrammaticEditRefusal.declined }
        storage.beginEditing()
        for item in descending { storage.replaceCharacters(in: item.range, with: item.replacement) }
        storage.endEditing()
        textView.didChangeText()
        undo?.setActionName(actionName)
        textView.breakUndoCoalescing()
        textView.selectedRanges = Self.mapSelection(selection, through: sorted).map { NSValue(range: $0) }
    }

    /// Maps ranges of the pre-edit text through ascending, non-overlapping replacements.
    static func mapSelection(_ ranges: [NSRange], through sorted: [MarkdownTextReplacement]) -> [NSRange] {
        func map(_ position: Int) -> Int {
            var shift = 0
            for item in sorted {
                let range = item.range, newLength = (item.replacement as NSString).length
                if position <= range.location { break }
                if position < NSMaxRange(range) { return range.location + shift + newLength }
                shift += newLength - range.length
            }
            return position + shift
        }
        var mapped: [NSRange] = []
        for range in ranges {
            let start = map(range.location), end = map(NSMaxRange(range))
            let next = NSRange(location: start, length: max(0, end - start))
            if !mapped.contains(next) { mapped.append(next) }
        }
        return mapped.isEmpty ? [NSRange(location: 0, length: 0)] : mapped
    }
}
