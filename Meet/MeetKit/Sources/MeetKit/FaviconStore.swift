import Foundation
import CryptoKit

/// PNG data keeps ImageIO and disk work off the main actor. A failed lookup stands
/// for a while: a host without a favicon is asked again after an hour, an
/// unreachable one after a minute, so rows scrolling into view do not refetch it.
actor FaviconStore {
    static let shared = FaviconStore()
    static let lifetime: TimeInterval = 7 * 24 * 60 * 60
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(MeetApplication.dataDirectory.lastPathComponent, isDirectory: true)
            .appendingPathComponent("favicons", isDirectory: true)
    }
    private let transport: any FaviconTransport
    private let directory: URL
    private let now: @Sendable () -> Date
    private var memory: [String: (data: Data, date: Date)] = [:]
    private var inFlight: [String: Task<Data?, Never>] = [:]
    /// Host -> until when its last failed lookup stands.
    private var misses: [String: Date] = [:]
    static let missLifetime: TimeInterval = 60 * 60
    static let errorLifetime: TimeInterval = 60
    /// Icons kept in memory; the oldest go first (the disk cache keeps them all).
    static let memoryLimit = 512

    init(transport: any FaviconTransport = URLSessionFaviconTransport(),
         directory: URL = FaviconStore.defaultDirectory, now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport
        self.directory = directory
        self.now = now
    }

    func icon(for url: URL) async -> Data? {
        // Built-in brand icons also bypass the network if a caller calls the store directly.
        guard BuiltInLinkIcon.match(url) == nil,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.port == nil || url.port == 443,
              let raw = url.host else { return nil }
        let host = FaviconAddress.host(raw)
        guard FaviconAddress.publicHost(host) else { return nil }
        if memory[host] == nil {
            let file = file(for: host)
            if let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               let bytes = try? Data(contentsOf: file), let png = FaviconImage.png(bytes) {
                remember(host, png, date)
            }
        }
        if let cached = memory[host] {
            if now().timeIntervalSince(cached.date) >= Self.lifetime { _ = start(host: host) }
            return cached.data
        }
        if let until = misses[host], now() < until { return nil }
        return await start(host: host).value
    }

    /// Called after displaying a successful cached lookup. Waits only for the
    /// refresh that lookup already started; never retries a failed request.
    func finishRefresh(for url: URL) async -> Data? {
        guard BuiltInLinkIcon.match(url) == nil,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.port == nil || url.port == 443,
              let raw = url.host else { return nil }
        let host = FaviconAddress.host(raw)
        guard FaviconAddress.publicHost(host) else { return nil }
        if let task = inFlight[host] { return await task.value ?? memory[host]?.data }
        // The background task may already have completed before this actor hop.
        return memory[host]?.data
    }

    private func remember(_ host: String, _ data: Data, _ date: Date) {
        memory[host] = (data, date)
        guard memory.count > Self.memoryLimit, let oldest = memory.min(by: { $0.value.date < $1.value.date })?.key else { return }
        memory[oldest] = nil
    }

    private func start(host: String) -> Task<Data?, Never> {
        if let task = inFlight[host] { return task }
        let task = Task { await download(host: host) }
        inFlight[host] = task
        return task
    }

    private func download(host: String) async -> Data? {
        defer { inFlight[host] = nil }
        var loader = FaviconLoader(host: host, transport: transport)
        let loaded: Data?
        do { loaded = try await loader.load() } catch {
            misses[host] = now().addingTimeInterval(Self.errorLifetime)
            return nil
        }
        guard let data = loaded else {
            misses[host] = now().addingTimeInterval(Self.missLifetime)
            return nil
        }
        misses[host] = nil
        let date = now()
        remember(host, data, date)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file(for: host), options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file(for: host).path)
        } catch { /* A cache write failure must not hide an otherwise valid icon. */ }
        return data
    }

    func file(for host: String) -> URL {
        let digest = SHA256.hash(data: Data(host.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest + ".png")
    }
}

private struct FaviconLoader {
    let host: String
    let transport: any FaviconTransport
    private let clock = ContinuousClock()
    private let started = ContinuousClock.now
    private var redirects = 0

    init(host: String, transport: any FaviconTransport) {
        self.host = host
        self.transport = transport
    }

    mutating func load() async throws -> Data? {
        var origin = URLComponents()
        origin.scheme = "https"
        origin.host = host.contains(":") ? "[\(host)]" : host
        origin.path = "/"
        guard let root = origin.url else { return nil }
        let page = try await fetch(root, body: .page)
        let tags: [FaviconTag]
        if let page, page.response.status == 200 {
            tags = FaviconTag.parse(page.response.data, base: page.url)
        } else { tags = [] }
        let icons = tags.filter { !$0.apple }
        let raster = icons.filter { FaviconAddress.permits($0.url, host: host) && $0.raster }
            .min { abs($0.size - 32) < abs($1.size - 32) }
        if let raster {
            if let png = try await image(raster.url) { return png }
        } else if icons.contains(where: { FaviconAddress.host($0.url.host ?? "") != host }) {
            return nil
        }
        if let png = try await image(root.appendingPathComponent("favicon.ico")) { return png }
        if let apple = tags.first(where: { $0.apple && FaviconAddress.permits($0.url, host: host) }) {
            return try await image(apple.url)
        }
        return nil
    }

    private mutating func image(_ url: URL) async throws -> Data? {
        guard let fetched = try await fetch(url, body: .image), fetched.response.status == 200 else { return nil }
        let png = FaviconImage.png(fetched.response.data)
        guard started.duration(to: clock.now) < .seconds(10) else { throw FaviconFailure.timeout }
        return png
    }

    private mutating func fetch(_ initial: URL, body: FaviconBody) async throws -> (url: URL, response: FaviconResponse)? {
        var url = initial
        while true {
            try Task.checkCancellation()
            guard FaviconAddress.permits(url, host: host) else { return nil }
            let duration = started.duration(to: clock.now)
            let elapsed = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            let remaining = 10 - elapsed
            guard remaining > 0 else { throw FaviconFailure.timeout }
            var response = try await transport.get(url, body: body, timeout: remaining)
            // Validate before using status, Location, body, or admitting any fallback.
            guard !response.remoteAddresses.isEmpty,
                  response.remoteAddresses.allSatisfy({ $0.flatMap(FaviconAddress.publicIP) == true }) else { throw FaviconFailure.address }
            guard started.duration(to: clock.now) < .seconds(10) else { throw FaviconFailure.timeout }
            if body == .image, response.data.count > body.limit { throw FaviconFailure.limit }
            if body == .page { response.data = Data(response.data.prefix(body.limit)) }
            if [301, 302, 303, 307, 308].contains(response.status) {
                guard redirects < 3, let location = response.location,
                      let next = URL(string: location, relativeTo: url)?.absoluteURL,
                      FaviconAddress.permits(next, host: host) else { return nil }
                redirects += 1
                url = next
            } else { return (url, response) }
        }
    }
}

/// The small HTML surface we consume is link tags and their attributes; no script,
/// stylesheet or external resource is interpreted or loaded.
struct FaviconTag {
    let url: URL
    let size: Int
    let raster: Bool
    let apple: Bool

    static func parse(_ data: Data, base: URL) -> [Self] {
        var html = String(decoding: data, as: UTF8.self)
        if let end = html.range(of: "</head>", options: .caseInsensitive) { html = String(html[..<end.upperBound]) }
        let links = try! NSRegularExpression(pattern: #"<link\b[^<>]*>"#, options: .caseInsensitive)
        let attributes = try! NSRegularExpression(pattern: #"(?<![a-zA-Z0-9_-])([a-zA-Z][a-zA-Z0-9_-]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#)
        let ns = html as NSString
        return links.matches(in: html, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let tag = ns.substring(with: match.range) as NSString
            var values: [String: String] = [:]
            for attribute in attributes.matches(in: tag as String, range: NSRange(location: 0, length: tag.length)) {
                let valueRange = (2...4).map { attribute.range(at: $0) }.first { $0.location != NSNotFound }!
                values[tag.substring(with: attribute.range(at: 1)).lowercased()] = tag.substring(with: valueRange)
            }
            let rel = values["rel", default: ""].lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let apple = rel == "apple-touch-icon" || rel == "apple-touch-icon-precomposed"
            guard apple || ["icon", "shortcut icon", "alternate icon"].contains(rel),
                  let href = values["href"], let url = URL(string: href.replacingOccurrences(of: "&amp;", with: "&"), relativeTo: base)?.absoluteURL else { return nil }
            let ext = url.pathExtension.lowercased()
            let mime = values["type", default: ""].lowercased()
            let raster = ["png", "ico", "jpg", "jpeg", "gif"].contains(ext) ||
                ["image/png", "image/x-icon", "image/vnd.microsoft.icon", "image/jpeg", "image/gif"].contains(mime)
            let sizes = values["sizes", default: ""].lowercased().split(whereSeparator: \.isWhitespace)
                .compactMap { token -> Int? in
                    let sides = token.split(separator: "x").compactMap { Int($0) }
                    guard sides.count == 2, sides.allSatisfy({ $0 > 0 && $0 <= 1024 }) else { return nil }
                    return sides.max()
                }
            let size = sizes.min { abs($0 - 32) < abs($1 - 32) } ?? 32
            return Self(url: url, size: size, raster: raster, apple: apple)
        }
    }
}
