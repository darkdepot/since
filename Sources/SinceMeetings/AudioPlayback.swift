@preconcurrency import AVFoundation
import AudioToolbox
import Foundation

/// The graph belongs to the meeting. Each range has its own queue and callbacks.
protocol PlaybackDevice: AnyObject {
    var running: Bool { get }
    func start() throws
    func stop()
    func makeRange() throws -> any PlaybackRange
    func observeRoute(_ changed: @escaping @Sendable () -> Void)
}

protocol PlaybackRange: AnyObject {
    var completions: PlaybackCompletions { get }
    func schedule(_ buffer: AVAudioPCMBuffer)
    func play()
    func close()
}

final class SystemPlaybackDevice: PlaybackDevice {
    private let engine: AVAudioEngine
    private let outputDeviceID: UInt32?
    private let deadlineClock: any RecordingDeadlineClock
    private let primary = AVAudioPlayerNode()
    private var primaryInUse = false
    private var observer: NSObjectProtocol?
    var running: Bool { engine.isRunning }

    init(engine: AVAudioEngine = AVAudioEngine(), outputDeviceID: UInt32? = nil,
         deadlineClock: any RecordingDeadlineClock = SuspendingClock()) throws {
        var output = AudioComponentDescription(componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_DefaultOutput, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard AudioComponentFindNext(nil, &output) != nil else { throw MeetingAudioError.unavailable }
        self.engine = engine
        self.outputDeviceID = outputDeviceID
        self.deadlineClock = deadlineClock
        // Bind this graph only. Never change the Mac's default device or its capture tap.
        if var id = outputDeviceID {
            guard id != 0, let unit = engine.outputNode.audioUnit,
                  AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                       0, &id, UInt32(MemoryLayout.size(ofValue: id))) == noErr else {
                throw MeetingAudioError.unavailable
            }
        }
        attach(primary)
    }

    func start() throws {
        if !running {
            do { try engine.start() } catch { throw MeetingAudioError.unavailable }
        }
        try verifyOutput()
    }

    private func verifyOutput() throws {
        if let outputDeviceID {
            var bound: UInt32 = 0
            var size = UInt32(MemoryLayout.size(ofValue: bound))
            guard let unit = engine.outputNode.audioUnit,
                  AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                       0, &bound, &size) == noErr, bound == outputDeviceID else {
                engine.stop()
                throw MeetingAudioError.outputChanged
            }
        }
    }
    func stop() { engine.stop() }
    private func attach(_ node: AVAudioPlayerNode) {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: RangePlayer.format)
    }

    func makeRange() throws -> any PlaybackRange {
        // A warm graph can survive a route change. Verify the device before reusing it.
        if running { try verifyOutput() }
        // Preserve independent concurrent API calls while keeping the ordinary graph intact.
        if primaryInUse {
            let node = AVAudioPlayerNode()
            attach(node)
            return RangePlayer(node: node, engine: engine, deadlineClock: deadlineClock) { [engine] in engine.detach(node) }
        }
        primaryInUse = true
        return RangePlayer(node: primary, engine: engine, deadlineClock: deadlineClock) { [weak self] in self?.primaryInUse = false }
    }

    func observeRoute(_ changed: @escaping @Sendable () -> Void) {
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                          object: engine, queue: nil) { _ in changed() }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}

final class RangePlayer: PlaybackRange {
    static var format: AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: Double(PCMClock.rate), channels: 1)! }
    private let node: AVAudioPlayerNode
    private let release: () -> Void
    let completions: PlaybackCompletions

    init(node: AVAudioPlayerNode, engine: AVAudioEngine,
         deadlineClock: any RecordingDeadlineClock = SuspendingClock(),
         release: @escaping () -> Void) {
        self.node = node
        self.release = release
        completions = PlaybackCompletions(engine: engine, deadlineClock: deadlineClock)
    }

    func schedule(_ buffer: AVAudioPCMBuffer) {
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [completions] _ in completions.played() }
    }
    func play() { if !node.isPlaying { node.play() } }
    func close() {
        completions.stop()
        node.stop()
        release()
    }

    static func buffer(_ samples: [Float], format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(samples.count)),
              let output = buffer.floatChannelData?[0] else { throw MeetingAudioError.unavailable }
        samples.withUnsafeBufferPointer { source in
            if let start = source.baseAddress { output.update(from: start, count: source.count) }
        }
        buffer.frameLength = buffer.frameCapacity
        return buffer
    }

}

/// Serializes graph changes. Driver callbacks only signal their own bounded queue.
actor PlaybackOutputs {
    private struct Route: Hashable {
        let meeting: UUID
        let outputDeviceID: UInt32?
    }

    private struct OpenMeeting {
        let device: any PlaybackDevice
        let generation = UUID()
        var listeners: Set<UUID>
    }

    private final class Request {
        let route: Route
        let device: any PlaybackDevice
        let range: any PlaybackRange
        var queued = 0

        init(route: Route, device: any PlaybackDevice, range: any PlaybackRange) {
            self.route = route
            self.device = device
            self.range = range
        }
    }

    private let makeDevice: @Sendable (UInt32?) throws -> any PlaybackDevice
    private var routes: [Route: OpenMeeting] = [:]
    private var requests: [UUID: Request] = [:]
    private let format = RangePlayer.format

    init(makeDevice: @escaping @Sendable (UInt32?) throws -> any PlaybackDevice = { try SystemPlaybackDevice(outputDeviceID: $0) }) {
        self.makeDevice = makeDevice
    }

    func open(_ meeting: UUID, outputDeviceID: UInt32? = nil) throws -> UUID {
        try Task.checkCancellation()
        let token = UUID()
        let route = Route(meeting: meeting, outputDeviceID: outputDeviceID)
        var entry = try routes[route] ?? OpenMeeting(device: makeDevice(outputDeviceID), listeners: [])
        if entry.listeners.isEmpty {
            let generation = entry.generation
            entry.device.observeRoute { [weak self] in
                Task { await self?.restoreOutput(route, generation: generation) }
            }
        }
        if !entry.device.running { try entry.device.start() }
        entry.listeners.insert(token)
        routes[route] = entry
        return token
    }

    private func restoreOutput(_ route: Route, generation: UUID) {
        guard let entry = routes[route], entry.generation == generation, !entry.device.running else { return }
        // If the new device is not ready yet, the next play will retry.
        try? entry.device.start()
    }

    /// An `exclusive` request first ends every other request of the meeting, so only it is heard.
    func begin(_ meeting: UUID, outputDeviceID: UInt32? = nil, exclusive: Bool = false) throws -> UUID {
        try Task.checkCancellation()
        if exclusive { for (id, request) in requests where request.route.meeting == meeting { end(id) } }
        let route = Route(meeting: meeting, outputDeviceID: outputDeviceID)
        let device = try routes[route]?.device ?? makeDevice(outputDeviceID)
        let range = try device.makeRange()
        let request = Request(route: route, device: device, range: range)
        let id = UUID()
        requests[id] = request
        return id
    }

    func enqueue(_ samples: [Float], for id: UUID) async throws {
        try Task.checkCancellation()
        guard let request = requests[id] else { throw CancellationError() }
        if request.queued >= 3 { try await waitForBuffer(request, id: id) }
        let buffer = try RangePlayer.buffer(samples, format: format)
        request.range.schedule(buffer)
        request.queued += 1
        if request.queued == 2 { try play(request) }
    }

    private func play(_ request: Request) throws {
        if !request.device.running { try request.device.start() }
        request.range.play()
    }

    private func waitForBuffer(_ request: Request, id: UUID) async throws {
        do { try await request.range.completions.next() } catch {
            // Another request ended this one: it stops, it did not fail.
            if requests[id] == nil { throw CancellationError() }
            throw error
        }
        try Task.checkCancellation()
        guard requests[id] != nil else { throw CancellationError() }
        request.queued -= 1
    }

    func finish(_ id: UUID) async throws {
        guard let request = requests[id] else { throw CancellationError() }
        if request.queued > 0 { try play(request) }
        while request.queued > 0 { try await waitForBuffer(request, id: id) }
        end(id)
    }

    func end(_ id: UUID) {
        guard let request = requests.removeValue(forKey: id) else { return }
        request.range.close()
        if routes[request.route]?.device !== request.device { request.device.stop() }
    }

    /// A stale window can only release its own listener.
    func close(_ meeting: UUID, listener: UUID?) -> Bool {
        if let listener {
            guard let route = routes.first(where: { $0.key.meeting == meeting && $0.value.listeners.contains(listener) })?.key
            else { return false }
            routes[route]?.listeners.remove(listener)
            guard routes[route]?.listeners.isEmpty == true else { return false }
            for (id, request) in requests where request.route == route { end(id) }
            routes.removeValue(forKey: route)?.device.stop()
            if routes.keys.contains(where: { $0.meeting == meeting }) { return false }
        }
        for (id, request) in requests where request.route.meeting == meeting { end(id) }
        for route in routes.keys where route.meeting == meeting {
            routes.removeValue(forKey: route)?.device.stop()
        }
        return true
    }

    func closeAll() {
        for id in Array(requests.keys) { end(id) }
        for entry in routes.values { entry.device.stop() }
        routes.removeAll()
    }
}

/// A route change can discard scheduled buffers without a dataPlayedBack callback.
final class PlaybackCompletions: @unchecked Sendable {
    private let stream: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation
    private let observer: NSObjectProtocol
    private let deadlineClock: any RecordingDeadlineClock

    init(engine: AVAudioEngine, deadlineClock: any RecordingDeadlineClock = SuspendingClock()) {
        self.deadlineClock = deadlineClock
        (stream, signal) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(3))
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                          object: engine, queue: nil) { [signal] _ in signal.finish() }
    }

    deinit { NotificationCenter.default.removeObserver(observer) }

    func played() { signal.yield(()) }
    func stop() { signal.finish() }

    func next() async throws {
        // A buffer contains at most 8192 frames (342 ms). Bound a lost callback
        // even when the audio driver never posts its configuration notification.
        let timeout = Task { [signal, deadlineClock] in
            let deadline = deadlineClock.deadline(for: .playbackCompletion)
            try await deadlineClock.sleep(until: deadline, tolerance: nil)
            signal.finish()
        }
        defer { timeout.cancel() }
        var iterator = stream.makeAsyncIterator()
        guard await iterator.next() != nil else {
            try Task.checkCancellation()
            throw MeetingAudioError.outputChanged
        }
    }
}
