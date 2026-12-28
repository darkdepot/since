import AppKit
import WhisprCapture

enum MicrophoneSample: Equatable, Sendable {
    case applications(Set<MicrophoneApplication>)
    case unavailable
}

/// One off-main poll per second shared by the call hint and recording consumers.
actor MicrophoneApplicationSource {
    private let read: @Sendable () throws -> Set<MicrophoneApplication>
    private var subscribers: [UUID: AsyncStream<MicrophoneSample>.Continuation] = [:]
    private var polling: Task<Void, Never>?

    init(read: @escaping @Sendable () throws -> Set<MicrophoneApplication> = { try currentApplications() }) {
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
                    do { sample = .applications(try read()) }
                    catch { sample = .unavailable }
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

    private static func currentApplications() throws -> Set<MicrophoneApplication> {
        let processes = try AudioProcessActivity.read()
        guard processes.contains(where: \.isRunningInput) else { return [] }

        var apps: [pid_t: MicrophoneApplication] = [:]
        for app in NSWorkspace.shared.runningApplications {
            guard app.processIdentifier > 0, !app.isTerminated,
                  let id = app.bundleIdentifier, !id.isEmpty else { continue }
            apps[app.processIdentifier] = MicrophoneApplication(bundleID: id, name: app.localizedName ?? id)
        }
        let resolver = MicrophoneApplicationResolver(
            apps: apps, responsible: { responsiblePID?($0) }, parent: AudioProcessActivity.parentPID(of:)
        )
        return resolver.applications(using: processes)
    }

    // RTLD_DEFAULT. A missing symbol leaves parent traversal and service rules available.
    private typealias Responsibility = @convention(c) (pid_t) -> pid_t
    private static let responsiblePID: Responsibility? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: Responsibility.self)
    }()
}
