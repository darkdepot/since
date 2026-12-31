import XCTest
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import AppKit
@testable import SinceKit

actor FaviconStub: FaviconTransport {
    var requests: [URL] = []
    var timeouts: [TimeInterval] = []
    var responses: [Result<FaviconResponse, Error>]
    let delay: Duration
    private var released: Bool
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []
    init(_ responses: [FaviconResponse], delay: Duration = .zero, gated: Bool = false) {
        self.responses = responses.map(Result.success)
        self.delay = delay
        self.released = !gated
    }
    init(results: [Result<FaviconResponse, Error>]) { responses = results; delay = .zero; released = true }
    func release() {
        released = true
        let waiters = gateWaiters
        gateWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
    func get(_ url: URL, body: FaviconBody, timeout: TimeInterval) async throws -> FaviconResponse {
        requests.append(url); timeouts.append(timeout)
        if !released {
            await withCheckedContinuation { gateWaiters.append($0) }
        }
        if delay > .zero { try await Task.sleep(for: delay) }
        guard !responses.isEmpty else { throw URLError(.resourceUnavailable) }
        return try responses.removeFirst().get()
    }
}

final class FaviconStoreTests: XCTestCase {
    let url = URL(string: "http://example.com/private/path?q=secret#section")!
    func page(_ html: String = "", status: Int = 200, location: String? = nil, remote: [String?] = ["93.184.215.14"]) -> FaviconResponse {
        FaviconResponse(status: status, location: location, data: Data(html.utf8), remoteAddresses: remote)
    }
    func image(_ data: Data) -> FaviconResponse { FaviconResponse(status: 200, data: data, remoteAddresses: ["93.184.215.14"]) }
    func directory() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("test-favicon-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: path) }
        return path
    }
    func png(_ size: Int = 32, red: CGFloat = 1) throws -> Data {
        let space = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: red, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
    func paths(_ stub: FaviconStub) async -> [String] { await stub.requests.map(\.absoluteString) }

    func testEveryBundledBrandBypassesNetworkEvenWhenStoreIsCalledDirectly() async throws {
        let stub = FaviconStub([])
        let store = FaviconStore(transport: stub, directory: try directory())
        for brand in BuiltInLinkIcon.all {
            for domain in brand.domains {
                let link = URL(string: "https://\(domain)/\(brand.pathSegment ?? "")")!
                let icon = await store.icon(for: link)
                XCTAssertNil(icon)
                XCTAssertEqual(BuiltInLinkIcon.match(link), brand)
            }
        }
        let requests = await paths(stub)
        XCTAssertEqual(requests, [])
    }
    func testPrivateHostsIPSpellingsAndPortsNeverRequest() async throws {
        let stub = FaviconStub([])
        let store = FaviconStore(transport: stub, directory: try directory())
        for host in ["localhost", "single", "a.local", "a.internal", "a.lan", "a.home.arpa", "127.0.0.1", "127.1", "0x7f.1", "10.0.0.1", "172.16.4.1", "192.168.1.1", "169.254.1.1", "100.64.1.1", "[::1]", "[::]", "[fc00::1]", "[fe80::1]", "[::ffff:192.168.1.1]", "example.com:8443", "example.com:80"] {
            let icon = await store.icon(for: try XCTUnwrap(URL(string: "https://\(host)/")))
            XCTAssertNil(icon, host)
        }
        let requests = await paths(stub)
        XCTAssertEqual(requests, [])
    }
    func testPrivateOrMissingMetricsAbortBeforeRedirectAndFaviconFallback() async throws {
        for remote: [String?] in [[], [nil], ["10.1.2.3"], ["127.0.0.1"], ["169.254.1.1"], ["::1"], ["fd00::1"], ["93.184.215.14", nil], ["not.an.ip"]] {
            let stub = FaviconStub([page(status: 302, location: "/secret", remote: remote), image(try png())])
            let store = FaviconStore(transport: stub, directory: try directory())
            let result = await store.icon(for: url)
            XCTAssertNil(result)
            let requests = await paths(stub)
            XCTAssertEqual(requests, ["https://example.com/"])
        }
    }
    func testCrossHostPageRedirectFallsBackOnlyToOriginFavicon() async throws {
        let stub = FaviconStub([page(status: 302, location: "https://www.example.com/"), image(try png())])
        let store = FaviconStore(transport: stub, directory: try directory())
        let result = await store.icon(for: url)
        XCTAssertNotNil(result)
        let requests = await paths(stub)
        XCTAssertEqual(requests, ["https://example.com/", "https://example.com/favicon.ico"])
    }
    func testCrossHostIconTagBlocksFaviconEvenForSVGAndAppleDoesNotOverrideIt() async throws {
        for html in [#"<link rel="icon" href="https://cdn.example.com/favicon.png">"#, #"<link rel="shortcut icon" href="//cdn.example.com/favicon.svg"><link rel="apple-touch-icon" href="/apple.png">"#] {
            let stub = FaviconStub([page(html)])
            let store = FaviconStore(transport: stub, directory: try directory())
            let result = await store.icon(for: url)
            XCTAssertNil(result)
            let requests = await paths(stub)
            XCTAssertEqual(requests, ["https://example.com/"])
        }
    }
    func testNearestSameHostRasterWinsOverCrossHostAndUnknownSizeMeans32() async throws {
        let html = #"<link rel="icon" href="//cdn.example.com/cdn.png"><link rel="icon" sizes="64x64" href="/64.png"><link rel="alternate icon" href="/unknown.png"><link rel="icon" sizes="16x16" href="/16.png">"#
        let stub = FaviconStub([page(html), image(try png(128))])
        let store = FaviconStore(transport: stub, directory: try directory())
        let loaded = await store.icon(for: url)
        let result = try XCTUnwrap(loaded)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(result as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 64)
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
        let requests = await paths(stub)
        XCTAssertEqual(requests, ["https://example.com/", "https://example.com/unknown.png"])
    }
    func testOwnSVGAndIgnoredRelFallBackToICOThenOwnApple() async throws {
        let html = #"<link rel="mask-icon" href="https://cdn.example.com/a.svg"><link rel="fluid-icon" href="https://cdn.example.com/a.png"><link rel="icon" href="/vector.svg"><link rel="apple-touch-icon" href="/apple.png">"#
        let stub = FaviconStub([page(html), page(status: 404), image(try png())])
        let store = FaviconStore(transport: stub, directory: try directory())
        let result = await store.icon(for: url)
        XCTAssertNotNil(result)
        let requests = await paths(stub)
        XCTAssertEqual(requests, ["https://example.com/", "https://example.com/favicon.ico", "https://example.com/apple.png"])
    }
    func testFaviconRedirectNeverContactsAnotherHostAndHTTPRedirectIsNotFollowed() async throws {
        for target in ["https://other.example.com/a.png", "http://example.com/a.png", "https://example.com:8443/a.png", "https://user:pass@example.com/a.png"] {
            let stub = FaviconStub([page(status: 500), page(status: 302, location: target)])
            let store = FaviconStore(transport: stub, directory: try directory())
            let result = await store.icon(for: url)
            XCTAssertNil(result)
            let requests = await paths(stub)
            XCTAssertEqual(requests, ["https://example.com/", "https://example.com/favicon.ico"])
        }
    }
    func testSameHostRedirectsAreSeparateAndStopAfterThree() async throws {
        let stub = FaviconStub([page(status: 302, location: "/a"), page(status: 302, location: "/b"), page(status: 302, location: "/c"), page(status: 302, location: "/d"), page(status: 404)])
        let store = FaviconStore(transport: stub, directory: try directory())
        _ = await store.icon(for: url)
        let requests = await paths(stub)
        XCTAssertEqual(requests, ["https://example.com/", "https://example.com/a", "https://example.com/b", "https://example.com/c", "https://example.com/favicon.ico"])
        let timeouts = await stub.timeouts
        XCTAssertTrue(timeouts.allSatisfy { $0 > 0 && $0 <= 10 })
        XCTAssertTrue(zip(timeouts, timeouts.dropFirst()).allSatisfy { $0 >= $1 })
    }
    /// A network error stands for a minute, so rows
    /// scrolling into view do not refetch it; the next appearance after that retries.
    func testErrorStandsForAMinuteThenTheNextAppearanceRetries() async throws {
        final class Clock: @unchecked Sendable { var date = Date(timeIntervalSince1970: 1_800_000_000) }
        let clock = Clock()
        let stub = FaviconStub(results: [.failure(URLError(.notConnectedToInternet)), .success(page()), .success(image(try png()))])
        let store = FaviconStore(transport: stub, directory: try directory(), now: { clock.date })
        let first = await store.icon(for: url)
        let soon = await store.icon(for: url)
        XCTAssertNil(first); XCTAssertNil(soon)
        var requests = await paths(stub)
        XCTAssertEqual(requests, ["https://example.com/"])
        clock.date.addTimeInterval(FaviconStore.errorLifetime + 1)
        let later = await store.icon(for: url)
        XCTAssertNotNil(later)
        requests = await paths(stub)
        XCTAssertEqual(requests, ["https://example.com/", "https://example.com/", "https://example.com/favicon.ico"])
    }
    /// A site without a favicon is asked again after an hour, not on every appearance.
    func testHostWithoutFaviconIsNotAskedAgainForAnHour() async throws {
        final class Clock: @unchecked Sendable { var date = Date(timeIntervalSince1970: 1_800_000_000) }
        let clock = Clock()
        let stub = FaviconStub([page(), page(status: 404), page(), image(try png())])
        let store = FaviconStore(transport: stub, directory: try directory(), now: { clock.date })
        for _ in 0..<5 { let icon = await store.icon(for: url); XCTAssertNil(icon) }
        var requests = await paths(stub)
        XCTAssertEqual(requests, ["https://example.com/", "https://example.com/favicon.ico"])
        clock.date.addTimeInterval(FaviconStore.missLifetime - 1)
        let stillMissing = await store.icon(for: url)
        XCTAssertNil(stillMissing)
        clock.date.addTimeInterval(2)
        let found = await store.icon(for: url)
        XCTAssertNotNil(found)
        requests = await paths(stub)
        XCTAssertEqual(requests.count, 4)
    }
    func testConcurrentLookupsShareOneLoadAndNormalizeHostAndDoNotSendLinkPathOrCredentials() async throws {
        let stub = FaviconStub([page(), image(try png())], delay: .milliseconds(20))
        let store = FaviconStore(transport: stub, directory: try directory())
        async let a = store.icon(for: URL(string: "http://user:pass@EXAMPLE.com./private?q=secret")!)
        async let b = store.icon(for: url)
        let result = await (a,b)
        XCTAssertNotNil(result.0); XCTAssertEqual(result.0, result.1)
        let requests = await paths(stub)
        XCTAssertEqual(requests, ["https://example.com/", "https://example.com/favicon.ico"])
    }
    func testOversizedBytesFrameAndInvalidOrSVGDataAreRejected() async throws {
        for data in [Data(repeating: 0, count: 512 * 1024 + 1), try png(1025), Data("<svg/>".utf8), Data()] {
            let stub = FaviconStub([page(), image(data)])
            let store = FaviconStore(transport: stub, directory: try directory())
            let result = await store.icon(for: url)
            XCTAssertNil(result)
        }
        XCTAssertNotNil(FaviconImage.png(try png(1024)))
    }
    func testHeadAndPageByteCapIgnoreLinksBeyondAllowedPrefix() async throws {
        for html in ["</HEAD><link rel='icon' href='https://other.example/x.png'>", String(repeating: " ", count: 1024 * 1024) + "<link rel='icon' href='https://other.example/x.png'>"] {
            let stub = FaviconStub([page(html), image(try png())])
            let store = FaviconStore(transport: stub, directory: try directory())
            let result = await store.icon(for: url)
            XCTAssertNotNil(result)
            let requests = await paths(stub)
            XCTAssertEqual(requests.last, "https://example.com/favicon.ico")
        }
    }
    func testCacheFileUsesHostSHAAndFreshFileSurvivesNewStore() async throws {
        let dir = try directory()
        let stub = FaviconStub([page(), image(try png())])
        let store = FaviconStore(transport: stub, directory: dir)
        let first = await store.icon(for: url)
        let digest = SHA256.hash(data: Data("example.com".utf8)).map { String(format: "%02x", $0) }.joined()
        let file = dir.appendingPathComponent(digest + ".png")
        XCTAssertEqual(try Data(contentsOf: file), first)
        let noNetwork = FaviconStub([])
        let next = FaviconStore(transport: noNetwork, directory: dir)
        let second = await next.icon(for: url)
        XCTAssertEqual(first, second)
        let requests = await paths(noNetwork)
        XCTAssertEqual(requests, [])
    }
    func testStaleIconIsReturnedWhileBackgroundRefreshRunsAndFailureKeepsOldFile() async throws {
        let dir = try directory()
        let old = Date(timeIntervalSince1970: 1_000)
        let initial = FaviconStore(transport: FaviconStub([page(), image(try png())]), directory: dir, now: { old })
        let first = await initial.icon(for: url)
        let stub = FaviconStub([page(status: 500), page(status: 500)], gated: true)
        defer { Task { await stub.release() } }
        let later = FaviconStore(transport: stub, directory: dir, now: { old.addingTimeInterval(604_801) })
        // Returns while the transport gate is still closed, proving the stale icon
        // does not wait for the background refresh to finish.
        let stale = await later.icon(for: url)
        XCTAssertEqual(first, stale)
        await stub.release()
        let finished = await later.finishRefresh(for: url)
        XCTAssertEqual(finished, first)
        let refreshedPaths = await paths(stub)
        XCTAssertEqual(refreshedPaths, ["https://example.com/", "https://example.com/favicon.ico"])
        let file = await later.file(for: "example.com")
        XCTAssertEqual(try Data(contentsOf: file), first)
        let again = await later.icon(for: url)
        XCTAssertEqual(again, first)
    }
    func testEphemeralTransportHasNoCookiesCacheOrCredentialsAndNoAlternateUserAgent() {
        let config = URLSessionFaviconTransport.configuration(timeout: 4)
        XCTAssertNil(config.httpCookieStorage); XCTAssertNil(config.urlCredentialStorage); XCTAssertNil(config.urlCache)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertEqual(config.httpAdditionalHeaders?["User-Agent"] as? String, "Since/1.0 (macOS)")
        XCTAssertEqual(config.timeoutIntervalForResource, 4)
        XCTAssertEqual(config.requestCachePolicy, .reloadIgnoringLocalCacheData)
    }
}

extension FaviconStoreTests {
    func testICOUsesLargestFrameAtMost256AndWritesPNGThumbnail() throws {
        let sizes = [16, 32, 128, 256]
        let frames = try sizes.map { try png($0, red: $0 == 256 ? 1 : 0) }
        var ico = Data()
        func append(_ value: Int, bytes: Int) {
            for shift in 0..<bytes { ico.append(UInt8((value >> (shift * 8)) & 255)) }
        }
        append(0, bytes: 2); append(1, bytes: 2); append(sizes.count, bytes: 2)
        var offset = 6 + sizes.count * 16
        for (size, frame) in zip(sizes, frames) {
            append(size == 256 ? 0 : size, bytes: 1); append(size == 256 ? 0 : size, bytes: 1)
            append(0, bytes: 2); append(1, bytes: 2); append(32, bytes: 2)
            append(frame.count, bytes: 4); append(offset, bytes: 4)
            offset += frame.count
        }
        for frame in frames { ico.append(frame) }
        let result = try XCTUnwrap(FaviconImage.png(ico))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(result as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 64)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: result))
        let center = try XCTUnwrap(bitmap.colorAt(x: 32, y: 32)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(center.redComponent, 0.9, "The red 256px frame must win over smaller black frames")
    }
    func testPrivateMetricsOnImageStopsBeforeAppleAndRequestCredentialsAreRejected() async throws {
        let stub = FaviconStub([page(#"<link rel="apple-touch-icon" href="/apple.png">"#), page(status: 302, location: "/secret", remote: ["10.0.0.1"])])
        let store = FaviconStore(transport: stub, directory: try directory())
        let result = await store.icon(for: url)
        XCTAssertNil(result)
        let requests = await paths(stub)
        XCTAssertEqual(requests, ["https://example.com/", "https://example.com/favicon.ico"])
        for invalid in ["https://user:pass@example.com/i.png", "https://example.com:80/i.png", "http://example.com/i.png", "https://other.example.com/i.png"] {
            XCTAssertFalse(FaviconAddress.permits(URL(string: invalid)!, host: "example.com"))
        }
    }
}

extension FaviconStoreTests {
    func testActualStreamingBufferStopsAtHeadAcrossChunksAndAtOneMiB() throws {
        var head = FaviconBuffer(body: .page)
        try head.append(Data("<html><head><link rel='icon' href='/i.png'></HE".utf8))
        XCTAssertFalse(head.complete)
        try head.append(Data("AD><body>must not be kept".utf8))
        XCTAssertTrue(head.complete)
        XCTAssertFalse(String(decoding: head.data, as: UTF8.self).contains("body"))
        let prefix = head.data
        try head.append(Data(repeating: 65, count: 2 * 1024 * 1024))
        XCTAssertEqual(prefix, head.data)
        var huge = FaviconBuffer(body: .page)
        try huge.append(Data(repeating: 32, count: 2 * 1024 * 1024))
        XCTAssertEqual(huge.data.count, 1024 * 1024)
        XCTAssertTrue(huge.complete)
        var image = FaviconBuffer(body: .image)
        try image.append(Data(repeating: 0, count: 512 * 1024))
        XCTAssertEqual(image.data.count, 512 * 1024)
        XCTAssertThrowsError(try image.append(Data([0])))
        XCTAssertEqual(image.data.count, 512 * 1024)
    }
}

extension FaviconStoreTests {
    func testFreshCacheBeforeSevenDaysMakesNoRequestAndExpiredSuccessReplacesFile() async throws {
        let dir = try directory(), old = Date(timeIntervalSince1970: 1_000)
        let initial = FaviconStore(transport: FaviconStub([page(), image(try png())]), directory: dir, now: { old })
        let first = await initial.icon(for: url)
        let noNetwork = FaviconStub([])
        let fresh = FaviconStore(transport: noNetwork, directory: dir, now: { old.addingTimeInterval(604_799) })
        let cached = await fresh.icon(for: url)
        XCTAssertEqual(first, cached)
        let freshPaths = await paths(noNetwork)
        XCTAssertEqual(freshPaths, [])
        let replacement = FaviconStub([page(), image(try png(red: 0))], gated: true)
        defer { Task { await replacement.release() } }
        let stale = FaviconStore(transport: replacement, directory: dir, now: { old.addingTimeInterval(604_801) })
        let oldImage = await stale.icon(for: url)
        XCTAssertEqual(first, oldImage)
        await replacement.release()
        let refreshed = await stale.finishRefresh(for: url)
        let updated = await stale.icon(for: url)
        XCTAssertNotNil(updated)
        XCTAssertEqual(refreshed, updated)
        XCTAssertNotEqual(first, updated)
        let file = await stale.file(for: "example.com")
        XCTAssertEqual(try Data(contentsOf: file), updated)
    }
    func testHostDeadlineStopsTheAttemptBeforeFallbackEvenWithInjectedSlowResponse() async throws {
        let stub = FaviconStub([page(status: 500), image(try png())], delay: .milliseconds(10_010))
        let store = FaviconStore(transport: stub, directory: try directory())
        let result = await store.icon(for: url)
        XCTAssertNil(result)
        let requests = await paths(stub)
        XCTAssertEqual(requests, ["https://example.com/"])
    }
}

extension FaviconStoreTests {
    func testMalformedHeadWithinByteLimitDoesNotCauseRepeatedSuffixScans() {
        let base = URL(string: "https://example.com/")!
        func threadCPUNanoseconds(_ input: Data) -> UInt64 {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            XCTAssertEqual(FaviconTag.parse(input, base: base).count, 0)
            return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
        }

        let cases: [(name: String, small: Data, large: Data, full: Data)] = [
            (
                "unclosed link tags",
                Data(String(repeating: "<link ", count: 3_000).utf8),
                Data(String(repeating: "<link ", count: 12_000).utf8),
                Data(String(repeating: "<link ", count: 170_000).utf8)
            ),
            (
                "unclosed attribute name",
                Data(("<link " + String(repeating: "a", count: 4_000) + ">").utf8),
                Data(("<link " + String(repeating: "a", count: 16_000) + ">").utf8),
                Data(("<link " + String(repeating: "a", count: 1_000_000) + ">").utf8)
            ),
        ]

        for item in cases {
            var bestSmall = UInt64.max
            var bestLarge = UInt64.max
            for _ in 0..<5 {
                bestSmall = min(bestSmall, threadCPUNanoseconds(item.small))
                bestLarge = min(bestLarge, threadCPUNanoseconds(item.large))
            }
            let growth = Double(bestLarge) / Double(max(bestSmall, 1))
            XCTAssertLessThan(growth, 10, "\(item.name): 4x input grew by \(growth)x")
            if growth < 10 {
                XCTAssertEqual(FaviconTag.parse(item.full, base: base).count, 0)
            }
        }
    }
}

extension FaviconStoreTests {
    func testDisplayedStaleIconReceivesRefreshWithoutAnotherAppearance() async throws {
        let dir = try directory(), old = Date(timeIntervalSince1970: 1_000)
        let initial = FaviconStore(transport: FaviconStub([page(), image(try png())]), directory: dir, now: { old })
        let original = await initial.icon(for: url)
        let network = FaviconStub([page(), image(try png(red: 0))], delay: .milliseconds(20))
        let store = FaviconStore(transport: network, directory: dir, now: { old.addingTimeInterval(604_801) })
        let displayed = await store.icon(for: url)
        XCTAssertEqual(original, displayed, "The stale sign must be displayed immediately")
        let refreshed = await store.finishRefresh(for: url)
        XCTAssertNotNil(refreshed)
        XCTAssertNotEqual(original, refreshed, "The same appearance receives the updated sign")
        let completed = await store.finishRefresh(for: url)
        XCTAssertEqual(refreshed, completed, "A refresh completed before the second actor hop must not be lost")
        let requests = await paths(network)
        XCTAssertEqual(requests, ["https://example.com/", "https://example.com/favicon.ico"])
    }
    func testWaitingForExistingFailedRefreshDoesNotRetryAndKeepsDisplayedSign() async throws {
        let dir = try directory(), old = Date(timeIntervalSince1970: 1_000)
        let initial = FaviconStore(transport: FaviconStub([page(), image(try png())]), directory: dir, now: { old })
        let original = await initial.icon(for: url)
        let network = FaviconStub([page(status: 500), page(status: 500)], delay: .milliseconds(10))
        let store = FaviconStore(transport: network, directory: dir, now: { old.addingTimeInterval(604_801) })
        let displayed = await store.icon(for: url)
        XCTAssertEqual(original, displayed)
        let result = await store.finishRefresh(for: url)
        XCTAssertEqual(original, result)
        let secondWait = await store.finishRefresh(for: url)
        XCTAssertEqual(original, secondWait)
        let requests = await paths(network)
        XCTAssertEqual(requests, ["https://example.com/", "https://example.com/favicon.ico"])
    }
}
