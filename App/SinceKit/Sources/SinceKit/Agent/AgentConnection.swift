import Foundation
import Observation
import OSLog

/// The app's end of the agent channel for the whole process lifetime.
/// It binds agent.sock as soon as the instance lock is held, before the database opens
/// and before any window, and answers since_starting until `serve` hands it the app's
/// responder. A failed bind is kept as `state` for Settings and published in agent.lock,
/// so the helper reports agent_unavailable instead of "open Since" while Since is open.
@MainActor @Observable public final class AgentConnection {
    public private(set) var state: AgentChannelState = .starting
    @ObservationIgnored private let lease: AgentInstanceLock
    @ObservationIgnored private var server: AgentSocketServer?
    @ObservationIgnored private var responder: (@MainActor ([String: Any]) async throws -> [String: Any])?
    private static let logger = Logger(subsystem: "SinceKit", category: "Agent")

    public init(lease: AgentInstanceLock) {
        self.lease = lease
        listen()
    }
    /// Requests are served from here on; until now they were answered since_starting.
    public func serve(_ responder: @escaping @MainActor ([String: Any]) async throws -> [String: Any]) {
        self.responder = responder
        if state == .starting { update(.ready) }
    }
    public var failure: String? { if case .failed(let reason) = state { return reason }; return nil }
    /// Settings › General «Try again»: binds agent.sock again after a failed start.
    public func retry() {
        guard failure != nil else { return }
        listen()
    }
    public func stop() { server?.stop(); server = nil }

    private func listen() {
        do {
            server = try AgentSocketServer(lease: lease) { [weak self] request in
                guard let self else { throw AgentChannelError.closed() }
                return try await self.respond(request)
            }
            update(responder == nil ? .starting : .ready)
        } catch {
            Self.logger.error("Agent channel failed: \(error.localizedDescription)")
            update(.failed(error.localizedDescription))
        }
    }
    private func respond(_ request: [String: Any]) async throws -> [String: Any] {
        guard let responder else { throw AgentChannelError.starting() }
        return try await responder(request)
    }
    private func update(_ next: AgentChannelState) {
        state = next
        lease.publish(next)
    }
}
