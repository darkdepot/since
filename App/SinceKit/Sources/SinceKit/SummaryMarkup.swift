import Foundation

/// Private display syntax is never persisted or copied. Source collisions are
/// escaped before generated markup is inserted, including inside footnote text.
enum SummaryMarkup {
    static let refOpen = "%%since-summary-ref:"
    static let refClose = ":since-summary%%"
    static let notesFence = "%%since-summary-notes%%"
    static let imageFence = "%%since-summary-image%%"
    static func reference(_ number: Int) -> String { refOpen + String(number) + refClose }
    static func note(number: Int, body: SummarySourceText, header: SummarySourceText, ending: SummarySourceText,
                     first: Bool, last: Bool, newline: String) -> SummarySourceText {
        var result = SummarySourceText()
        result.appendGenerated(notesFence + " \(number)" + (first ? " first" : "") + (last ? " last" : "") + newline,
                               origin: header.origin(0..<header.bytes.count))
        result.append(body)
        result.appendGenerated(" \u{FFFC}" + newline)
        result.appendGenerated(notesFence + newline, origin: ending.origin(0..<ending.bytes.count))
        return result
    }
    static func image(caption: SummarySourceText, url: String, original: Range<Int>?, newline: String) -> SummarySourceText {
        let address = Data(url.utf8).base64EncodedString()
        let text = plainCaption(caption)
        let label = text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? SummarySourceText() : text
        var result = SummarySourceText(generated: imageFence + " " + address + newline, origin: original)
        if !label.isEmpty { result.append(label); result.appendGenerated(newline) }
        result.appendGenerated(imageFence)
        return result
    }
    private static func plainCaption(_ source: SummarySourceText) -> SummarySourceText {
        var units: [(character: Character, range: Range<Int>)] = []
        var offset = 0
        for character in source.text {
            let end = offset + String(character).utf8.count
            units.append((character, offset..<end)); offset = end
        }
        var result = SummarySourceText(), index = 0
        var pendingNewline: Range<Int>?
        let punctuation = CharacterSet.punctuationCharacters.union(.symbols)
        while index < units.count {
            let start = units[index].range.lowerBound
            var character = units[index].character
            if character.isNewline {
                pendingNewline = (pendingNewline?.lowerBound ?? start)..<units[index].range.upperBound
                index += 1; continue
            }
            if let pendingNewline, !result.isEmpty {
                result.appendGenerated(" ", origin: source.origin(pendingNewline))
            }
            pendingNewline = nil
            if character == "\\", index + 1 < units.count,
               units[index + 1].character.unicodeScalars.allSatisfy({ $0.isASCII && punctuation.contains($0) }) {
                index += 1; character = units[index].character
            }
            if character.unicodeScalars.allSatisfy({ $0.isASCII && punctuation.contains($0) }) { result.appendGenerated("\\") }
            result.appendGenerated(String(character), origin: source.origin(start..<units[index].range.upperBound))
            index += 1
        }
        return result
    }
}
