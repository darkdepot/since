import Foundation
import CryptoKit

public enum JSONValue: Codable, Sendable, Equatable {
    case string(String), number(Int), bool(Bool), object([String: JSONValue]), array([JSONValue]), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else { self = .array(try c.decode([JSONValue].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
}

/// A closed tool set: the app cannot invoke logout or any recording mutation.
public enum PlaudTool: String, Sendable, CaseIterable {
    case currentUser = "get_current_user"
    case listFiles = "list_files"
    case transcript = "get_transcript"
    case login
}

public protocol PlaudTransport: Sendable {
    func call(_ tool: PlaudTool, arguments: [String: JSONValue], timeout: TimeInterval) async throws -> MCPToolResult
}

public struct MCPToolResult: Decodable, Sendable {
    public struct Content: Decodable, Sendable {
        public let type: String
        public let text: String?
    }
    public let content: [Content]
    public let isError: Bool?

    func checkedText() throws -> String {
        let text = content.filter { $0.type == "text" }.compactMap(\.text).joined(separator: "\n")
        if isError == true { throw Self.classify(text) }
        guard !text.isEmpty else { throw PlaudError.invalidResponse }
        return text
    }

    /// Match only known official-tool error vocabulary; never expose raw server/user text in UI errors.
    static func classify(_ text: String) -> PlaudError {
        let value = text.lowercased()
        if value.contains("timeout") || value.contains("timed out") || value.contains("etimedout") { return .timeout }
        if ["fetch failed", "network", "enotfound", "econnrefused", "econnreset", "eai_again", "unreachable"].contains(where: value.contains) { return .network }
        if value.contains("401") || value.contains("unauthorized") || value.contains("expired") || value.contains("token refresh failed: 403") { return .authenticationExpired }
        if value.contains("not authenticated") || value.contains("please login") { return .notSignedIn }
        // get_transcript/get_file on a deleted or trashed recording: "API error: 404".
        if value.range(of: #"\b404\b"#, options: .regularExpression) != nil { return .recordingNotFound }
        if value.range(of: #"\b429\b"#, options: .regularExpression) != nil ||
            ["too many requests", "rate limit"].contains(where: value.contains) { return .rateLimited }
        return .processFailed
    }

    /// MCP 0.3.14 wraps JSON in a random untrusted-data tag. Match the exact tag,
    /// including its closing name; braces or instruction-like text inside remain data.
    func payload() throws -> Data {
        let text = try checkedText()
        let pattern = #"<(untrusted-user-data-[a-f0-9]{16}) source="plaud-recording">\n"#
        let regex = try NSRegularExpression(pattern: pattern)
        let range = NSRange(text.startIndex..., in: text)
        if let match = regex.firstMatch(in: text, range: range),
           let opening = Range(match.range, in: text), let nameRange = Range(match.range(at: 1), in: text) {
            let closing = "\n</\(text[nameRange])>"
            guard let end = text.range(of: closing, options: .backwards), end.lowerBound >= opening.upperBound else {
                throw PlaudError.invalidResponse
            }
            return Data(text[opening.upperBound..<end.lowerBound].utf8)
        }
        return Data(text.utf8)
    }

    func recordings() throws -> PlaudRecordingsPage {
        do {
            let bytes = try payload()
            var page = try JSONDecoder().decode(PlaudRecordingsPage.self, from: bytes)
            if let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any], let rows = object["data"] as? [Any] {
                let canonicalRows = try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])
                page.paginationKey = SHA256.hash(data: canonicalRows).map { String(format: "%02x", $0) }.joined()
            }
            return page
        }
        catch let error as PlaudError { throw error }
        catch { throw PlaudError.invalidResponse }
    }

    func transcript() throws -> PlaudTranscriptPage {
        let text = try checkedText()
        // The official server returns these successful text variants for a missing
        // transaction block. Other unexpected text is an error, not "processing".
        if text.hasPrefix("Block \"transaction\" not available for this recording. Available blocks:") ||
            text == "Block \"transaction\" has no content for this recording yet." {
            return .processing
        }
        let data: Data
        do { data = try payload() }
        catch PlaudError.invalidResponse { throw PlaudError.unreadableTranscript }
        if (try? JSONSerialization.jsonObject(with: data) as? [Any])?.isEmpty == true { return .processing }
        do { return try JSONDecoder().decode(PlaudTranscriptPage.self, from: data) }
        catch { throw PlaudError.unreadableTranscript }
    }
}
