import Foundation
import Darwin
import CoreFoundation

public enum AgentChannel {
    /// 2: save_promise (Meet Promises). 3: companies and labels (Meet Companies). 4: save_promise_comment.
    /// 5: editable promise statuses. 6: Meet Spaces (save_space, update_meeting space, save_person space).
    public static let version = 6
    public static let directory = MeetApplication.dataDirectory
    public static var pingResponse: [String: Any] {
        ["ok": true, "protocol": version, "migration": MeetDatabase.latestMigration]
    }
    static func isCurrent(_ response: [String: Any]) -> Bool {
        guard let protocolNumber = response["protocol"] as? NSNumber,
              CFGetTypeID(protocolNumber) != CFBooleanGetTypeID() else { return false }
        return protocolNumber.doubleValue == Double(version) && response["migration"] as? String == MeetDatabase.latestMigration
    }
    static func isWrite(_ request: [String: Any]) -> Bool {
        ["append_notes", "set_summary", "update_meeting", "save_link", "delete_link", "save_document",
         "save_person", "delete_person", "save_promise", "save_promise_comment", "save_company", "merge_companies", "delete_company", "save_space"].contains(request["operation"] as? String ?? "")
    }
    static func failure(_ error: Error) -> [String: Any] {
        let channel = error as? AgentChannelError
        let code = (error as? CardUpdateError)?.code ?? (error as? DocumentError)?.code ?? (error as? DocumentEditError)?.code
            ?? (error as? PersonError)?.code ?? (error as? PromiseError)?.code ?? (error as? PromiseCommentError)?.code ?? (error as? CompanyError)?.code ?? (error as? SpaceError)?.code
            ?? (error as? NoteLinkError)?.code ?? (error as? MeetReadError)?.code
            ?? channel?.code ?? "request_failed"
        var result: [String: Any] = ["ok": false, "code": code, "message": error.localizedDescription]
        // The app's refusal details (space, companyId, candidates, id…) reach the agent unchanged.
        for (key, value) in channel?.details ?? [:] where result[key] == nil { result[key] = value }
        if case .exists(let id)? = error as? NoteLinkError { result["id"] = id.uuidString }
        if case .ambiguous(let cards)? = error as? MeetReadError {
            result["candidates"] = cards.map { ["id": $0.id.uuidString, "title": $0.title, "date": $0.meeting?.start ?? $0.start] as [String: Any] }
        }
        if case .ambiguous(let documents)? = error as? DocumentError {
            result["candidates"] = documents.map { ["id": $0.id.uuidString, "title": $0.title, "updatedAt": $0.updatedAt] as [String: Any] }
        }
        if case .ambiguous(let promises)? = error as? PromiseError {
            result["candidates"] = promises.map { promise -> [String: Any] in
                var row: [String: Any] = ["id": promise.id.uuidString, "title": promise.title, "status": promise.status.name,
                                          "direction": promise.direction.rawValue, "person": promise.personName]
                if !promise.dueDate.isEmpty { row["due"] = promise.dueDate }
                return row
            }
        }
        if case .ambiguous(let people)? = error as? PersonError {
            result["candidates"] = people.map { MeetingJSON.person($0) }
        }
        switch error as? SpaceError {
        case .locked(let space)?: result["space"] = ["id": space.id.uuidString, "name": space.name, "source": SpaceSource.owner.rawValue]
        case .notFound(let names)?: result["spaces"] = names
        default: break
        }
        switch error as? CompanyError {
        case .ambiguous(let companies)?:
            result["candidates"] = companies.map { ["id": $0.id.uuidString, "name": $0.displayName, "domains": $0.domains] as [String: Any] }
        case .domainTaken(_, let company)?, .nameTaken(_, let company)?: result["companyId"] = company.uuidString
        case .labelNotFound(let names)?: result["labels"] = names
        default: break
        }
        return result
    }
}

public struct AgentChannelError: LocalizedError {
    public let code: String
    public let message: String
    /// The fields of the app's refusal besides ok, code and message: the space of
    /// space_locked, companyId of domain_taken, candidates of ambiguous, and so on.
    public var details: [String: Any] = [:]
    public var errorDescription: String? { message }
    public init(code: String, message: String) { self.code = code; self.message = message }
    /// The app the helper belongs to is closed: "Open Since." or "Open Since Dev.".
    static func closed(_ app: String = MeetApplication.displayName) -> Self { Self(code: "open_since", message: "\(app) is not running. Open \(app) and try again: writes and upcoming meetings need it.") }
    /// The app is launching and its channel is not serving yet. Retrying soon works.
    static func starting(_ app: String = MeetApplication.displayName) -> Self { Self(code: "since_starting", message: "\(app) is starting. Retry in a few seconds; nothing was written.") }
    /// The app runs, but its channel failed to start (the owner sees why in Settings › General).
    static func unavailable(_ app: String, reason: String) -> Self {
        let reason = reason.isEmpty ? "agent.sock could not be created." : reason.hasSuffix(".") ? reason : reason + "."
        return Self(code: "agent_unavailable", message: "\(app) is running, but its agent connection is not available: \(reason) Ask the owner to open \(app) › Settings › General and choose Try again; nothing was written.")
    }
    static func unknownWriteOutcome(for operation: String?) -> Self {
        if let operation, ["save_company", "merge_companies", "delete_company"].contains(operation) {
            return unknownCompanyOutcome(operation)
        }
        if operation == "append_notes" {
            return Self(code: "outcome_unknown", message: "It is unknown whether the Notes text was added. Read notes with get_meeting before repeating save_notes: a repeat adds nothing only while this text is still the last block.")
        }
        if operation == "update_meeting" {
            return Self(code: "outcome_unknown", message: "It is unknown whether the title, description, icon and space were saved. Read get_meeting first and check title, description, icon, iconColor and space. Repeat update_meeting by id only after that check: the owner may have edited in between.")
        }
        if operation == "save_document" {
            return Self(code: "outcome_unknown", message: "It is unknown whether save_document was saved. Read get_document by id (or list_documents of the meeting after a create) before repeating. Never repeat blindly.")
        }
        if operation == "save_person" {
            return Self(code: "outcome_unknown", message: "It is unknown whether save_person was saved. Read get_person by id or email and check the fields and hasPhoto before repeating: a repeat by email never creates a second person, but the owner may have edited in between.")
        }
        if operation == "delete_person" {
            return Self(code: "outcome_unknown", message: "It is unknown whether the person was deleted. Read get_person by id: person_not_found means deleted; repeat delete_person only if the person is still there.")
        }
        if operation == "save_promise" {
            return Self(code: "outcome_unknown", message: "It is unknown whether save_promise was saved. Read list_promises (after a create: with the same meeting or person) or get_promise by id before repeating: repeating a create with the same meeting, direction, person and title never makes a duplicate.")
        }
        if operation == "save_space" {
            return Self(code: "outcome_unknown", message: "It is unknown whether save_space was saved. Read list_spaces or get_space before repeating: a repeated create returns space_name_taken when the space exists.")
        }
        if operation == "save_promise_comment" {
            return Self(code: "outcome_unknown", message: "It is unknown whether the comment was saved. Read comments with get_promise before repeating: a repeated create adds a second comment, a repeated edit by id is safe.")
        }
        let message = operation == "set_summary"
            ? "It is unknown whether the Summary was saved. Read summary and writtenAt with get_meeting before writing again. Never repeat save_summary blindly."
            : "It is unknown whether the change was saved. Read get_meeting before repeating; adding the same link again never duplicates it."
        return Self(code: "outcome_unknown", message: message)
    }
    /// Create: a document with the same title and text created at or after the
    /// request is the one this call created. Edit: check the new text by id.
    static func unknownDocumentOutcome(created: Bool, requestedAt: String) -> Self {
        if created {
            return Self(code: "outcome_unknown", message: "It is unknown whether the document was created. Do not repeat save_document right away: call list_documents with this meeting and get_document for documents with the same title. A document with the same title and content whose createdAt is not earlier than \(requestedAt) was created by this call; repeat the create only if there is none.")
        }
        return Self(code: "outcome_unknown", message: "It is unknown whether the document edit was saved. Read get_document by id and check for the new text (and title, icon and meetings). If the edit is missing, repeat save_document with the revision from that read; never repeat blindly.")
    }
    static let unauthorized = Self(code: "unauthorized", message: "Access denied: the local Since channel must belong to the current macOS user.")
    static func system(_ action: String) -> Self {
        Self(code: "channel_error", message: "\(action): \(String(cString: strerror(errno)))")
    }
}

/// Acquired before opening the app database. Only this lease may replace agent.sock.
/// Holding the descriptor for the whole process lifetime also covers closed windows/crashes.
public final class AgentInstanceLock: @unchecked Sendable {
    public let directory: URL
    private let descriptor: Int32
    public init(directory: URL = AgentChannel.directory) throws {
        self.directory = directory
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR else {
            throw AgentChannelError.unauthorized
        }
        guard chmod(directory.path, 0o700) == 0 else { throw AgentChannelError.system("Could not protect the Since folder") }
        let fd = open(directory.appendingPathComponent("agent.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw AgentChannelError.system("Could not open agent.lock") }
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG else {
            close(fd); throw AgentChannelError.unauthorized
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw AgentChannelError(code: "already_running", message: "Since is already running. Quit this second copy: it can't serve agents or save data.")
        }
        descriptor = fd
    }
    deinit { close(descriptor) }

    /// The channel state the helper reads when agent.sock does not answer,
    /// written into agent.lock (the app holds that file for its whole life). One JSON line:
    /// pid, executable path (a reused pid never reads as Meet) and state.
    public func publish(_ state: AgentChannelState) {
        var line: [String: Any] = ["pid": Int(getpid()), "path": Self.executablePath(getpid()) ?? "", "state": state.name]
        if case .failed(let reason) = state { line["reason"] = reason }
        guard let text = try? MCPJSON.string(line) else { return }
        let bytes = Array((text + "\n").utf8)
        _ = ftruncate(descriptor, 0)
        _ = bytes.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, bytes.count, 0) }
    }
    /// The state a running app published, or nil when no live app holds this channel.
    public static func published(in directory: URL) -> AgentChannelState? {
        guard let data = FileManager.default.contents(atPath: directory.appendingPathComponent("agent.lock").path),
              let line = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let pid = (line["pid"] as? NSNumber)?.int32Value, pid > 0, let path = line["path"] as? String, !path.isEmpty,
              kill(pid, 0) == 0, executablePath(pid) == path else { return nil }
        switch line["state"] as? String {
        case "starting": return .starting
        case "ready": return .ready
        case "failed": return .failed(line["reason"] as? String ?? "")
        default: return nil
        }
    }
    static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}

/// The agent channel as the app publishes it: listening but not serving yet, serving, or
/// not listening because agent.sock could not be created.
public enum AgentChannelState: Equatable, Sendable {
    case starting, ready, failed(String)
    var name: String { switch self { case .starting: "starting"; case .ready: "ready"; case .failed: "failed" } }
}

private enum SocketIO {
    static let maxBytes = AgentInput.frameBytes
    static func address(_ path: String) throws -> sockaddr_un {
        let bytes = Array(path.utf8)
        guard bytes.count < 104 else { throw AgentChannelError(code: "path_too_long", message: "The agent.sock path must be shorter than 104 bytes.") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { target in target.copyBytes(from: bytes + [0]) }
        return address
    }
    static func configure(_ fd: Int32) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }
    static func responseTimeout(_ fd: Int32, seconds: Int) throws {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else {
            throw AgentChannelError.system("Could not set the Since response timeout")
        }
    }
    static func read(_ fd: Int32) throws -> [String: Any] {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while data.count <= maxBytes {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw AgentChannelError.system("Since sent no response") }
            if let newline = buffer[..<count].firstIndex(of: 10) {
                data.append(contentsOf: buffer[..<newline])
                guard data.count <= maxBytes, let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw AgentChannelError(code: "invalid_request", message: "Send one JSON object per line.")
                }
                return json
            }
            data.append(contentsOf: buffer[..<count])
        }
        throw AgentChannelError(code: "too_large", message: "The Since channel message is larger than 16 MiB. Shorten the content or the calendar window.")
    }
    static func write(_ object: [String: Any], to fd: Int32) throws {
        try write(encode(object), to: fd)
    }
    /// One JSON line, newline included.
    static func encode(_ object: [String: Any]) throws -> [UInt8] { Array((try MCPJSON.string(object) + "\n").utf8) }
    static func write(_ bytes: [UInt8], to fd: Int32) throws {
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.send(fd, buffer.baseAddress!.advanced(by: offset), bytes.count - offset, MSG_NOSIGNAL)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw AgentChannelError.system("Could not send to Since") }
                offset += count
            }
        }
    }
}

public final class AgentSocketServer {
    private let source: DispatchSourceRead
    private let lease: AgentInstanceLock
    private let closed = DispatchGroup()
    public convenience init(lease: AgentInstanceLock, handler: @escaping ([String: Any]) async throws -> [String: Any]) throws {
        try self.init(lease: lease, allowedUID: getuid(), handler: handler)
    }
    init(lease: AgentInstanceLock, allowedUID: uid_t, handler: @escaping ([String: Any]) async throws -> [String: Any]) throws {
        self.lease = lease
        let path = lease.directory.appendingPathComponent("agent.sock").path
        var address = try SocketIO.address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AgentChannelError.system("socket") }
        do {
            // The lease is already exclusive; a loser can never unlink a live socket.
            if unlink(path) != 0 && errno != ENOENT { throw AgentChannelError.system("unlink agent.sock") }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard bound == 0 else { throw AgentChannelError.system("bind agent.sock") }
            guard chmod(path, 0o600) == 0, listen(fd, 16) == 0 else { throw AgentChannelError.system("listen agent.sock") }
        } catch { close(fd); throw error }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "Meet.agent.accept"))
        self.source = source
        source.setEventHandler {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            SocketIO.configure(client)
            var uid: uid_t = 0, gid: gid_t = 0
            let authorized = getpeereid(client, &uid, &gid) == 0 && uid == allowedUID
            DispatchQueue.global(qos: .userInitiated).async {
                guard authorized else {
                    try? SocketIO.write(AgentChannel.failure(AgentChannelError.unauthorized), to: client)
                    close(client); return
                }
                do {
                    let request = try SocketIO.read(client)
                    Task {
                        let response: [String: Any]
                        do { response = try await handler(request) } catch { response = AgentChannel.failure(error) }
                        try? SocketIO.write(response, to: client)
                        close(client)
                    }
                } catch {
                    try? SocketIO.write(AgentChannel.failure(error), to: client)
                    close(client)
                }
            }
        }
        closed.enter()
        source.setCancelHandler { [lease, closed] in
            close(fd)
            unlink(path)
            withExtendedLifetime(lease) {}
            closed.leave()
        }
        source.resume()
    }
    /// Returns once agent.sock is closed and removed: the cancel handler runs later on
    /// the accept queue, and until then a client still connects and gets cut off.
    public func stop() { source.cancel(); closed.wait() }
    deinit { source.cancel() }
}

/// The helper never opens a writer. All mutations are authenticated app requests.
public struct AgentSocketClient {
    public let directory: URL
    private let expectedPeerUID: uid_t
    private let expectedFileUID: uid_t
    private let responseTimeoutSeconds: Int
    public init(directory: URL = AgentChannel.directory) { self.directory = directory; expectedPeerUID = getuid(); expectedFileUID = getuid(); responseTimeoutSeconds = 60 }
    init(directory: URL, expectedFileUID: uid_t = getuid(), expectedPeerUID: uid_t, responseTimeoutSeconds: Int = 60) {
        self.directory = directory; self.expectedFileUID = expectedFileUID; self.expectedPeerUID = expectedPeerUID; self.responseTimeoutSeconds = responseTimeoutSeconds
    }
    /// The app this helper talks to ("Since" or "Since Dev"), named in "Open …".
    var appName: String { MeetApplication.displayName(forDataDirectory: directory) }
    public func request(_ request: [String: Any]) throws -> [String: Any] {
        // Measured before connecting: the app refuses a frame over the limit by closing
        // the connection, which would read as outcome_unknown although nothing was written.
        let line = try SocketIO.encode(request)
        guard line.count - 1 <= SocketIO.maxBytes else {
            throw AgentChannelError(code: "invalid_request", message: "Request too large: \(line.count - 1) bytes, the limit is \(SocketIO.maxBytes) bytes (16 MiB). Nothing was written; shorten the text.")
        }
        let path = directory.appendingPathComponent("agent.sock").path
        var info = stat()
        guard lstat(path, &info) == 0 else { throw unreachable() }
        guard info.st_uid == expectedFileUID, info.st_mode & S_IFMT == S_IFSOCK else {
            // The app could not replace what sits at agent.sock and says so in agent.lock.
            if case .failed? = AgentInstanceLock.published(in: directory) { throw unreachable() }
            throw AgentChannelError.unauthorized
        }
        var address = try SocketIO.address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AgentChannelError.system("socket") }
        defer { close(fd) }
        SocketIO.configure(fd)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { throw unreachable() }
        var credential = xucred(), length = socklen_t(MemoryLayout<xucred>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &credential, &length) == 0,
              credential.cr_version == XUCRED_VERSION, credential.cr_uid == expectedPeerUID else { throw AgentChannelError.unauthorized }
        // The request keeps the short send budget. EventKit and queued app work
        // get a separate response budget; they are not idle/malformed clients.
        try SocketIO.responseTimeout(fd, seconds: responseTimeoutSeconds)
        let response: [String: Any]
        do {
            try SocketIO.write(line, to: fd)
            response = try SocketIO.read(fd)
        } catch {
            if AgentChannel.isWrite(request) {
                // A partial send, EOF, malformed reply or response timeout cannot
                // prove that the app did not commit. Never retry a mutation here.
                throw AgentChannelError.unknownWriteOutcome(for: request["operation"] as? String)
            }
            throw error
        }
        guard let ok = response["ok"] as? NSNumber, CFGetTypeID(ok) == CFBooleanGetTypeID() else {
            if AgentChannel.isWrite(request) { throw AgentChannelError.unknownWriteOutcome(for: request["operation"] as? String) }
            throw AgentChannelError(code: "invalid_response", message: "Update Since and its helper: the response was malformed.")
        }
        guard ok.boolValue else {
            if AgentChannel.isWrite(request), (response["code"] as? String == nil || response["message"] as? String == nil) {
                throw AgentChannelError.unknownWriteOutcome(for: request["operation"] as? String)
            }
            var error = AgentChannelError(code: response["code"] as? String ?? "request_failed", message: response["message"] as? String ?? "The request failed. Check that Since is running and try again.")
            // space_locked names the owner's space, domain_taken the company…; the helper passes them on.
            error.details = response.filter { !["ok", "code", "message"].contains($0.key) }
            throw error
        }
        return response
    }
    /// agent.sock does not answer: closed app (open_since), a launch in progress
    /// (since_starting) or a running app whose channel failed (agent_unavailable).
    func unreachable() -> AgentChannelError {
        switch AgentInstanceLock.published(in: directory) {
        case nil: return .closed(appName)
        case .starting?: return .starting(appName)
        case .failed(let reason)?: return .unavailable(appName, reason: reason)
        case .ready?: return .unavailable(appName, reason: "agent.sock stopped answering.")
        }
    }
    public func updateMeeting(meeting: String, date: String? = nil, title: String? = nil, description: String? = nil,
                              icon: String? = nil, iconColor: String? = nil, space: String? = nil, proposeSpace: String? = nil,
                              proposeReason: String? = nil, agent: String? = nil) throws -> [String: Any] {
        var intent: [String: Any] = ["operation": "update_meeting", "meeting": meeting]
        intent["date"] = date; intent["title"] = title; intent["description"] = description
        intent["icon"] = icon; intent["iconColor"] = iconColor
        intent["space"] = space; intent["proposeSpace"] = proposeSpace; intent["proposeReason"] = proposeReason
        _ = try MeetingCardUpdate(intent)
        if space != nil || proposeSpace != nil { intent["agent"] = agent }
        let response = try write(intent)
        guard let rawID = response["id"] as? String, UUID(uuidString: rawID) != nil,
              response["title"] is String, response["description"] is String, let savedIcon = response["icon"] as? String,
              savedIcon.isEmpty || IconCatalog.shared.containsIcon(savedIcon) || IconCatalog.shared.validatedEmoji(savedIcon) != nil,
              IconCatalog.shared.containsIcon(savedIcon)
                ? (response["iconColor"] as? String).flatMap(NoteIconColor.init(rawValue:)) != nil
                : response["iconColor"] == nil,
              space == nil && proposeSpace == nil || response["space"] is [String: Any] || response["space"] is NSNull
            else { throw AgentChannelError.unknownWriteOutcome(for: "update_meeting") }
        return response
    }
    public func setSummary(meeting: String, content: String) throws -> [String: Any] {
        try write(["operation": "set_summary", "meeting": meeting, "content": content])
    }
    public func appendNotes(meeting: String, text: String) throws -> [String: Any] {
        let response = try write(["operation": "append_notes", "meeting": meeting, "text": text])
        guard let id = response["id"] as? String, UUID(uuidString: id) != nil,
              let status = response["status"] as? String, ["added", "already_added"].contains(status) else {
            throw AgentChannelError.unknownWriteOutcome(for: "append_notes")
        }
        return response
    }
    public func saveLink(meeting: String? = nil, id: UUID? = nil, url: String? = nil, title: String? = nil) throws -> [String: Any] {
        var intent: [String: Any] = ["operation": "save_link"]
        intent["meeting"] = meeting; intent["id"] = id?.uuidString; intent["url"] = url; intent["title"] = title
        let response = try write(intent)
        guard let responseID = response["id"] as? String, let uuid = UUID(uuidString: responseID),
              id == nil || uuid == id,
              let savedURL = response["url"] as? String, let savedTitle = response["title"] as? String,
              (try? NormalizedNoteLink.normalize(savedURL, title: savedTitle, savedURL: savedURL)) != nil,
              let created = response["created"] as? NSNumber, CFGetTypeID(created) == CFBooleanGetTypeID(),
              id == nil || !created.boolValue else { throw AgentChannelError.unknownWriteOutcome(for: "save_link") }
        return response
    }
    public func deleteLink(id: UUID) throws -> [String: Any] {
        let response = try write(["operation": "delete_link", "id": id.uuidString])
        guard let responseID = response["id"] as? String, UUID(uuidString: responseID) == id else { throw AgentChannelError.unknownWriteOutcome(for: "delete_link") }
        return response
    }
    /// `args` are save_person tool arguments, already validated by `PersonSave`.
    public func savePerson(_ args: [String: Any]) throws -> [String: Any] {
        let id = (args["id"] as? String).flatMap(UUID.init(uuidString:))
        var intent = args.filter { PersonSave.fields.contains($0.key) }
        intent["operation"] = "save_person"
        let response = try write(intent)
        guard let rawID = response["id"] as? String, let saved = UUID(uuidString: rawID), id == nil || saved == id,
              let created = response["created"] as? NSNumber, CFGetTypeID(created) == CFBooleanGetTypeID(),
              id == nil || !created.boolValue else { throw AgentChannelError.unknownWriteOutcome(for: "save_person") }
        if let email = response["email"] as? String {
            guard MeetDatabase.personID(for: email) == saved else { throw AgentChannelError.unknownWriteOutcome(for: "save_person") }
        } else {
            // A named speaker has no public email. Correlate the update by its requested ID.
            guard response["email"] == nil, id == saved, let name = response["name"] as? String, !name.isEmpty
            else { throw AgentChannelError.unknownWriteOutcome(for: "save_person") }
        }
        return response
    }
    public func deletePerson(id: UUID) throws -> [String: Any] {
        let response = try write(["operation": "delete_person", "id": id.uuidString])
        guard let responseID = response["id"] as? String, UUID(uuidString: responseID) == id,
              response["deleted"] as? Bool == true else { throw AgentChannelError.unknownWriteOutcome(for: "delete_person") }
        return response
    }
    /// `args` are save_promise tool arguments, already validated by `PromiseSave`;
    /// `agent` is the name shown in the promise history.
    public func savePromise(_ args: [String: Any], agent: String) throws -> [String: Any] {
        let id = (args["id"] as? String).flatMap(UUID.init(uuidString:))
        var intent = args.filter { PromiseSave.fields.contains($0.key) }
        intent["operation"] = "save_promise"; intent["agent"] = agent
        let response = try write(intent)
        guard let rawID = response["id"] as? String, let saved = UUID(uuidString: rawID), id == nil || saved == id,
              let status = response["status"] as? String, !status.isEmpty,
              let created = response["created"] as? NSNumber, CFGetTypeID(created) == CFBooleanGetTypeID(),
              id == nil || !created.boolValue else { throw AgentChannelError.unknownWriteOutcome(for: "save_promise") }
        return response
    }
    /// `args` are save_promise_comment tool arguments, already validated by `PromiseCommentSave`;
    /// `agent` is the author name.
    public func savePromiseComment(_ args: [String: Any], agent: String) throws -> [String: Any] {
        let id = (args["id"] as? String).flatMap(UUID.init(uuidString:))
        var intent = args.filter { PromiseCommentSave.fields.contains($0.key) }
        intent["operation"] = "save_promise_comment"; intent["agent"] = agent
        let response = try write(intent)
        guard let rawID = response["id"] as? String, let saved = UUID(uuidString: rawID), id == nil || saved == id,
              (response["promiseId"] as? String).flatMap(UUID.init(uuidString:)) != nil, response["body"] is String,
              let created = response["created"] as? NSNumber, CFGetTypeID(created) == CFBooleanGetTypeID(),
              created.boolValue == (id == nil) else { throw AgentChannelError.unknownWriteOutcome(for: "save_promise_comment") }
        return response
    }
    /// `args` are save_document tool arguments, already validated by `DocumentSave`.
    public func saveDocument(_ args: [String: Any]) throws -> [String: Any] {
        let id = (args["id"] as? String).flatMap(UUID.init(uuidString:))
        let requestedAt = MeetDatabase.timestamp(Date())
        var intent = args.filter { DocumentSave.fields.contains($0.key) }
        intent["operation"] = "save_document"
        let response: [String: Any]
        do { response = try write(intent) }
        catch let error as AgentChannelError where error.code == "outcome_unknown" {
            throw AgentChannelError.unknownDocumentOutcome(created: id == nil, requestedAt: requestedAt)
        }
        guard let rawID = response["id"] as? String, let saved = UUID(uuidString: rawID), id == nil || saved == id,
              let revision = response["revision"] as? NSNumber, CFGetTypeID(revision) != CFBooleanGetTypeID(), revision.int64Value >= 1,
              response["title"] is String, response["meetings"] is [[String: Any]],
              let created = response["created"] as? NSNumber, CFGetTypeID(created) == CFBooleanGetTypeID(),
              created.boolValue == (id == nil) else {
            throw AgentChannelError.unknownDocumentOutcome(created: id == nil, requestedAt: requestedAt)
        }
        return response
    }
    func write(_ intent: [String: Any]) throws -> [String: Any] {
        let ping = try request(["operation": "ping"])
        guard AgentChannel.isCurrent(ping) else {
            throw AgentChannelError(code: "version_mismatch", message: "Update Since and its helper: their protocol or database versions differ. Restart the helper after updating Since.")
        }
        var intent = intent
        intent["protocol"] = AgentChannel.version; intent["migration"] = MeetDatabase.latestMigration
        return try request(intent)
    }
}
