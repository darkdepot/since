import XCTest
@testable import SinceKit

final class FaviconLiveTests: XCTestCase {
    /// Live network diagnostic; skipped unless explicitly enabled.
    func testRepresentativeHostsLive() async throws {
        guard ProcessInfo.processInfo.environment["SINCE_LIVE_FAVICONS"] == "1" else {
            throw XCTSkip("Live network check; opt in with SINCE_LIVE_FAVICONS=1")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Since-live-favicons-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FaviconStore(directory: dir)
        // Representative hosts checked for live favicon retrieval.
        // The full original 31-host probe list was not included in that snapshot.
        let namedHosts = ["apple.com", "anthropic.com", "cloudflare.com", "datadoghq.com", "hubspot.com", "intercom.com", "stackoverflow.com", "openai.com", "loom.com", "discord.com", "docs.google.com", "example.org", "stripe.com", "miro.com", "trello.com", "www.reddit.com"]
        let hosts = ProcessInfo.processInfo.environment["SINCE_LIVE_FAVICON_HOSTS"]?.split(separator: ",").map(String.init) ?? namedHosts
        for host in hosts {
            let clock = ContinuousClock(); let start = clock.now
            let data = await store.icon(for: URL(string: "https://\(host)/")!)
            XCTAssertLessThan(start.duration(to: clock.now), .seconds(11), host)
            if let data { XCTAssertNotNil(FaviconImage.png(data), host) }
            print("Favicon live: \(host) \(data == nil ? "placeholder" : "PNG") \(start.duration(to: clock.now))")
        }
    }
}
