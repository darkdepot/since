import Foundation
import Darwin

/// One bounded stdio session per call: no daemon, shell, npx, or token handling.
/// The official tool owns OAuth storage and refresh. stderr is drained but never logged.
public struct StdioPlaudTransport: PlaudTransport {
    private let runtime: @Sendable () throws -> PlaudRuntime
    public init(resolver: PlaudRuntimeResolver = .system()) {
        runtime = { try resolver.resolve() }
    }
    public init(runtime: PlaudRuntime) { self.runtime = { runtime } }

    /// Shared by stdout and stderr. POSIX read returns available bytes without
    /// Foundation's Objective-C exceptions or its full-buffer read loop.
    /// nil means would-block; empty Data means EOF.
    static func readChunk(from descriptor: Int32) throws -> Data? {
        var bytes = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let count = bytes.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count >= 0 { return Data(bytes.prefix(count)) }
            let error = errno
            if error == EINTR { continue }
            if error == EAGAIN || error == EWOULDBLOCK { return nil }
            throw PlaudError.processFailed
        }
    }

    public func call(_ tool: PlaudTool, arguments: [String: JSONValue], timeout: TimeInterval) async throws -> MCPToolResult {
        let job = StdioJob()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let resolved = try runtime()
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do { continuation.resume(returning: try job.run(runtime: resolved, tool: tool, arguments: arguments, timeout: timeout)) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { job.cancel() }
    }
}

private final class StdioJob: @unchecked Sendable {
    private let condition = NSCondition()
    private var process: Process?
    private var cancelled = false
    private var failure: PlaudError?
    private var buffer = Data()
    private var replies: [Int: Data] = [:]
    private var byteCount = 0
    private var readingClosed = false
    private var finished = false
    private static let maxOutput = 16 * 1_024 * 1_024

    func cancel() {
        condition.lock()
        cancelled = true
        let running = process
        condition.broadcast()
        condition.unlock()
        if let running { Self.stop(running) }
    }

    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    func run(runtime: PlaudRuntime, tool: PlaudTool, arguments: [String: JSONValue], timeout: TimeInterval) throws -> MCPToolResult {
        guard timeout > 0, timeout.isFinite,
              let timeoutNanoseconds = Int(exactly: (timeout * 1_000_000_000).rounded(.up)) else { throw PlaudError.invalidRequest }
        let deadline = Date().addingTimeInterval(timeout)
        let child = Process()
        let input = Pipe(), output = Pipe(), errors = Pipe()
        var deadlineWork: DispatchWorkItem?
        child.executableURL = runtime.node
        child.arguments = [runtime.entrypoint.path]
        // GUI launch has no shell PATH. The JS entrypoint bypasses #!/usr/bin/env node.
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = runtime.node.deletingLastPathComponent().path + ":/usr/bin:/bin"
        child.environment = environment
        child.standardInput = input
        child.standardOutput = output
        child.standardError = errors
        let outputDescriptor = output.fileHandleForReading.fileDescriptor
        let errorDescriptor = errors.fileHandleForReading.fileDescriptor
        output.fileHandleForReading.readabilityHandler = { [weak self] _ in
            self?.read(from: outputDescriptor, isOutput: true)
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] _ in
            self?.read(from: errorDescriptor, isOutput: false)
        }
        defer {
            condition.lock()
            finished = true
            condition.unlock()
            deadlineWork?.cancel()
            try? input.fileHandleForWriting.close()
            Self.stop(child)
            if child.isRunning { child.waitUntilExit() }
            output.fileHandleForReading.readabilityHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            condition.lock()
            readingClosed = true
            try? output.fileHandleForReading.close()
            try? errors.fileHandleForReading.close()
            condition.unlock()
        }
        for descriptor in [outputDescriptor, errorDescriptor] {
            let flags = fcntl(descriptor, F_GETFL)
            guard flags != -1, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { throw PlaudError.processFailed }
        }
        // The child can exit between any two protocol writes, including during
        // cancellation. Suppress SIGPIPE on this descriptor so EPIPE throws
        // instead of terminating Since; do not change process-wide signal policy.
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw PlaudError.processFailed
        }
        condition.lock()
        if cancelled { condition.unlock(); throw PlaudError.cancelled }
        do { try child.run() }
        catch { condition.unlock(); throw PlaudError.processFailed }
        process = child
        condition.unlock()
        // The condition wait alone cannot time out a blocked stdin write.
        // A deadline also stops the child, unblocking write with a typed error.
        let work = DispatchWorkItem { [weak self] in self?.expire() }
        deadlineWork = work
        DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(timeoutNanoseconds), execute: work)

        try send(id: 1, method: "initialize", params: .object([
            "protocolVersion": .string("2024-11-05"), "capabilities": .object([:]),
            "clientInfo": .object(["name": .string("Since"), "version": .string("0.1.0")])
        ]), to: input)
        let initialized = try response(id: 1, deadline: deadline)
        let initialization = try JSONSerialization.jsonObject(with: initialized) as? [String: Any]
        let server = initialization?["serverInfo"] as? [String: Any]
        guard server?["version"] as? String == PlaudRuntime.mcpVersion else {
            throw PlaudError.versionMismatch(expected: PlaudRuntime.mcpVersion)
        }
        try send(id: nil, method: "notifications/initialized", params: .object([:]), to: input)
        try send(id: 2, method: "tools/call", params: .object([
            "name": .string(tool.rawValue), "arguments": .object(arguments)
        ]), to: input)
        let result = try response(id: 2, deadline: deadline)
        do { return try JSONDecoder().decode(MCPToolResult.self, from: result) }
        catch { throw PlaudError.invalidResponse }
    }

    private func send(id: Int?, method: String, params: JSONValue, to pipe: Pipe) throws {
        var message: [String: JSONValue] = ["jsonrpc": .string("2.0"), "method": .string(method), "params": params]
        if let id { message["id"] = .number(id) }
        var data = try JSONEncoder().encode(message)
        data.append(0x0A)
        do { try pipe.fileHandleForWriting.write(contentsOf: data) }
        catch {
            condition.lock()
            defer { condition.unlock() }
            if cancelled { throw PlaudError.cancelled }
            throw failure ?? .processFailed
        }
    }

    private func receive(_ data: Data) {
        // Called with condition held, atomically with the read. A concurrent EOF
        // callback must not publish failure before the preceding frame is stored.
        guard failure == nil else { return }
        if data.isEmpty { failure = .processFailed; return }
        byteCount += data.count
        guard byteCount <= Self.maxOutput else { failure = .outputTooLarge; return }
        buffer.append(data)
        // Search only new bytes until the next frame. Re-scanning a growing
        // unterminated line on every read would make the size limit quadratic.
        var searchFrom = buffer.index(buffer.endIndex, offsetBy: -data.count)
        while let newline = buffer[searchFrom...].firstIndex(of: 0x0A) {
            let line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            searchFrom = buffer.startIndex
            if line.isEmpty { continue }
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                failure = .invalidResponse; return
            }
            if let id = object["id"] as? Int { replies[id] = line }
        }
    }

    private func read(from descriptor: Int32, isOutput: Bool) {
        // Reuse the job lock so a late callback cannot read a descriptor after
        // cleanup closes it (and the OS potentially reuses its number).
        condition.lock()
        defer { condition.broadcast(); condition.unlock() }
        guard !readingClosed else { return }
        do {
            if let data = try StdioPlaudTransport.readChunk(from: descriptor), isOutput { receive(data) }
        }
        catch {
            failure = failure ?? .processFailed
        }
    }

    private func expire() {
        condition.lock()
        guard !finished else { condition.unlock(); return }
        failure = failure ?? .timeout
        let running = process
        condition.broadcast()
        condition.unlock()
        if let running { Self.stop(running) }
    }

    private func response(id: Int, deadline: Date) throws -> Data {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if cancelled { throw PlaudError.cancelled }
            if failure == .timeout { throw PlaudError.timeout }
            if let data = replies.removeValue(forKey: id) {
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      object["error"] == nil, let result = object["result"] as? [String: Any] else { throw PlaudError.invalidResponse }
                return try JSONSerialization.data(withJSONObject: result)
            }
            if let failure { throw failure }
            if !condition.wait(until: deadline) { throw PlaudError.timeout }
        }
    }
}
