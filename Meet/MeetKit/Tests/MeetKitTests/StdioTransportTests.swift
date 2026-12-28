import XCTest
import Darwin
@testable import MeetKit

final class StdioTransportTests: XCTestCase {
    private let initialization = #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"plaud","version":"0.3.14"}}}"#

    private func peer(_ body: String) throws -> (URL, StdioPlaudTransport) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("peer.sh")
        try Data(body.utf8).write(to: file)
        return (root, StdioPlaudTransport(runtime: PlaudRuntime(node: URL(fileURLWithPath: "/bin/sh"), entrypoint: file)))
    }

    func testRealPipesHandshakeNotificationPartialFramesAndStderrDrain() async throws {
        let (root, transport) = try peer("""
        IFS= read -r line
        case "$line" in *initialize*) ;; *) exit 3;; esac
        case "$line" in *Since*) ;; *) exit 3;; esac
        printf '%s\\n' '\(initialization)'
        IFS= read -r line
        case "$line" in *notifications*initialized*) ;; *) exit 4;; esac
        IFS= read -r line
        case "$line" in *list_files*) ;; *) exit 5;; esac
        /usr/bin/head -c 131072 /dev/zero >&2
        printf '%s' '{"jsonrpc":"2.0","id":2,'
        printf '%s\\n' '"result":{"content":[{"type":"text","text":"[]"}]}}'
        IFS= read -r line
        """)
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try await transport.call(.listFiles, arguments: ["page": .number(1)], timeout: 3)
        XCTAssertEqual(try result.checkedText(), "[]")
    }

    func testTimeoutKillsEvenUncooperativeChildAndReapsIt() async throws {
        let (root, transport) = try peer("""
        trap '' TERM
        printf '%s' "$$" > "$0.pid"
        IFS= read -r line
        printf '%s\\n' '\(initialization)'
        while :; do IFS= read -r line; done
        """)
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date()
        do { _ = try await transport.call(.transcript, arguments: [:], timeout: 0.25); XCTFail("No timeout") }
        catch { XCTAssertEqual(error as? PlaudError, .timeout) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        let pid = try XCTUnwrap(Int32(String(contentsOf: root.appendingPathComponent("peer.sh.pid"))))
        XCTAssertEqual(kill(pid, 0), -1, "The timed-out child must be reaped")
        XCTAssertEqual(errno, ESRCH)
    }

    func testCancellationUnblocksAnActiveStdioRead() async throws {
        let (root, transport) = try peer("""
        IFS= read -r line
        printf '%s\\n' '\(initialization)'
        while IFS= read -r line; do :; done
        """)
        defer { try? FileManager.default.removeItem(at: root) }
        let task = Task { try await transport.call(.currentUser, arguments: [:], timeout: 30) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled request completed") }
        catch { XCTAssertTrue(error is CancellationError || error as? PlaudError == .cancelled) }
    }

    func testMalformedStdoutAndRPCErrorAreRejected() async throws {
        for reply in ["not JSON", #"{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"synthetic error"}}"#] {
            let (root, transport) = try peer("IFS= read -r line\nprintf '%s\\n' '\(reply)'\nIFS= read -r line\n")
            defer { try? FileManager.default.removeItem(at: root) }
            do { _ = try await transport.call(.currentUser, arguments: [:], timeout: 2); XCTFail("Invalid response accepted") }
            catch { XCTAssertEqual(error as? PlaudError, .invalidResponse) }
        }
    }

    func testOutputLimitStopsUnboundedServerData() async throws {
        let (root, transport) = try peer("""
        IFS= read -r line
        /usr/bin/head -c 16777217 /dev/zero
        IFS= read -r line
        """)
        defer { try? FileManager.default.removeItem(at: root) }
        do { _ = try await transport.call(.currentUser, arguments: [:], timeout: 3); XCTFail("Unbounded output accepted") }
        catch { XCTAssertEqual(error as? PlaudError, .outputTooLarge) }
    }

    func testUnexpectedServerVersionIsRejectedBeforeReadingOwnerData() async throws {
        let reply = initialization.replacingOccurrences(of: "0.3.14", with: "0.3.99")
        let (root, transport) = try peer("IFS= read -r line\nprintf '%s\\n' '\(reply)'\nIFS= read -r line\n")
        defer { try? FileManager.default.removeItem(at: root) }
        do { _ = try await transport.call(.currentUser, arguments: [:], timeout: 3); XCTFail("Wrong server version accepted") }
        catch { XCTAssertEqual(error as? PlaudError, .versionMismatch(expected: "0.3.14")) }
    }

    func testPeerClosingStdinAfterInitializeReturnsErrorWithoutKillingConsumer() async throws {
        let (root, transport) = try peer("""
        IFS= read -r line
        exec 0<&-
        printf '%s\\n' '\(initialization)'
        exit 0
        """)
        defer { try? FileManager.default.removeItem(at: root) }
        do { _ = try await transport.call(.currentUser, arguments: [:], timeout: 3); XCTFail("Exited peer accepted") }
        catch { XCTAssertEqual(error as? PlaudError, .processFailed) }
    }

    func testNonObjectInitializeResultsReturnInvalidResponseWithoutFoundationException() async throws {
        for value in [#""synthetic scalar""#, "true", "5", "null", "[]"] {
            let reply = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\(value)}"
            let (root, transport) = try peer("IFS= read -r line\nprintf '%s\\n' '\(reply)'\nIFS= read -r line\n")
            defer { try? FileManager.default.removeItem(at: root) }
            do { _ = try await transport.call(.currentUser, arguments: [:], timeout: 3); XCTFail("Non-object initialize result accepted") }
            catch { XCTAssertEqual(error as? PlaudError, .invalidResponse) }
        }
    }

    func testNonObjectToolResultsReturnInvalidResponseWithoutFoundationException() async throws {
        for value in [#""synthetic scalar""#, "true", "5", "null", "[]"] {
            let reply = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":\(value)}"
            let (root, transport) = try peer("""
            IFS= read -r line
            printf '%s\\n' '\(initialization)'
            IFS= read -r line
            IFS= read -r line
            printf '%s\\n' '\(reply)'
            IFS= read -r line
            """)
            defer { try? FileManager.default.removeItem(at: root) }
            do { _ = try await transport.call(.currentUser, arguments: [:], timeout: 3); XCTFail("Non-object tool result accepted") }
            catch { XCTAssertEqual(error as? PlaudError, .invalidResponse) }
        }
    }

    func testClosedSyntheticPipeReadBecomesPlaudError() throws {
        let pipe = Pipe()
        let descriptor = pipe.fileHandleForReading.fileDescriptor
        try pipe.fileHandleForReading.close()
        defer { try? pipe.fileHandleForWriting.close() }
        XCTAssertThrowsError(try StdioPlaudTransport.readChunk(from: descriptor)) {
            XCTAssertEqual($0 as? PlaudError, .processFailed)
        }
    }

    func testNonblockingSyntheticPipeDistinguishesNoDataFromEOF() throws {
        let pipe = Pipe()
        defer { try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close() }
        let descriptor = pipe.fileHandleForReading.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        XCTAssertNotEqual(flags, -1)
        XCTAssertEqual(fcntl(descriptor, F_SETFL, flags | O_NONBLOCK), 0)
        XCTAssertNil(try StdioPlaudTransport.readChunk(from: descriptor))
        try pipe.fileHandleForWriting.close()
        XCTAssertEqual(try StdioPlaudTransport.readChunk(from: descriptor), Data())
    }

    func testPeerExitAfterFinalReplyDoesNotLoseTheReplyToEOF() async throws {
        for _ in 0..<10 {
            let (root, transport) = try peer("""
            IFS= read -r line
            printf '%s\\n' '\(initialization)'
            IFS= read -r line
            IFS= read -r line
            printf '%s\\n' '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"[]"}]}}'
            exit 0
            """)
            defer { try? FileManager.default.removeItem(at: root) }
            let result = try await transport.call(.listFiles, arguments: [:], timeout: 3)
            XCTAssertEqual(try result.checkedText(), "[]")
        }
    }

    func testTimeoutAlsoUnblocksLargeWriteToPeerThatStopsReading() async throws {
        let (root, transport) = try peer("""
        trap '' TERM
        IFS= read -r line
        printf '%s\\n' '\(initialization)'
        while :; do :; done
        """)
        defer { try? FileManager.default.removeItem(at: root) }
        let call = Task { try await transport.call(.transcript, arguments: ["file_id": .string(String(repeating: "x", count: 131_072))], timeout: 0.2) }
        // Without the deadline the write never returns; a busy Mac only makes it late.
        // The watchdog ends a hung call as cancelled, which is not the expected timeout.
        let watchdog = Task { try await Task.sleep(for: .seconds(60)); call.cancel() }
        defer { watchdog.cancel() }
        do {
            _ = try await call.value
            XCTFail("Blocked write did not time out")
        } catch { XCTAssertEqual(error as? PlaudError, .timeout) }
    }

    func testInvalidOrUnrepresentableDeadlineReturnsPlaudError() async throws {
        let (root, transport) = try peer("exit 0\n")
        defer { try? FileManager.default.removeItem(at: root) }
        for timeout in [Double.greatestFiniteMagnitude, .infinity, .nan, 0, -1] {
            do { _ = try await transport.call(.currentUser, arguments: [:], timeout: timeout); XCTFail("Invalid timeout accepted") }
            catch { XCTAssertEqual(error as? PlaudError, .invalidRequest) }
        }
    }
    @MainActor
    func testMalformedTranscriptTransportResponseFailsWholeSyncWithoutAdvancingTime() async throws {
        let record = try syntheticRecord("transport-bad", "2026-11-03T10:00:00")
        let list = #"{"data":[{"id":"transport-bad","name":"Synthetic","start_at":"2026-11-03T10:00:00","duration":60000}],"page":1,"page_size":100}"#
        let response = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 2,
            "result": ["content": [["type": "text", "text": list]]]])
        let (root, transport) = try peer("""
        IFS= read -r line
        printf '%s\\n' '\(initialization)'
        IFS= read -r line
        IFS= read -r line
        case "$line" in
          *list_files*) printf '%s\\n' '\(String(decoding: response, as: UTF8.self))';;
          *get_transcript*) printf '%s\\n' 'not JSON';;
        esac
        IFS= read -r line
        """)
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = MemoryFeedPreferences(record.start)
        preferences.lastSync = record.start.addingTimeInterval(-3600)
        let model = MeetModel(source: MCPPlaudSource(transport: transport),
            database: try MeetDatabase(url: nil), preferences: preferences, now: { record.start })
        await model.sync(manual: true)
        XCTAssertEqual(model.syncError, PlaudError.invalidResponse.localizedDescription)
        XCTAssertEqual(model.lastSync, record.start.addingTimeInterval(-3600))
        XCTAssertEqual(preferences.lastSync, model.lastSync)
        XCTAssertTrue(model.unreadableRecordings.isEmpty)
        XCTAssertEqual(PlaudScreen(model: model).connectionStatus, .failed)
    }

}
