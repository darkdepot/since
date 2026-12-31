import Foundation
import MarkdownEngine

/// Prepares an agent's markdown for display. The saved source remains the copy format.
public enum SummaryDisplay {
    public static func prepare(_ source: String) -> String { document(source).markdown }

    public static func document(_ source: String) -> SummaryDisplayDocument {
        let input = SummarySourceText(original: source)
        let document = Markdown(escapeMarkupDelimiters(input,
            delimiters: [SummaryMarkup.refOpen, SummaryMarkup.refClose, SummaryMarkup.notesFence, SummaryMarkup.imageFence]))
        var boundaries = [0]
        for (index, line) in document.lines.enumerated() {
            guard document.text(line.content).trimmingCharacters(in: .whitespaces) == "---",
                  !document.literal[line.content.lowerBound] else { continue }
            let following = document.lines[(index + 1)...].first {
                !document.text($0.content).trimmingCharacters(in: .whitespaces).isEmpty
            }
            if let following, !document.literal[following.content.lowerBound] {
                let heading = document.text(following.content).drop(while: { " \t*_#>[".contains($0) })
                if heading.hasPrefix("Earlier summary (") { boundaries.append(line.content.lowerBound) }
            }
        }
        boundaries.append(document.bytes.count)
        var output = SummarySourceText()
        for (start, end) in zip(boundaries, boundaries.dropFirst()) {
            output.append(prepareSegment(Markdown(document.source.slice(start..<end))))
        }
        return SummaryDisplayDocument(original: source, display: output)
    }

    private static func escapeMarkupDelimiters(_ source: SummarySourceText, delimiters: [String]) -> SummarySourceText {
        guard delimiters.contains(where: source.text.contains) else { return source }
        let document = Markdown(source)
        var output = SummarySourceText()
        let needles = delimiters.map { Array($0.utf8) }
        for index in document.bytes.indices {
            if needles.contains(where: {
                index + $0.count <= document.bytes.count && document.bytes[index..<(index + $0.count)].elementsEqual($0)
            }) {
                if document.literal[index] {
                    output.appendByte(source, at: index)
                    output.appendGenerated("\u{2060}")
                    continue
                }
                var start = index
                while start > 0, document.bytes[start - 1] == 92 { start -= 1 }
                if (index - start).isMultiple(of: 2) { output.appendGenerated("\\") }
            }
            output.appendByte(source, at: index)
        }
        return output
    }

    private struct Link {
        let destination: String
        let url: String
        let end: Int
        // A quoted title with no destination is not an image address.
        var hasImageDestination: Bool { !url.isEmpty && url.first != "\"" && url.first != "'" }
    }

    private static func key(_ label: String) -> String {
        label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    private struct Note {
        let body: SummarySourceText
        let header: SummarySourceText
        let ending: SummarySourceText
    }

    private static func prepareSegment(_ document: Markdown) -> SummarySourceText {
        var links: [String: Link] = [:]
        var notes: [String: Note] = [:]
        var definitionOrder: [String] = []
        var omitted = Array(repeating: false, count: document.bytes.count)
        var row = 0
        while row < document.lines.count {
            let line = document.lines[row]
            guard let header = document.definition(in: line) else { row += 1; continue }
            let label = key(header.label)
            if header.label.hasPrefix("^") {
                var body = document.source.slice(header.body)
                var endRow = row + 1
                while endRow < document.lines.count {
                    let next = document.lines[endRow]
                    let start = document.skipSpaces(next.content.lowerBound, to: next.content.upperBound)
                    if start == next.content.upperBound {
                        // Blank lines belong to the note only when another indented line follows.
                        var lookahead = endRow + 1
                        while lookahead < document.lines.count,
                              document.text(document.lines[lookahead].content).trimmingCharacters(in: .whitespaces).isEmpty {
                            lookahead += 1
                        }
                        guard lookahead < document.lines.count,
                              document.indentation(in: document.lines[lookahead]) > 0 else { break }
                    } else if document.indentation(in: next) == 0 || document.definition(in: next) != nil {
                        break
                    }
                    let indent = min(document.indentation(in: next), 4)
                    let previousEnd = document.lines[endRow - 1].content.upperBound
                    body.appendGenerated("\n", origin: document.source.origin(previousEnd..<(next.content.lowerBound + indent)))
                    body.append(document.source, range: (next.content.lowerBound + indent)..<next.content.upperBound)
                    endRow += 1
                }
                body = collectingNoteLinks(Markdown(body), into: &links)
                if notes[label] == nil {
                    let last = document.lines[endRow - 1]
                    notes[label] = Note(body: body,
                        header: document.source.slice(line.range.lowerBound..<header.body.lowerBound),
                        ending: document.source.slice(last.content.upperBound..<last.range.upperBound))
                    definitionOrder.append(label)
                }
                for index in line.range.lowerBound..<document.lines[endRow - 1].range.upperBound { omitted[index] = true }
                row = endRow
            } else if let link = document.destination(at: header.body.lowerBound, to: header.body.upperBound, inline: false) {
                if links[label] == nil { links[label] = link }
                for index in line.range { omitted[index] = true }
                row += 1
            } else {
                row += 1
            }
        }

        var order: [String] = []
        var numbers: [String: Int] = [:]
        func number(_ label: String) -> String? {
            guard notes[label] != nil else { return nil }
            let value: Int
            if let existing = numbers[label] { value = existing } else {
                order.append(label)
                value = order.count
                numbers[label] = value
            }
            return SummaryMarkup.reference(value)
        }
        var output = document.render(omitted: omitted, links: links, noteNumber: number, blockImages: true)
        // Keep even unreferenced note text, after notes numbered by first mention.
        for label in definitionOrder { _ = number(label) }
        if !order.isEmpty {
            let newline = document.bytes.contains(13) ? "\r\n" : "\n"
            if !output.text.hasSuffix(newline + newline) {
                output.appendGenerated(output.text.hasSuffix(newline) ? newline : newline + newline)
            }
            for (index, label) in order.enumerated() {
                guard let note = notes[label] else { continue }
                let body = Markdown(note.body).render(links: links, noteNumber: number)
                    .replacing("\r\n", with: "\n").replacing("\n", with: newline)
                output.append(SummaryMarkup.note(number: index + 1, body: body, header: note.header,
                    ending: note.ending, first: index == 0, last: index == order.count - 1, newline: newline))
            }
            output.appendGenerated(newline)
        }
        return output
    }

    private static func collectingNoteLinks(_ document: Markdown, into links: inout [String: Link]) -> SummarySourceText {
        var output = SummarySourceText()
        var removed = false
        for line in document.lines {
            if let header = document.definition(in: line), !header.label.hasPrefix("^"),
               let link = document.destination(at: header.body.lowerBound, to: header.body.upperBound, inline: false) {
                let label = key(header.label)
                if links[label] == nil { links[label] = link }
                removed = true
            } else {
                output.append(document.source, range: line.range)
            }
        }
        return removed ? output.trimmingNewlines() : output
    }

    /// Byte offsets keep arbitrary Unicode text intact while scanning ASCII markdown delimiters.
    private struct Markdown {
        struct Line {
            let range: Range<Int>
            let content: Range<Int>
        }
        let source: SummarySourceText
        let bytes: [UInt8]
        let lines: [Line]
        var literal: [Bool]
        var blockStarts: [Int: Int] = [:]
        var brackets: [Int: Int] = [:]
        var nestedBrackets: Set<Int> = []
        var tasks: Set<Int> = []

        init(_ source: SummarySourceText) {
            self.source = source
            bytes = source.bytes
            var rows: [Line] = []
            var start = 0
            for index in bytes.indices where bytes[index] == 10 {
                let end = index > start && bytes[index - 1] == 13 ? index - 1 : index
                rows.append(Line(range: start..<(index + 1), content: start..<end))
                start = index + 1
            }
            if start < bytes.count { rows.append(Line(range: start..<bytes.count, content: start..<bytes.count)) }
            lines = rows
            literal = Array(repeating: false, count: bytes.count)
            protectCode()
            var stack: [Int] = []
            var index = 0
            while index < bytes.count {
                if !literal[index], bytes[index] == 92, index + 1 < bytes.count, Self.punctuation(bytes[index + 1]) {
                    index += 2
                    continue
                }
                if !literal[index] {
                    if bytes[index] == 91 { stack.append(index) }
                    if bytes[index] == 93, let open = stack.popLast() {
                        brackets[open] = index
                        if let parent = stack.last { nestedBrackets.insert(parent) }
                    }
                }
                index += 1
            }
            for line in lines {
                var index = skipSpaces(line.content.lowerBound, to: line.content.upperBound)
                while index < line.content.upperBound, bytes[index] == 62 {
                    index = skipSpaces(index + 1, to: line.content.upperBound)
                }
                guard let content = listContent(at: index, to: line.content.upperBound) else { continue }
                index = content
                if index + 2 < line.content.upperBound, bytes[index] == 91,
                   [32, 88, 120].contains(bytes[index + 1]), bytes[index + 2] == 93,
                   index + 3 == line.content.upperBound || Self.space(bytes[index + 3]) {
                    tasks.insert(index)
                }
            }
        }

        func text(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }
        static func space(_ byte: UInt8) -> Bool { byte == 32 || byte == 9 }
        static func punctuation(_ byte: UInt8) -> Bool {
            (33...47).contains(byte) || (58...64).contains(byte) || (91...96).contains(byte) || (123...126).contains(byte)
        }
        func skipSpaces(_ start: Int, to end: Int) -> Int {
            var index = start
            while index < end, Self.space(bytes[index]) { index += 1 }
            return index
        }
        func indentation(in line: Line) -> Int {
            skipSpaces(line.content.lowerBound, to: line.content.upperBound) - line.content.lowerBound
        }

        private func listContent(at start: Int, to end: Int) -> Int? {
            var index = start
            if index < end, [45, 43, 42].contains(bytes[index]) {
                index += 1
            } else {
                while index < end, (48...57).contains(bytes[index]) { index += 1 }
                guard index > start, index - start <= 9, index < end, [46, 41].contains(bytes[index]) else { return nil }
                index += 1
            }
            guard index < end, Self.space(bytes[index]) else { return nil }
            return skipSpaces(index, to: end)
        }

        private mutating func protectCode() {
            var fence: (byte: UInt8, count: Int, quotes: Int, listIndent: Int?)?
            var listIndent: Int?
            var indentedCode = false
            var previousBlank = true
            var previousQuotes = 0
            var paragraphOpen = false
            var inlineBoundaries: Set<Int> = []
            for line in lines {
                var base = line.content.lowerBound
                var start = skipSpaces(base, to: line.content.upperBound)
                var quotes = 0
                while start < line.content.upperBound, bytes[start] == 62 {
                    quotes += 1
                    base = start + 1
                    if base < line.content.upperBound, Self.space(bytes[base]) { base += 1 }
                    start = skipSpaces(base, to: line.content.upperBound)
                }
                let indent = start - base
                let blank = start == line.content.upperBound
                if let open = fence, quotes < open.quotes || (!blank && indent < (open.listIndent ?? 0)) {
                    fence = nil
                    listIndent = nil
                }
                if blank || quotes != previousQuotes { inlineBoundaries.insert(line.range.lowerBound) }
                if blank { inlineBoundaries.insert(line.range.upperBound) }
                if quotes != previousQuotes { paragraphOpen = false }
                previousQuotes = quotes
                var blockLine = false
                if fence == nil, !blank {
                    let compact = bytes[start..<line.content.upperBound].filter { !Self.space($0) }
                    let rule = compact.count >= 3 && [45, 42, 95].contains(compact[0]) && compact.allSatisfy { $0 == compact[0] }
                    let ordered = (48...57).contains(bytes[start])
                    let startsAtOne = bytes[start] == 49 && start + 1 < line.content.upperBound && [46, 41].contains(bytes[start + 1])
                    if !rule, let content = listContent(at: start, to: line.content.upperBound),
                       !paragraphOpen || listIndent != nil || (content < line.content.upperBound && (!ordered || startsAtOne)) {
                        inlineBoundaries.insert(line.range.lowerBound)
                        listIndent = content - base
                        start = content
                    } else if indent < (listIndent ?? 0) {
                        inlineBoundaries.insert(line.range.lowerBound)
                        listIndent = nil
                    }
                    var headingEnd = start
                    while headingEnd < line.content.upperBound, bytes[headingEnd] == 35 { headingEnd += 1 }
                    let heading = (1...6).contains(headingEnd - start) &&
                        (headingEnd == line.content.upperBound || Self.space(bytes[headingEnd]))
                    if heading || rule {
                        blockLine = true
                        inlineBoundaries.insert(line.range.lowerBound)
                        inlineBoundaries.insert(line.range.upperBound)
                    }
                }
                let allowedIndent = indent <= 3 || listIndent.map { indent <= $0 + 3 } == true
                var end = start
                if start < line.content.upperBound, [96, 126].contains(bytes[start]) {
                    while end < line.content.upperBound, bytes[end] == bytes[start] { end += 1 }
                }
                let count = end - start
                if let open = fence {
                    for index in line.range { literal[index] = true }
                    if allowedIndent, count >= open.count, bytes[start] == open.byte,
                       skipSpaces(end, to: line.content.upperBound) == line.content.upperBound { fence = nil }
                } else if listIndent == nil, indent >= 4 || (start > base && bytes[base] == 9),
                          previousBlank || indentedCode {
                    for index in line.range { literal[index] = true }
                    indentedCode = true
                } else if allowedIndent, count >= 3,
                          bytes[start] != 96 || !bytes[end..<line.content.upperBound].contains(96) {
                    fence = (bytes[start], count, quotes, listIndent)
                    for index in line.range { literal[index] = true }
                } else if !blank {
                    indentedCode = false
                }
                previousBlank = blank
                paragraphOpen = !blank && !blockLine && !literal[line.range.lowerBound]
                if allowedIndent, !literal[line.range.lowerBound] {
                    blockStarts[line.range.lowerBound] = start
                }
            }
            // Pair exact-length backtick runs within each block. Reverse indexing
            // avoids repeatedly searching the suffix for unmatched inline delimiters.
            var index = 0
            while index < bytes.count {
                if literal[index] { index += 1; continue }
                var runs: [Range<Int>] = []
                let regionStart = index
                while index < bytes.count, !literal[index], index == regionStart || !inlineBoundaries.contains(index) {
                    if bytes[index] == 96 {
                        let start = index
                        while index < bytes.count, !literal[index], bytes[index] == 96 { index += 1 }
                        runs.append(start..<index)
                    } else { index += 1 }
                }
                var next: [Int: Int] = [:]
                var matches: [Int: Int] = [:]
                var escapedMatches: [Int: Int] = [:]
                for run in runs.indices.reversed() {
                    matches[run] = next[runs[run].count]
                    escapedMatches[run] = next[runs[run].count - 1]
                    next[runs[run].count] = run
                }
                var run = 0
                while run < runs.count {
                    let start = runs[run].lowerBound
                    var slash = start
                    while slash > 0, bytes[slash - 1] == 92 { slash -= 1 }
                    let escaped = !(start - slash).isMultiple(of: 2)
                    if let close = escaped ? escapedMatches[run] : matches[run] {
                        for position in (start + (escaped ? 1 : 0))..<runs[close].upperBound { literal[position] = true }
                        run = close + 1
                    } else { run += 1 }
                }
            }
        }

        func definition(in line: Line) -> (label: String, body: Range<Int>)? {
            guard let start = blockStarts[line.range.lowerBound], start < line.content.upperBound,
                  !literal[start], bytes[start] == 91, let close = brackets[start],
                  !nestedBrackets.contains(start),
                  close + 1 < line.content.upperBound, bytes[close + 1] == 58 else { return nil }
            let body = skipSpaces(close + 2, to: line.content.upperBound)
            return (text((start + 1)..<close), body..<line.content.upperBound)
        }

        /// Reads a destination and optional title, retaining the title in the resulting link.
        func destination(at start: Int, to end: Int, inline: Bool) -> Link? {
            var index = skipSpaces(start, to: end)
            let payloadStart = index
            let urlStart: Int
            let urlEnd: Int
            if index < end, bytes[index] == 60 {
                index += 1
                urlStart = index
                while index < end, bytes[index] != 62, bytes[index] != 10, bytes[index] != 13 {
                    if bytes[index] == 92, index + 1 < end { index += 1 }
                    index += 1
                }
                guard index < end, bytes[index] == 62 else { return nil }
                urlEnd = index
                index += 1
            } else {
                urlStart = index
                var depth = 0
                while index < end, !Self.space(bytes[index]), bytes[index] != 10, bytes[index] != 13 {
                    let byte = bytes[index]
                    if byte == 92, index + 1 < end { index += 2; continue }
                    if byte == 40 { depth += 1 }
                    if byte == 41 {
                        if depth == 0 { break }
                        depth -= 1
                    }
                    index += 1
                }
                guard depth == 0 else { return nil }
                urlEnd = index
            }
            let afterURL = index
            index = skipSpaces(index, to: end)
            if index > afterURL, index < end, [34, 39, 40].contains(bytes[index]) {
                let closing: UInt8 = bytes[index] == 40 ? 41 : bytes[index]
                index += 1
                while index < end, bytes[index] != closing, bytes[index] != 10, bytes[index] != 13 {
                    if bytes[index] == 92, index + 1 < end { index += 1 }
                    index += 1
                }
                guard index < end, bytes[index] == closing else { return nil }
                index += 1
            }
            let payloadEnd = index
            index = skipSpaces(index, to: end)
            if inline {
                guard index < end, bytes[index] == 41 else { return nil }
            } else {
                guard index == end, urlEnd > urlStart else { return nil }
            }
            return Link(destination: text(payloadStart..<payloadEnd), url: text(urlStart..<urlEnd), end: inline ? index + 1 : end)
        }

        private func topLevelImageParagraphs(omitted: [Bool]) -> [Int: Int] {
            let source = String(decoding: bytes, as: UTF8.self)
            guard source.contains("![") else { return [:] }
            let ns = source as NSString
            // Definitions have no displayed paragraph content. The source
            // scanner also protects tilde/indented code, which the engine's flat
            // block parser does not classify. Blank complete removed/code lines
            // while preserving UTF-16 offsets into the original source.
            let blockSource = lines.map { line -> String in
                let value = text(line.range)
                let removed = !omitted.isEmpty && line.range.allSatisfy { omitted[$0] }
                guard removed || line.range.allSatisfy({ literal[$0] }) else { return value }
                return value.unicodeScalars.map { scalar in
                    scalar == "\n" || scalar == "\r" ? String(scalar) : String(repeating: " ", count: scalar.utf16.count)
                }.joined()
            }.joined()
            var result: [Int: Int] = [:]
            for paragraph in MarkdownSourceStructure.topLevelParagraphs(in: blockSource) {
                let raw = ns.substring(with: paragraph)
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("!["), let local = raw.range(of: trimmed),
                      let base = Range(paragraph, in: source) else { continue }
                let offset = raw[..<local.lowerBound].utf8.count
                let start = source[..<base.lowerBound].utf8.count + offset
                result[start] = start + trimmed.utf8.count
            }
            return result
        }

        func render(omitted: [Bool] = [], links: [String: Link], noteNumber: (String) -> String?, blockImages: Bool = false) -> SummarySourceText {
            let imageParagraphs = blockImages ? topLevelImageParagraphs(omitted: omitted) : [:]
            let newline = bytes.contains(13) ? "\r\n" : "\n"
            var output = SummarySourceText()
            func appendLinkStart(_ range: Range<Int>) {
                if output.last == 33 {
                    var start = output.bytes.count - 1
                    while start > 0, output.bytes[start - 1] == 92 { start -= 1 }
                    if (output.bytes.count - 1 - start).isMultiple(of: 2) {
                        output.insertGenerated(92, at: output.bytes.count - 1)
                    }
                }
                output.appendGenerated("[", origin: source.origin(range))
            }
            var omittedCount = [0]
            for removed in omitted { omittedCount.append(omittedCount.last! + (removed ? 1 : 0)) }
            func intact(_ start: Int, _ end: Int) -> Bool {
                omitted.isEmpty || omittedCount[start] == omittedCount[end]
            }
            var endings: [(close: Int, end: Int, suffix: SummarySourceText)] = []
            var index = 0
            while index < bytes.count {
                if let ending = endings.last, index == ending.close {
                    output.append(ending.suffix)
                    index = ending.end; endings.removeLast()
                    continue
                }
                if !omitted.isEmpty, omitted[index] { index += 1; continue }
                if literal[index] { output.appendByte(source, at: index); index += 1; continue }
                if bytes[index] == 92, index + 1 < bytes.count, Self.punctuation(bytes[index + 1]) {
                    output.append(source, range: index..<(index + 2)); index += 2; continue
                }
                let image = bytes[index] == 33 && index + 1 < bytes.count && bytes[index + 1] == 91
                let open = image ? index + 1 : index
                let limit = endings.last?.close ?? bytes.count
                guard bytes[open] == 91, let close = brackets[open], close < limit,
                      !tasks.contains(open), intact(index, close + 1) else {
                    output.appendByte(source, at: index); index += 1; continue
                }
                let label = nestedBrackets.contains(open) ? nil : text((open + 1)..<close)
                if !image, let label, label.hasPrefix("^") {
                    if let number = noteNumber(key(label)) {
                        output.appendGenerated(number, origin: source.origin(index..<(close + 1)))
                    } else { output.append(source, range: index..<(close + 1)) }
                    index = close + 1; continue
                }
                if close + 1 < limit, bytes[close + 1] == 40,
                   let link = destination(at: close + 2, to: limit, inline: true) {
                    if image, blockImages, imageParagraphs[index] == link.end, link.hasImageDestination {
                        while output.last == 32 || output.last == 9 { output.removeLast() }
                        output.append(SummaryMarkup.image(caption: source.slice((open + 1)..<close), url: link.url,
                            original: source.origin(index..<link.end), newline: newline))
                        index = link.end; continue
                    }
                    if image, open + 1 == close {
                        appendLinkStart(index..<(open + 1))
                        output.appendGenerated(Self.urlLabel(link.url), origin: source.origin(index..<link.end))
                        output.append(source, range: close..<link.end)
                        index = link.end
                    } else {
                        appendLinkStart(index..<(open + 1))
                        endings.append((close, link.end, source.slice(close..<link.end)))
                        index = open + 1
                    }
                    continue
                }
                var end = close + 1
                var reference = label
                if end < limit, bytes[end] == 91, let referenceClose = brackets[end], referenceClose < limit {
                    reference = end + 1 == referenceClose ? label : text((end + 1)..<referenceClose)
                    end = referenceClose + 1
                }
                guard intact(index, end) else { output.appendByte(source, at: index); index += 1; continue }
                if let reference, let link = links[key(reference)] {
                    if image, blockImages, imageParagraphs[index] == end,
                       end > close + 3, bytes[close + 1] == 91, link.hasImageDestination {
                        while output.last == 32 || output.last == 9 { output.removeLast() }
                        output.append(SummaryMarkup.image(caption: source.slice((open + 1)..<close), url: link.url,
                            original: source.origin(index..<end), newline: newline))
                        index = end; continue
                    }
                    if image, open + 1 == close {
                        appendLinkStart(index..<(open + 1))
                        output.appendGenerated(Self.urlLabel(link.url) + "](" + link.destination + ")", origin: source.origin(index..<end))
                        index = end; continue
                    }
                    appendLinkStart(index..<(open + 1))
                    endings.append((close, end, SummarySourceText(generated: "](" + link.destination + ")", origin: source.origin(close..<end))))
                } else {
                    if image {
                        output.append(source, range: index..<end); index = end; continue
                    }
                    output.append(source, range: index..<(index + 1))
                    endings.append((close, end, source.slice(close..<end)))
                }
                index = open + 1
            }
            return output
        }

        private static func urlLabel(_ url: String) -> String {
            url.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
        }
    }
}
