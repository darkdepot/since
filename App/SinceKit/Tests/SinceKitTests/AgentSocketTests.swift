import XCTest
import Darwin
@testable import SinceKit

final class AgentSocketTests: XCTestCase {
    func testProductionAndDevChannelsCanHoldIndependentLocksAndSockets() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("d-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: root) }
        let production = root.appendingPathComponent(AppIdentity.dataDirectory(forBundleIdentifier: "io.darkdepot.since").lastPathComponent)
        let dev = root.appendingPathComponent(AppIdentity.dataDirectory(forBundleIdentifier: "io.darkdepot.since.dev").lastPathComponent)
        let productionLease = try AgentInstanceLock(directory: production)
        let devLease = try AgentInstanceLock(directory: dev)
        let productionServer = try AgentSocketServer(lease: productionLease) { _ in ["ok": true, "app": "Since"] }
        let devServer = try AgentSocketServer(lease: devLease) { _ in ["ok": true, "app": "Since Dev"] }
        defer { productionServer.stop(); devServer.stop() }
        XCTAssertEqual(try AgentSocketClient(directory: production).request(["operation": "ping"])["app"] as? String, "Since")
        XCTAssertEqual(try AgentSocketClient(directory: dev).request(["operation": "ping"])["app"] as? String, "Since Dev")
        XCTAssertThrowsError(try AgentInstanceLock(directory: production))
        XCTAssertThrowsError(try AgentInstanceLock(directory: dev))
    }

    func testRealSocketPingPermissionsAndClosedApp() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("s-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let lease = try AgentInstanceLock(directory: directory)
        let server = try AgentSocketServer(lease: lease) { request in
            AgentChannel.pingResponse
        }
        let client = AgentSocketClient(directory: directory)
        let ping = try client.request(["operation": "ping"])
        XCTAssertEqual(ping["protocol"] as? Int, AgentChannel.version)
        XCTAssertEqual(ping["migration"] as? String, expectedLatestAppMigrationID)
        let fm = FileManager.default
        XCTAssertEqual((try fm.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((try fm.attributesOfItem(atPath: directory.appendingPathComponent("agent.sock").path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertThrowsError(try AgentInstanceLock(directory: directory))
        server.stop()
        // stop() returns with the socket gone; a client right after it hears "Open Since", not a cut connection.
        XCTAssertFalse(fm.fileExists(atPath: directory.appendingPathComponent("agent.sock").path))
        XCTAssertThrowsError(try client.request(["operation": "ping"])) { XCTAssertTrue($0.localizedDescription.contains("Open Since")) }
    }
}

extension AgentSocketTests {
    func testKernelCredentialsRejectForeignUIDPolicyOnBothEndsAndSymlinks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("p-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let lease = try AgentInstanceLock(directory: directory)
        let calls = SocketCallCounter()
        var server: AgentSocketServer? = try AgentSocketServer(lease: lease, allowedUID: getuid() &+ 1) { _ in calls.increment(); return AgentChannel.pingResponse }
        XCTAssertThrowsError(try AgentSocketClient(directory: directory).request(["operation": "ping"]))
        XCTAssertEqual(calls.value, 0)
        server?.stop(); server = nil
        let stopped = expectation(description: "accept source closed")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { stopped.fulfill() }
        wait(for: [stopped], timeout: 1)
        server = try AgentSocketServer(lease: lease) { _ in calls.increment(); return AgentChannel.pingResponse }
        XCTAssertThrowsError(try AgentSocketClient(directory: directory, expectedFileUID: getuid() &+ 1, expectedPeerUID: getuid()).request(["operation": "ping"]))
        XCTAssertThrowsError(try AgentSocketClient(directory: directory, expectedPeerUID: getuid() &+ 1).request(["operation": "ping"]))
        XCTAssertEqual(calls.value, 0)
        let alias = directory.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: alias, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias.appendingPathComponent("agent.sock"), withDestinationURL: directory.appendingPathComponent("agent.sock"))
        XCTAssertThrowsError(try AgentSocketClient(directory: alias).request(["operation": "ping"]))
        server?.stop()
    }

    /// Subprocess entry point, selected by -XCTest. Normal suite invocation does no work here.
    func testProcessLockContender() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["SINCE_LOCK_TEST"], let name = env["SINCE_LOCK_NAME"] else { return }
        let directory = URL(fileURLWithPath: path), fm = FileManager.default
        for _ in 0..<1000 {
            if fm.fileExists(atPath: directory.appendingPathComponent("start").path) { break }
            Thread.sleep(forTimeInterval: 0.005)
        }
        do {
            let lease = try AgentInstanceLock(directory: directory)
            let db = try AppDatabase(url: directory.appendingPathComponent("test.sqlite"), instanceLock: lease)
            _ = try db.save(recording: PlaudRecording(id: name, name: name, start: Date(), duration: 1), transcript: nil)
            let server = try AgentSocketServer(lease: lease) { _ in AgentChannel.pingResponse }
            // Atomic: the parent never reads a created but still empty result.
            try Data("owner".utf8).write(to: directory.appendingPathComponent(name), options: .atomic)
            // Parent terminates the winner, exercising OS lock release and stale-socket cleanup.
            // The bound only ends an orphan whose parent died.
            let orphanDeadline = Date().addingTimeInterval(600)
            while Date() < orphanDeadline { Thread.sleep(forTimeInterval: 0.05) }
            withExtendedLifetime((lease, server, db)) {}
        } catch let error as AgentChannelError where error.code == "already_running" {
            try Data("loser".utf8).write(to: directory.appendingPathComponent(name), options: .atomic)
        }
    }
    func testSimultaneousProcessesHaveOneWriterAndOnlyLockOwnerReplacesStaleSocket() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("l-" + UUID().uuidString.prefix(8))
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }
        // An abandoned socket pathname (even a non-socket file) is removed only after flock.
        try Data("stale".utf8).write(to: directory.appendingPathComponent("agent.sock"))
        let bundle = Bundle(for: AgentSocketTests.self).bundleURL
        let children = try ["one", "two"].map { name -> Process in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = ["xctest", "-XCTest", "SinceKitTests.AgentSocketTests/testProcessLockContender", bundle.path]
            var env = ProcessInfo.processInfo.environment
            env["SINCE_LOCK_TEST"] = directory.path; env["SINCE_LOCK_NAME"] = name
            process.environment = env
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run()
            return process
        }
        defer { for process in children where process.isRunning { process.terminate(); process.waitUntilExit() } }
        try Data().write(to: directory.appendingPathComponent("start"))
        // Two xctest launches on a busy Mac take seconds; stop as soon as both have answered.
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline, !["one", "two"].allSatisfy({ fm.fileExists(atPath: directory.appendingPathComponent($0).path) }) {
            Thread.sleep(forTimeInterval: 0.005)
        }
        let results = try ["one", "two"].map { try String(contentsOf: directory.appendingPathComponent($0)) }
        XCTAssertEqual(results.sorted(), ["loser", "owner"])
        let client = AgentSocketClient(directory: directory)
        XCTAssertEqual(try client.request(["operation": "ping"])["protocol"] as? Int, AgentChannel.version)
        // Another failed lease must not unlink the winner's live socket.
        XCTAssertThrowsError(try AgentInstanceLock(directory: directory))
        XCTAssertEqual(try client.request(["operation": "ping"])["protocol"] as? Int, AgentChannel.version)
        let db = try AppDatabase(readOnlyAt: directory.appendingPathComponent("test.sqlite"))
        XCTAssertEqual(try db.notes().count, 1)
        let winner = try XCTUnwrap(results.firstIndex(of: "owner"))
        children[winner].terminate(); children[winner].waitUntilExit()
        XCTAssertTrue(fm.fileExists(atPath: directory.appendingPathComponent("agent.sock").path))
        XCTAssertThrowsError(try client.request(["operation": "ping"])) { XCTAssertTrue($0.localizedDescription.contains("Open Since")) }
        let lease = try AgentInstanceLock(directory: directory)
        let restarted = try AgentSocketServer(lease: lease) { _ in AgentChannel.pingResponse }
        XCTAssertEqual(try client.request(["operation": "ping"])["protocol"] as? Int, AgentChannel.version)
        restarted.stop()
    }

    func testHelperChecksProtocolAndMigrationBeforeEveryWrite() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("v-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let lease = try AgentInstanceLock(directory: directory)
        let operations = SocketOperations()
        let server = try AgentSocketServer(lease: lease) { request in
            let op = request["operation"] as? String ?? ""
            operations.add(op)
            if op == "ping" { return ["ok": true, "protocol": operations.value.count == 1 ? 999 : AgentChannel.version, "migration": operations.value.count == 1 ? AppDatabase.latestMigration : "future"] }
            XCTFail("Write sent before version check")
            return ["ok": true]
        }
        defer { server.stop() }
        let client = AgentSocketClient(directory: directory)
        XCTAssertThrowsError(try client.setSummary(meeting: UUID().uuidString, content: "blocked"))
        XCTAssertThrowsError(try client.updateMeeting(meeting: UUID().uuidString, title: "blocked"))
        XCTAssertEqual(operations.value, ["ping", "ping"])
    }
}

private final class SocketCallCounter: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    func increment() { lock.lock(); defer { lock.unlock() }; count += 1 }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
private final class SocketOperations: @unchecked Sendable {
    private let lock = NSLock(); private var operations: [String] = []
    func add(_ op: String) { lock.lock(); defer { lock.unlock() }; operations.append(op) }
    var value: [String] { lock.lock(); defer { lock.unlock() }; return operations }
}
