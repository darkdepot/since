import Foundation

struct TranscriptPage {
    let text: String
    let totalChars: Int
    let offset: Int
    let nextCursor: String?

    var json: [String: Any] {
        var result: [String: Any] = ["text": text, "totalChars": totalChars, "offset": offset]
        if let nextCursor { result["nextCursor"] = nextCursor }
        return result
    }

    /// Count scalars, preserve all separators, and account for both layers of JSON escaping.
    static func make(_ text: String, offset: Int) throws -> TranscriptPage {
        let scalars = Array(text.unicodeScalars)
        guard offset >= 0, offset <= scalars.count else {
            throw MeetReadError.invalid("Pass cursor: the nextCursor of the previous transcript page, or omit it for the first page.")
        }
        func page(_ end: Int) -> TranscriptPage {
            TranscriptPage(text: String(String.UnicodeScalarView(scalars[offset..<end])), totalChars: scalars.count,
                           offset: offset, nextCursor: end < scalars.count ? String(end) : nil)
        }
        var end = min(offset + 20_000, scalars.count)
        // Leave room for JSON-RPC envelope/id outside the tool result.
        if try MCPJSON.string(MCPJSON.toolResult(page(end).json)).unicodeScalars.count > 21_744 {
            var low = offset + 1, high = end
            while low < high {
                let mid = (low + high + 1) / 2
                if try MCPJSON.string(MCPJSON.toolResult(page(mid).json)).unicodeScalars.count <= 21_744 { low = mid }
                else { high = mid - 1 }
            }
            end = low
        }
        if end < scalars.count {
            let slice = String(String.UnicodeScalarView(scalars[offset..<end]))
            let header = try NSRegularExpression(pattern: #"(?m)^\*\*[^\n]+\*\* · [0-9]{2,}:[0-9]{2}"#)
            let starts = header.matches(in: slice, range: NSRange(slice.startIndex..., in: slice)).compactMap { match -> Int? in
                guard let range = Range(match.range, in: slice) else { return nil }
                let count = slice[..<range.lowerBound].unicodeScalars.count
                return count > 0 ? offset + count : nil
            }
            if let boundary = starts.last { end = boundary }
            else if let newline = (offset..<end).last(where: { scalars[$0] == "\n" }) { end = newline + 1 }
            else if let space = (offset..<end).last(where: { CharacterSet.whitespaces.contains(scalars[$0]) }) { end = space + 1 }
        }
        return page(end)
    }
}

// One serializer for wire messages and nested text content keeps size checks honest.
enum MCPJSON {
    static func string(_ object: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }
    static func toolResult(_ object: [String: Any]) throws -> [String: Any] {
        ["content": [["type": "text", "text": try string(object)]]]
    }
}
