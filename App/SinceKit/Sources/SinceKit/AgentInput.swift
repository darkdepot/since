import Foundation

/// Size and character rules for text an agent writes. The helper checks
/// before it sends a write and the app checks again before it stores one, so an
/// oversized or malformed value is refused with `invalid_request` and changes nothing.
///
/// The limits sit well above real content (a long meeting Summary is about 50 KB)
/// and far below the 16 MiB socket frame. They count characters, like every other
/// field limit in Since.
public enum AgentInput {
    /// One save_notes append.
    public static let notesAppend = 100_000
    /// The whole Summary of one meeting.
    public static let summary = 200_000
    /// A document body (save_document content, or the body after a patch).
    public static let document = 1_000_000
    /// Largest JSON line the helper reads from stdin or sends to the app: the socket frame.
    public static let frameBytes = 16 * 1024 * 1024

    /// The first control character `value` may not hold, or nil. Multi-line text
    /// keeps tab, line feed and carriage return; one-line text keeps none.
    /// C0 controls (NUL included), DEL, C1 controls and the bidi embedding, override and
    /// isolate controls (U+202A–U+202E, U+2066–U+2069) are refused: they reorder what the
    /// owner reads without being visible.
    static func controlCharacter(in value: String, multiline: Bool) -> Unicode.Scalar? {
        for scalar in value.unicodeScalars {
            let code = scalar.value
            if code < 0x20 {
                if multiline, code == 0x09 || code == 0x0A || code == 0x0D { continue }
                return scalar
            }
            if code == 0x7F || (0x80...0x9F).contains(code) { return scalar }
            if (0x202A...0x202E).contains(code) || (0x2066...0x2069).contains(code) { return scalar }
        }
        return nil
    }
    /// The reason `value` is refused, in English; nil when it is fine.
    static func problem(_ value: String, field: String, multiline: Bool, limit: Int? = nil) -> String? {
        if let scalar = controlCharacter(in: value, multiline: multiline) {
            let code = String(format: "U+%04X", scalar.value)
            return multiline
                ? "\(field) contains the control character \(code). Remove it: only tab and newline are allowed."
                : "\(field) contains the control character \(code). Pass one line without control characters."
        }
        if let limit, exceeds(value, limit) {
            return "\(field) is too long: at most \(limit) characters, got \(value.count)."
        }
        return nil
    }
    /// Throws `invalid_request` when `value` breaks a rule.
    static func check(_ value: String, field: String, multiline: Bool, limit: Int? = nil) throws {
        if let problem = problem(value, field: field, multiline: multiline, limit: limit) { throw CardReadError.invalid(problem) }
    }
    /// Throws `invalid_request` when `value` is longer than `limit` characters.
    static func checkLength(_ value: String, field: String, limit: Int) throws {
        if exceeds(value, limit) {
            throw CardReadError.invalid("\(field) is too long: at most \(limit) characters, got \(value.count).")
        }
    }
    /// Notes append text (already non-empty after trimming).
    static func checkNotes(_ text: String) throws { try check(text, field: "text", multiline: true, limit: notesAppend) }
    /// A Summary: never blank, at most `summary` characters, no control characters.
    static func checkSummary(_ content: String) throws {
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CardReadError.invalid("content is empty. Pass the complete Summary in markdown; an empty Summary is not stored.")
        }
        try check(content, field: "content", multiline: true, limit: summary)
    }
    /// Counting characters walks the whole string: decide by bytes when that settles it.
    private static func exceeds(_ value: String, _ limit: Int) -> Bool {
        let bytes = value.utf8.count
        if bytes <= limit { return false }
        // A character is at least one byte; most Swift characters stay within 4 bytes,
        // but grapheme clusters can be longer, so only the low side is a shortcut.
        return value.count > limit
    }
}
