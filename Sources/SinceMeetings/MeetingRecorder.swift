import Foundation
import GRDB
import os
import WhisprCore

/// A retired writer cannot start publishing a gap. Retirement waits off the actor
/// only for the file operation that already claimed this write.
struct RecordingWrite: Sendable {
    private struct State {
        var retired = false
        var gapWrite: DispatchGroup?
        var pendingOverlap: Span?
    }
    private let state: OSAllocatedUnfairLock<State>

    init(overlap: Span? = nil) {
        state = OSAllocatedUnfairLock(initialState: State(pendingOverlap: overlap))
    }

    // The catalog commit or durable file publication owns this acknowledgement, even after retirement.
    var pendingOverlap: Span? { state.withLock { $0.pendingOverlap } }
    func didPersistOverlap() { state.withLock { $0.pendingOverlap = nil } }

    var isRetired: Bool { state.withLock { $0.retired } }

    func retire() -> DispatchGroup? {
        state.withLock {
            $0.retired = true
            return $0.gapWrite
        }
    }

    func beginGapWrite() -> DispatchGroup? {
        state.withLock {
            guard !$0.retired else { return nil }
            let group = DispatchGroup()
            group.enter()
            $0.gapWrite = group
            return group
        }
    }
}

/// Accept canonical 24 kHz mono PCM after the capture callback. A slow writer never blocks admission.
public actor MeetingRecorder {
    package nonisolated let directory: URL
    public nonisolated let id: UUID
    public nonisolated let stops: AsyncStream<AdmissionStop>
    private let events: AsyncStream<AdmissionStop>.Continuation
    package nonisolated let deadlineClock: any RecordingDeadlineClock
    package nonisolated let devices: MeetingDeviceWriter
    private let disk: MeetingDatabase
    public private(set) var diskFull = false

    private var partWrite: (@Sendable (Int64) -> Void)?

    package func observePartWrites(_ observer: @escaping @Sendable (Int64) -> Void) {
        partWrite = observer
    }

    public func lowDiskSpace() -> Bool { diskFull || volumeIsLow() }

    package nonisolated func volumeIsLow() -> Bool {
        let free = try? disk.root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        return free.map { $0 < 10 * 1024 * 1024 } ?? false
    }

    private func observeWriteError(_ error: Error) {
        if case MeetingAudioError.diskFull = error { diskFull = true }
    }


    private struct Block: Sendable {
        let start: Int64
        var samples: [Int16]
    }

    private enum Entry: Sendable {
        case audio(Block)
        case gap(AudioGap)
        case overlap(RecordingWrite)

        var overlapWrite: RecordingWrite? {
            if case .overlap(let write) = self { return write }
            return nil
        }
    }

    private struct TrackState {
        var pending: [Entry] = []
        var tailLoss: AudioGap?
        var sourceStopOverlaps: [RecordingWrite] = []
        var sourceLoss: AudioGap?
        var count = 0
        var next = 0
        var confirmed: Int64 = 0
        var accepted: Int64 = 0
        var observed: Int64 = 0
        var stop: AdmissionStop?
        var deferredBusyGap = false
        var failed = false
        var writing: Task<Void, Never>?
        var expired = false
        var currentWrite: RecordingWrite?
        var retiredGapWrite: DispatchGroup?
        var waiters: [UUID: AsyncStream<Void>.Continuation] = [:]
        var deadline: Task<Void, Never>?
        var stopWrite: Task<Void, Error>?

        var readyToWrite: Bool {
            // Only a single trailing audio block can grow with the next packet.
            if pending.count == 1, case .audio = pending.first { return count >= PCMClock.rate / 2 }
            return !pending.isEmpty
        }
    }
    private var tracks: [Channel: TrackState] = [.mic: TrackState(), .remote: TrackState()]
    /// A stalled part write holds up to 30 s per track in memory (about 1.4 MB) before admission drops audio.
    package static let backlog = 30 * PCMClock.rate
    private var closingEnd: Int64?
    private var finishing = false
    private var finished: StoredRecording?
    private var closeWaiters: [UUID: AsyncThrowingStream<StoredRecording, Error>.Continuation] = [:]

    init(id: UUID, disk: MeetingDatabase, deadlineClock: any RecordingDeadlineClock) {
        self.deadlineClock = deadlineClock
        directory = disk.folder(id)
        self.id = id
        devices = MeetingDeviceWriter(disk: disk, meeting: id, deadlineClock: deadlineClock)
        self.disk = disk
        (stops, events) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(2))
    }

    /// A dropped buffer advances the observed timeline and leaves the track open.
    /// startUS is the timestamp of the first sample, rounded down to whole microseconds.
    public func accept(_ samples: [Int16], channel: Channel, startUS: Int64) throws -> AudioAdmission {
        guard closingEnd == nil else { throw MeetingAudioError.closed }
        guard !samples.isEmpty, samples.count <= PCMClock.rate,
              startUS <= PCMClock.maximumUS - 1_000_000 else { throw MeetingAudioError.invalidBuffer }
        let start = try PCMClock.frame(startUS)
        let end = start + Int64(samples.count)
        guard start >= tracks[channel]!.observed else { throw MeetingAudioError.invalidBuffer }
        tracks[channel]!.observed = end
        if let stop = tracks[channel]!.stop { return .stopped(stop) }
        if tracks[channel]!.count + samples.count > Self.backlog { startWrite(channel) }
        if tracks[channel]!.count + samples.count > Self.backlog {
            let reason: AudioGap.Reason
            if disk.waitingOnBusyDatabase(channel) { reason = .databaseBusy }
            else { reason = tracks[channel]!.expired ? .diskDelay : .overflow }
            enqueueGap(channel, AudioGap(span: Span(PCMClock.time(start), PCMClock.time(end))!, kind: .loss, reason: reason))
            return .dropped(reason)
        }
        // A backlog drains as ordinary half-second parts.
        if case .audio(var last) = tracks[channel]!.pending.last,
           last.start + Int64(last.samples.count) == start, last.samples.count < PCMClock.rate / 2 {
            tracks[channel]!.pending.removeLast()
            last.samples.append(contentsOf: samples)
            tracks[channel]!.pending.append(.audio(last))
        } else {
            tracks[channel]!.pending.append(.audio(Block(start: start, samples: samples)))
        }
        tracks[channel]!.count += samples.count
        tracks[channel]!.tailLoss = nil
        tracks[channel]!.accepted = end
        if tracks[channel]!.count >= PCMClock.rate / 2 { startWrite(channel) }
        return .accepted
    }

    private func enqueueGap(_ ch: Channel, _ gap: AudioGap) {
        // Keep the full trailing loss even while its first entry is in flight.
        if gap.kind == .loss, gap.reason != nil {
            if let old = tracks[ch]!.tailLoss, old.reason == gap.reason, old.span.endUS == gap.span.startUS {
                tracks[ch]!.tailLoss = AudioGap(span: Span(old.span.startUS, gap.span.endUS)!, kind: .loss, reason: gap.reason)
            } else {
                tracks[ch]!.tailLoss = gap
            }
        } else {
            tracks[ch]!.tailLoss = nil
        }
        if case .gap(let last) = tracks[ch]!.pending.last,
           last.kind == gap.kind, last.reason == gap.reason, last.span.endUS == gap.span.startUS {
            tracks[ch]!.pending.removeLast()
            tracks[ch]!.pending.append(.gap(AudioGap(span: Span(last.span.startUS, gap.span.endUS)!,
                                                      kind: gap.kind, reason: gap.reason)))
        } else {
            tracks[ch]!.pending.append(.gap(gap))
        }
    }

    /// Commits the absence after all preceding Mac audio. A nil result acknowledges the
    /// right boundary on the PCM timeline, even when no audio has arrived since Start.
    public func recordMacAudioGap(_ span: Span, reason: MacAudioGapReason) async throws -> AdmissionStop? {
        try await recordGap(span, channel: .remote, kind: reason.kind)
    }

    // A shorter route latency can place newly received samples inside an already
    // stored interval. Preserve the original parts and record the missing second input.
    package func recordMacOverlapLoss(_ span: Span) async throws {
        guard closingEnd == nil else { throw MeetingAudioError.closed }
        guard span.endUS <= PCMClock.time(tracks[.remote]!.observed) else { throw MeetingAudioError.invalidRange }
        tracks[.remote]!.pending.append(.overlap(RecordingWrite(overlap: span)))
        await checkpoint(.remote)
    }

    /// Only the capture adapter can certify the start of the first presented packet.
    package func recordMacStartEdge(until endUS: Int64) async throws -> AdmissionStop? {
        guard tracks[.remote]!.observed == 0, let edge = Span(0, endUS) else { throw MeetingAudioError.invalidRange }
        return try await recordGap(edge, channel: .remote, kind: .startEdge)
    }

    public func recordGap(_ span: Span, channel: Channel, kind: AudioGap.Kind,
                          reason: AudioGap.Reason? = nil) async throws -> AdmissionStop? {
        guard closingEnd == nil else { throw MeetingAudioError.closed }
        let start = try PCMClock.frame(span.startUS)
        let end = try PCMClock.frame(span.endUS)
        guard start >= tracks[channel]!.observed,
              let aligned = Span(PCMClock.time(start), PCMClock.time(end)) else { throw MeetingAudioError.invalidRange }
        tracks[channel]!.observed = end
        if let stop = tracks[channel]!.stop { return stop }
        enqueueGap(channel, AudioGap(span: aligned, kind: kind, reason: reason))
        tracks[channel]!.accepted = end
        if channel == .mic && kind == .loss { startWrite(channel) } else { await checkpoint(channel) }
        return tracks[channel]!.stop
    }

    /// A failed capture device stops admission on that channel while its writer drains.
    @discardableResult public func sourceLost(_ channel: Channel, atUS: Int64) throws -> AdmissionStop {
        guard closingEnd == nil else { throw MeetingAudioError.closed }
        let frame = try PCMClock.frame(atUS)
        guard frame >= tracks[channel]!.observed else { throw MeetingAudioError.invalidRange }
        if let stop = tracks[channel]!.stop { return stop }
        if let reason = tracks[channel]!.tailLoss?.reason,
           let loss = Span(PCMClock.time(tracks[channel]!.observed), PCMClock.time(frame)) {
            enqueueGap(channel, AudioGap(span: loss, kind: .loss, reason: reason))
        }
        tracks[channel]!.observed = frame
        tracks[channel]!.sourceLoss = tracks[channel]!.tailLoss
        return stopAdmission(channel)
    }

    @discardableResult private func stopAdmission(_ ch: Channel) -> AdmissionStop {
        if let stop = tracks[ch]!.stop { return stop }
        let state = tracks[ch]!
        let stop = AdmissionStop(channel: ch, confirmedUS: PCMClock.time(state.confirmed),
                                 stoppedUS: PCMClock.time(state.accepted), notifiedUS: PCMClock.time(state.observed))
        tracks[ch]!.stop = stop
        tracks[ch]!.tailLoss = nil
        events.yield(stop)
        if state.tailLoss != nil && !state.failed && state.confirmed < state.observed {
            // Admission is already closed. The writer commits the stop after the last
            // reasoned gap (or its durable busy marker), in order with preceding PCM.
            if state.expired { retireSourceWriter(ch, reason: .diskDelay) } else { startWrite(ch) }
        } else {
            persistStop(stop)
        }
        return stop
    }

    private func persistStop(_ stop: AdmissionStop) {
        // A full or stalled catalog can still be repaired from immutable parts on open.
        // Stop repeats the metadata transaction after releasing the close reserve.
        tracks[stop.channel]!.stopWrite = Task { [id, disk] in try? await MeetingStore.io { try disk.recordStop(stop, id: id) } }
    }

    /// Freeze admission and detach the outstanding write before scheduling catalog I/O.
    private func retireSourceWriter(_ ch: Channel, reason: AudioGap.Reason?) {
        guard let gap = tracks[ch]!.sourceLoss, let stop = tracks[ch]!.stop,
              tracks[ch]!.stopWrite == nil else { return }
        var overlaps = tracks[ch]!.pending.compactMap(\.overlapWrite)
        if let current = tracks[ch]!.currentWrite, current.pendingOverlap != nil {
            overlaps.insert(current, at: 0)
        }
        tracks[ch]!.sourceStopOverlaps = overlaps
        retireWrite(ch)
        tracks[ch]!.deferredBusyGap = true
        let gapWrite = tracks[ch]!.retiredGapWrite
        tracks[ch]!.stopWrite = Task { [id, disk, overlaps] in
            try await MeetingStore.io {
                gapWrite?.wait()
                try disk.recordSourceStop(stop, id: id, gap: gap, writerReason: reason,
                                          overlaps: overlaps)
            }
        }
        wakeCheckpoints(ch)
    }

    private func retireWrite(_ ch: Channel) {
        tracks[ch]!.retiredGapWrite = tracks[ch]!.currentWrite?.retire()
        tracks[ch]!.deadline?.cancel()
        tracks[ch]!.writing?.cancel()
        tracks[ch]!.failed = true
        tracks[ch]!.pending.removeAll()
        tracks[ch]!.count = 0
    }

    private func startWrite(_ ch: Channel) {
        guard tracks[ch]!.writing == nil, !tracks[ch]!.failed, !tracks[ch]!.expired,
              !tracks[ch]!.pending.isEmpty else { return }
        let entry = tracks[ch]!.pending.removeFirst()
        let number = tracks[ch]!.next
        if case .audio(let block) = entry { tracks[ch]!.count -= block.samples.count }
        // Stop arms one deadline for the whole remaining drain.
        if closingEnd == nil || tracks[ch]!.deadline == nil { armDeadline(ch) }
        let write = entry.overlapWrite ?? RecordingWrite()
        tracks[ch]!.currentWrite = write
        let deferredBusyGap = tracks[ch]!.deferredBusyGap
        tracks[ch]!.writing = Task.detached { [disk, id, partWrite] in
            do {
                switch entry {
                case .audio(let block):
                    let saved = try await MeetingStore.io {
                        let started = partWrite.map { _ in DispatchTime.now().uptimeNanoseconds }
                        defer {
                            if let started { partWrite?(Int64((DispatchTime.now().uptimeNanoseconds - started) / 1000)) }
                        }
                        let part = try PartFile.seal(samples: block.samples, channel: ch, number: number,
                                                     start: block.start, directory: disk.folder(id, ch), probe: disk.probe)
                        do {
                            guard !write.isRetired else { throw MeetingAudioError.closed }
                            try disk.register(part, id, ch, replay: deferredBusyGap, write: write)
                        } catch let error as DatabaseError where error.resultCode == .SQLITE_BUSY {
                            let end = PCMClock.time(block.start + Int64(block.samples.count))
                            let loss = AudioGap(span: Span(part.startUS, end)!, kind: .loss, reason: .databaseBusy)
                            try disk.deferWriterGap(loss, id, ch, part: part.file, write: write)
                            return false
                        } catch {
                            try disk.quarantine(part.file, id)
                            throw error
                        }
                        try disk.probe(ch, .partRegistered)
                        return true
                    }
                    let end = block.start + Int64(block.samples.count)
                    if saved {
                        await self.confirm(ch, end: end, wrotePart: true)
                    } else {
                        await self.setDeferred(ch, true)
                    }
                case .overlap:
                    let deferred = try await MeetingStore.io {
                        guard let span = write.pendingOverlap, !write.isRetired else { throw MeetingAudioError.closed }
                        do {
                            try disk.recordMacOverlapLoss(id, span, replay: deferredBusyGap, write: write)
                            return false
                        } catch let error as DatabaseError where error.resultCode == .SQLITE_BUSY {
                            try disk.deferWriterGap(AudioGap(span: span, kind: .loss), id, ch, overlap: true, write: write)
                            return true
                        }
                    }
                    await self.setDeferred(ch, deferred)
                case .gap(let gap):
                    let deferred = try await MeetingStore.io {
                        guard !write.isRetired else { throw MeetingAudioError.closed }
                        do {
                            try disk.registerGap(id, ch, gap, replay: deferredBusyGap, write: write)
                            return false
                        } catch let error as DatabaseError where error.resultCode == .SQLITE_BUSY {
                            try disk.deferWriterGap(gap, id, ch, write: write)
                            return true
                        }
                    }
                    await self.confirm(ch, end: try PCMClock.frame(gap.span.endUS), wrotePart: false, deferred: deferred)
                }
                await self.writeFinished(ch)
            } catch {
                guard !write.isRetired else { return }
                await self.writeFinished(ch, error: error)
            }
        }
    }

    private func armDeadline(_ ch: Channel) {
        tracks[ch]!.deadline?.cancel()
        tracks[ch]!.deadline = Task { [weak self, deadlineClock] in
            guard !Task.isCancelled else { return }
            let deadline = deadlineClock.deadline(for: .part(ch))
            do { try await deadlineClock.sleep(until: deadline, tolerance: nil) } catch { return }
            await self?.expireWrite(ch)
        }
    }

    private func expireWrite(_ ch: Channel) {
        guard !Task.isCancelled, tracks[ch]!.writing != nil || closingEnd != nil && !tracks[ch]!.pending.isEmpty else { return }
        tracks[ch]!.expired = true
        retireSourceWriter(ch, reason: .diskDelay)
        wakeCheckpoints(ch)
    }

    private func setDeferred(_ ch: Channel, _ deferred: Bool) {
        guard !tracks[ch]!.failed else { return }
        tracks[ch]!.deferredBusyGap = deferred
    }

    private func confirm(_ ch: Channel, end: Int64, wrotePart: Bool, deferred: Bool = false) {
        guard !tracks[ch]!.failed else { return }
        tracks[ch]!.deferredBusyGap = deferred
        tracks[ch]!.confirmed = end
        if wrotePart { tracks[ch]!.next += 1 }
        if let stop = tracks[ch]!.stop, tracks[ch]!.stopWrite == nil, PCMClock.time(end) == stop.notifiedUS {
            persistStop(stop)
        }
    }

    private func writeFinished(_ ch: Channel, error: Error? = nil) {
        guard !tracks[ch]!.failed else { return }
        // An expired Stop deadline stays expired until the close finishes.
        if closingEnd == nil {
            tracks[ch]!.deadline?.cancel()
            tracks[ch]!.deadline = nil
            tracks[ch]!.expired = false
        }
        tracks[ch]!.writing = nil
        wakeCheckpoints(ch)
        if let error {
            observeWriteError(error)
            retireSourceWriter(ch, reason: nil)
            tracks[ch]!.currentWrite = nil
            tracks[ch]!.failed = true
            tracks[ch]!.pending = []
            tracks[ch]!.count = 0
            stopAdmission(ch)
        } else {
            tracks[ch]!.currentWrite = nil
            if tracks[ch]!.readyToWrite { startWrite(ch) }
        }
    }

    package func confirmedPosition(_ ch: Channel) -> Int64 {
        PCMClock.time(tracks[ch]!.confirmed)
    }

    /// A producer that can wait (synthetic import, for example) can explicitly checkpoint its tail.
    @discardableResult public func checkpoint(_ ch: Channel) async -> Int64 {
        let deadline = deadlineClock.deadline(for: .checkpoint(ch))
        while !Task.isCancelled {
            startWrite(ch)
            guard tracks[ch]!.writing != nil, !tracks[ch]!.failed, !tracks[ch]!.expired else { break }
            let key = UUID()
            let (stream, signal) = AsyncStream.makeStream(of: Void.self)
            tracks[ch]!.waiters[key] = signal
            let timeout = Task {
                try await deadlineClock.sleep(until: deadline, tolerance: nil)
                signal.finish()
            }
            var iterator = stream.makeAsyncIterator()
            _ = await iterator.next()
            timeout.cancel()
            tracks[ch]!.waiters.removeValue(forKey: key)
            if deadlineClock.now >= deadline { break }
        }
        return PCMClock.time(tracks[ch]!.confirmed)
    }

    private func wakeCheckpoints(_ ch: Channel) {
        for waiter in tracks[ch]!.waiters.values { waiter.finish() }
        tracks[ch]!.waiters.removeAll()
    }

    /// The shared end position supplies the known duration of trailing source loss on either track.
    public func close(endUS: Int64) async throws -> StoredRecording {
        try await close(endUS: endUS, unfinishedChannels: [])
    }

    package func close(endUS: Int64, unfinishedChannels: Set<Channel>) async throws -> StoredRecording {
        try Task.checkCancellation()
        let end = try PCMClock.frame(endUS)
        guard tracks.values.allSatisfy({ end >= $0.observed }),
              closingEnd == nil || closingEnd == end else { throw MeetingAudioError.invalidRange }
        if let finished { return finished }
        if closingEnd == nil {
            devices.endRecording()
            closingEnd = end
            for ch in [Channel.mic, .remote] {
                let unfinished = unfinishedChannels.contains(ch) && tracks[ch]!.stop == nil
                var reason = tracks[ch]!.tailLoss?.reason
                if unfinished && reason == nil {
                    if disk.waitingOnBusyDatabase(ch) { reason = .databaseBusy }
                    else { reason = tracks[ch]!.expired ? .diskDelay : .noPackets }
                }
                if let reason, let tail = Span(PCMClock.time(tracks[ch]!.observed), PCMClock.time(end)) {
                    enqueueGap(ch, AudioGap(span: tail, kind: .loss, reason: reason))
                }
            }
            // Retire the admission timer. One deadline bounds the in-flight write and the
            // queued backlog; what remains after it is a disk-delay loss. Retrying close never extends it.
            for ch in [Channel.mic, .remote] where tracks[ch]!.writing != nil && !tracks[ch]!.expired && tracks[ch]!.sourceLoss == nil {
                armDeadline(ch)
            }
        }

        // Each caller may leave independently. The shared close keeps saving the healthy track.
        let key = UUID()
        let (stream, reply) = AsyncThrowingStream.makeStream(of: StoredRecording.self)
        closeWaiters[key] = reply
        if !finishing {
            finishing = true
            let stoppedAt = Date().timeIntervalSince1970
            Task { await finish(PCMClock.time(end), stoppedAt: stoppedAt) }
        }
        // A volume-wide stall can block even the final SQLite transaction. A retry joins
        // the same close instead of launching a second writer against the catalog.
        let timeout = Task {
            let deadline = deadlineClock.deadline(for: .close)
            try await deadlineClock.sleep(until: deadline, tolerance: nil)
            reply.finish(throwing: MeetingAudioError.closeTimedOut)
        }
        defer {
            timeout.cancel()
            closeWaiters.removeValue(forKey: key)
        }
        var iterator = stream.makeAsyncIterator()
        guard let saved = try await iterator.next() else { throw CancellationError() }
        return saved
    }

    private func finish(_ end: Int64, stoppedAt: TimeInterval) async {
        defer {
            finishing = false
            events.finish()
        }
        do {
            try await MeetingStore.io { [disk, id] in try disk.releaseReserve(id) }
            async let mic = finishTrack(.mic, end: end)
            async let remote = finishTrack(.remote, end: end)
            let results = await (mic, remote)
            guard results.0 && results.1 else { throw MeetingAudioError.unavailable }
            let saved = try await MeetingStore.io { [disk, id] in try disk.finishRecording(id, end: end, stoppedAt: stoppedAt) }
            await devices.flushed()
            finished = saved
            for waiter in closeWaiters.values {
                waiter.yield(saved)
                waiter.finish()
            }
        } catch {
            observeWriteError(error)
            for waiter in closeWaiters.values { waiter.finish(throwing: diskFull ? MeetingAudioError.diskFull : .unavailable) }
        }
    }

    private func finishTrack(_ ch: Channel, end: Int64) async -> Bool {
        repeat { await checkpoint(ch) }
        while !tracks[ch]!.failed && !tracks[ch]!.expired && (tracks[ch]!.writing != nil || !tracks[ch]!.pending.isEmpty)
        if tracks[ch]!.expired { retireWrite(ch) }
        do { try await MeetingStore.io { [disk] in try disk.probe(ch, .stop) } }
        catch {
            observeWriteError(error)
            tracks[ch]!.failed = true
            stopAdmission(ch)
        }
        let state = tracks[ch]!
        do {
            do { try await state.stopWrite?.value }
            catch {
                // The reserve is released now. Retry the complete stop before closing its track.
                guard let stop = state.stop, let gap = state.sourceLoss else { throw error }
                try await MeetingStore.io { [disk, id] in
                    try disk.recordSourceStop(stop, id: id, gap: gap, writerReason: state.expired ? .diskDelay : nil,
                                              overlaps: state.sourceStopOverlaps)
                }
            }
            try await MeetingStore.io { [disk, id] in
                // A retired writer owns its pending file until it returns from the kernel.
                if state.failed && state.writing == nil {
                    let track = try disk.snapshot(id).tracks.first { $0.channel == ch }!
                    try disk.reconcileFiles(id: id, track: track, canExtend: false)
                }
                state.retiredGapWrite?.wait()
                if state.deferredBusyGap || state.retiredGapWrite != nil { try disk.replayBusyGaps(id, ch) }
                try disk.finishTrack(id, ch, end: end, stop: state.stop, closed: !state.failed,
                                     tailReason: state.expired && state.sourceLoss == nil ? .diskDelay : nil)
            }
            return true
        } catch { observeWriteError(error); return false }
    }
}
