import Foundation
import WhisprCore
import WhisprMeetings

package enum MacRebuildReason: String, Codable {
    case defaultInput, defaultOutput, sampleRate, accessAllowed, noPackets, forcedTrial
}

package struct MacCaptureSegment: Codable, Equatable, Sendable {
    package let startFrame: Int64
    package let inputLatencyUS: Int64
    package let outputLatencyUS: Int64
    package let markerSpeakerLatencyUS: Int64?

    package init(startFrame: Int64, inputLatencyUS: Int64, outputLatencyUS: Int64, markerSpeakerLatencyUS: Int64?) {
        self.startFrame = startFrame
        self.inputLatencyUS = inputLatencyUS
        self.outputLatencyUS = outputLatencyUS
        self.markerSpeakerLatencyUS = markerSpeakerLatencyUS
    }
}

struct RebuildEvent: Codable, Sendable {
    let positionUS: Int64
    let reason: MacRebuildReason
}

/// One independently scheduled consumer per HAL ring. Actor hops to the store
/// happen after copying a bounded batch of rendered PCM, never inside an IOProc.
final class RecordingTrack {
    private struct Block {
        let frame: Int64
        let sourceStartUS: Int64
        let hostStartUS: Int64
        let segmentStart: Int?
        let replacesRenderedSegment: Bool
        var samples: [Int16]
    }
    private var blocks: [Block] = []
    private var segments: [MacCaptureSegment] = []
    private var lastSegment: Int?
    private var rebuildAfterSegment: Int?
    private var rebuildingIdleSource = false
    private var events: [RebuildEvent] = []
    private lazy var pcm: CapturePCM = CapturePCM { [unowned self] frame, samples, latency in
        let segment = pcm.presenting
        let beginsSegment = channel == .remote && lastSegment != segment.number
        let replacesRenderedSegment = beginsSegment && lastSegment != nil
        if beginsSegment {
            segments.append(.init(startFrame: frame, inputLatencyUS: segment.inputLatencyUS, outputLatencyUS: latency,
                                  markerSpeakerLatencyUS: segment.speakerLatencyUS))
            lastSegment = segment.number
        }
        if !beginsSegment, let last = blocks.last, last.frame + Int64(last.samples.count) == frame,
           last.samples.count + samples.count <= 24_000 {
            blocks[blocks.count - 1].samples.append(contentsOf: samples)
        } else {
            blocks.append(Block(frame: frame, sourceStartUS: pcm.presentedStartUS - latency, hostStartUS: pcm.presentedStartUS, segmentStart: beginsSegment ? segment.number : nil,
                                replacesRenderedSegment: replacesRenderedSegment, samples: samples))
        }
    }

    private let channel: Channel
    private let recorder: MeetingRecorder
    private let source: any RecordingSource
    private var access: CaptureClock
    private var code: Int?
    private var playingSinceUS: Int64?
    private var idlePrefixPending = false
    private var lastReadUS: Int64?
    private var lastEndUS: Int64?
    private var lastSignalUS: Int64?
    private var lastSamplesUS: Int64?
    private var nextFrame: Int64 = 0
    private var appliedSleeps = 0
    private var awaitingWakePacket = false
    private var droppedReason: AudioGap.Reason?
    private var overflows: [Range<Int64>] = []
    private var gapReason: MacAudioGapReason?
    private var nextRebuildUS: Int64 = 0
    private var peak = 0.0
    private var previousPeakUS: Int64 = 0
    private let journal: RebuildJournal?
    private var nextRouteCheckUS: Int64 = 0
    private var deviceObservation: (id: UInt32, startUS: Int64, saved: Bool)?
    private var firstDevicePoll = true

    private func observeDevice(at positionUS: Int64) {
        defer { firstDevicePoll = false }
        guard let id = source.meetingDeviceID else { return }
        if deviceObservation?.id != id {
            deviceObservation = (id, firstDevicePoll || channel == .mic ? 0 : positionUS, false)
        }
        guard let observed = deviceObservation, !observed.saved, let device = source.meetingDevice() else { return }
        recorder.devices.append(device, role: channel == .mic ? .microphone : .output, at: observed.startUS)
        deviceObservation?.saved = true
    }

    init(channel: Channel, recorder: MeetingRecorder, source: any RecordingSource, clock: CaptureClock,
         journal: RebuildJournal? = nil, probe: StabilityJournal? = nil) throws {
        self.channel = channel
        self.recorder = recorder
        self.source = source
        self.journal = journal
        access = try CaptureClock(startUS: 0)
        if let probe { pcm.observedPacket = { probe.packet(channel, hostUS: $0) } }
    }

    struct Reading {
        let status: MacAudioStatus
        let level: Double
        let rebuild: Bool
        let segments: [MacCaptureSegment]
        let events: [RebuildEvent]
        let delivered: Bool
    }

    func step(clock: CaptureClock, now: Int64, final: Bool = false, forceTrial: Bool = false) async throws -> Reading {
        let remote = channel == .remote
        var reason: MacRebuildReason?
        let poll = remote && (lastReadUS == nil || now - lastReadUS! >= 1_000_000)
        let previousPlaying = playingSinceUS
        let previousCode = code
        let previousRead = lastReadUS
        if poll {
            code = source.accessCode(at: now - clock.origin)
            if source.otherOutputPlaying(at: now - clock.origin) == false {
                playingSinceUS = nil
                idlePrefixPending = true
            } else if playingSinceUS == nil {
                playingSinceUS = previousRead == nil ? clock.origin : max(clock.origin, now)
            }
            if code == 1 && access.phase == .recording {
                try access.pause(at: lastReadUS == nil ? min(clock.origin, now) : now)
            } else if code != 1 && access.phase == .paused {
                try access.resume(at: now)
            }
            let firstGrant = code == 0 && previousCode == 2
            if firstGrant || (previousCode == 1 && code != 1) { reason = .accessAllowed }
            lastReadUS = now
        }
        if now >= nextRouteCheckUS {
            nextRouteCheckUS = now + 50_000
            if remote, let change = source.routeChange(), code != 1 { reason = change }
            if firstDevicePoll || clock.phase != .stopped { observeDevice(at: clock.elapsedUS(at: now)) }
        }
        if forceTrial && remote && code != 1 { reason = .forcedTrial }
        blocks.removeAll(keepingCapacity: true)
        let previousPacketEnd = lastEndUS
        let oldPackets = pcm.inputPackets
        if channel == .remote && appliedSleeps < clock.sleeps.count {
            try pcm.present(through: now, clock: clock, access: access)
        }
        try source.read(pcm, clock: clock, access: remote ? access : nil, now: now)
        for loss in pcm.takeOverflows() {
            let endUS = loss.endUS ?? now
            let start = CapturePCM.frame(at: clock.elapsedUS(at: loss.startUS))
            var cursor = start
            for sleep in clock.sleeps where loss.startUS < sleep.hostUS && sleep.hostUS <= endUS {
                appendOverflow(from: cursor, to: CapturePCM.frame(at: sleep.interval.startUS))
                cursor = CapturePCM.frame(at: sleep.interval.endUS)
            }
            // An explicitly bounded loss ending at the wake stamp has no post-wake tail.
            if loss.endUS == nil || !clock.sleeps.contains(where: { $0.hostUS == endUS && loss.startUS < endUS }) {
                appendOverflow(from: cursor, to: CapturePCM.frame(at: clock.elapsedUS(at: endUS)))
            }
        }
        let delivered = pcm.inputPackets != oldPackets
        if delivered { lastEndUS = pcm.lastPacketEndUS }
        let boundary = CapturePCM.frame(at: clock.elapsedUS(at: now))
        let newStreamIsIdle = !pcm.segmentReceivedPackets && !pcm.hasQueuedPackets
        let quietRestart = (rebuildingIdleSource || newStreamIsIdle) && playingSinceUS == nil
            && rebuildAfterSegment.map { pcm.segment.number > $0 } == true
        let restartFrame = CapturePCM.frame(at: clock.elapsedUS(at: pcm.segment.startedAtUS ?? now))
        let endGapAtPoll = poll && playingSinceUS == nil && code != 1
            && (gapReason == .accessDenied || previousPlaying != nil && gapReason == .noData)
        let firstSleep = clock.sleeps.dropFirst(appliedSleeps).first
        let transition = min(boundary, blocks.first?.frame ?? boundary,
                             firstSleep.map { CapturePCM.frame(at: $0.interval.startUS) } ?? boundary)
        if remote && !pcm.hasQueuedPackets && poll && (playingSinceUS == nil || code == 1) {
            try await saveOverflows(to: transition, extend: false)
        }
        if endGapAtPoll, let gapReason {
            try await saveGap(to: transition, reason: gapReason)
            self.gapReason = nil
            if previousPlaying != nil { rebuildAfterSegment = nil }
        }
        if now - previousPeakUS >= 150_000 { peak = 0; previousPeakUS = now }
        for block in blocks {
            try await applySleeps(in: clock, through: block.frame)
            let blockPeak = block.samples.reduce(0) { max($0, abs(Int($1))) }
            let skip = Int(max(0, nextFrame - block.frame))
            guard skip < block.samples.count else { continue }
            if let number = block.segmentStart, block.replacesRenderedSegment || rebuildAfterSegment.map({ number > $0 }) == true {
                if gapReason == nil && !quietRestart && !(idlePrefixPending && rebuildAfterSegment == nil) {
                    gapReason = code == 1 ? .accessDenied : .noData
                }
                if let previous = rebuildAfterSegment, number > previous { rebuildAfterSegment = nil }
            }
            let start = block.frame + Int64(skip)
            try await saveOverflows(to: start, extend: true)
            // With no kernel stamp the final packet preceding the inferred cut
            // can already be returning audio. Classify its unexplained lead-in
            // only inside the window since the last timeline distribution.
            if start > nextFrame, let sleep = clock.sleeps.dropFirst(appliedSleeps).first,
               let since = sleep.fallbackFromUS, nextFrame >= CapturePCM.frame(at: clock.elapsedUS(at: since)),
               block.frame + Int64(block.samples.count) == CapturePCM.frame(at: sleep.interval.startUS) {
                if !remote { try await saveWakeGap(to: start) }
                else if gapReason == nil && playingSinceUS != nil && code != 1 { try await saveGap(to: start, reason: .noData) }
            }
            if awaitingWakePacket {
                try await saveWakeGap(to: start)
                awaitingWakePacket = false
            } else if !remote && start - nextFrame >= 2 * CapturePCM.rate {
                try await saveLoss(from: nextFrame, to: start, reason: .noPackets)
            }
            if let gapReason {
                let end = quietRestart && block.segmentStart == pcm.segment.number ? min(start, restartFrame) : start
                try await saveGap(to: end, reason: gapReason)
                if end < start { try await saveSilence(to: start) }
                self.gapReason = nil
            } else if remote, idlePrefixPending && start > nextFrame {
                if let since = playingSinceUS, case .noData = MacAudioStatus.evaluate(accessCode: code,
                    nowUS: block.sourceStartUS, originUS: clock.origin, lastPacketEndUS: previousPacketEnd,
                    receivedSamples: false, nonzero: false, playingSinceUS: since) {
                    try await saveSilence(to: min(start, CapturePCM.frame(at: clock.elapsedUS(at: since))))
                    try await saveGap(to: start, reason: .noData)
                } else { try await saveSilence(to: start) }
            } else if remote, nextFrame == 0, start > 0, let first = pcm.firstPacket,
                      let position = clock.position(of: first.presentationUS), CapturePCM.frame(at: position) == start {
                // Only the first native packet proves this prefix. Any later
                // timestamp discontinuity is an ordinary loss in the store.
                let beforeFirst = MacAudioStatus.evaluate(accessCode: code, nowUS: first.sourceUS, originUS: clock.origin,
                    lastPacketEndUS: nil, receivedSamples: false, nonzero: false, playingSinceUS: playingSinceUS)
                if case .noData = beforeFirst {
                    try await saveGap(to: start, reason: .noData)
                } else if let stop = try await recorder.recordMacStartEdge(until: time(start)) {
                    throw RecordingFailure.admissionStopped(stop)
                }
            }
            if let since = playingSinceUS, block.hostStartUS + time(Int64(block.samples.count)) > since { idlePrefixPending = false }
            let samples = skip == 0 ? block.samples : Array(block.samples.dropFirst(Int(skip)))
            switch try await recorder.accept(samples, channel: channel, startUS: time(start)) {
            case .stopped(let stop): throw RecordingFailure.admissionStopped(stop)
            case .dropped(let reason): droppedReason = reason
            case .accepted: droppedReason = nil
            }
            nextFrame = block.frame + Int64(block.samples.count)
            peak = max(peak, Double(blockPeak) / 32768)
            lastSamplesUS = now
            if blockPeak != 0 { lastSignalUS = now }
        }
        try await applySleeps(in: clock, through: boundary)
        for frames in pcm.takeDiscardedFrames() {
            if let overlap = Span(time(frames.lowerBound), time(frames.upperBound)) {
                try await recorder.recordMacOverlapLoss(overlap)
            }
        }
        let status = MacAudioStatus.evaluate(accessCode: code, nowUS: min(now, clock.stoppedAt ?? now), originUS: clock.origin,
                                             lastPacketEndUS: lastEndUS,
                                             receivedSamples: lastSamplesUS.map { now - $0 < 1_000_000 } ?? false,
                                             nonzero: lastSignalUS.map { now - $0 < 1_000_000 } ?? false, playingSinceUS: playingSinceUS)
        if remote && !pcm.hasQueuedPackets {
            // A known idle, denied or packetless interval has its own meaning.
            // Flush only the overflow already observed before recording that interval.
            if case .noData = status { try await saveOverflows(to: boundary, extend: false) }
            if playingSinceUS == nil || code == 1 || quietRestart {
                try await saveOverflows(to: boundary, extend: false)
            }
        }
        if final { try await saveOverflows(to: boundary, extend: true) }
        if remote && overflows.isEmpty {
            if quietRestart {
                try await saveGap(to: min(boundary, restartFrame), reason: gapReason ?? .noData)
                gapReason = nil
                rebuildAfterSegment = nil
            }
            if code == 1 {
                if previousCode != 1, previousRead != nil {
                    if let gapReason { try await saveGap(to: boundary, reason: gapReason) }
                    else if idlePrefixPending || previousPlaying == nil { try await saveSilence(to: boundary) }
                }
                gapReason = .accessDenied
            } else if case .noData(let since) = status, gapReason == nil {
                if since == playingSinceUS { try await saveSilence(to: CapturePCM.frame(at: clock.elapsedUS(at: since))) }
                gapReason = .noData
            }
            if final && rebuildAfterSegment != nil && gapReason == nil { gapReason = .noData }
            if let gapReason {
                let end = final || code == 1 ? boundary : boundary - 24_000
                if final || ((code == 1 || !delivered) && end - nextFrame >= 24_000) {
                    try await saveGap(to: end, reason: gapReason)
                }
            } else if rebuildAfterSegment == nil && (playingSinceUS == nil || final && idlePrefixPending) {
                // Leave the current second open for a late first buffer; commit the
                // remaining prefix against its actual timestamp, or against Stop.
                let end = final ? boundary : boundary - 24_000
                if final || end - nextFrame >= 12_000 { try await saveSilence(to: end) }
            }
        } else if final && awaitingWakePacket {
            try await saveWakeGap(to: boundary)
        } else if final && !remote && boundary - nextFrame >= 2 * CapturePCM.rate {
            try await saveLoss(from: nextFrame, to: boundary, reason: .noPackets)
        }
        if remote, case .noData = status, now >= nextRebuildUS, reason == nil { reason = .noPackets }
        if let reason, !final, clock.phase != .stopped {
            let event = RebuildEvent(positionUS: clock.elapsedUS(at: now), reason: reason)
            events.append(event)
            journal?.submit(events)
            // An idle HAL observation can coincide with packets already in flight.
            // Preserve the old segment through its last presented sample in that case.
            rebuildingIdleSource = playingSinceUS == nil && !delivered && blocks.isEmpty
                && (lastEndUS ?? clock.origin) <= now && reason != .accessAllowed
            if overflows.isEmpty && gapReason == nil && idlePrefixPending && !delivered {
                try await saveSilence(to: boundary)
            }
            if rebuildingIdleSource && code != 1 {
                gapReason = .noData
            }
            // Returning access during idle output closes the denial immediately.
            rebuildAfterSegment = reason == .accessAllowed && playingSinceUS == nil ? nil : pcm.segment.number
            nextRebuildUS = now + 3_000_000
        }
        return Reading(status: status, level: code == 1 || clock.phase != .recording ? 0 : peak,
                       rebuild: reason != nil && clock.phase != .stopped && !final, segments: segments, events: events,
                       delivered: delivered)
    }

    private func time(_ frame: Int64) -> Int64 { frame * 125 / 3 }

    private func appendOverflow(from start: Int64, to end: Int64) {
        if let last = overflows.last, last.upperBound == start {
            overflows[overflows.count - 1] = last.lowerBound..<max(start, end)
        } else {
            overflows.append(start..<max(start, end))
        }
    }

    private func applySleeps(in clock: CaptureClock, through frame: Int64) async throws {
        for sleep in clock.sleeps.dropFirst(appliedSleeps) {
            let start = CapturePCM.frame(at: sleep.interval.startUS)
            let end = CapturePCM.frame(at: sleep.interval.endUS)
            guard end <= frame else { break }
            try await saveOverflows(to: start, extend: true)
            if channel == .mic {
                try await saveWakeGap(to: start)
            } else if let reason = gapReason {
                try await saveGap(to: start, reason: reason)
            } else if playingSinceUS == nil {
                try await saveSilence(to: start)
            } else {
                try await saveGap(to: start, reason: .noData)
            }
            try await saveInterval(from: start, to: end, kind: .sleep)
            appliedSleeps += 1
            awaitingWakePacket = channel == .mic
            if channel == .remote {
                gapReason = code == 1 ? .accessDenied : playingSinceUS == nil ? nil : .noData
            }
        }
    }

    private func saveWakeGap(to end: Int64) async throws {
        if let droppedReason {
            try await saveLoss(from: nextFrame, to: end, reason: droppedReason)
        } else if end - nextFrame >= 2 * CapturePCM.rate {
            try await saveLoss(from: nextFrame, to: end, reason: .noPackets)
        } else {
            try await saveInterval(from: nextFrame, to: end, kind: .wakeEdge)
        }
    }

    private func saveOverflows(to end: Int64, extend: Bool) async throws {
        while let first = overflows.first, first.lowerBound <= end {
            if let gapReason { try await saveGap(to: first.lowerBound, reason: gapReason) }
            else if channel == .remote && idlePrefixPending { try await saveSilence(to: first.lowerBound) }
            let lossEnd = extend ? end : min(first.upperBound, end)
            try await saveLoss(from: max(nextFrame, first.lowerBound), to: lossEnd, reason: .overflow)
            overflows.removeFirst()
            if !extend && first.upperBound > end {
                overflows.insert(end..<first.upperBound, at: 0)
                break
            }
        }
    }

    private func saveLoss(from start: Int64, to end: Int64, reason: AudioGap.Reason) async throws {
        try await saveInterval(from: start, to: end, kind: .loss, reason: reason)
    }

    private func saveInterval(from start: Int64, to end: Int64, kind: AudioGap.Kind, reason: AudioGap.Reason? = nil) async throws {
        guard let span = Span(time(start), time(end)) else { return }
        if let stop = try await recorder.recordGap(span, channel: channel, kind: kind, reason: reason) {
            throw RecordingFailure.admissionStopped(stop)
        }
        nextFrame = end
    }

    private func saveSilence(to end: Int64) async throws {
        while end > nextFrame {
            let count = Int(min(12_000, end - nextFrame))
            if case .stopped(let stop) = try await recorder.accept(Array(repeating: 0, count: count), channel: .remote, startUS: time(nextFrame)) {
                throw RecordingFailure.admissionStopped(stop)
            }
            nextFrame += Int64(count)
            // Backfill may release several batches at once after the playback
            // threshold. Wait for the writer before admitting the next batch.
            if count == 12_000 { await recorder.checkpoint(.remote) }
        }
    }

    private func saveGap(to end: Int64, reason: MacAudioGapReason) async throws {
        guard let span = Span(time(nextFrame), time(end)) else { return }
        if let stop = try await recorder.recordMacAudioGap(span, reason: reason) {
            throw RecordingFailure.admissionStopped(stop)
        }
        nextFrame = end
    }
}
