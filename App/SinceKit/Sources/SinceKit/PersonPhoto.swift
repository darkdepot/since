import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Person photos: an https link (FaviconStore address checks, 5 MB) or an
/// absolute file path on this Mac (10 MB, read by the app). Any failure rejects
/// the whole write. ImageIO scales to 256 px on the long side and stores JPEG.
public enum PersonPhoto {
    static let urlLimit = 5 * 1024 * 1024
    static let fileLimit = 10 * 1024 * 1024
    static let maxPixel = 256
    static let timeout: TimeInterval = 15

    /// "" is not a source: callers map it to `PersonPhotoChange.remove` first.
    public static func load(_ source: String) async throws -> Data {
        try await load(source, transport: URLSessionFaviconTransport())
    }
    static func load(_ source: String, transport: any FaviconTransport) async throws -> Data {
        switch try Source(source) {
        case .file(let url): return try jpeg(readFile(url))
        case .web(let url): return try jpeg(await download(url, transport: transport))
        }
    }

    enum Source: Equatable {
        case web(URL), file(URL)
        /// Shape only; the helper validates arguments before asking the app.
        init(_ raw: String) throws {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.hasPrefix("/") { self = .file(URL(fileURLWithPath: value)); return }
            guard let url = URL(string: value), let scheme = url.scheme?.lowercased() else {
                throw PersonError.photo("pass an https link to an image or an absolute file path on this Mac.")
            }
            if scheme == "file", url.path.hasPrefix("/") { self = .file(url); return }
            guard scheme == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443,
                  let host = url.host, FaviconAddress.publicHost(FaviconAddress.host(host)) else {
                throw PersonError.photo("the link must be https to a public address, without a login or port.")
            }
            self = .web(url)
        }
    }

    static func readFile(_ url: URL) throws -> Data {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile == true, let size = values?.fileSize else { throw PersonError.photo("file not found: \(url.path).") }
        guard size <= fileLimit else { throw PersonError.photo("the file is larger than 10 MB.") }
        guard let data = try? Data(contentsOf: url) else { throw PersonError.photo("the file can't be read: \(url.path).") }
        return data
    }

    /// At most three redirects, each to a public https address; every hop's
    /// remote address must be public, like favicons.
    static func download(_ initial: URL, transport: any FaviconTransport) async throws -> Data {
        let clock = ContinuousClock(), started = clock.now
        var url = initial, redirects = 0
        while true {
            try Task.checkCancellation()
            let elapsed = started.duration(to: clock.now)
            let remaining = timeout - (Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
            guard remaining > 0 else { throw PersonError.photo("the server did not answer within \(Int(timeout)) seconds.") }
            let response: FaviconResponse
            do { response = try await transport.get(url, body: .photo, timeout: remaining) }
            catch FaviconFailure.limit { throw PersonError.photo("the image is larger than 5 MB.") }
            catch { throw PersonError.photo("the link could not be loaded (\(error.localizedDescription)).") }
            guard !response.remoteAddresses.isEmpty,
                  response.remoteAddresses.allSatisfy({ $0.flatMap(FaviconAddress.publicIP) == true }) else {
                throw PersonError.photo("the server address is not public.")
            }
            if [301, 302, 303, 307, 308].contains(response.status) {
                guard redirects < 3, let location = response.location,
                      let next = URL(string: location, relativeTo: url)?.absoluteURL,
                      case .web = try? Source(next.absoluteString) else { throw PersonError.photo("too many or disallowed redirects.") }
                redirects += 1; url = next
                continue
            }
            guard response.status == 200 else { throw PersonError.photo("the server answered \(response.status).") }
            guard response.data.count <= urlLimit else { throw PersonError.photo("the image is larger than 5 MB.") }
            return response.data
        }
    }

    /// Company logos (same sources and limits as photos): PNG keeps a transparent
    /// background, which JPEG would turn black.
    public static func loadLogo(_ source: String) async throws -> Data {
        try await loadLogo(source, transport: URLSessionFaviconTransport())
    }
    static func loadLogo(_ source: String, transport: any FaviconTransport) async throws -> Data {
        switch try Source(source) {
        case .file(let url): return try logo(readFile(url))
        case .web(let url): return try logo(await download(url, transport: transport))
        }
    }
    /// Any ImageIO image, oriented, at most 256 px on the long side, as PNG.
    public static func logo(_ data: Data) throws -> Data { try encode(data, as: .png, quality: nil) }
    /// Any ImageIO image, oriented, at most 256 px on the long side, as JPEG.
    public static func jpeg(_ data: Data) throws -> Data { try encode(data, as: .jpeg, quality: 0.85) }
    private static func encode(_ data: Data, as target: UTType, quality: Double?) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0, let type = CGImageSourceGetType(source) as String?,
              UTType(type)?.conforms(to: .image) == true,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw PersonError.photo("this is not an image (JPEG, PNG, HEIC, GIF or WebP).") }
        guard width * height <= 100_000_000 else { throw PersonError.photo("the image has too many pixels.") }
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary) else { throw PersonError.photo("the image could not be scaled down.") }
        let output = NSMutableData()
        let format = target == .png ? "PNG" : "JPEG"
        guard let destination = CGImageDestinationCreateWithData(output, target.identifier as CFString, 1, nil) else {
            throw PersonError.photo("the image could not be saved as \(format).")
        }
        CGImageDestinationAddImage(destination, thumbnail, quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary })
        guard CGImageDestinationFinalize(destination) else { throw PersonError.photo("the image could not be saved as \(format).") }
        return output as Data
    }
}
