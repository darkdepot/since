import Foundation
import CoreFoundation
import GRDB
import Darwin

/// Line-delimited JSON-RPC over stdio. Reads locally; authenticated app channel owns writes/calendar.
public final class MCPServer {
    public static let instructions = """
        Use list_meetings to find meetings, get_meeting for details, get_transcript for text. Reading stored data works even when Since is closed. save_notes, save_summary, every other write and when=upcoming require running Since. Notes are append-only; save_notes never replaces owner text; repeating the final block returns already_added. Summary is replaced entirely.
        On outcome_unknown never retry blindly: read first (get_meeting for notes, summary, writtenAt, links and card fields; get_document, get_person, get_company or get_promise/list_promises for the rest). Use returned ids; follow cursor or nextCursor to the end.
        get_meeting returns notes, summary, links, documents, promises, participants and companies. update_meeting changes title, description and icon of any meeting, live events too: omitted fields stay, empty clears, null is invalid. save_link adds a URL or edits a link by id; delete_link removes one.
        Documents: list_documents searches titles or lists one meeting's documents; get_document reads by id or exact title. save_document creates on a meeting or edits by id with the revision you read, whole content or an all-or-nothing patch; on conflict or stale read again, on editing retry. Agents never delete documents.
        People: each email invitee (not the owner, rooms or groups) is a person; get_profile reads the owner's name and emails (read only). list_people filters by query, label, company and sorts by name or lastMeetingAt; get_person takes an id, email or exact name; list_meetings(person) lists their meetings. save_person creates by email or edits by id; label is a list_labels name; a company set by hand is never relinked by domain. delete_person only without meetings.
        Companies: a person joins the company of their work email domain (never personal mail) until set by hand. list_companies and get_company (id, domain or exact name) read companies with people and meeting counts; list_meetings(company) lists their meetings. save_company, merge_companies and delete_company (only without people) write.
        Promises: what the owner owes (direction owe) or is owed (owed). list_promise_statuses lists the owner's statuses by stage (triage, backlog, unstarted, started, completed, canceled). list_promises filters by status (open, closed, a stage or a status name), direction, person, meeting, overdue, dueBefore and dueAfter; get_promise (id or exact title) adds history. save_promise creates only in triage (New): first check list_promises, a promise said again at another meeting gets mention, not a new one. Close to a completed status only with proof (exact quote within 2 s of at, or url), to a canceled one only with reason; removeLinks unlinks. No deletion. save_promise_comment comments or replies (one level) under your name; edit only your own comments, never delete.
        Search uses word prefixes, not meaning: past searches titles and transcripts, upcoming titles only, Summary never. Past calendar-only meetings appear when they have Notes, Summary, documents, a custom title, description or icon. Upcoming covers seven days by default, at most 30, ongoing included; live events are read only while Since runs. Writes never create meetings, except that update_meeting, save_notes, save_document and save_promise store a live event. Never invent missing information. Date-only bounds use this Mac's timezone; timestamps without an offset are UTC. Titles match exactly, case insensitive. Meeting errors: meeting_not_found, ambiguous (pass a candidate id), invalid_request. An upcoming row with ambiguous=true lists recording candidates: use a candidate id for reads and writes. Use fields to limit metadata.
        Errors carry a snake_case code and a recovery hint; *_taken and link_exists return the existing id.
        Spaces: read get_meeting space first.
        """
    let database: () throws -> AppDatabase
    let now: () -> Date
    let timeZone: TimeZone
    /// The app's feed settings, read on every call: counts follow the People screen.
    let feed: () -> PersonFeedSettings
    let channel: AgentSocketClient
    /// `--agent <name>` from the helper's arguments; wins over clientInfo.
    private let agentOverride: String?
    /// `clientInfo.name` from initialize.
    private var clientName: String?
    /// The name written into promise history: `--agent`, else clientInfo.name, else «Agent».
    var agentName: String { PromiseActor.agentName(agentOverride ?? clientName) }
    /// An upcoming page cursor: the filters, the absolute window and the last row returned.
    /// `snapshot` names the list this process assembled; another process asks Since again.
    private struct UpcomingCursor: Codable {
        let query: String; let from: String?; let to: String?; let person: String?; let company: String?
        let start: Date; let end: Date; let lastID: String; let lastDate: String; let snapshot: UUID
    }
    /// Lists this process assembled, so the next pages keep their rows and order (at most 8).
    private var upcomingSnapshots: [UUID: [[String: Any]]] = [:]
    private var upcomingSnapshotOrder: [UUID] = []

    public init(url: URL = AppDatabase.defaultURL, socketDirectory: URL = AgentChannel.directory, appIdentifier: String? = nil,
                agentName: String? = nil) {
        channel = AgentSocketClient(directory: socketDirectory); agentOverride = agentName
        let shared = SharedReadOnlyDatabase(url: url)
        database = { try shared.get() }; now = Date.init; timeZone = .current
        feed = { appIdentifier.flatMap(UserDefaults.init(suiteName:)).map(PersonFeedSettings.init(defaults:)) ?? PersonFeedSettings() }
    }
    init(database: AppDatabase, now: @escaping () -> Date = Date.init, timeZone: TimeZone = .current, socketDirectory: URL = URL(fileURLWithPath: "/nonexistent-since-test"),
         feed: @escaping () -> PersonFeedSettings = { PersonFeedSettings() }, agentName: String? = nil) {
        channel = AgentSocketClient(directory: socketDirectory); agentOverride = agentName
        self.database = { database }; self.now = now; self.timeZone = timeZone; self.feed = feed
    }

    public static func run() {
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let directory = AppIdentity.dataDirectory(forExecutable: executable)
        if CommandLine.arguments.dropFirst() == ["--ping-app"] {
            let response: [String: Any]
            do { response = try AgentSocketClient(directory: directory).request(["operation": "ping"]) }
            catch { response = AgentChannel.failure(error) }
            if let line = try? MCPJSON.string(response) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }
            exit(response["ok"] as? Bool == true ? 0 : 1)
        }
        let server = MCPServer(url: directory.appendingPathComponent(AppIdentity.databaseFileName), socketDirectory: directory,
                                   appIdentifier: AppIdentity.bundleIdentifier(forExecutable: executable),
                                   agentName: agentArgument(CommandLine.arguments))
        var input = BoundedLineReader(limit: AgentInput.frameBytes) { Darwin.read(STDIN_FILENO, $0, $1) }
        while let next = input.next() {
            let response: String?
            switch next {
            case .line(let line): response = server.handle(line)
            // The line was dropped as it arrived; it is never buffered whole.
            case .tooLong: response = server.error(nil, -32600, "Request too large: one JSON-RPC message is limited to \(AgentInput.frameBytes) bytes (16 MiB).")
            }
            if let response {
                // A client waits for each response before sending the next request.
                // FileHandle writes immediately, unlike buffered stdout on a pipe.
                FileHandle.standardOutput.write(Data((response + "\n").utf8))
            }
        }
    }

    /// `--agent Dot` or `--agent=Dot` in the helper's MCP configuration.
    static func agentArgument(_ arguments: [String]) -> String? {
        for (index, argument) in arguments.enumerated().dropFirst() {
            if argument.hasPrefix("--agent=") { return String(argument.dropFirst(8)) }
            if argument == "--agent", index + 1 < arguments.count { return arguments[index + 1] }
        }
        return nil
    }

    public func handle(_ line: String) -> String? {
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: Data(line.utf8), options: [.fragmentsAllowed]) }
        catch { return self.error(Self.salvagedID(line), -32700, "Parse error: send one JSON-RPC message per line as valid JSON (no lone surrogates, numbers within double range).") }
        guard let request = object as? [String: Any], request["jsonrpc"] as? String == "2.0",
              let method = request["method"] as? String,
              request["id"] == nil || request["id"] is NSNull || request["id"] is String || isNumber(request["id"]) else {
            return error(nil, -32600, "Invalid request: send a JSON-RPC 2.0 request with jsonrpc \"2.0\", a method and a string or number id.")
        }
        let id = request["id"]
        // Notifications never produce a response, including notifications/initialized and cancelled.
        guard let id else { return nil }
        if let params = request["params"], !(params is [String: Any]) {
            return error(id, -32602, "Invalid params: pass params as an object.")
        }
        let params = request["params"] as? [String: Any] ?? [:]
        do {
            let result: [String: Any]
            switch method {
            case "initialize":
                if let name = (params["clientInfo"] as? [String: Any])?["name"] as? String { clientName = name }
                let supported = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"]
                let requested = params["protocolVersion"] as? String ?? ""
                result = ["protocolVersion": supported.contains(requested) ? requested : "2025-11-25",
                          "capabilities": ["tools": [:]], "serverInfo": ["name": "since", "version": "1.0.0"],
                          "instructions": Self.instructions]
            case "ping": result = [:]
            case "tools/list": result = ["tools": Self.tools]
            case "tools/call":
                // Many clients send null for "no arguments".
                guard let name = params["name"] as? String,
                      params["arguments"] == nil || params["arguments"] is NSNull || params["arguments"] is [String: Any] else {
                    return error(id, -32602, "Invalid params: pass the tool name and arguments as an object.")
                }
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                guard Self.tools.contains(where: { $0["name"] as? String == name }) else {
                    return error(id, -32602, "Unknown tool \(name). Call tools/list for the available tools.")
                }
                do { result = try MCPJSON.toolResult(call(name, arguments)) }
                catch {
                    var failure = try MCPJSON.toolResult(AgentChannel.failure(error))
                    failure["isError"] = true
                    result = failure
                }
            default: return error(id, -32601, "Unknown method. Use initialize, tools/list, tools/call or ping.")
            }
            return try MCPJSON.string(["jsonrpc": "2.0", "id": id, "result": result])
        } catch { return self.error(id, -32603, error.localizedDescription) }
    }

    /// Unknown argument names are refused by name, with the tool's own list.
    static func checkArguments(_ tool: String, _ args: [String: Any], _ allowed: Set<String>) throws {
        let unknown = Set(args.keys).subtracting(allowed).sorted()
        guard !unknown.isEmpty else { return }
        let names = unknown.joined(separator: ", ")
        let accepted = allowed.isEmpty ? "it takes no arguments" : "it accepts " + allowed.sorted().joined(separator: ", ")
        throw CardReadError.invalid("Unknown argument\(unknown.count == 1 ? "" : "s") \(names) for \(tool): \(accepted).")
    }
    /// The id of a line JSONSerialization refused (a lone surrogate, a number like 1e400),
    /// so the client can still match the parse error to its request.
    static func salvagedID(_ line: String) -> Any? {
        let pattern = #""id"\s*:\s*("(?:[^"\\]|\\.)*"|-?[0-9]+)"#
        guard let match = line.range(of: pattern, options: .regularExpression) else { return nil }
        let raw = line[match].split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)
        if raw.hasPrefix("\"") { return (try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed])) as? String }
        return Int(raw)
    }

    func error(_ id: Any?, _ code: Int, _ message: String) -> String? {
        try? MCPJSON.string(["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]])
    }
    private func isNumber(_ value: Any?) -> Bool {
        guard let value = value as? NSNumber else { return false }
        return CFGetTypeID(value) != CFBooleanGetTypeID()
    }

    private static let listFields = ["space", "spaceProposal", "participants", "companies", "description", "icon", "iconColor", "id", "title", "date", "hasTranscript", "hasSummary", "hasNotes", "notes", "snippet", "end", "calendar", "attendees", "durationSeconds", "summary", "writtenAt", "transcriptStatus", "ambiguous", "candidates"]
    private static let detailFields = ["space", "spaceProposal", "participants", "companies", "description", "icon", "iconColor", "links", "documents", "promises", "id", "title", "date", "end", "calendar", "attendees", "durationSeconds", "transcriptStatus", "hasTranscript", "hasSummary", "hasNotes", "notes", "summary", "writtenAt", "ambiguous", "candidates"]
    static var tools: [[String: Any]] { baseTools + companyTools + promiseCommentTools + profileTools + spaceTools }
    private static let baseTools: [[String: Any]] = [
        tool("list_meetings", "Find Since meetings: past searches prefix words across titles/transcripts; upcoming searches titles only and requires running Since (default 7 days, maximum 30, ongoing included). person or company keeps only their meetings before paging. Each upcoming row includes all known fields, Notes and Summary. A multi-recording event has ambiguous=true and candidates (note id/title, hasSummary, optional writtenAt, hasTranscript); use a candidate note id for details or writes. Past calendar-only rows require Notes, Summary, documents, a custom title, description or icon (person and company lists include them all). When a meeting has both a local recording and a Plaud recording, past lists return only the local recording; reading or writing a Plaud recording by its exact id still works. List rows mark hasNotes; read notes with get_meeting. Search is lexical: use keywords, not a question. Follow hasNextPage/cursor with the same filters; upcoming cursors carry their window and work in any helper process. Use returned ids with get_meeting and get_transcript.", [
            "query": ["type": "string", "description": "Words in any language matched by prefix (AND), e.g. storage or stor."],
            "when": ["type": "string", "enum": ["past", "upcoming"], "default": "past"],
            "from": ["type": "string", "description": "Inclusive local YYYY-MM-DD, ISO timestamp (without an offset: UTC), or negative ISO day duration such as -P7D, relative to now."],
            "to": ["type": "string", "description": "Exclusive ISO timestamp (without an offset: UTC); YYYY-MM-DD includes that whole local day. Negative day duration is relative to now. Default: now for past; now plus 7 days for upcoming."],
            "fields": ["type": "array", "items": ["type": "string", "enum": listFields]],
            "limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 20],
            "cursor": ["type": "string", "description": "Opaque cursor from the previous page; keep the same filters."],
            "person": ["type": "string", "description": "Only this person's meetings: person id, email or exact name (see list_people). Past: the meetings counted in meetingsCount (the person did not decline); upcoming: events inviting them."],
            "company": ["type": "string", "description": "Only this company's meetings: company id, domain or exact name (see list_companies). Past: the meetings counted in get_company meetingsCount (at least one of its people did not decline); upcoming: events inviting its people. Not together with person."],
            "space": ["type": "string", "description": "Past only: meetings in this space (id or exact name from list_spaces), or none for the Inbox (meetings without a space, calendar-only ones included) to find what still needs a space. Rows carry space {id, name} when placed, else spaceProposal {space, reason, agent} when an agent suggested one."]
        ], required: []),
        tool("get_meeting", "Get available recording metadata without transcript text. Pass an id from list_meetings or an exact case-insensitive title; use date (YYYY-MM-DD) to disambiguate titles. Unknown meetings return meeting_not_found; namesakes or a calendar id with several linked recordings return ambiguous with candidates (id, title, date): pass a candidate id. Includes Notes (notes, hasNotes), Summary, writtenAt, ordered links (id, url, optional title), ordered documents (id, title; read with get_document) and promises (id, title, status, direction; read with get_promise). space: the meeting's space {id, name, description, icon, iconColor, context, resources (url, title), source owner|agent|rule}, or null when it is in the Inbox (then spaceProposal {space, reason, agent} when an agent suggested one); read its context before writing Summary or promises. Events absent from the database are read from the next 30 days of the live calendar, requiring running Since. hasTranscript indicates stored text; transcriptStatus is the raw sync state, which may still be processing when cached text is readable. Missing information is omitted. Use get_transcript to read the text.", [
            "meeting": ["type": "string", "description": "Recording/calendar id or exact meeting title."],
            "date": ["type": "string", "description": "Local YYYY-MM-DD for an exact title."],
            "fields": ["type": "array", "items": ["type": "string", "enum": detailFields]]
        ], required: ["meeting"]),
        tool("get_transcript", "Read a meeting transcript in pages of at most 20,000 Unicode scalars, split at speaker turns where possible. Pass an id from list_meetings or an unambiguous exact title. Follow nextCursor until absent; concatenate text unchanged to reconstruct the transcript. totalChars and offset count Unicode scalars. Empty text means no transcript is stored yet, also for a calendar-only meeting or a live event get_meeting knows.", [
            "meeting": ["type": "string"], "cursor": ["type": "string", "description": "Scalar offset returned as nextCursor; omit for the first page."]
        ], required: ["meeting"]),
        tool("list_documents", "Find meeting documents. Without meeting, query matches document title words by prefix (AND) across all meetings; empty query lists every document, most recently updated first. With meeting (id or exact title), lists that meeting's documents in display order; a live event without a stored row has none yet. Reads stored data and works even when Since is closed. Rows: id, title, icon, iconColor (Lucide only), meetings (id, title), revision, updatedAt; several matches are all returned. Read content with get_document. Follow hasNextPage/cursor with the same filters.", [
            "meeting": ["type": "string", "description": "Recording/calendar id or exact meeting title; omit to search all meetings."],
            "query": ["type": "string", "description": "Document title words matched by prefix (AND)."],
            "limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 20],
            "cursor": ["type": "string", "description": "Opaque cursor from the previous page; keep the same meeting/query."]
        ], required: []),
        tool("get_document", "Read one meeting document by id from list_documents or get_meeting.documents, or by exact case-insensitive title; several documents with that title return ambiguous with candidates (id, title, updatedAt), so pass an id. Works even when Since is closed. Returns id, title, content (markdown), icon, iconColor (Lucide only), meetings (id, title) in link order, revision, createdAt and updatedAt. revision grows with each content change; title, icon and meetings do not change it. An unknown id or title returns document_not_found.", [
            "id": ["type": "string", "format": "uuid"],
            "title": ["type": "string", "description": "Exact document title, instead of id."]
        ], required: []),
        tool("save_notes", "Append markdown to the end of a meeting's Notes. Never replaces or erases the owner's text. Requires running Since. A live calendar event in the next 30 days without a stored row (for notes before the meeting) is stored by the write, as update_meeting does. Leading/trailing whitespace is trimmed; empty text is rejected. At most 100000 characters per call; control characters other than tab and newline are rejected (invalid_request, nothing is written). Returns added or already_added: repeating the same text adds nothing while that text remains the final block; after the owner appends, it can be added again. On outcome_unknown, read get_meeting notes before retrying. Pass an id or exact unambiguous title; use a candidate id if ambiguous.", [
            "meeting": ["type": "string"], "text": ["type": "string", "maxLength": AgentInput.notesAppend, "description": "Markdown to append, never replacement Notes."]
        ], required: ["meeting", "text"], readOnly: false, destructive: false, idempotent: true),
        tool("save_summary", "Replace a stored meeting's Summary entirely with markdown, without version history. Requires running Since; the app sets writtenAt. Does not create meetings or change Notes. content must not be blank, holds at most 200000 characters and no control characters other than tab and newline; otherwise invalid_request and nothing changes. On outcome_unknown, read get_meeting and check summary/writtenAt; never blindly retry a write. Pass an id or exact unambiguous title.", [
            "meeting": ["type": "string"], "content": ["type": "string", "minLength": 1, "maxLength": AgentInput.summary, "description": "Complete replacement Summary in markdown."]
        ], required: ["meeting", "content"], readOnly: false, destructive: true, idempotent: true),
        tool("update_meeting", "Update title, description, icon and/or space of any meeting, including a live calendar event in the next 30 days. Requires running Since. Use meeting/date like get_meeting; an ambiguous calendar id requires a candidate note id. At least one of title/description/icon/space/proposeSpace is required. space (id or exact name from list_spaces; none or empty moves it back to the Inbox) places the meeting: do it only when the transcript makes the space clear; a space the owner chose returns space_locked with that space and nothing changes, so leave it; a space you or Since's rules set can be changed; placing also counts toward the derived space of participants without an explicit one. When unsure or no space fits, keep the meeting in the Inbox and pass proposeSpace with proposeReason (one short line, at most 200 characters) instead: the owner sees your suggestion in the Inbox and decides. proposeSpace works only for a meeting in the Inbox; a placed meeting returns invalid_request (use space to move it). Not together with space. Omitted fields stay unchanged; empty strings clear; null is invalid. Text is trimmed, one line, at most 200 characters; clearing a custom title restores the calendar title. icon accepts a curated Lucide kebab-case name or one RGI emoji cluster; unknown names return up to eight suggestions. iconColor accepts gray, slate, indigo, blue, teal, green, yellow, purple, red or #rrggbb (case-insensitive hex, stored lowercase), only for a Lucide icon: with icon, or alone to recolor the current Lucide icon; defaults to the card tile color. Returns id/title/description/icon and iconColor for Lucide only, using round-trippable icon values. On outcome_unknown, first read get_meeting; repeat by id only after checking for owner edits.", [
            "meeting": ["type": "string"], "date": ["type": "string", "description": "Local YYYY-MM-DD for an exact title."],
            "title": ["type": "string", "maxLength": CardTextLimit.maximum], "description": ["type": "string", "maxLength": CardTextLimit.maximum],
            "icon": ["type": "string", "description": "Curated Lucide name, e.g. calendar, or one emoji cluster; empty clears."],
            "iconColor": ["type": "string", "pattern": NoteIconColor.pattern],
            "space": ["type": "string", "description": "Space id or exact name; none or empty: back to the Inbox."],
            "proposeSpace": ["type": "string", "description": "Suggested space id or name; the meeting stays in the Inbox."],
            "proposeReason": ["type": "string", "maxLength": SpaceFieldLimit.reason, "description": "Why, one short line (with proposeSpace)."]
        ], required: ["meeting"], readOnly: false, idempotent: true),
        tool("save_link", "Add a stored meeting link: meeting (recording id, calendar id or exact title), url, optional title. Edit by global link id with url and/or title, without meeting; an unknown id returns link_not_found, and a URL another link of that meeting has returns link_exists with that link's id. HTTP(S) only, url at most 2048 characters; missing scheme becomes https. title is one line, at most 200 characters. Returns id, url, title and created. Re-adding the same URL returns the existing link with created=false and keeps its title. Requires running Since. On outcome_unknown, check get_meeting before retrying; repeated additions do not duplicate links.", [
            "meeting": ["type": "string"], "id": ["type": "string", "format": "uuid"],
            "url": ["type": "string", "maxLength": 2048], "title": ["type": "string", "maxLength": 200]
        ], required: [], readOnly: false, destructive: false, idempotent: true),
        tool("save_document", "Create or edit a meeting document; requires running Since. Agents cannot delete documents or remove a document's last meeting (last_meeting). Edits use the revision read by get_document: conflict means the owner changed a line your patch touches, stale means your read is older than an hour; in both cases read get_document again and retry. editing means the owner is typing in the open document: retry. Errors change nothing. Without id: create on meeting (id or exact title, live calendar events too) with title, optional content/icon/iconColor. With id: change title, icon, iconColor, addMeetings, removeMeetings, and the body whole (content, needs the current revision) or in pieces (patch). patch runs in order, all or none: replace{old_string,new_string}, insert_before/insert_after{anchor,text}, prepend/append{text}; each anchor must occur exactly once (not_found: anchor missing; ambiguous: anchor repeated). Text is inserted as is: include newlines yourself. Up to 50 operations. A patch on an older revision is checked line by line against the version you read; prepend/append never conflict. An unknown id returns document_not_found. Returns id, title, revision, meetings, updatedAt, created. A revision newer than the document's returns invalid_request. On outcome_unknown, follow its message: after a create, look for the document with list_documents and get_document before retrying; after an edit, read get_document. Link another document in content, Notes or Summary as [Title](\(DocumentLinks.scheme)://\(DocumentLinks.host)/<id>); Since opens it on click.", [
            "id": ["type": "string", "format": "uuid", "description": "Document id to edit; omit to create."],
            "meeting": ["type": "string", "description": "Create only: recording/calendar id or exact meeting title."],
            "title": ["type": "string", "maxLength": CardTextLimit.maximum],
            "content": ["type": "string", "description": "Whole markdown body. Edit: replaces the body and needs the current revision."],
            "revision": ["type": "integer", "minimum": 1, "description": "revision from get_document; required with content or patch."],
            "patch": ["type": "array", "minItems": 1, "maxItems": DocumentPatchOperation.maximumCount, "items": [
                "type": "object", "required": ["op"], "additionalProperties": false,
                "properties": ["op": ["type": "string", "enum": DocumentPatchOperation.names],
                               "old_string": ["type": "string", "description": "replace: exact text to replace, occurring once."],
                               "new_string": ["type": "string", "description": "replace: new text, may be empty."],
                               "anchor": ["type": "string", "description": "insert_before/insert_after: exact text occurring once."],
                               "text": ["type": "string", "description": "insert/prepend/append: text inserted as is."]]
            ]],
            "icon": ["type": "string", "description": "Curated Lucide name or one emoji cluster; empty clears."],
            "iconColor": ["type": "string", "pattern": NoteIconColor.pattern],
            "addMeetings": ["type": "array", "items": ["type": "string"], "minItems": 1, "maxItems": DocumentSave.maximumMeetings,
                            "description": "Edit: meeting ids or exact titles to link."],
            "removeMeetings": ["type": "array", "items": ["type": "string"], "minItems": 1, "maxItems": DocumentSave.maximumMeetings,
                               "description": "Edit: meeting ids or exact titles to unlink; the last meeting stays."]
        ], required: [], readOnly: false, destructive: false),
        tool("list_people", "Find people from Since meetings and agent writes. query matches word prefixes (AND) of name, email and company name; label filters by a label name from list_labels (case-insensitive); company by company id, domain or exact name. sort: name (default; name, email when unnamed, then id) or lastMeetingAt (latest meeting first, people without meetings last). Rows: id, email, filled name/label/role/about, company {id, name}, hasPhoto, meetingsCount (past meetings the person did not decline), firstMeetingAt, lastMeetingAt. Reads stored data and works even when Since is closed. Follow hasNextPage/cursor with the same filters and sort.", [
            "query": ["type": "string", "description": "Words matched by prefix (AND) in name, email and company name."],
            "label": ["type": "string", "description": "A label name from list_labels, e.g. Client."],
            "company": ["type": "string", "description": "Only this company's people: company id, domain or exact name."],
            "sort": ["type": "string", "enum": ["name", "lastMeetingAt"], "default": "name"],
            "limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 20],
            "cursor": ["type": "string", "description": "Opaque cursor from the previous page; keep the same query/label/company/sort."]
        ], required: []),
        tool("get_person", "Read one person's card by id, email or exact case-insensitive name; namesakes return ambiguous with candidates, so pass an id or email. Returns id, email, filled name/label/role/about, company {id, name}, space {id, name, source: explicit (set by the owner or an agent) or derived (the leading space of their latest 10 placed meetings)}, hasPhoto, meetingsCount, firstMeetingAt, lastMeetingAt and meetings: up to 20 latest (id, title, date); list them all with list_meetings(person). Works even when Since is closed. Unknown people return person_not_found.", [
            "person": ["type": "string", "description": "Person id, email or exact name."]
        ], required: ["person"]),
        tool("save_person", "Create or change a person's card; requires running Since. A company value you or the owner set (including empty, which removes it) is manual: Since never relinks that person by email domain again. The last saved edit wins, including the owner's edits in the app. With email: creates the person (created=true) or changes the existing one with that email (created=false); the owner's addresses, rooms and groups are rejected. With id: changes that person. Fields: name, label (a label name from list_labels, case-insensitive; empty clears; an unknown name returns label_not_found with the list; there is no type field), role, company (company id, or a name: the company with that exact name, a company holding that domain, else a new company without domains; namesakes return ambiguous with candidates), about (one line: who this is), space (a space id or exact name from list_spaces: the person's space, which new meetings with them follow; empty or none removes it and Since derives it from their meetings again), photo (https link to an image up to 5 MB or an absolute file path on this Mac up to 10 MB; Since stores a 256 px JPEG; empty removes it). Text is trimmed, one line; name/role/company at most 200 characters, about at most 500. Omitted fields stay unchanged; empty strings clear; null is invalid. Email never changes. A new person with a work email joins that domain's company. A photo error rejects the whole call. Returns the card (filled fields, label, company, hasPhoto) and created. On outcome_unknown read get_person before retrying.", [
            "id": ["type": "string", "format": "uuid", "description": "Person id to change; omit when passing email."],
            "email": ["type": "string", "description": "Create or find by email; omit when passing id."],
            "name": ["type": "string", "maxLength": PersonFieldLimit.text], "label": ["type": "string", "description": "Label name from list_labels or empty."],
            "role": ["type": "string", "maxLength": PersonFieldLimit.text],
            "company": ["type": "string", "maxLength": CompanyFieldLimit.name, "description": "Company id or name; empty removes the company."],
            "about": ["type": "string", "maxLength": PersonFieldLimit.about, "description": "One line: who this person is."],
            "photo": ["type": "string", "description": "https image link or absolute file path; empty removes the photo."],
            "space": ["type": "string", "description": "Space id or exact name; empty removes it."]
        ], required: [], readOnly: false, destructive: false, idempotent: true),
        tool("delete_person", "Delete a person without meetings by id. A person with any meeting returns has_meetings and stays. A person deleted while still invited to future meetings comes back on the next calendar pass. Requires running Since. On outcome_unknown read get_person before retrying.", [
            "id": ["type": "string", "format": "uuid"]
        ], required: ["id"], readOnly: false),
        tool("list_promises", "List promises where the owner is one side: direction owe (the owner owes) or owed (owed to the owner). Filters: status (open = triage/backlog/unstarted/started stages, closed = completed/canceled stages, a stage, or one status name from list_promise_statuses), direction, person (id, email or exact name: the person's promises plus name-only ones with that name; a name without a card matches personName), meeting (id or exact title; a live event without a stored row has none yet), query (word prefixes in title, description, person name), overdue (true: open promises due before today on this Mac), dueAfter and dueBefore (inclusive YYYY-MM-DD bounds on due); any due filter leaves out undated promises. Ordered by due date (undated last), then newest first. Rows: id, title, status (name), stage, direction, person {name, id, email}, due, dueText, meeting {id, title, date}, createdAt, updatedAt, closedAt. Reads stored data and works even when Since is closed. Follow hasNextPage/cursor with the same filters.", [
            "query": ["type": "string"], "direction": ["type": "string", "enum": PromiseDirection.allCases.map(\.rawValue)],
            "status": ["type": "string", "description": "open, closed, a stage (triage, backlog, unstarted, started, completed, canceled) or a status name from list_promise_statuses."],
            "person": ["type": "string", "description": "Person id, email or exact name; or the second side's name."],
            "meeting": ["type": "string", "description": "Recording/calendar id or exact meeting title."],
            "overdue": ["type": "boolean", "description": "true: only open promises with due before today (local)."],
            "dueAfter": ["type": "string", "description": "YYYY-MM-DD: due on or after this day."],
            "dueBefore": ["type": "string", "description": "YYYY-MM-DD: due on or before this day."],
            "limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 20],
            "cursor": ["type": "string", "description": "Opaque cursor from the previous page; keep the same filters."]
        ], required: []),
        tool("get_promise", "Read one promise by id, or by exact case-insensitive title (several promises with that title return ambiguous with candidates: id, title, status, direction, person, due; pass an id): the list fields plus description, quote, quoteState (visible, cut with restoreUntil, or deleted; quote text is omitted when cut or deleted), at (seconds) and timecode, quoteSpeaker, links (id, url, title), closure {status, stage, by (agent name or owner), reason, proof} while closed, events (history, oldest first: kind created/status/field/link/mention/proof, by, from, to (status names for created/status), meeting, quote, quoteState, at, url, note), anchor {utterance, speaker, timecode, at, quoteFound}: the transcript line the quote points at, and comments (oldest first: id, author owner or agent, agentName, body markdown, createdAt, updatedAt, replies with the same fields). Works even when Since is closed. Unknown promises return promise_not_found.", [
            "id": ["type": "string", "format": "uuid"],
            "title": ["type": "string", "description": "Exact promise title, instead of id."]
        ], required: []),
        tool("save_promise", "Create or change a promise; requires running Since. Before creating, check list_promises for this person: when the same promise is said again at another meeting, pass id with mention {meeting, quote, at} (history only, the status stays), never a new promise. status is any name from list_promise_statuses, rules by stage: completed needs proof {quote, at, meeting} (the quote inside a transcript line at most 2 s from at) or proof {url}, else proof_required; canceled needs reason. There is no deletion. Without id: create with title, direction (owe/owed), person (id, email or exact name from list_people) or personName (a name without a card), not both, optional meeting (id or exact title), quote and at (the exact words and second of the transcript line; quote needs at and must be in a line within 2 s of at, else invalid_request), due (YYYY-MM-DD), dueText (the deadline as said), description, url. Agents create only in a triage status (the first one, New, unless status names another triage status). Repeating the same create (meeting, direction, person, title) returns the existing promise with created=false. With id: change fields (empty strings clear, null is invalid), add url, removeLinks (link ids from get_promise; each removal is a link event in the history; an unknown id returns link_not_found and nothing changes), set status, mention. proof meeting defaults to the promise's meeting. A proof already used before the owner reopened returns proof_reused: only a new proof closes again. at accepts seconds or a transcript timecode such as 48:25. Your name goes into the history (--agent in the helper arguments, else your MCP client name). Returns the promise with links, closure and created. On outcome_unknown read list_promises or get_promise before retrying.", [
            "id": ["type": "string", "format": "uuid", "description": "Promise id to change; omit to create."],
            "title": ["type": "string", "maxLength": PromiseLimit.text], "description": ["type": "string", "maxLength": PromiseLimit.description],
            "direction": ["type": "string", "enum": PromiseDirection.allCases.map(\.rawValue)],
            "person": ["type": "string", "description": "Person id, email or exact name from list_people."],
            "personName": ["type": "string", "maxLength": PromiseLimit.text, "description": "The second side's name when there is no person card."],
            "meeting": ["type": "string", "description": "Recording/calendar id or exact meeting title; empty clears on edit."],
            "quote": ["type": "string", "maxLength": PromiseLimit.quote, "description": "Create only: exact words from the transcript line."],
            "at": ["type": ["integer", "string"], "description": "Create only: second of the line, or its timecode like 48:25."],
            "due": ["type": "string", "description": "YYYY-MM-DD or empty."], "dueText": ["type": "string", "maxLength": PromiseLimit.text],
            "url": ["type": "string", "maxLength": 2048, "description": "Link to add (Linear issue, document)."],
            "removeLinks": ["type": "array", "items": ["type": "string", "format": "uuid"], "minItems": 1, "maxItems": PromiseSave.maximumRemovedLinks,
                            "description": "Edit: link ids from get_promise links to remove."],
            "status": ["type": "string", "description": "A status name from list_promise_statuses, e.g. Todo or Done."],
            "proof": ["type": "object", "additionalProperties": false, "properties": [
                "meeting": ["type": "string"], "quote": ["type": "string"], "at": ["type": ["integer", "string"]], "url": ["type": "string"]]],
            "reason": ["type": "string", "maxLength": PromiseLimit.reason, "description": "Why it is canceled (required for canceled)."],
            "mention": ["type": "object", "additionalProperties": false, "required": ["meeting"], "properties": [
                "meeting": ["type": "string"], "quote": ["type": "string"], "at": ["type": ["integer", "string"]]]]
        ], required: [], readOnly: false, destructive: false, idempotent: true),
        tool("list_promise_statuses", "List the owner's promise statuses (Settings › Promise statuses), like Linear workflow states, in display order: by stage triage, backlog, unstarted, started, completed, canceled, then position inside the stage. Rows: id, name, stage, position (from 0 inside the stage), isDefault (new promises the owner adds start there), color (#rrggbb when set), description. save_promise and list_promises take these names; completed statuses close only with proof, canceled ones only with reason. Agents never create, rename or delete statuses. Works even when Since is closed.", [:], required: []),
        tool("delete_link", "Delete a link by its global UUID; meeting is not needed. No confirmation. Unknown id returns link_not_found (a duplicate may have been merged during a card move). Requires running Since. On outcome_unknown, check get_meeting before retrying.", [
            "id": ["type": "string", "format": "uuid"]
        ], required: ["id"], readOnly: false)
    ]
    /// Writes declare destructiveHint (may erase or overwrite) and idempotentHint (a repeat with the same arguments changes nothing more).
    static func tool(_ name: String, _ description: String, _ properties: [String: Any], required: [String], readOnly: Bool = true,
                     destructive: Bool? = nil, idempotent: Bool = false) -> [String: Any] {
        var annotations: [String: Any] = ["readOnlyHint": readOnly, "destructiveHint": destructive ?? !readOnly, "openWorldHint": false]
        if !readOnly { annotations["idempotentHint"] = idempotent }
        return ["name": name, "description": description,
                "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false],
                "annotations": annotations]
    }

    func call(_ name: String, _ args: [String: Any]) throws -> [String: Any] {
        let allowed: Set<String>
        switch name {
        case "list_meetings": allowed = ["query", "when", "from", "to", "fields", "limit", "cursor", "person", "company", "space"]
        case "list_people": allowed = ["query", "label", "company", "sort", "limit", "cursor"]
        case "get_person": allowed = ["person"]
        case "save_person": allowed = PersonSave.fields
        case "delete_person": allowed = ["id"]
        case "get_meeting": allowed = ["meeting", "date", "fields"]
        case "get_transcript": allowed = ["meeting", "cursor"]
        case "list_documents": allowed = ["meeting", "query", "limit", "cursor"]
        case "get_document": allowed = ["id", "title"]
        case "update_meeting": allowed = ["meeting", "date", "title", "description", "icon", "iconColor", "space", "proposeSpace", "proposeReason"]
        case "save_summary": allowed = ["meeting", "content"]
        case "save_notes": allowed = ["meeting", "text"]
        case "save_link": allowed = ["meeting", "id", "url", "title"]
        case "delete_link": allowed = ["id"]
        case "save_document": allowed = DocumentSave.fields
        case "list_promises": allowed = ["query", "direction", "status", "person", "meeting", "overdue", "dueBefore", "dueAfter", "limit", "cursor"]
        case "get_promise": allowed = ["id", "title"]
        case "list_promise_statuses": allowed = []
        case "save_promise": allowed = PromiseSave.fields
        case "save_promise_comment": allowed = PromiseCommentSave.fields
        default:
            if let result = try callCompanies(name, args) { return result }
            if let result = try callProfile(name, args) { return result }
            if let result = try callSpaces(name, args) { return result }
            throw CardReadError.invalid("Unknown tool \(name). Call tools/list for the available tools.")
        }
        if name == "save_person", args["type"] != nil { _ = try PersonSave(args) }
        if name == "list_people", args["type"] != nil {
            throw PersonError.invalid("There is no type filter: a person's type is now a label. Pass label: a name from list_labels.")
        }
        try Self.checkArguments(name, args, allowed)
        if name == "save_notes" {
            guard let meeting = try string(args, "meeting"), !meeting.isEmpty,
                  let text = try string(args, "text"), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CardReadError.invalid("Pass meeting and a non-empty text, both as strings.")
            }
            try AgentInput.checkNotes(text.trimmingCharacters(in: .whitespacesAndNewlines))
            return try channel.appendNotes(meeting: meeting, text: text)
        }
        if name == "save_link" || name == "delete_link" {
            let rawID = try string(args, "id")
            let id = try rawID.map { value -> UUID in
                guard let id = UUID(uuidString: value) else { throw CardReadError.invalid("Pass id: the link id (UUID) from get_meeting links.") }
                return id
            }
            if name == "delete_link" {
                guard let id else { throw CardReadError.invalid("Pass id: the link id (UUID) from get_meeting links.") }
                return try channel.deleteLink(id: id)
            }
            let meeting = try string(args, "meeting"), url = try string(args, "url"), title = try string(args, "title")
            guard id == nil ? (meeting?.isEmpty == false && url != nil) : (meeting == nil && (url != nil || title != nil)) else {
                throw CardReadError.invalid("To add a link pass meeting and url; to edit one pass id with url and/or title, without meeting.")
            }
            return try channel.saveLink(meeting: meeting, id: id, url: url, title: title)
        }
        if name == "save_person" {
            _ = try PersonSave(args)
            return try channel.savePerson(args)
        }
        if name == "delete_person" {
            guard let raw = try string(args, "id"), let id = UUID(uuidString: raw) else { throw PersonError.invalid("Pass id: the person id (UUID) from list_people.") }
            return try channel.deletePerson(id: id)
        }
        if name == "save_promise" {
            _ = try PromiseSave(args)
            return try channel.savePromise(args, agent: agentName)
        }
        if name == "save_promise_comment" {
            _ = try PromiseCommentSave(args)
            return try channel.savePromiseComment(args, agent: agentName)
        }
        if name == "save_document" {
            _ = try DocumentSave(args)
            return try channel.saveDocument(args)
        }
        if name == "update_meeting" {
            _ = try MeetingCardUpdate(args)
            return try channel.updateMeeting(meeting: string(args, "meeting")!, date: string(args, "date"),
                                             title: string(args, "title"), description: string(args, "description"),
                                             icon: string(args, "icon"), iconColor: string(args, "iconColor"),
                                             space: string(args, "space"), proposeSpace: string(args, "proposeSpace"),
                                             proposeReason: string(args, "proposeReason"), agent: agentName)
        }
        if name == "save_summary" {
            guard let meeting = try string(args, "meeting"), !meeting.isEmpty, let content = try string(args, "content") else {
                throw CardReadError.invalid("Pass meeting and content, both as strings.")
            }
            try AgentInput.checkSummary(content)
            return try channel.setSummary(meeting: meeting, content: content)
        }
        if name == "list_meetings", (try string(args, "when")) == "upcoming" {
            guard args["space"] == nil else { throw CardReadError.invalid("space filters past meetings only (when past); upcoming meetings have no space yet.") }
            return try upcoming(args)
        }
        let db = try database()
        if name == "list_meetings" { return try list(db, args) }
        if name == "list_documents" { return try listDocuments(db, args) }
        if name == "list_people" { return try listPeople(db, args) }
        if name == "list_promises" { return try listPromises(db, args) }
        if name == "list_promise_statuses" {
            let statuses = try db.promiseStatuses().ordered
            return ["statuses": statuses.map { status -> [String: Any] in
                var row: [String: Any] = ["id": status.id, "name": status.name, "stage": status.stage.rawValue, "position": status.position,
                                          "isDefault": status.isDefault]
                if !status.hex.isEmpty { row["color"] = status.hex }
                if !status.description.isEmpty { row["description"] = status.description }
                return row
            }]
        }
        if name == "get_promise" {
            let id = try Self.reference(args, invalid: PromiseError.invalid("Pass either id (a promise UUID from list_promises) or an exact title, not both."),
                                        string: string) { title in
                try db.writer.read { db -> UUID in
                    let matches = try Row.fetchAll(db, sql: AppDatabase.promiseSelect).compactMap(AppDatabase.promiseRecord)
                        .filter { Self.sameTitle($0.title, title) }.sorted(by: AppDatabase.listOrder)
                    guard let first = matches.first else { throw PromiseError.notFound }
                    guard matches.count == 1 else { throw PromiseError.ambiguous(matches) }
                    return first.id
                }
            }
            return try getPromise(db, id)
        }
        if name == "get_person" {
            guard let reference = try string(args, "person") else { throw PersonError.invalid("Pass person: an id, email or exact name from list_people.") }
            return try getPerson(db, reference)
        }
        if name == "get_document" {
            let id = try Self.reference(args, invalid: CardReadError.invalid("Pass either id (a document UUID from list_documents or get_meeting documents) or an exact title, not both."),
                                        string: string) { title in
                try db.writer.read { db -> UUID in
                    let matches = try AppDatabase.allDocuments(in: db).filter { Self.sameTitle($0.title, title) }
                    guard let first = matches.first else { throw DocumentError.notFound }
                    guard matches.count == 1 else { throw DocumentError.ambiguous(matches) }
                    return first.id
                }
            }
            let (document, titles) = try db.writer.read { db -> (MeetingDocument, [UUID: String]) in
                guard let document = try AppDatabase.document(id, in: db) else { throw DocumentError.notFound }
                return (document, try Self.cardTitles(document.meetings, in: db))
            }
            return try documentJSON(document, cardTitles: titles, content: true)
        }
        guard let reference = try string(args, "meeting"), !reference.isEmpty else {
            throw CardReadError.invalid("Pass meeting: an id from list_meetings or the exact meeting title.")
        }
        let date = try string(args, "date"), zone = timeZone
        if name == "get_meeting" {
            // One read per answer: a UUID loads only its own card, never the whole history.
            let details: [String: Any]
            do {
                details = try db.writer.read { db in
                    let card = try MeetingCardResolver.resolve(reference, date: date, timeZone: zone, in: db)
                    let id = card.id
                    let spaces = try SpaceDirectory.load(in: db)
                    var details = MeetingJSON.details(card, hasTranscript: try AppDatabase.transcriptAvailability(for: [id], in: db)[id] ?? false,
                                               summary: try AppDatabase.summary(id, in: db), notes: try AppDatabase.noteBodies(for: [id], in: db)[id],
                                               links: try AppDatabase.links(for: id, in: db), documents: try AppDatabase.documents(forCard: id, in: db),
                                               promises: try AppDatabase.promiseItems(.meeting(id), in: db, cards: [id: card]).map(\.promise),
                                               participants: try AppDatabase.participants(forCards: [id], in: db)[id] ?? [],
                                               directory: try PeopleDirectory.load(in: db))
                    details["space"] = MeetingJSON.spaceBlock(spaces.cardSpaces[id], directory: spaces)
                    if spaces.cardSpaces[id] == nil, let proposal = MeetingJSON.proposalBlock(spaces.proposals[id], directory: spaces) {
                        details["spaceProposal"] = proposal
                    }
                    return details
                }
            } catch CardReadError.notFound {
                return try liveMeeting(reference, date: date, fields: args["fields"])
            }
            return try project(details, fields: args["fields"], allowed: Self.detailFields)
        }
        let cursor = try string(args, "cursor") ?? "0"
        guard !cursor.isEmpty, cursor.allSatisfy({ $0.isASCII && $0.isNumber }), let offset = Int(cursor) else {
            throw CardReadError.invalid("Pass cursor: the nextCursor of the previous transcript page, or omit it for the first page.")
        }
        let transcript: String
        do {
            transcript = try db.writer.read { db -> String in
                let card = try MeetingCardResolver.resolve(reference, date: date, timeZone: zone, recordingsOnly: true, in: db)
                guard let recording = card.recording, let note = try AppDatabase.fetchNote(recording.id.uuidString, in: db) else { throw CardReadError.notFound }
                return note.transcript
            }
        } catch CardReadError.notFound {
            // A meeting get_meeting knows (stored without a recording, or a live
            // event) has no transcript yet: an empty page, as the description says.
            try requireKnownMeeting(db, reference, date: date)
            transcript = ""
        }
        return try TranscriptPage.make(transcript, offset: offset).json
    }

    private struct ListCursor: Codable {
        let after: NoteSearchCursor
        let query: String
        let from: Date?
        let to: Date
        let fromInput: String?
        let toInput: String?
        var person: String?
        var company: String?
        var space: String?
    }
    private func list(_ db: AppDatabase, _ args: [String: Any]) throws -> [String: Any] {
        guard (try string(args, "when") ?? "past") == "past" else {
            throw CardReadError.invalid("Pass when: past or upcoming.")
        }
        let query = try string(args, "query") ?? ""
        let fromInput = try string(args, "from"), toInput = try string(args, "to")
        let personInput = try string(args, "person"), companyInput = try string(args, "company"), spaceInput = try string(args, "space")
        guard personInput == nil || companyInput == nil else { throw CardReadError.invalid("Pass person or company, not both.") }
        let clock = now()
        var from = try fromInput.map { try bound($0, now: clock, upper: false, field: "from") }
        var to = min(try toInput.map { try bound($0, now: clock, upper: true, field: "to") } ?? clock, clock)
        var after: NoteSearchCursor?
        if let cursor = try string(args, "cursor") {
            guard let data = Data(base64Encoded: cursor), let saved = try? JSONDecoder().decode(ListCursor.self, from: data),
                  saved.query == query, saved.fromInput == fromInput, saved.toInput == toInput, saved.person == personInput,
                  saved.company == companyInput, saved.space == spaceInput else {
                throw CardReadError.invalid("This cursor belongs to other filters: keep query, from, to, person, company and space as on the previous page, or repeat without cursor.")
            }
            from = saved.from; to = saved.to; after = saved.after
        }
        guard from.map({ $0 < to }) ?? true else { throw CardReadError.invalid("from must be earlier than to. For past meetings to defaults to now; for future dates use when upcoming.") }
        var limit = 20
        if let value = args["limit"] {
            guard isNumber(value), let number = value as? NSNumber, number.doubleValue.rounded(.towardZero) == number.doubleValue,
                  number.doubleValue >= 1, number.doubleValue <= 100 else {
                throw CardReadError.invalid("Pass limit: a whole number from 1 to 100.")
            }
            limit = number.intValue
        }
        let settings = feed(), zone = timeZone
        let searchFrom = from, searchTo = to, searchAfter = after, searchLimit = limit
        let (page, participants, directory, spaces, availability, summaryIDs, bodyIDs) = try db.writer.read { db in
            let person = try personInput.map { try AppDatabase.resolvePerson($0, in: db) }
            // A company's meetings: those of its people, the unit of get_company.meetingsCount.
            let companyPeople = try companyInput.map { reference in
                Set(try AppDatabase.companyPeopleIDs(try AppDatabase.resolveCompanyReference(reference, in: db).id, in: db))
            }
            let space = try spaceInput.map { reference -> SpaceFilter in
                let value = reference.trimmingCharacters(in: .whitespacesAndNewlines)
                if value.isEmpty || value.lowercased() == "none" { return .inbox }
                return .space(try AppDatabase.resolveSpace(value, in: db).id)
            }
            let page = try AppDatabase.search(query, from: searchFrom, to: searchTo, after: searchAfter, limit: searchLimit,
                                               includeSummaries: true, includeNotes: true, includeDocuments: true,
                                               person: person.map { ($0.id, clock) }, people: companyPeople.map { ($0, clock) },
                                               space: space.map { ($0, clock) }, feed: settings, timeZone: zone, in: db)
            let ids = page.results.map(\.id)
            return (page,
                    try AppDatabase.participants(forCards: ids, in: db),
                    try PeopleDirectory.load(in: db),
                    try SpaceDirectory.load(in: db),
                    try AppDatabase.transcriptAvailability(for: ids, in: db),
                    try AppDatabase.summaryIDs(for: ids, in: db),
                    try AppDatabase.noteBodyIDs(for: ids, in: db))
        }
        let rows = try page.results.map { result -> [String: Any] in
            var row: [String: Any] = ["id": result.id.uuidString, "title": result.title.text, "date": result.start,
                                      "hasTranscript": availability[result.id] ?? false, "hasSummary": summaryIDs.contains(result.id), "hasNotes": bodyIDs.contains(result.id)]
            row.merge(MeetingJSON.profileFields(description: result.description, icon: result.icon)) { _, new in new }
            if !query.isEmpty { row["snippet"] = result.snippet.text }
            row.merge(MeetingJSON.participantFields(participants[result.id] ?? [], directory: directory)) { _, new in new }
            if let placed = spaces.space(spaces.cardSpaces[result.id]?.spaceID) { row["space"] = ["id": placed.id.uuidString, "name": placed.name] }
            else if let block = MeetingJSON.proposalBlock(spaces.proposals[result.id], directory: spaces) { row["spaceProposal"] = block }
            return try project(row, fields: args["fields"], allowed: Self.listFields)
        }
        var result: [String: Any] = ["meetings": rows, "hasNextPage": page.hasNextPage]
        if let after = page.cursor {
            let cursor = ListCursor(after: after, query: query, from: from, to: to, fromInput: fromInput, toInput: toInput, person: personInput,
                                    company: companyInput, space: spaceInput)
            result["cursor"] = try JSONEncoder().encode(cursor).base64EncodedString()
        }
        return result
    }
    private struct DocumentCursor: Codable {
        let meeting: String?
        let query: String
        let updatedAt: String
        let id: UUID
    }
    /// Global lists use (updatedAt desc, id) keyset paging; a meeting list keeps
    /// display order and continues after the last returned id.
    private func listDocuments(_ db: AppDatabase, _ args: [String: Any]) throws -> [String: Any] {
        let query = try string(args, "query") ?? "", meeting = try string(args, "meeting")
        let limit = try pageLimit(args)
        if let meeting, meeting.isEmpty { throw CardReadError.invalid("Pass meeting as an id from list_meetings or the exact meeting title, or omit it to search all documents.") }
        var cursor: DocumentCursor?
        if let raw = try string(args, "cursor") {
            guard let data = Data(base64Encoded: raw), let saved = try? JSONDecoder().decode(DocumentCursor.self, from: data),
                  saved.query == query, saved.meeting == meeting else {
                throw CardReadError.invalid("This cursor belongs to other filters: keep meeting and query as on the previous page, or repeat without cursor.")
            }
            cursor = saved
        }
        let zone = timeZone
        // One read: the meeting's card (narrow for a UUID), the page and its meeting titles.
        let read = { try db.writer.read { db -> ([MeetingDocument], [MeetingDocument], [UUID: String]) in
            var documents: [MeetingDocument]
            if let meeting {
                documents = try AppDatabase.documents(forCard: MeetingCardResolver.resolve(meeting, timeZone: zone, in: db).id, in: db)
            } else {
                documents = try AppDatabase.allDocuments(in: db)
            }
            documents = documents.filter { Self.titleMatches($0.title, query: query) }
            if let cursor {
                if meeting != nil {
                    guard let index = documents.firstIndex(where: { $0.id == cursor.id }) else {
                        throw CardReadError.invalid("The cursor's document is no longer linked to this meeting. Repeat list_documents without cursor.")
                    }
                    documents = Array(documents[(index + 1)...])
                } else {
                    documents = documents.filter { $0.updatedAt < cursor.updatedAt || ($0.updatedAt == cursor.updatedAt && $0.id.uuidString > cursor.id.uuidString) }
                }
            }
            let page = Array(documents.prefix(limit))
            return (documents, page, try Self.cardTitles(page.flatMap(\.meetings), in: db))
        } }
        let documents: [MeetingDocument], page: [MeetingDocument], titles: [UUID: String]
        do { (documents, page, titles) = try read() }
        catch CardReadError.notFound where meeting != nil {
            // A live event get_meeting knows has no documents yet.
            try requireKnownMeeting(db, meeting!, date: nil)
            (documents, page, titles) = ([], [], [:])
        }
        var result: [String: Any] = ["documents": try page.map { try documentJSON($0, cardTitles: titles, content: false) },
                                     "hasNextPage": documents.count > page.count]
        if documents.count > page.count, let last = page.last {
            let cursor = DocumentCursor(meeting: meeting, query: query, updatedAt: last.updatedAt, id: last.id)
            result["cursor"] = try JSONEncoder().encode(cursor).base64EncodedString()
        }
        return result
    }
    private struct PeopleCursor: Codable {
        let query: String
        let label: String?
        var company: String?
        var sort: String?
        let key: String
        var last: String?
        let id: UUID
    }
    /// Keyset paging over (lowercased name or email, id), or (lastMeetingAt newest first,
    /// never met last, name, id) with sort lastMeetingAt; counts share PersonMeetings.
    private func listPeople(_ db: AppDatabase, _ args: [String: Any]) throws -> [String: Any] {
        let query = try string(args, "query") ?? ""
        let limit = try pageLimit(args)
        let settings = feed(), clock = now(), zone = timeZone
        let (all, directory) = try db.writer.read { db in
            (try AppDatabase.peopleSummaries(in: db, now: clock, disabledIDs: settings.disabledIDs, firstLaunch: settings.firstLaunch, timeZone: zone),
             try PeopleDirectory.load(in: db))
        }
        let label = try string(args, "label").map { raw -> String in
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let label = directory.labels.first(where: { $0.name.compare(name, options: .caseInsensitive) == .orderedSame }) else {
                throw CompanyError.labelNotFound(directory.labels.map(\.name))
            }
            return label.id.uuidString
        }
        let company = try string(args, "company").map { reference in
            try db.writer.read { try AppDatabase.resolveCompanyReference(reference, in: $0) }.id.uuidString
        }
        let sort = try string(args, "sort") ?? "name"
        guard ["name", "lastMeetingAt"].contains(sort) else { throw CardReadError.invalid("Pass sort: name or lastMeetingAt.") }
        typealias Key = (last: Date?, key: String, id: String)
        func key(_ summary: PersonSummary) -> Key {
            (summary.lastMeetingAt.flatMap(PlaudTime.parseUTC), AppDatabase.sortKey(summary.person), summary.person.id.uuidString)
        }
        func precedes(_ a: Key, _ b: Key) -> Bool {
            if sort == "lastMeetingAt" {
                switch (a.last, b.last) {
                case let (x?, y?) where x != y: return x > y
                case (.some, nil): return true
                case (nil, .some): return false
                default: break
                }
            }
            return a.key == b.key ? a.id < b.id : a.key < b.key
        }
        var people = all.filter { summary in
            let person = summary.person
            return (label == nil || person.labelID?.uuidString == label) && (company == nil || person.companyID?.uuidString == company)
                && Self.titleMatches([person.name, person.contactEmail ?? "", directory.company(person.companyID)?.displayName ?? ""].joined(separator: " "), query: query)
        }.sorted { precedes(key($0), key($1)) }
        if let raw = try string(args, "cursor") {
            guard let data = Data(base64Encoded: raw), let cursor = try? JSONDecoder().decode(PeopleCursor.self, from: data),
                  cursor.query == query, cursor.label == label, cursor.company == company, (cursor.sort ?? "name") == sort else {
                throw CardReadError.invalid("This cursor belongs to other filters: keep query, label, company and sort as on the previous page, or repeat without cursor.")
            }
            let after: Key = (cursor.last.flatMap(PlaudTime.parseUTC), cursor.key, cursor.id.uuidString)
            people = people.filter { precedes(after, key($0)) }
        }
        let page = Array(people.prefix(limit))
        var result: [String: Any] = ["people": page.map { MeetingJSON.summary($0, directory: directory) }, "hasNextPage": people.count > page.count]
        if people.count > page.count, let last = page.last {
            let cursor = PeopleCursor(query: query, label: label, company: company, sort: sort, key: AppDatabase.sortKey(last.person),
                                      last: last.lastMeetingAt, id: last.person.id)
            result["cursor"] = try JSONEncoder().encode(cursor).base64EncodedString()
        }
        return result
    }
    private func getPerson(_ db: AppDatabase, _ reference: String) throws -> [String: Any] {
        let clock = now(), zone = timeZone, settings = feed()
        let (summary, cards, directory) = try db.writer.read { db -> (PersonSummary, [MeetingCard], PeopleDirectory) in
            let person = try AppDatabase.resolvePerson(reference, in: db)
            let summary = try AppDatabase.peopleSummaries(in: db, now: clock, disabledIDs: settings.disabledIDs, firstLaunch: settings.firstLaunch,
                                                           timeZone: zone).first { $0.person.id == person.id }
            return (summary ?? PersonSummary(person: person, meetingsCount: 0, firstMeetingAt: nil, lastMeetingAt: nil),
                    try AppDatabase.personCards(person.id, in: db, now: clock, disabledIDs: settings.disabledIDs,
                                                 firstLaunch: settings.firstLaunch, timeZone: zone),
                    try PeopleDirectory.load(in: db))
        }
        var result = MeetingJSON.summary(summary, directory: directory)
        let (space, spaces) = try db.writer.read { db in (try AppDatabase.personSpace(summary.person.id, in: db), try SpaceDirectory.load(in: db)) }
        if let block = MeetingJSON.personSpace(space, directory: spaces) { result["space"] = block }
        result["meetings"] = cards.prefix(20).map { ["id": $0.id.uuidString, "title": $0.title, "date": $0.meeting?.start ?? $0.start] as [String: Any] }
        return result
    }
    private struct PromiseCursor: Codable {
        let filters: [String]
        let key: PromiseListKey
    }
    /// Keyset paging over the list order: due date (undated last), newest first, id.
    private func listPromises(_ db: AppDatabase, _ args: [String: Any]) throws -> [String: Any] {
        let query = try string(args, "query") ?? "", directionInput = try string(args, "direction"), statusInput = try string(args, "status")
        let personInput = try string(args, "person"), meetingInput = try string(args, "meeting")
        var overdue = false
        if let raw = args["overdue"] {
            guard let flag = raw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                throw PromiseError.invalid("Pass overdue as true (open promises due before today) or false.")
            }
            overdue = flag.boolValue
        }
        func day(_ key: String) throws -> String? {
            guard let raw = try string(args, key) else { return nil }
            guard !raw.trimmingCharacters(in: .whitespaces).isEmpty, let value = try? PromiseValidate.dueDate(raw) else {
                throw PromiseError.invalid("Pass \(key) as a date in the form YYYY-MM-DD.")
            }
            return value
        }
        let dueBefore = try day("dueBefore"), dueAfter = try day("dueAfter")
        if let dueBefore, let dueAfter, dueAfter > dueBefore { throw PromiseError.invalid("dueAfter must not be later than dueBefore.") }
        // Overdue: open, due before today on this Mac (a due today is not overdue yet).
        let today: String? = overdue ? {
            let formatter = DateFormatter()
            formatter.calendar = Calendar(identifier: .gregorian); formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone; formatter.dateFormat = "yyyy-MM-dd"
            return formatter.string(from: now())
        }() : nil
        var filter = PromiseQuery(text: query)
        if let directionInput {
            guard let direction = PromiseDirection(rawValue: directionInput.lowercased()) else { throw PromiseError.invalid("Pass direction: owe or owed.") }
            filter.direction = direction
        }
        if let statusInput {
            // open/closed, then a status name or id, then a stage.
            let statuses = try db.promiseStatuses()
            switch statusInput.trimmingCharacters(in: .whitespaces).lowercased() {
            case "open": filter.stages = PromiseStage.open
            case "closed": filter.stages = PromiseStage.closed
            case let raw:
                if let status = statuses.named(raw) { filter.statuses = [status.id] }
                else if let stage = PromiseStage(rawValue: raw) { filter.stages = [stage] }
                else {
                    throw PromiseError.invalid("Pass status: open, closed, a stage (triage, backlog, unstarted, started, completed, canceled) or a status name: "
                                               + statuses.ordered.map(\.name).joined(separator: ", ") + ".")
                }
            }
        }
        // A person card matches its promises and name-only promises with its name;
        // a name without a card matches personName.
        var party: PromisePartyMatch?
        if let personInput, !personInput.isEmpty {
            do {
                let person = try db.writer.read { try AppDatabase.resolvePerson(personInput, in: $0) }
                party = PromisePartyMatch(personID: person.id, name: person.name)
            } catch PersonError.notFound where !personInput.contains("@") && UUID(uuidString: personInput) == nil {
                party = PromisePartyMatch(personID: nil, name: personInput)
            }
        }
        let limit = try pageLimit(args), zone = timeZone, base = filter
        var items: [PromiseListItem]
        do {
            items = try db.writer.read { db -> [PromiseListItem] in
                let resolver = MeetingCardResolver(snapshot: try AppDatabase.fetchMeetingSnapshot(db))
                var filter = base
                if let meetingInput, !meetingInput.isEmpty { filter.cardID = try resolver.resolve(meetingInput, timeZone: zone).id }
                return try AppDatabase.promiseItems(filter, in: db, cards: Dictionary(resolver.cards.map { ($0.id, $0) }) { first, _ in first })
            }
        } catch CardReadError.notFound where meetingInput?.isEmpty == false {
            // A live event get_meeting knows has no promises yet.
            try requireKnownMeeting(db, meetingInput!, date: nil)
            items = []
        }
        if let party {
            items = items.filter { party.matches(personID: $0.promise.personID, personName: $0.promise.personName) }
        }
        // Due bounds are inclusive dates; undated promises never match a due filter.
        if dueBefore != nil || dueAfter != nil || today != nil {
            items = items.filter { item in
                let due = item.promise.dueDate
                guard !due.isEmpty else { return false }
                if let dueBefore, due > dueBefore { return false }
                if let dueAfter, due < dueAfter { return false }
                if let today, !(due < today && !item.promise.status.isClosed) { return false }
                return true
            }
        }
        // `today` keeps an overdue cursor on the day it was made.
        let filters = [query, directionInput ?? "", statusInput ?? "", personInput ?? "", meetingInput ?? "",
                       today ?? "", dueBefore ?? "", dueAfter ?? ""]
        if let raw = try string(args, "cursor") {
            guard let data = Data(base64Encoded: raw), let cursor = try? JSONDecoder().decode(PromiseCursor.self, from: data), cursor.filters == filters else {
                throw CardReadError.invalid("This cursor belongs to other filters: keep the filters of the previous page, or repeat without cursor.")
            }
            items = items.filter { cursor.key < AppDatabase.listKey($0.promise) }
        }
        let page = Array(items.prefix(limit))
        var result: [String: Any] = ["promises": page.map(MeetingJSON.promise), "hasNextPage": items.count > page.count]
        if items.count > page.count, let last = page.last {
            result["cursor"] = try JSONEncoder().encode(PromiseCursor(filters: filters, key: AppDatabase.listKey(last.promise))).base64EncodedString()
        }
        return result
    }
    private func getPromise(_ db: AppDatabase, _ id: UUID) throws -> [String: Any] {
        let (detail, anchor, titles, comments, statuses) = try db.writer.read { db -> (PromiseDetail, PromiseAnchor?, [UUID: String], [PromiseComment], [PromiseStatus]) in
            let cards = try AppDatabase.promiseCards(id, in: db)
            guard let detail = try AppDatabase.promiseDetail(id, in: db, cards: cards) else { throw PromiseError.notFound }
            let promise = detail.promise
            let anchor = try promise.quoteState.isVisible ? promise.quoteAt.flatMap { try AppDatabase.anchor(cardID: promise.cardID, at: $0, quote: promise.quote, in: db) } : nil
            return (detail, anchor, cards.mapValues(\.title), try AppDatabase.promiseComments(id, in: db), try AppDatabase.promiseStatuses(in: db))
        }
        var row = MeetingJSON.promise(detail, anchor: anchor, cardTitles: titles, events: true, statuses: statuses)
        row["comments"] = MeetingJSON.promiseComments(comments)
        return row
    }
    /// `id` (UUID) or an exact `title`, exactly one: the get_document/get_promise reference.
    static func reference(_ args: [String: Any], invalid: Error, string: ([String: Any], String) throws -> String?,
                          byTitle: (String) throws -> UUID) throws -> UUID {
        let rawID = try string(args, "id"), title = try string(args, "title")
        switch (rawID, title) {
        case let (raw?, nil):
            guard let id = UUID(uuidString: raw) else { throw invalid }
            return id
        case let (nil, title?) where !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            return try byTitle(title.trimmingCharacters(in: .whitespacesAndNewlines))
        default: throw invalid
        }
    }
    /// Exact title, case-insensitive, like meeting, person and company names.
    static func sameTitle(_ stored: String, _ title: String) -> Bool {
        stored.trimmingCharacters(in: .whitespacesAndNewlines).compare(title, options: .caseInsensitive) == .orderedSame
    }
    /// Titles of only these cards (document meetings), not of the whole history.
    static func cardTitles(_ ids: [UUID], in db: Database) throws -> [UUID: String] {
        try MeetingCardResolver.cards(ids, in: db).mapValues(\.title)
    }
    private func documentJSON(_ document: MeetingDocument, cardTitles: [UUID: String], content: Bool) throws -> [String: Any] {
        MeetingJSON.document(document, cardTitles: cardTitles, content: content)
    }
    private func upcoming(_ args: [String: Any]) throws -> [String: Any] {
        let query = try string(args, "query") ?? ""
        let personInput = try string(args, "person"), companyInput = try string(args, "company")
        guard personInput == nil || companyInput == nil else { throw CardReadError.invalid("Pass person or company, not both.") }
        let person = try personInput.map { reference -> PersonRecord in
            let db = try database()
            return try db.writer.read { try AppDatabase.resolvePerson(reference, in: $0) }
        }
        let company = try companyInput.map { reference -> String in
            let db = try database()
            return try db.writer.read { try AppDatabase.resolveCompanyReference(reference, in: $0) }.id.uuidString
        }
        let from = try string(args, "from"), to = try string(args, "to")
        let limit = try pageLimit(args)
        // The cursor carries the window and the last row, so any helper process
        // continues the list by asking Since again; it never expires with this process.
        let clock = now()
        let start: Date, end: Date
        var after: UpcomingCursor?
        if let cursor = try string(args, "cursor") {
            guard let data = Data(base64Encoded: cursor), let saved = try? JSONDecoder().decode(UpcomingCursor.self, from: data) else {
                throw CardReadError.invalid("This is not a list_meetings cursor. Repeat list_meetings without cursor.")
            }
            guard saved.query == query, saved.from == from, saved.to == to, saved.person == personInput, saved.company == companyInput else {
                throw CardReadError.invalid("This cursor belongs to other filters: keep query, from, to, person and company as on the previous page, or repeat without cursor.")
            }
            start = saved.start; end = saved.end; after = saved
        } else {
            start = max(try from.map { try bound($0, now: clock, upper: false, field: "from") } ?? clock, clock)
            end = try to.map { try bound($0, now: clock, upper: true, field: "to") } ?? clock.addingTimeInterval(7 * 86400)
            let maximum = clock.addingTimeInterval(30 * 86400)
            guard end > clock else {
                throw CardReadError.invalid("The upcoming window ends before now: to must be later than now. For past meetings use when past.")
            }
            guard start < end else { throw CardReadError.invalid("from must be earlier than to.") }
            guard end <= maximum else {
                throw CardReadError.invalid("Upcoming covers at most 30 days from now: to must not be later than \(AppDatabase.timestamp(maximum)).")
            }
        }
        var rows: [[String: Any]] = []
        let token = after?.snapshot ?? UUID()
        if let saved = upcomingSnapshots[token] {
            _ = try channel.request(["operation": "ping"])  // upcoming needs running Since, even for a kept page
            // This process assembled the list: a new calendar answer cannot reorder or drop its rows.
            rows = saved
        } else if end > clock {
            // A window that has passed by the next page simply ends the list.
            let response = try channel.request(["operation": "upcoming", "from": AppDatabase.timestamp(max(start, clock)), "to": AppDatabase.timestamp(end)])
            let all = response["meetings"] as? [[String: Any]] ?? []
            rows = all.filter { row in
                Self.titleMatches(row["title"] as? String ?? "", query: query) && person.map { person in
                    (row["participants"] as? [[String: Any]] ?? []).contains { $0["email"] as? String == person.email && $0["declined"] as? Bool != true }
                } ?? true && company.map { company in
                    (row["participants"] as? [[String: Any]] ?? []).contains { $0["companyId"] as? String == company && $0["declined"] as? Bool != true }
                } ?? true
            }
        }
        var offset = 0
        if let after {
            // After the last row returned; if it is gone (ended, deleted), after its start.
            if let index = rows.firstIndex(where: { $0["id"] as? String == after.lastID }) { offset = index + 1 }
            else { offset = rows.firstIndex(where: { ($0["date"] as? String ?? "") > after.lastDate }) ?? rows.count }
        }
        let stop = min(rows.count, offset + limit)
        let page = try rows[offset..<stop].map { try project($0, fields: args["fields"], allowed: Self.listFields) }
        var result: [String: Any] = ["meetings": page, "hasNextPage": stop < rows.count]
        if stop < rows.count, let last = rows[..<stop].last {
            if upcomingSnapshots[token] == nil {
                if upcomingSnapshotOrder.count == 8 { upcomingSnapshots.removeValue(forKey: upcomingSnapshotOrder.removeFirst()) }
                upcomingSnapshots[token] = rows; upcomingSnapshotOrder.append(token)
            }
            let cursor = UpcomingCursor(query: query, from: from, to: to, person: personInput, company: companyInput, start: start, end: end,
                                        lastID: last["id"] as? String ?? "", lastDate: last["date"] as? String ?? "", snapshot: token)
            result["cursor"] = try JSONEncoder().encode(cursor).base64EncodedString()
        } else {
            upcomingSnapshots.removeValue(forKey: token); upcomingSnapshotOrder.removeAll { $0 == token }
        }
        return result
    }
    /// get_transcript, list_documents and list_promises know the meetings
    /// get_meeting knows. A stored card or a live event passes; anything else throws
    /// meeting_not_found (or asks to open Since when only the live calendar could tell).
    private func requireKnownMeeting(_ db: AppDatabase, _ reference: String, date: String?) throws {
        let zone = timeZone
        do { _ = try db.writer.read { try MeetingCardResolver.resolve(reference, date: date, timeZone: zone, in: $0) } }
        catch CardReadError.notFound { _ = try liveMeeting(reference, date: date, fields: nil) }
    }
    private func liveMeeting(_ reference: String, date: String?, fields: Any?) throws -> [String: Any] {
        let response: [String: Any]
        do { response = try channel.request(["operation": "upcoming", "days": 30]) }
        catch let error as AgentChannelError where error.code == "open_since" {
            throw CardReadError.invalid("This meeting is not stored, and live calendar events are read only while \(channel.appName) runs. Open \(channel.appName) and try again.")
        }
        let rows = response["meetings"] as? [[String: Any]] ?? []
        let meetings = rows.compactMap { row -> CalendarMeeting? in
            guard let raw = row["id"] as? String, let id = UUID(uuidString: raw), let start = row["date"] as? String, let end = row["end"] as? String else { return nil }
            return CalendarMeeting(id: id, calendarItemExternalID: "", occurrenceStart: "", calendarID: "", calendarTitle: row["calendar"] as? String ?? "", title: row["title"] as? String ?? "", start: start, end: end, attendees: row["attendees"] as? [String] ?? [])
        }
        let card = try MeetingCardResolver(snapshot: MeetingSnapshot(notes: [], meetings: meetings, links: [])).resolve(reference, date: date, timeZone: timeZone)
        guard let row = rows.first(where: { $0["id"] as? String == card.id.uuidString }) else { throw CardReadError.notFound }
        return try project(row, fields: fields, allowed: Self.detailFields)
    }
    func pageLimit(_ args: [String: Any]) throws -> Int {
        guard let raw = args["limit"] else { return 20 }
        guard isNumber(raw), let n = raw as? NSNumber, n.doubleValue.rounded(.towardZero) == n.doubleValue, (1...100).contains(n.doubleValue) else { throw CardReadError.invalid("Pass limit: a whole number from 1 to 100.") }
        return n.intValue
    }
    static func titleMatches(_ title: String, query: String) -> Bool {
        func words(_ text: String) -> [String] {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX")).split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        let tokens = words(query), titleWords = words(title)
        return query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (!tokens.isEmpty && tokens.allSatisfy { token in titleWords.contains { $0.hasPrefix(token) } })
    }
    func project(_ row: [String: Any], fields: Any?, allowed: [String]) throws -> [String: Any] {
        guard let fields else { return row }
        guard let fields = fields as? [String], Set(fields).isSubset(of: Set(allowed)) else {
            throw CardReadError.invalid("Pass fields as an array of field names from tools/list.")
        }
        return row.filter { fields.contains($0.key) }
    }
    func string(_ args: [String: Any], _ key: String) throws -> String? {
        guard let value = args[key] else { return nil }
        guard let value = value as? String else { throw CardReadError.invalid("Pass \(key) as a string.") }
        return value
    }
    private func bound(_ input: String, now: Date, upper: Bool, field: String) throws -> Date {
        if input.hasPrefix("-P"), input.hasSuffix("D"), let days = Int(input.dropFirst(2).dropLast()), days >= 0 {
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
            if let date = calendar.date(byAdding: .day, value: -days, to: now) { return date }
        }
        if input.count == 10 { let day = try MeetingDay(input, timeZone: timeZone, field: field); return upper ? day.end : day.start }
        if let date = PlaudTime.parseUTC(input) { return date }
        throw CardReadError.invalid("Pass \(field) as a local day YYYY-MM-DD, an ISO timestamp (UTC without an offset), or whole days back from now like -P7D. Hours (-PT5H) and positive durations (P7D) are not supported.")
    }
}

extension AppDatabase {
    /// Agent-only projection: app feed/sync summaries must never read transcript text.
    /// Batch the current page rather than loading every transcript or issuing N+1 reads.
    func transcriptAvailability(for ids: [UUID]) throws -> [UUID: Bool] {
        try writer.read { try Self.transcriptAvailability(for: ids, in: $0) }
    }
    static func transcriptAvailability(for ids: [UUID], in db: Database) throws -> [UUID: Bool] {
        var result: [UUID: Bool] = [:]
        for start in stride(from: 0, to: ids.count, by: 500) {
            let batch = ids[start..<min(start + 500, ids.count)]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            for row in try Row.fetchAll(db, sql: "SELECT id, transcript <> '' AS available FROM notes WHERE id IN (\(placeholders))", arguments: StatementArguments(batch.map(\.uuidString))) {
                if let id = UUID(uuidString: row["id"]) { result[id] = row["available"] }
            }
        }
        return result
    }
}

/// One read-only pool per helper process. A replaced database file (Since wiped and
/// refilled it) opens a new pool; every call re-checks the migration level.
final class SharedReadOnlyDatabase {
    private let url: URL
    private var cached: (database: AppDatabase, device: dev_t, inode: ino_t)?
    init(url: URL) { self.url = url }
    func get() throws -> AppDatabase {
        var info = stat()
        if let cached, stat(url.path, &info) == 0, cached.device == info.st_dev, cached.inode == info.st_ino {
            try cached.database.checkMigrations()
            return cached.database
        }
        cached = nil
        let database = try AppDatabase(readOnlyAt: url)
        if stat(url.path, &info) == 0 { cached = (database, info.st_dev, info.st_ino) }
        return database
    }
}

/// stdin as lines of at most `limit` bytes. A longer line is discarded while it
/// streams in and reported once as `.tooLong`, so memory stays bounded by `limit`.
/// Like readLine(strippingNewline:), "\n" and "\r\n" end a line and invalid UTF-8 is repaired.
struct BoundedLineReader {
    enum Line: Equatable { case line(String), tooLong }
    let limit: Int
    /// Darwin.read: bytes read, 0 at end of input, -1 on error.
    let read: (UnsafeMutableRawPointer, Int) -> Int
    private var pending: [UInt8] = []
    /// Bytes of `pending` already searched for a newline.
    private var scanned = 0
    private var overflow = false
    private var finished = false
    init(limit: Int, read: @escaping (UnsafeMutableRawPointer, Int) -> Int) { self.limit = limit; self.read = read }

    mutating func next() -> Line? {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            if let newline = pending[scanned...].firstIndex(of: 10) {
                let line = Array(pending[..<newline])
                pending.removeSubrange(...newline); scanned = 0
                if overflow { overflow = false; return .tooLong }
                return line.count > limit ? .tooLong : .line(Self.decode(line))
            }
            scanned = pending.count
            if pending.count > limit { overflow = true; pending.removeAll(keepingCapacity: true); scanned = 0 }
            if finished {
                if overflow { overflow = false; pending.removeAll(); return .tooLong }
                guard !pending.isEmpty else { return nil }
                defer { pending.removeAll(); scanned = 0 }
                return .line(Self.decode(pending))
            }
            let count = buffer.withUnsafeMutableBytes { read($0.baseAddress!, $0.count) }
            if count < 0, errno == EINTR { continue }
            if count <= 0 { finished = true; continue }
            pending.append(contentsOf: buffer[..<count])
        }
    }
    private static func decode(_ bytes: [UInt8]) -> String {
        String(decoding: bytes.last == 13 ? bytes.dropLast() : bytes[...], as: UTF8.self)
    }
}
