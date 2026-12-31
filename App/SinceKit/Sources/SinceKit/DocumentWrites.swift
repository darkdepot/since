import Foundation
import GRDB
import MarkdownEngine

/// Refusals of an agent document write (save_document). A refusal never changes the document.
public enum DocumentEditError: LocalizedError, Equatable {
    /// The document changed after the agent read it (also: content with an old revision).
    case conflict
    /// Operation number (1-based) whose anchor is missing.
    case anchorNotFound(Int)
    /// Operation number (1-based) whose anchor occurs more than once.
    case ambiguous(Int)
    /// The version the agent read is no longer kept.
    case stale
    case lastMeeting
    /// The owner kept composing with an input method for longer than the wait.
    case editing

    public var code: String {
        switch self {
        case .conflict: return "conflict"
        case .anchorNotFound: return "not_found"
        case .ambiguous: return "ambiguous"
        case .stale: return "stale"
        case .lastMeeting: return "last_meeting"
        case .editing: return "editing"
        }
    }
    public var errorDescription: String? {
        switch self {
        case .conflict:
            return "The document changed after you read it. Read it again with get_document and repeat save_document with the new revision."
        case .anchorNotFound(let index):
            return "Operation \(index): the anchor is not in the version you read. Read get_document again and pass an exact piece of the text."
        case .ambiguous(let index):
            return "Operation \(index): the anchor occurs more than once. Pass a longer piece that occurs exactly once."
        case .stale:
            return "The version you read is no longer kept. Read the document again with get_document and repeat save_document with the new revision."
        case .lastMeeting:
            return "A document keeps at least one meeting: its last meeting can't be removed."
        case .editing:
            return "The owner is typing in this document. Repeat save_document in a few seconds."
        }
    }
}

/// One piece of a save_document patch, applied in order.
public enum DocumentPatchOperation: Equatable, Sendable {
    case replace(old: String, new: String)
    case insertBefore(anchor: String, text: String)
    case insertAfter(anchor: String, text: String)
    case prepend(String)
    case append(String)

    static let maximumCount = 50
    static let names = ["replace", "insert_before", "insert_after", "prepend", "append"]

    var anchor: String? {
        switch self {
        case .replace(let old, _): return old
        case .insertBefore(let anchor, _), .insertAfter(let anchor, _): return anchor
        case .prepend, .append: return nil
        }
    }

    init(json value: Any, index: Int) throws {
        let label = "patch[\(index)]"
        guard let object = value as? [String: Any], let op = object["op"] as? String else {
            throw CardReadError.invalid("\(label): pass an object with op: \(Self.names.joined(separator: ", ")).")
        }
        func string(_ key: String, empty: Bool = false) throws -> String {
            guard let text = object[key] as? String else { throw CardReadError.invalid("\(label): pass \(key) as a string.") }
            guard empty || !text.isEmpty else { throw CardReadError.invalid("\(label): \(key) can't be empty.") }
            try AgentInput.check(text, field: "\(label).\(key)", multiline: true, limit: AgentInput.document)
            return text
        }
        func keys(_ allowed: Set<String>) throws {
            guard Set(object.keys) == allowed.union(["op"]) else {
                throw CardReadError.invalid("\(label): op \(op) takes exactly \(allowed.sorted().joined(separator: ", ")).")
            }
        }
        switch op {
        case "replace":
            try keys(["old_string", "new_string"])
            self = .replace(old: try string("old_string"), new: try string("new_string", empty: true))
        case "insert_before":
            try keys(["anchor", "text"])
            self = .insertBefore(anchor: try string("anchor"), text: try string("text"))
        case "insert_after":
            try keys(["anchor", "text"])
            self = .insertAfter(anchor: try string("anchor"), text: try string("text"))
        case "prepend":
            try keys(["text"]); self = .prepend(try string("text"))
        case "append":
            try keys(["text"]); self = .append(try string("text"))
        default:
            throw CardReadError.invalid("\(label): unknown op. Use \(Self.names.joined(separator: ", ")).")
        }
    }
}

/// Parsed save_document intent. The helper validates it before sending; the app
/// parses the same fields again and owns resolution, revision checks and writes.
struct DocumentSave: Sendable {
    public enum Body: Sendable, Equatable {
        case unchanged
        case content(String)
        case patch([DocumentPatchOperation])
    }
    public let id: UUID?
    /// Create only: the meeting reference (resolved to a card id by the app).
    public internal(set) var meeting: String?
    public let title: String?
    public let icon: CardIcon?
    public let body: Body
    public let revision: Int64?
    public internal(set) var addMeetings: [String]
    public internal(set) var removeMeetings: [String]

    static let fields: Set<String> = ["id", "meeting", "title", "content", "patch", "revision", "icon", "iconColor", "addMeetings", "removeMeetings"]
    static let maximumMeetings = 20

    init(_ args: [String: Any], isEmojiRenderable: (String) -> Bool = EmojiGlyphs.isRenderable) throws {
        func string(_ key: String) throws -> String? {
            guard let value = args[key] else { return nil }
            guard let text = value as? String else { throw CardReadError.invalid("Pass \(key) as a string; null is invalid.") }
            return text
        }
        func references(_ key: String) throws -> [String] {
            guard let value = args[key] else { return [] }
            guard let items = value as? [Any], !items.isEmpty, items.count <= Self.maximumMeetings,
                  let strings = items as? [String], strings.allSatisfy({ !$0.isEmpty }) else {
                throw CardReadError.invalid("Pass \(key) as an array of 1 to \(Self.maximumMeetings) meeting ids or exact titles.")
            }
            return strings
        }
        if let raw = try string("id") {
            guard let id = UUID(uuidString: raw) else { throw CardReadError.invalid("Pass id: the document id (UUID) from list_documents or get_meeting documents.") }
            self.id = id
        } else { id = nil }
        meeting = try string("meeting")
        title = try string("title").map { try CardTextLimit.validate($0, field: "title") }
        if title?.isEmpty == true {
            throw CardReadError.invalid("title is blank. Pass a document title: one line, at most \(CardTextLimit.maximum) characters.")
        }
        icon = try MeetingCardUpdate.icon(try string("icon"), color: try string("iconColor"), isEmojiRenderable: isEmojiRenderable)
        let content = try string("content")
        if let content { try AgentInput.check(content, field: "content", multiline: true, limit: AgentInput.document) }
        var operations: [DocumentPatchOperation]?
        if let value = args["patch"] {
            guard let items = value as? [Any], !items.isEmpty, items.count <= DocumentPatchOperation.maximumCount else {
                throw CardReadError.invalid("Pass patch as an array of 1 to \(DocumentPatchOperation.maximumCount) operations.")
            }
            operations = try items.enumerated().map { try DocumentPatchOperation(json: $1, index: $0) }
        }
        if let value = args["revision"] {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.rounded(.towardZero) == number.doubleValue, number.doubleValue >= 1,
                  number.doubleValue < 9e15 else {
                throw CardReadError.invalid("Pass revision: the whole number from get_document.")
            }
            revision = number.int64Value
        } else { revision = nil }
        addMeetings = try references("addMeetings")
        removeMeetings = try references("removeMeetings")
        guard content == nil || operations == nil else {
            throw CardReadError.invalid("Pass content (the whole text) or patch (pieces), not both.")
        }
        body = content.map(Body.content) ?? operations.map(Body.patch) ?? .unchanged
        if id == nil {
            guard let meeting, !meeting.isEmpty, title != nil else {
                throw CardReadError.invalid("To create pass meeting and title (optionally content and icon); to edit pass the document id.")
            }
            guard operations == nil, revision == nil, addMeetings.isEmpty, removeMeetings.isEmpty else {
                throw CardReadError.invalid("A create takes no patch, revision, addMeetings or removeMeetings: create the document, then edit it by id.")
            }
        } else {
            guard meeting == nil else { throw CardReadError.invalid("An edit by id takes no meeting: change meetings with addMeetings and removeMeetings.") }
            if body != .unchanged, revision == nil {
                throw CardReadError.invalid("content and patch need the revision from get_document.")
            }
            if body == .unchanged, revision != nil {
                throw CardReadError.invalid("Pass revision only with content or patch.")
            }
            guard title != nil || icon != nil || body != .unchanged || !addMeetings.isEmpty || !removeMeetings.isEmpty else {
                throw CardReadError.invalid("Pass at least one change: title, icon, content, patch, addMeetings or removeMeetings.")
            }
        }
    }
}

/// The text change of one save, both as the new body and as non-overlapping
/// replacements of the current text (for the open editor's single undo step).
struct DocumentTextChange: Equatable {
    let body: String
    let replacements: [MarkdownTextReplacement]
}

enum DocumentPatch {
    /// Applies a whole-content replacement or a patch to `current`. `read` is the
    /// body the agent read (equal to `current` when the revision is current).
    /// Order of refusals: conflict (touched lines changed, a unique anchor vanished
    /// or multiplied), then not_found/ambiguous in the read version, then in the
    /// text at the time of each operation.
    static func apply(_ operations: [DocumentPatchOperation], current: String, read: String) throws -> DocumentTextChange {
        let readText = read as NSString, currentText = current as NSString
        if read != current {
            let changed = changedLines(from: read, to: current)
            for operation in operations {
                guard let anchor = operation.anchor else { continue } // prepend/append never conflict
                let inRead = occurrences(of: anchor, in: readText)
                guard inRead.count == 1, let range = inRead.first else { continue }
                let first = line(at: range.location, in: readText), last = line(at: NSMaxRange(range) - 1, in: readText)
                if (first...last).contains(where: changed.contains) { throw DocumentEditError.conflict }
                if occurrences(of: anchor, in: currentText).count != 1 { throw DocumentEditError.conflict }
            }
        }
        for (index, operation) in operations.enumerated() {
            guard let anchor = operation.anchor else { continue }
            switch occurrences(of: anchor, in: readText).count {
            case 0: throw DocumentEditError.anchorNotFound(index + 1)
            case 1: break
            default: throw DocumentEditError.ambiguous(index + 1)
            }
        }
        var edits = EditList(current)
        for (index, operation) in operations.enumerated() {
            func locate(_ anchor: String) throws -> NSRange {
                let found = occurrences(of: anchor, in: edits.text)
                guard let range = found.first else { throw DocumentEditError.anchorNotFound(index + 1) }
                guard found.count == 1 else { throw DocumentEditError.ambiguous(index + 1) }
                return range
            }
            switch operation {
            case .replace(let old, let new):
                edits.replace(try locate(old), with: new)
            case .insertBefore(let anchor, let text):
                edits.replace(NSRange(location: try locate(anchor).location, length: 0), with: text)
            case .insertAfter(let anchor, let text):
                edits.replace(NSRange(location: NSMaxRange(try locate(anchor)), length: 0), with: text)
            case .prepend(let text):
                edits.replace(NSRange(location: 0, length: 0), with: text)
            case .append(let text):
                edits.replace(NSRange(location: edits.text.length, length: 0), with: text)
            }
        }
        return edits.change(of: currentText)
    }

    /// Whole content: one replacement between the common prefix and suffix,
    /// compared by exact scalars so canonically equal forms are not merged.
    static func replace(current: String, with content: String) -> DocumentTextChange {
        let old = Array(current), new = Array(content)
        func same(_ a: Character, _ b: Character) -> Bool { a.unicodeScalars.elementsEqual(b.unicodeScalars) }
        var prefix = 0
        while prefix < min(old.count, new.count), same(old[prefix], new[prefix]) { prefix += 1 }
        var suffix = 0
        while suffix < min(old.count, new.count) - prefix, same(old[old.count - 1 - suffix], new[new.count - 1 - suffix]) { suffix += 1 }
        guard prefix + suffix < max(old.count, new.count) else { return DocumentTextChange(body: content, replacements: []) }
        func utf16(_ characters: ArraySlice<Character>) -> Int { characters.reduce(0) { $0 + $1.utf16.count } }
        let start = utf16(old[..<prefix]), removed = utf16(old[prefix..<(old.count - suffix)])
        let inserted = String(new[prefix..<(new.count - suffix)])
        return DocumentTextChange(body: content, replacements: [MarkdownTextReplacement(range: NSRange(location: start, length: removed), replacement: inserted)])
    }

    /// Literal UTF-16 matches whose ends fall on composed-character boundaries,
    /// overlapping matches included; stops after two (only 0, 1 or "more" matter).
    static func occurrences(of needle: String, in text: NSString) -> [NSRange] {
        var result: [NSRange] = [], start = 0
        func isBoundary(_ location: Int) -> Bool {
            location == 0 || location == text.length || text.rangeOfComposedCharacterSequence(at: location).location == location
        }
        while start < text.length, result.count < 2 {
            let found = text.range(of: needle, options: .literal, range: NSRange(location: start, length: text.length - start))
            guard found.location != NSNotFound else { break }
            if isBoundary(found.location), isBoundary(NSMaxRange(found)) { result.append(found) }
            start = found.location + 1
        }
        return result
    }
    private static func line(at location: Int, in text: NSString) -> Int {
        var count = 0, position = 0
        while position < location {
            let found = text.range(of: "\n", options: .literal, range: NSRange(location: position, length: location - position))
            guard found.location != NSNotFound else { break }
            count += 1; position = found.location + 1
        }
        return count
    }
    /// Indexes of lines of `read` that are gone or changed in `current`, by a
    /// line diff (appending to a line changes it). Deliberately coarse.
    static func changedLines(from read: String, to current: String) -> Set<Int> {
        let old = read.components(separatedBy: "\n"), new = current.components(separatedBy: "\n")
        var prefix = 0
        while prefix < min(old.count, new.count), old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(old.count, new.count) - prefix, old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        let oldMiddle = Array(old[prefix..<(old.count - suffix)]), newMiddle = Array(new[prefix..<(new.count - suffix)])
        var changed = Set<Int>()
        for change in newMiddle.difference(from: oldMiddle) {
            if case .remove(let offset, _, _) = change { changed.insert(prefix + offset) }
        }
        return changed
    }

    /// Replacements recorded in the original text's coordinates while the
    /// operations run on the evolving text. Touching or overlapping edits merge.
    private struct EditList {
        private(set) var text: NSMutableString
        private var edits: [MarkdownTextReplacement] = [] // ranges in the original text, ascending
        init(_ original: String) { text = NSMutableString(string: original) }

        private func delta(_ edit: MarkdownTextReplacement) -> Int { (edit.replacement as NSString).length - edit.range.length }

        mutating func replace(_ range: NSRange, with string: String) {
            // Current-text spans of the recorded edits.
            var shift = 0
            var spans: [(start: Int, end: Int, shiftBefore: Int)] = []
            for edit in edits {
                let start = edit.range.location + shift
                spans.append((start, start + (edit.replacement as NSString).length, shift))
                shift += delta(edit)
            }
            let touching = spans.indices.filter { spans[$0].start <= NSMaxRange(range) && spans[$0].end >= range.location }
            if touching.isEmpty {
                let before = spans.firstIndex { $0.start > range.location } ?? spans.count
                let shiftBefore = before < spans.count ? spans[before].shiftBefore : shift
                text.replaceCharacters(in: range, with: string)
                edits.insert(MarkdownTextReplacement(range: NSRange(location: range.location - shiftBefore, length: range.length), replacement: string), at: before)
                return
            }
            let first = touching.first!, last = touching.last!
            let spanStart = min(range.location, spans[first].start), spanEnd = max(NSMaxRange(range), spans[last].end)
            let originalStart = spanStart == spans[first].start ? edits[first].range.location : spanStart - spans[first].shiftBefore
            let originalEnd = spanEnd == spans[last].end ? NSMaxRange(edits[last].range)
                : spanEnd - spans[last].shiftBefore - delta(edits[last])
            text.replaceCharacters(in: range, with: string)
            let newEnd = spanEnd + (string as NSString).length - range.length
            let merged = MarkdownTextReplacement(range: NSRange(location: originalStart, length: originalEnd - originalStart),
                                                 replacement: text.substring(with: NSRange(location: spanStart, length: newEnd - spanStart)))
            edits.replaceSubrange(first...last, with: [merged])
        }
        func change(of original: NSString) -> DocumentTextChange {
            let effective = edits.filter { original.substring(with: $0.range) != $0.replacement }
            return DocumentTextChange(body: text as String, replacements: effective)
        }
    }
}

/// What a save will change, computed against one stored state of the document.
struct DocumentSavePlan {
    let document: MeetingDocument
    /// Nil when the body stays as it is.
    let change: DocumentTextChange?
}

extension AppDatabase {
    /// Read-only: checks the document, revision and patch against the stored body.
    static func planDocumentSave(_ save: DocumentSave, in db: Database) throws -> DocumentSavePlan {
        guard let id = save.id, let document = try document(id, in: db) else { throw DocumentError.notFound }
        // A revision the document never had is a wrong value, not a conflict.
        if let revision = save.revision, revision > document.revision {
            throw CardReadError.invalid("revision \(revision) does not exist: the document is at revision \(document.revision). Pass the revision you read with get_document.")
        }
        switch save.body {
        case .unchanged:
            return DocumentSavePlan(document: document, change: nil)
        case .content(let content):
            guard save.revision == document.revision else { throw DocumentEditError.conflict }
            let change = DocumentPatch.replace(current: document.body, with: content)
            return DocumentSavePlan(document: document, change: change.replacements.isEmpty ? nil : change)
        case .patch(let operations):
            guard let revision = save.revision else { throw DocumentEditError.conflict }
            let read: String
            if revision == document.revision { read = document.body }
            else if revision < document.revision,
                    let version = try String.fetchOne(db, sql: "SELECT body FROM documentVersions WHERE documentID = ? AND revision = ?",
                                                      arguments: [id.uuidString, revision]) { read = version }
            else if revision < document.revision { throw DocumentEditError.stale }
            else { throw DocumentEditError.conflict }
            let change = try DocumentPatch.apply(operations, current: document.body, read: read)
            // Each piece is bounded on its own; the patched body has the same limit as content.
            // Only the size: the owner's own text may hold anything.
            try AgentInput.checkLength(change.body, field: "The patched document", limit: AgentInput.document)
            return DocumentSavePlan(document: document, change: change.replacements.isEmpty ? nil : change)
        }
    }
    /// One transaction: body (revision + 1 and a version, only when it changes),
    /// title, icon and meetings (no revision change). The plan must still match
    /// the stored document; `live` events are stored first, as for links.
    static func commitDocumentSave(_ save: DocumentSave, plan: DocumentSavePlan, live: [CalendarMeeting], profileColor: NoteTileColor,
                                   timeZone: TimeZone, at date: Date, in db: Database) throws -> MeetingDocument {
        guard let id = save.id, let current = try document(id, in: db) else { throw DocumentError.notFound }
        guard current.revision == plan.document.revision, current.body == plan.document.body else { throw DocumentEditError.conflict }
        let stamp = timestamp(date)
        if let change = plan.change { _ = try saveDocumentBody(id, body: change.body, at: date, in: db) }
        let title = save.title ?? current.title
        let (icon, color) = try save.icon.map { try documentIcon($0) } ?? (current.icon, current.iconColor)
        if title != current.title || icon != current.icon || color != current.iconColor {
            try db.execute(sql: "UPDATE documents SET title = ?, icon = ?, iconColor = ?, updatedAt = ? WHERE id = ?",
                           arguments: [title, icon, color, stamp, id.uuidString])
        }
        if !save.addMeetings.isEmpty || !save.removeMeetings.isEmpty {
            for meeting in live where try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM notes WHERE id = ? UNION ALL SELECT 1 FROM meetings WHERE id = ?)",
                                                         arguments: [meeting.id.uuidString, meeting.id.uuidString]) == false {
                try store(meeting, in: db, profileColor: profileColor)
            }
            // The app resolved references to ids: each loads only its own card.
            for reference in save.addMeetings {
                try linkDocument(id, to: try MeetingCardResolver.resolve(reference, timeZone: timeZone, in: db).id, in: db)
            }
            for reference in save.removeMeetings {
                try db.execute(sql: "DELETE FROM documentMeetings WHERE documentID = ? AND cardID = ?",
                               arguments: [id.uuidString, try MeetingCardResolver.resolve(reference, timeZone: timeZone, in: db).id.uuidString])
            }
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM documentMeetings WHERE documentID = ?)", arguments: [id.uuidString]) == true else {
                throw DocumentEditError.lastMeeting
            }
        }
        return try document(id, in: db)!
    }
}
