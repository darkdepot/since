import AppKit
import WhisprCapture

enum MicrophoneSample: Equatable, Sendable {
    case applications(Set<MicrophoneApplication>, output: Set<MicrophoneApplication> = [])
    case unavailable
}

/// One off-main poll per second shared by the call hint and recording consumers.
actor MicrophoneApplicationSource {
    private let read: @Sendable () throws -> MicrophoneApplicationResolver.Activity
    private var subscribers: [UUID: AsyncStream<MicrophoneSample>.Continuation] = [:]
    private var polling: Task<Void, Never>?

    init(read: @escaping @Sendable () throws -> MicrophoneApplicationResolver.Activity = { try currentActivity() }) {
        self.read = read
    }

    func updates() -> AsyncStream<MicrophoneSample> {
        let id = UUID()
        let (stream, sink) = AsyncStream<MicrophoneSample>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers[id] = sink
        sink.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        if polling == nil {
            polling = Task {
                while !Task.isCancelled {
                    let deadline = ContinuousClock.now + .seconds(1)
                    let sample: MicrophoneSample
                    do {
                        let activity = try read()
                        sample = .applications(activity.input, output: activity.output)
                    } catch { sample = .unavailable }
                    for sink in subscribers.values { sink.yield(sample) }
                    do { try await Task.sleep(until: deadline, clock: .continuous) }
                    catch { break }
                }
            }
        }
        return stream
    }

    private func unsubscribe(_ id: UUID) {
        subscribers[id] = nil
        if subscribers.isEmpty {
            polling?.cancel()
            polling = nil
        }
    }

    private static func currentActivity() throws -> MicrophoneApplicationResolver.Activity {
        let processes = try AudioProcessActivity.read()
        guard processes.contains(where: { $0.isRunningInput || $0.isRunningOutput }) else { return .init() }

        var apps: [pid_t: MicrophoneApplication] = [:]
        for app in NSWorkspace.shared.runningApplications {
            guard app.processIdentifier > 0, !app.isTerminated,
                  let id = app.bundleIdentifier, !id.isEmpty else { continue }
            apps[app.processIdentifier] = MicrophoneApplication(bundleID: id, name: app.localizedName ?? id)
        }
        let resolver = MicrophoneApplicationResolver(
            apps: apps, responsible: { responsiblePID?($0) }, parent: AudioProcessActivity.parentPID(of:)
        )
        return resolver.activity(using: processes)
    }

    // RTLD_DEFAULT. A missing symbol leaves parent traversal and service rules available.
    private typealias Responsibility = @convention(c) (pid_t) -> pid_t
    private static let responsiblePID: Responsibility? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: Responsibility.self)
    }()
}
