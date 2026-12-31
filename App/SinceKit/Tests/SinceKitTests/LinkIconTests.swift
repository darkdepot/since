import XCTest
@testable import SinceKit

final class LinkIconTests: XCTestCase {
    func testMatchesServiceBeforeNetworkAndHonorsHostAndPathBoundaries() throws {
        XCTAssertEqual(BuiltInLinkIcon.match(URL(string: "HTTP://GitHub.COM.:8080/org")!)?.name, "github")
        for host in ["github.com.evil.com", "evilgithub.com", "github.io", "notion.site", "vercel.app", "supabase.co", "x.up.railway.app"] {
            XCTAssertNil(BuiltInLinkIcon.match(URL(string: "https://\(host)")!), host)
        }
        for (host, name) in [("team.linear.app", "linear"), ("notion.so", "notion"), ("notion.com", "notion"), ("railway.app", "railway"), ("railway.com", "railway")] {
            XCTAssertEqual(BuiltInLinkIcon.match(URL(string: "https://\(host)")!)?.name, name)
        }
        for (path, name) in [("/document", "googledocs"), ("/document/abc", "googledocs"), ("/spreadsheets/d/1", "googlesheets"), ("/presentation/d/1", "googleslides")] {
            XCTAssertEqual(BuiltInLinkIcon.match(URL(string: "https://docs.google.com\(path)")!)?.name, name)
        }
        for path in ["/documentary", "/forms", "/", "/Document"] {
            XCTAssertNil(BuiltInLinkIcon.match(URL(string: "https://docs.google.com\(path)")!))
        }
        XCTAssertEqual(BuiltInLinkIcon.all.count, 14)
        XCTAssertEqual(Set(BuiltInLinkIcon.all.filter(\.darkBacking).map(\.name)), ["github", "notion", "vercel", "railway", "zoom"])
        XCTAssertEqual(Set(BuiltInLinkIcon.all.filter(\.lightBacking).map(\.name)), ["googlesheets", "googleslides", "supabase", "claude"])
    }

    func testRemovedBrandLinksUseNormalFaviconPathInsteadOfBuiltInIcon() async throws {
        for urlString in [
            "https://slack.com/archives/C123",
            "https://team.slack.com/messages",
            "https://wonder.so/doc/1",
            "https://app.wonder.design/file",
            "https://paper.design/canvas",
        ] {
            XCTAssertNil(BuiltInLinkIcon.match(try XCTUnwrap(URL(string: urlString))), urlString)
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("test-link-icon-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let stub = FaviconStub([
            FaviconResponse(status: 200, data: Data(), remoteAddresses: ["93.184.215.14"]),
            FaviconResponse(status: 404, data: Data(), remoteAddresses: ["93.184.215.14"]),
        ])
        let store = FaviconStore(transport: stub, directory: directory)
        let slackURL = try XCTUnwrap(URL(string: "https://slack.com/archives/C123"))
        let icon = await store.icon(for: slackURL)
        XCTAssertNil(icon)
        let requested = await stub.requests.map(\.absoluteString)
        XCTAssertEqual(requested, ["https://slack.com/", "https://slack.com/favicon.ico"])
    }
}
