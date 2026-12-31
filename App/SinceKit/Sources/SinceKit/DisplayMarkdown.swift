import Foundation

/// Foundation owns Markdown parsing. Source positions and CollectionDifference
/// carry SQLite's match flags onto the displayed characters, including markup
/// whose delimiters cross highlight runs. No index or stored text is rewritten.
extension SearchText {
    var displayPlainText: SearchText {
        displayPlainText(parsed: try? AttributedString(markdown: text,
            options: .init(failurePolicy: .returnPartiallyParsedIfPossible, appliesSourcePositionAttributes: true)))
    }
    func displayPlainText(parsed: AttributedString?) -> SearchText {
        let source = text
        guard !source.isEmpty else { return SearchText(runs: []) }
        let flags = runs.flatMap { Array(repeating: $0.matched, count: $0.text.utf16.count) }
        var output: [(Character, Bool, Bool)] = []
        var previousEnd = 0
        let ns = source as NSString
        if let parsed {
            for run in parsed.runs {
                let literal = run.inlinePresentationIntent?.contains(.code) == true ||
                    run.presentationIntent?.components.contains { if case .codeBlock = $0.kind { return true }; return false } == true
                let visible = Array(parsed[run.range].characters)
                guard let position = run.markdownSourcePosition, let sourceRange = Range<String.Index>(position, in: source) else {
                    // Generated whitespace and unusual Markdown can lack a source
                    // range. Keep all visible characters; only mapped runs carry matches.
                    output.append(contentsOf: visible.map { ($0, false, literal) })
                    continue
                }
                let range = NSRange(sourceRange, in: source)
                if range.location > previousEnd, ns.substring(with: NSRange(location: previousEnd, length: range.location - previousEnd)).contains(where: \.isNewline) {
                    output.append((" ", false, false))
                }
                let original = Array(ns.substring(with: range))
                var offset = range.location
                let matches = original.map { character -> Bool in
                    let end = offset + character.utf16.count
                    defer { offset = end }
                    return flags[offset..<end].contains(true)
                }
                // Parsing may also decode escapes/entities inside a source range.
                let difference = visible.difference(from: original)
                let removed = Set(difference.removals.map { change -> Int in if case .remove(let i, _, _) = change { return i }; preconditionFailure() })
                let inserted = Set(difference.insertions.map { change -> Int in if case .insert(let i, _, _) = change { return i }; preconditionFailure() })
                let retained = original.indices.filter { !removed.contains($0) }
                var cursor = 0, previous = -1
                for i in visible.indices {
                    if inserted.contains(i) {
                        let next = cursor < retained.count ? retained[cursor] : original.count
                        output.append((visible[i], matches[(previous + 1)..<next].contains(true), literal))
                    } else {
                        let index = retained[cursor]
                        output.append((visible[i], matches[index], literal)); previous = index; cursor += 1
                    }
                }
                previousEnd = NSMaxRange(range)
            }
        } else {
            var offset = 0
            output = source.map { character in
                defer { offset += character.utf16.count }
                return (character, flags[offset..<(offset + character.utf16.count)].contains(true), false)
            }
        }
        return Self.displayPlainText(characters: output, clipped: source.hasPrefix("…") || source.hasSuffix("…"))
    }
    static func displayPlainText(characters output: [(Character, Bool, Bool)], clipped: Bool) -> SearchText {
        // Carry UTF-16 positions as fragments are appended. Adjacent characters
        // can merge into one grapheme, so value.indices cannot index the fragments.
        var value = "", position = 0
        var positioned: [(range: NSRange, item: (Character, Bool, Bool))] = []
        for item in output {
            let length = String(item.0).utf16.count
            positioned.append((NSRange(location: position, length: length), item))
            value.append(item.0)
            position += length
        }
        // Only SQLite's explicitly ellipsized fragments need orphan-wrapper
        // cleanup. Foundation's code intents protect literal punctuation; hashes
        // in prose are content, while real heading markers were parsed above.
        let protected = positioned.filter { $0.item.2 }.map(\.range)
        let remnants = clipped ? (try? NSRegularExpression(pattern: #"\*\*|__|`"#))?
            .matches(in: value, range: NSRange(location: 0, length: position)).map(\.range)
            .filter { range in !protected.contains { NSIntersectionRange($0, range).length > 0 } } ?? [] : []
        var kept: [(Character, Bool)] = []
        for fragment in positioned where !remnants.contains(where: { NSIntersectionRange($0, fragment.range).length > 0 }) {
            let item = fragment.item
            if item.0.isWhitespace {
                if !kept.isEmpty, kept.last?.0 != " " { kept.append((" ", item.1)) }
            } else { kept.append((item.0, item.1)) }
        }
        if kept.last?.0 == " " { kept.removeLast() }
        var result: [Run] = []
        var buffer = "", matching = false
        for (character, matched) in kept {
            if matched != matching, !buffer.isEmpty {
                result.append(.init(text: buffer, matched: matching)); buffer = ""
            }
            matching = matched; buffer.append(character)
        }
        if !buffer.isEmpty { result.append(.init(text: buffer, matched: matching)) }
        return SearchText(runs: result)
    }
    var singleLine: String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
}
