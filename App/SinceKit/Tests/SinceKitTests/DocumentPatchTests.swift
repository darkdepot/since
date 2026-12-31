import XCTest
import GRDB
@testable import MarkdownEngine
@testable import SinceKit

/// Patch semantics, the line conflict check and the replacements the
/// open editor receives, without the app or the socket.
final class DocumentPatchTests: XCTestCase {
    private func applied(_ change: DocumentTextChange, to text: String) -> String {
        let result = NSMutableString(string: text)
        for item in change.replacements.sorted(by: { $0.range.location > $1.range.location }) {
            result.replaceCharacters(in: item.range, with: item.replacement)
        }
        return result as String
    }
    private func patch(_ ops: [DocumentPatchOperation], _ current: String, read: String? = nil) throws -> DocumentTextChange {
        let change = try DocumentPatch.apply(ops, current: current, read: read ?? current)
        XCTAssertEqual(applied(change, to: current), change.body, "Editor replacements reproduce the stored body")
        return change
    }
    private func assertError(_ expected: DocumentEditError, file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Any) {
        XCTAssertThrowsError(try body(), file: file, line: line) { XCTAssertEqual($0 as? DocumentEditError, expected, file: file, line: line) }
    }

    func testLinearExampleAndEveryOperationInOrder() throws {
        let text = "# План\n- спросить про сроки\n- итог"
        let change = try patch([.replace(old: "- спросить про сроки", new: "- спросить про сроки\n- спросить про лимиты")], text)
        XCTAssertEqual(change.body, "# План\n- спросить про сроки\n- спросить про лимиты\n- итог")
        XCTAssertEqual(change.replacements.count, 1)

        let all = try patch([.prepend("Вводная\n"), .insertBefore(anchor: "- итог", text: "- риск\n"),
                             .insertAfter(anchor: "# План", text: " 😀"), .append("\nКонец"),
                             .replace(old: "сроки", new: "даты")], text)
        XCTAssertEqual(all.body, "Вводная\n# План 😀\n- спросить про даты\n- риск\n- итог\nКонец")
        XCTAssertEqual(all.replacements.count, 5, "Separate pieces stay separate replacements, so the caret is not moved")
    }

    func testOverlappingAndAdjacentOperationsMergeIntoValidReplacements() throws {
        let text = "alpha beta gamma"
        let change = try patch([.replace(old: "beta", new: "B"), .insertBefore(anchor: " gamma", text: "!"),
                                .replace(old: "alpha ", new: "")], text)
        XCTAssertEqual(change.body, "B! gamma")
        XCTAssertEqual(change.replacements, [MarkdownTextReplacement(range: NSRange(location: 0, length: 10), replacement: "B!")])
        let empty = try patch([.prepend("A"), .append("B")], "")
        XCTAssertEqual(empty.body, "AB")
        // Identity replacements produce no editor change and no revision.
        XCTAssertTrue(try patch([.replace(old: "beta", new: "beta")], text).replacements.isEmpty)
    }

    func testAnchorsMustBeUniqueAtTheirOperationAndPresentInTheReadVersion() throws {
        let text = "one two one"
        assertError(.ambiguous(1)) { try DocumentPatch.apply([.replace(old: "one", new: "1")], current: text, read: text) }
        assertError(.anchorNotFound(2)) { try DocumentPatch.apply([.append("!"), .replace(old: "three", new: "3")], current: text, read: text) }
        // An anchor created by an earlier operation is not in the read version.
        assertError(.anchorNotFound(2)) { try DocumentPatch.apply([.replace(old: "two", new: "zwei"), .insertAfter(anchor: "zwei", text: "!")], current: text, read: text) }
        // Overlapping matches count: "aa" twice in "aaa".
        assertError(.ambiguous(1)) { try DocumentPatch.apply([.replace(old: "aa", new: "b")], current: "aaa", read: "aaa") }
        // A match splitting a composed character is not a match.
        assertError(.anchorNotFound(1)) { try DocumentPatch.apply([.replace(old: "e", new: "x")], current: "cafe\u{301}", read: "cafe\u{301}") }
    }

    func testPatchOnAnOlderRevisionKeepsTheOwnersEditsElsewhere() throws {
        let read = "# Prep\n- question one\n- question two\n- notes"
        let current = "# Prep\n- question one (owner)\n- question two\n- notes\n- owner line"
        let change = try patch([.replace(old: "- question two", new: "- question two\n- pricing"), .append("\nagent")], current, read: read)
        XCTAssertEqual(change.body, "# Prep\n- question one (owner)\n- question two\n- pricing\n- notes\n- owner line\nagent")
    }

    func testChangedTouchedLineVanishedOrMultipliedAnchorIsAConflict() throws {
        let read = "# Prep\n- question one\n- question two"
        // The owner typed into the line the anchor touches (an append to the line).
        assertError(.conflict) {
            try DocumentPatch.apply([.replace(old: "two", new: "2")], current: "# Prep\n- question one\n- question two!", read: read)
        }
        assertError(.conflict) {
            try DocumentPatch.apply([.insertAfter(anchor: "- question one", text: "x")], current: "# Prep\n- question one?\n- question two", read: read)
        }
        // Unique in the read version, then repeated by the owner elsewhere.
        assertError(.conflict) {
            try DocumentPatch.apply([.replace(old: "two", new: "2")], current: read + "\ntwo", read: read)
        }
        // Prepend and append never conflict.
        XCTAssertEqual(try patch([.prepend("A\n"), .append("\nZ")], read + " edited", read: read).body, "A\n" + read + " edited\nZ")
    }

    func testRefusalOrderConflictBeforeNotFoundAndAmbiguous() throws {
        let read = "a\nb\nb"
        let current = "a!\nb\nb"
        assertError(.conflict) {
            try DocumentPatch.apply([.replace(old: "missing", new: "x"), .replace(old: "a", new: "A")], current: current, read: read)
        }
        assertError(.anchorNotFound(1)) {
            try DocumentPatch.apply([.replace(old: "missing", new: "x"), .replace(old: "b", new: "B")], current: current, read: read)
        }
        assertError(.ambiguous(1)) { try DocumentPatch.apply([.replace(old: "b", new: "B")], current: current, read: read) }
    }

    func testWholeContentReplacementIsMinimalAndKeepsExactScalars() {
        let change = DocumentPatch.replace(current: "Hello world", with: "Hello brave world")
        XCTAssertEqual(change.replacements, [MarkdownTextReplacement(range: NSRange(location: 6, length: 0), replacement: "brave ")])
        let composed = DocumentPatch.replace(current: "caf\u{e9}", with: "cafe\u{301}")
        XCTAssertEqual(applied(composed, to: "caf\u{e9}"), "cafe\u{301}")
        XCTAssertTrue(DocumentPatch.replace(current: "same", with: "same").replacements.isEmpty)
    }

    func testRequestParsingAcceptsTheContractAndRejectsTheRest() throws {
        let id = UUID().uuidString
        let save = try DocumentSave(["id": id, "revision": 7, "patch": [["op": "replace", "old_string": "a", "new_string": ""],
                                                                        ["op": "append", "text": "z"]]])
        XCTAssertEqual(save.body, .patch([.replace(old: "a", new: ""), .append("z")]))
        XCTAssertEqual(save.revision, 7)
        XCTAssertNoThrow(try DocumentSave(["meeting": "Weekly", "title": "Prep", "content": "x", "icon": "file-text", "iconColor": "teal"]))
        XCTAssertNoThrow(try DocumentSave(["id": id, "removeMeetings": ["Weekly"]]))
        let invalid: [[String: Any]] = [
            ["meeting": "Weekly"],                                                   // create without title
            ["meeting": "Weekly", "title": "T", "revision": 1, "content": "x"],     // revision on create
            ["id": id, "content": "x"],                                              // content without revision
            ["id": id, "content": "x", "patch": [["op": "append", "text": "x"]], "revision": 1],
            ["id": id, "revision": 1],                                               // revision without body
            ["id": id],                                                              // nothing to change
            ["id": id, "meeting": "Weekly", "title": "x"],
            ["id": id, "revision": 1, "patch": []],
            ["id": id, "revision": 1, "patch": Array(repeating: ["op": "append", "text": "x"], count: 51)],
            ["id": id, "revision": 1, "patch": [["op": "replace", "old_string": "", "new_string": "x"]]],
            ["id": id, "revision": 1, "patch": [["op": "append", "text": "x", "anchor": "y"]]],
            ["id": id, "revision": 1, "patch": [["op": "delete", "text": "x"]]],
            ["id": id, "revision": true, "content": "x"],
            ["id": id, "revision": 1.5, "content": "x"],
            ["id": id, "addMeetings": []],
            ["id": id, "title": "two\nlines"],
            ["id": id, "iconColor": "teal"],
            ["id": "not-a-uuid", "title": "x"]
        ]
        for args in invalid { XCTAssertThrowsError(try DocumentSave(args), "\(args)") }
    }
}
