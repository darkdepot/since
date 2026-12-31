import XCTest
@testable import SinceKit

final class RuntimeTests: XCTestCase {
    func testDockResolverFindsPinnedGlobalToolWithoutShellPATH() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let node = root.appendingPathComponent("bin/node")
        let package = root.appendingPathComponent("lib/node_modules/@plaud-ai/mcp")
        try FileManager.default.createDirectory(at: node.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: package.appendingPathComponent("dist"), withIntermediateDirectories: true)
        try Data("test executable".utf8).write(to: node)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: node.path)
        try Data("{}".utf8).write(to: package.appendingPathComponent("dist/index.js"))
        let resolver = PlaudRuntimeResolver(nodeCandidates: [root.appendingPathComponent("missing/node"), node])
        XCTAssertThrowsError(try PlaudRuntimeResolver(nodeCandidates: []).resolve()) { XCTAssertEqual($0 as? PlaudError, .nodeMissing) }
        XCTAssertThrowsError(try resolver.resolve()) { XCTAssertEqual($0 as? PlaudError, .toolMissing) }
        try Data(#"{"version":"999.0.0"}"#.utf8).write(to: package.appendingPathComponent("package.json"))
        XCTAssertThrowsError(try resolver.resolve()) { XCTAssertEqual($0 as? PlaudError, .versionMismatch(expected: "0.3.14")) }
        try Data(#"{"version":"0.3.14"}"#.utf8).write(to: package.appendingPathComponent("package.json"))
        let runtime = try resolver.resolve()
        XCTAssertEqual(runtime.node, node)
        XCTAssertEqual(runtime.entrypoint, package.appendingPathComponent("dist/index.js"))
    }
}
