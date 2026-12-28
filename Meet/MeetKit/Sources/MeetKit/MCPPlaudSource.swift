import Foundation
import CryptoKit

public actor MCPPlaudSource: PlaudSource {
    private let transport: any PlaudTransport
    private var previouslySignedIn: Bool
    public init(transport: any PlaudTransport = StdioPlaudTransport(), previouslySignedIn: Bool = false) {
        self.transport = transport
        self.previouslySignedIn = previouslySignedIn
    }

    public func authentication() async throws -> PlaudAuthentication {
        do {
            _ = try await call(.currentUser, arguments: [:])
            return .signedIn
        } catch PlaudError.notSignedIn { return .notSignedIn }
        catch PlaudError.authenticationExpired { return .expired }
    }

    public func signIn() async throws {
        // Official MCP login opens the browser and listens for the OAuth callback.
        // It uses tokens-mcp.json, independent of the CLI's tokens.json.
        _ = try await call(.login, arguments: [:], timeout: 150)
    }

    public func recordings(_ request: PlaudListRequest = .init()) async throws -> PlaudRecordingsPage {
        guard Self.validDate(request.dateFrom), Self.validDate(request.dateTo) else { throw PlaudError.invalidRequest }
        if let from = request.dateFrom, let to = request.dateTo, from > to { throw PlaudError.invalidRequest }
        var args: [String: JSONValue] = [:]
        let filtered = request.dateFrom != nil || request.dateTo != nil
        if !filtered {
            guard request.page >= 1, (10...100).contains(request.pageSize) else { throw PlaudError.invalidRequest }
            args["page"] = .number(request.page)
            args["page_size"] = .number(request.pageSize)
        }
        if let date = request.dateFrom { args["date_from"] = .string(date) }
        if let date = request.dateTo { args["date_to"] = .string(date) }
        if !filtered { return try await call(.listFiles, arguments: args).recordings() }
        // MCP 0.3.14 pages date-filtered results (confirmed by the live probe).
        // Preserve the caller contract: a range query ignores caller pagination
        // and returns the whole range. The adapter consumes server pages itself.
        var records: [PlaudRecording] = []
        var ids = Set<String>()
        var pageNumber = 1
        var invalidRecords = 0
        var errors: [PlaudError] = []
        var seenPages = Set<String>()
        var budget = PaginationBudget(limitError: .incompleteRange)
        while true {
            try Task.checkCancellation()
            do { try budget.beginPage() }
            catch { errors.append(.incompleteRange); break }
            args["page"] = .number(pageNumber)
            args["page_size"] = .number(100)
            let response: MCPToolResult
            do { response = try await call(.listFiles, arguments: args) }
            catch {
                if error is CancellationError || error as? PlaudError == .cancelled { throw error }
                try Task.checkCancellation()
                // A failed request has no reliable end-of-range information.
                // Stop fetching, but return all records from successful pages.
                errors.append(error as? PlaudError ?? .processFailed)
                break
            }
            try Task.checkCancellation()
            let page: PlaudRecordingsPage
            do { page = try response.recordings() }
            catch {
                // A bad response is one failed page, not the entire range.
                // Repeated content terminates a stalled/misbehaving server.
                let text = try response.checkedText()
                let bytes = (try? response.payload()) ?? Data(text.utf8)
                let key = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                errors.append(.invalidResponse)
                do { try budget.unparseablePage() }
                catch { errors.append(.incompleteRange); break }
                guard seenPages.insert(key).inserted else { break }
                pageNumber += 1
                continue
            }
            budget.decodedPage()
            let key = page.paginationKey ?? page.data.map(\.id).joined(separator: "\u{0}")
            guard seenPages.insert(key).inserted else { errors.append(.invalidResponse); break }
            invalidRecords += page.invalidRecordCount
            errors += page.errors
            for record in page.data {
                if ids.insert(record.id).inserted { records.append(record) }
            }
            if page.rawCount < 100 { break }
            pageNumber += 1
        }
        return PlaudRecordingsPage(data: records, page: 1, pageSize: records.count, invalidRecordCount: invalidRecords, errors: errors)
    }

    public func transcript(recordingID: String, cursor: String? = nil, limit: Int = 50) async throws -> PlaudTranscriptPage {
        guard !recordingID.isEmpty, (1...500).contains(limit) else { throw PlaudError.invalidRequest }
        var args: [String: JSONValue] = ["file_id": .string(recordingID), "limit": .number(limit)]
        if let cursor { args["cursor"] = .string(cursor) }
        return try await call(.transcript, arguments: args).transcript()
    }

    private func call(_ tool: PlaudTool, arguments: [String: JSONValue], timeout: TimeInterval = 30) async throws -> MCPToolResult {
        do {
            let response = try await transport.call(tool, arguments: arguments, timeout: timeout)
            _ = try response.checkedText()
            previouslySignedIn = true
            return response
        } catch PlaudError.notSignedIn where previouslySignedIn {
            // The official refresh path may return generic "Not authenticated"
            // after rejecting a saved token. Keep "sign in again" distinct.
            throw PlaudError.authenticationExpired
        }
    }

    private static func validDate(_ date: String?) -> Bool {
        guard let date else { return true }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard let parsed = formatter.date(from: date) else { return false }
        return formatter.string(from: parsed) == date
    }
}
