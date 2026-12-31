import Foundation

public enum PlaudAuthentication: String, Sendable {
    case signedIn, notSignedIn, expired
}

/// Read-only Plaud boundary used by the probe and the future importer.
public protocol PlaudSource: Sendable {
    func authentication() async throws -> PlaudAuthentication
    /// Opens the official MCP OAuth flow only after a user action.
    func signIn() async throws
    func recordings(_ request: PlaudListRequest) async throws -> PlaudRecordingsPage
    func transcript(recordingID: String, cursor: String?, limit: Int) async throws -> PlaudTranscriptPage
}

public struct PlaudListRequest: Sendable, Equatable {
    public var page: Int
    public var pageSize: Int
    /// YYYY-MM-DD in the server's timezone. Date filtering ignores pagination.
    public var dateFrom: String?
    public var dateTo: String?

    public init(page: Int = 1, pageSize: Int = 20, dateFrom: String? = nil, dateTo: String? = nil) {
        self.page = page
        self.pageSize = pageSize
        self.dateFrom = dateFrom
        self.dateTo = dateTo
    }
}

public struct PlaudRecording: Decodable, Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let start: Date
    public let durationMilliseconds: Double
    public var duration: TimeInterval { durationMilliseconds / 1_000 }
    public let durationDescription: String

    enum CodingKeys: String, CodingKey {
        case id, name
        case start = "start_at", durationMilliseconds = "duration"
    }

    public init(id: String, name: String, start: Date, duration: TimeInterval) throws {
        guard !id.isEmpty, duration.isFinite, duration >= 0, (duration * 1_000).isFinite else { throw PlaudError.invalidResponse }
        self.id = id; self.name = name; self.start = start
        self.durationMilliseconds = duration * 1_000
        self.durationDescription = try PlaudTime.duration(duration)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        guard !id.isEmpty else { throw PlaudError.invalidResponse }
        name = try c.decode(String.self, forKey: .name)
        let timestamp = try c.decode(String.self, forKey: .start)
        guard let date = PlaudTime.parseUTC(timestamp) else {
            throw DecodingError.dataCorruptedError(forKey: .start, in: c, debugDescription: "Invalid Plaud UTC timestamp")
        }
        start = date
        durationMilliseconds = try c.decode(Double.self, forKey: .durationMilliseconds)
        guard durationMilliseconds.isFinite, durationMilliseconds >= 0 else {
            throw DecodingError.dataCorruptedError(forKey: .durationMilliseconds, in: c, debugDescription: "Invalid duration")
        }
        // Validate the display conversion while decoding, so an out-of-range
        // peer value becomes PlaudError before the view receives a recording.
        durationDescription = try PlaudTime.duration(durationMilliseconds / 1_000)
    }
}

public struct PlaudRecordingsPage: Decodable, Sendable, Equatable {
    public let data: [PlaudRecording]
    public let page: Int
    public let pageSize: Int
    public let rawCount: Int
    public let invalidRecordCount: Int
    /// Failed list pages remain visible even when valid rows can still be imported.
    public internal(set) var errors: [PlaudError] = []
    /// Hash of raw rows, excluding server page numbers and random MCP wrappers.
    var paginationKey: String?
    enum CodingKeys: String, CodingKey { case data, page; case pageSize = "page_size" }
    public init(data: [PlaudRecording], page: Int, pageSize: Int, rawCount: Int? = nil, invalidRecordCount: Int = 0, errors: [PlaudError] = []) {
        self.data = data; self.page = page; self.pageSize = pageSize
        self.rawCount = rawCount ?? data.count; self.invalidRecordCount = invalidRecordCount
        self.errors = errors
    }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        page = try container.decode(Int.self, forKey: .page)
        pageSize = try container.decode(Int.self, forKey: .pageSize)
        var rows = try container.nestedUnkeyedContainer(forKey: .data)
        var records: [PlaudRecording] = [], invalid = 0, count = 0
        while !rows.isAtEnd {
            let row = try rows.superDecoder()
            count += 1
            do { records.append(try PlaudRecording(from: row)) } catch { invalid += 1 }
        }
        data = records; rawCount = count; invalidRecordCount = invalid
        if invalid > 0 { errors = [.invalidResponse] }
    }
}

public struct PlaudSegment: Decodable, Identifiable, Sendable, Equatable {
    public let segmentUID: String?
    var position = 0
    public var id: String { segmentUID.map { "uid:\($0)" } ?? "position:\(position)" }
    public let startMilliseconds: Double
    public let endMilliseconds: Double
    public let content: String
    public let speaker: String
    public var start: TimeInterval { startMilliseconds / 1_000 }
    public var end: TimeInterval { endMilliseconds / 1_000 }
    /// Plaud omits `speaker` when speaker recognition was off for a recording.
    static let unknownSpeaker = "Speaker"

    enum CodingKeys: String, CodingKey {
        case segmentUID = "segment_uid", startMilliseconds = "start_time", endMilliseconds = "end_time"
        case content, speaker, originalSpeaker = "original_speaker"
    }

    /// Every field is optional on the wire: Plaud sends recordings without speakers,
    /// and a missing or odd time must not cost the whole transcript. A missing start
    /// becomes NaN, which the reader replaces with the previous segment's start.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        segmentUID = Self.text(c, .segmentUID).flatMap { $0.isEmpty ? nil : $0 }
        startMilliseconds = Self.number(c, .startMilliseconds).map { $0.rounded() } ?? .nan
        endMilliseconds = Self.number(c, .endMilliseconds).map { $0.rounded() } ?? startMilliseconds
        content = Self.text(c, .content) ?? ""
        let name = [Self.text(c, .speaker), Self.text(c, .originalSpeaker)].compactMap { $0 }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        speaker = name ?? Self.unknownSpeaker
    }

    private static func text(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> String? {
        if let value = try? c.decodeIfPresent(String.self, forKey: key) { return value }
        if let value = try? c.decodeIfPresent(Int.self, forKey: key) { return String(value) }
        return nil
    }
    private static func number(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Double? {
        if let value = try? c.decodeIfPresent(Double.self, forKey: key) { return value }
        if let value = try? c.decodeIfPresent(String.self, forKey: key) { return Double(value) }
        return nil
    }
}

extension PlaudSegment {
    init(id: String?, startMilliseconds: Double, endMilliseconds: Double, content: String, speaker: String) {
        self.segmentUID = id; self.startMilliseconds = startMilliseconds; self.endMilliseconds = endMilliseconds
        self.content = content; self.speaker = speaker
    }
    /// The same segment with a start the importer can format.
    func withStart(_ milliseconds: Double) -> PlaudSegment {
        var copy = PlaudSegment(id: segmentUID, startMilliseconds: milliseconds,
                                endMilliseconds: endMilliseconds.isFinite ? endMilliseconds : milliseconds,
                                content: content, speaker: speaker)
        copy.position = position
        return copy
    }
}

public struct PlaudTranscriptPage: Decodable, Sendable, Equatable {
    public let total: Int
    public let offset: Int
    public let limit: Int
    public let nextCursor: String?
    public let segments: [PlaudSegment]
    public var isProcessing: Bool { total == 0 && segments.isEmpty }
    enum CodingKeys: String, CodingKey {
        case total, offset, limit, segments
        case nextCursor = "next_cursor"
    }
    public init(total: Int, offset: Int, limit: Int, nextCursor: String?, segments: [PlaudSegment]) {
        self.total = total; self.offset = offset; self.limit = limit; self.nextCursor = nextCursor
        self.segments = segments.enumerated().map { index, segment in
            var segment = segment
            segment.position = offset.addingReportingOverflow(index).partialValue
            return segment
        }
    }
    /// Only `segments` is required. Counters and the cursor are hints: the reader
    /// trusts the cursor to end the pages and the segments themselves for content.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var rows = try c.nestedUnkeyedContainer(forKey: .segments)
        var segments: [PlaudSegment] = []
        while !rows.isAtEnd {
            let row = try rows.superDecoder()
            // A row that is not an object carries no text; skip it, keep the rest.
            if let segment = try? PlaudSegment(from: row) { segments.append(segment) }
        }
        let cursor = (try? c.decodeIfPresent(String.self, forKey: .nextCursor))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .nextCursor)).map { String($0) }
        self.init(total: (try? c.decodeIfPresent(Int.self, forKey: .total)) ?? segments.count,
            offset: (try? c.decodeIfPresent(Int.self, forKey: .offset)) ?? 0,
            limit: (try? c.decodeIfPresent(Int.self, forKey: .limit)) ?? 0,
            nextCursor: cursor.flatMap { $0.isEmpty ? nil : $0 }, segments: segments)
    }
    static let processing = PlaudTranscriptPage(total: 0, offset: 0, limit: 0, nextCursor: nil, segments: [])
}

public enum PlaudTime {
    /// Plaud's timezone-less ISO timestamps are UTC, never local Mac time.
    public static func parseUTC(_ text: String) -> Date? {
        if let date = fastUTC(text) { return date }
        return formatterUTC(text)
    }
    /// The database's own shape, `yyyy-MM-ddTHH:mm:ss[.SSS][Z]`, without a formatter:
    /// every card's dates are parsed on each database change. Anything else, including
    /// offsets and other fraction lengths, goes to ISO8601DateFormatter.
    static func fastUTC(_ text: String) -> Date? {
        var utf8 = text.utf8.makeIterator()
        var bytes: [UInt8] = []; bytes.reserveCapacity(24)
        while let byte = utf8.next() { bytes.append(byte); if bytes.count > 24 { return nil } }
        var end = bytes.count
        if end > 0, bytes[end - 1] == UInt8(ascii: "Z") { end -= 1 }
        guard end == 19 || end == 23 else { return nil }
        func number(_ from: Int, _ count: Int) -> Int? {
            var value = 0
            for index in from..<(from + count) {
                let digit = Int(bytes[index]) - 48
                guard (0...9).contains(digit) else { return nil }
                value = value * 10 + digit
            }
            return value
        }
        guard bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"), bytes[10] == UInt8(ascii: "T"),
              bytes[13] == UInt8(ascii: ":"), bytes[16] == UInt8(ascii: ":"),
              let year = number(0, 4), let month = number(5, 2), let day = number(8, 2),
              let hour = number(11, 2), let minute = number(14, 2), let second = number(17, 2),
              (1...12).contains(month), hour < 24, minute < 60, second < 60 else { return nil }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard day >= 1, day <= lengths[month - 1] else { return nil }
        var millis = 0
        if end == 23 {
            guard bytes[19] == UInt8(ascii: "."), let value = number(20, 3) else { return nil }
            millis = value
        }
        // Days from 1970-01-01 (Howard Hinnant's days_from_civil).
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        let seconds = Double(days * 86_400 + hour * 3600 + minute * 60 + second)
        return Date(timeIntervalSince1970: seconds + Double(millis) / 1000)
    }
    static func formatterUTC(_ text: String) -> Date? {
        let suffix = text.dropFirst(10)
        let hasZone = suffix.hasSuffix("Z") || suffix.contains("+") || suffix.contains("-")
        let value = hasZone ? text : text + "Z"
        return fractional.date(from: value) ?? whole.date(from: value)
    }
    /// Creating an ISO8601DateFormatter costs far more than parsing; the feed parses
    /// every card. ISO8601DateFormatter is thread-safe, so one instance per format.
    nonisolated(unsafe) private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return formatter
    }()
    nonisolated(unsafe) private static let whole: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime]; return formatter
    }()

    public static func display(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    public static func duration(_ seconds: TimeInterval) throws -> String {
        guard seconds.isFinite, seconds >= 0,
              let minutes = Int(exactly: (seconds / 60).rounded(.towardZero)) else { throw PlaudError.invalidResponse }
        return minutes >= 60 ? "\(minutes / 60) hr \(minutes % 60) min" : "\(minutes) min"
    }
}

public enum PlaudError: Error, LocalizedError, Sendable, Equatable {
    case nodeMissing
    case toolMissing
    case versionMismatch(expected: String)
    case notSignedIn, authenticationExpired, network, timeout, cancelled
    case invalidResponse, invalidRequest, processFailed, outputTooLarge
    case incompleteRange
    case incompleteSync, incompleteTranscript
    case unreadableTranscript, rateLimited
    /// Plaud answers 404: the recording was deleted or trashed in Plaud.
    case recordingNotFound

    /// A failure of one recording's transcript. The sync records it, shows the recording
    /// on the Plaud page and retries it later, but the other recordings still import and
    /// the sync completes. Sign-in, network, rate-limit and runtime errors stop the sync.
    public var isRecordingScoped: Bool {
        switch self {
        case .unreadableTranscript, .incompleteTranscript, .timeout, .processFailed, .outputTooLarge, .recordingNotFound: true
        default: false
        }
    }

    /// True when the Plaud runtime on this Mac is missing or has the wrong version.
    public var isToolSetupError: Bool {
        switch self {
        case .nodeMissing, .toolMissing, .versionMismatch: true
        default: false
        }
    }

    /// Plain-English copy for Settings › Integrations when the Plaud tool is missing or mismatched.
    public static let toolSetupMessage = "Since needs the Plaud tool on this Mac. Install it, then check again."

    /// Plain-English copy for Settings › General › Sync and tooltips when the Plaud tool cannot run.
    public static let toolSyncFailureMessage = "Since needs the Plaud tool on this Mac. Open Settings › Integrations."

    /// Previous messages retained so persisted Plaud failures remain recognized.
    static let legacyToolSetupMessage = "Meet needs the Plaud tool on this Mac. Install it, then check again."
    static let legacyToolSyncFailureMessage = "Meet needs the Plaud tool on this Mac. Open Settings › Plaud."
    static let legacySinceToolSyncFailureMessage = "Since needs the Plaud tool on this Mac. Open Settings › Plaud."
    static let legacyRateLimitedMessage = "Plaud is limiting how often Meet can ask. Meet will try again in a few minutes."

    /// Exact runtime requirement shown on a separate secondary line in Settings › Integrations.
    public var setupRequirement: String? {
        switch self {
        case .nodeMissing: "Requires Node.js 20 or later and @plaud-ai/mcp@\(PlaudRuntime.mcpVersion)."
        case .toolMissing: "Requires @plaud-ai/mcp@\(PlaudRuntime.mcpVersion)."
        case .versionMismatch(let expected): "Requires @plaud-ai/mcp@\(expected)."
        default: nil
        }
    }

    public var errorDescription: String? {
        switch self {
        case .nodeMissing, .toolMissing, .versionMismatch: return Self.toolSyncFailureMessage
        case .notSignedIn: return "Sign in to Plaud to check your recordings."
        case .authenticationExpired: return "Sign in to Plaud again."
        case .network: return "Cannot reach Plaud. Check your internet connection and try again."
        case .timeout: return "Plaud did not respond in time. Please try again."
        case .cancelled: return "The Plaud request was cancelled."
        case .invalidResponse: return "Plaud returned an unexpected response. Please try again."
        case .invalidRequest: return "The Plaud request is invalid."
        case .processFailed: return "Plaud stopped responding. Please try again."
        case .outputTooLarge: return "The Plaud response is too large. Try importing fewer recordings."
        case .incompleteRange: return "Plaud could not finish loading this period. Saved meetings are kept. Try a smaller date range."
        case .incompleteSync: return "Plaud could not finish loading your recordings. Saved meetings are kept. Import a smaller date range to retrieve the rest."
        case .unreadableTranscript: return "Plaud sent a transcript Since can't read."
        case .rateLimited: return "Plaud is limiting how often Since can ask. Since will try again in a few minutes."
        case .incompleteTranscript: return "Plaud could not finish loading this recording. Any previously saved text is kept. Try syncing again."
        case .recordingNotFound: return "This recording is no longer in Plaud."
        }
    }
}
