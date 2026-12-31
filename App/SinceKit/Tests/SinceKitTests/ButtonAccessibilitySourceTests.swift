import XCTest
@testable import MeetKit

final class ButtonAccessibilitySourceTests: XCTestCase {
    private var sources: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
    }

    func testButtonBodiesDoNotOverrideCallerWithFixedAccessibilityLabels() throws {
        let design = sources.appendingPathComponent("MeetKit/DesignSystem")
        let button = try String(contentsOf: design.appendingPathComponent("Buttons.swift"))
            .components(separatedBy: "struct MeetButtonStyle:")[0]
        let menu = try String(contentsOf: design.appendingPathComponent("MeetMenuButton.swift"))
            .components(separatedBy: "private struct MeetMenuAnchor:")[0]
        let fixedLabel = try NSRegularExpression(pattern: #"\.accessibilityLabel\s*\(\s*""#)
        for (name, source) in [("MeetButton", button), ("MeetMenuButton", menu)] {
            XCTAssertEqual(fixedLabel.numberOfMatches(in: source, range: NSRange(source.startIndex..., in: source)), 0, name)
            XCTAssertFalse(source.contains("\"Action\""), name)
            XCTAssertFalse(source.contains("\"Back to Home\""), name)
        }
        XCTAssertTrue(menu.contains("var label: String = \"Meeting actions\""), "Menu label must be a replaceable parameter default")
        XCTAssertTrue(menu.contains(".accessibilityLabel(label)"))
        XCTAssertEqual(MeetMenuButton(label: "Custom note actions", action: {}).label, "Custom note actions")
    }

    func testEveryIconOnlyButtonCallInSourcesHasAnExternalLabelInTheSameExpression() throws {
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        let calls = try NSRegularExpression(pattern: #"\bMeet(?:Menu)?Button\s*\("#)
        let title = try NSRegularExpression(pattern: #"\btitle\s*:"#)
        let emptyTitle = try NSRegularExpression(pattern: #"\btitle\s*:\s*""\s*[,)]"#)
        var iconOnlyCount = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            let source = try String(contentsOf: file)
            for match in calls.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                let start = try XCTUnwrap(Range(match.range, in: source)).lowerBound
                let open = source.index(try XCTUnwrap(Range(match.range, in: source)).upperBound, offsetBy: -1)
                let end = try balancedEnd(in: source, at: open)
                let arguments = String(source[open..<end])
                let range = NSRange(arguments.startIndex..., in: arguments)
                if title.firstMatch(in: arguments, range: range) != nil && emptyTitle.firstMatch(in: arguments, range: range) == nil { continue }
                iconOnlyCount += 1
                let expression = try buttonExpression(in: source, start: start, argumentsEnd: end)
                XCTAssertTrue(expression.contains(".accessibilityLabel("), "Unlabelled icon-only button in \(file.lastPathComponent): \(expression)")
            }
        }
        XCTAssertGreaterThan(iconOnlyCount, 0, "The source check must inspect real button calls")
    }

    // Read just the call, optional action closure, and chained modifiers. The next
    // statement's label cannot accidentally satisfy an unlabelled button.
    private func buttonExpression(in source: String, start: String.Index, argumentsEnd: String.Index) throws -> String {
        var cursor = argumentsEnd
        func skipSpace() { while cursor < source.endIndex && source[cursor].isWhitespace { cursor = source.index(after: cursor) } }
        skipSpace()
        if cursor < source.endIndex && source[cursor] == "{" { cursor = try balancedEnd(in: source, at: cursor) }
        while true {
            skipSpace()
            guard cursor < source.endIndex, source[cursor] == "." else { break }
            cursor = source.index(after: cursor)
            while cursor < source.endIndex && (source[cursor].isLetter || source[cursor].isNumber || source[cursor] == "_") { cursor = source.index(after: cursor) }
            skipSpace()
            guard cursor < source.endIndex, source[cursor] == "(" else { break }
            cursor = try balancedEnd(in: source, at: cursor)
        }
        return String(source[start..<cursor])
    }
    private func balancedEnd(in source: String, at start: String.Index) throws -> String.Index {
        var cursor = start, depth = 0, quoted = false, escaped = false
        while cursor < source.endIndex {
            let character = source[cursor]
            if quoted {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { quoted = false }
            } else if character == "\"" { quoted = true }
            else if character == "(" || character == "{" || character == "[" { depth += 1 }
            else if character == ")" || character == "}" || character == "]" {
                depth -= 1
                if depth == 0 { return source.index(after: cursor) }
            }
            cursor = source.index(after: cursor)
        }
        throw NSError(domain: "Unbalanced button source expression", code: 1)
    }
}
