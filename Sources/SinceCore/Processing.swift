import Foundation

public enum Channel: String, Sendable { case mic, remote }

/// A finalized mono PCM part. Start time is on the shared meeting clock.
public struct AudioPart: Sendable {
    public let number: Int
    public let startUS: Int64
    public let sampleCount: Int
    public let file: URL
    public let sha256: String

    public init(number: Int, startUS: Int64, sampleCount: Int, file: URL, sha256: String) {
        self.number = number
        self.startUS = startUS
        self.sampleCount = sampleCount
        self.file = file
        self.sha256 = sha256
    }
}

public struct AudioGap: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case loss, macAccessDenied, macNoData, startEdge, stopEdge, sleep, wakeEdge
    }
    public enum Reason: String, Sendable {
        case overflow, diskDelay, databaseBusy, noPackets, unreadable
    }
    public let span: Span
    public let kind: Kind
    public let reason: Reason?

    public init(span: Span, kind: Kind, reason: Reason? = nil) {
        self.span = span
        self.kind = kind
        self.reason = reason
    }
}

public struct AudioTrack: Sendable {
    public let channel: Channel
    public let parts: [AudioPart]
    public let audioGaps: [AudioGap]
    public var gaps: [Span] { audioGaps.map(\.span) }

    public init(channel: Channel, parts: [AudioPart], gaps: [Span]) {
        self.init(channel: channel, parts: parts, audioGaps: gaps.map { AudioGap(span: $0, kind: .loss) })
    }

    public init(channel: Channel, parts: [AudioPart], audioGaps: [AudioGap]) {
        self.channel = channel
        self.parts = parts
        self.audioGaps = audioGaps
    }
}

public struct TimedWord: Sendable {
    public let text: String
    public let span: Span
    public init(text: String, span: Span) {
        self.text = text
        self.span = span
    }
}

public struct Activity: Sendable {
    public let group: Int
    public let span: Span
    public init(group: Int, span: Span) {
        self.group = group
        self.span = span
    }
}

/// Adapters belong outside this target. Only finalized, local tracks enter analysis.
public protocol Transcribing: Sendable {
    func words(in track: AudioTrack) async throws -> [TimedWord]
}

public protocol Diarizing: Sendable {
    func activity(inRemoteTrack track: AudioTrack) async throws -> [Activity]
}

public struct Attribution {
    private struct Voice {
        let group: Int
        let intervals: [Span]
        let speechUS: Int64

        init(group: Int, activity: [Activity]) {
            self.group = group
            var merged: [Span] = []
            for span in activity.map(\.span).sorted(by: { $0.startUS < $1.startUS }) {
                if let last = merged.last, span.startUS <= last.endUS {
                    if span.endUS > last.endUS {
                        merged[merged.count - 1] = Span(last.startUS, span.endUS)!
                    }
                } else {
                    merged.append(span)
                }
            }
            intervals = merged
            speechUS = merged.reduce(0) { $0 + $1.durationUS }
        }

        func evidence(for word: Span) -> (coverage: Int64, distance: Int64) {
            // Disjoint intervals have ordered ends. Only the two neighbors
            // can be nearest when the word falls in a gap.
            var low = 0, high = intervals.count
            while low < high {
                let mid = low + (high - low) / 2
                if intervals[mid].endUS <= word.startUS { low = mid + 1 } else { high = mid }
            }
            var covered: Int64 = 0
            for interval in intervals[low...] {
                guard interval.startUS < word.endUS else { break }
                covered += min(interval.endUS, word.endUS) - max(interval.startUS, word.startUS)
            }
            if covered > 0 { return (covered, 0) }
            let before = low > 0 ? word.startUS - intervals[low - 1].endUS : .max
            let after = low < intervals.count ? intervals[low].startUS - word.endUS : .max
            return (0, min(before, after))
        }
    }

    private struct Candidate {
        let group: Int
        let coverage: Int64
        let distance: Int64
        let speech: Int64

        func precedes(_ other: Self, previous: Speaker?) -> Bool {
            if coverage != other.coverage { return coverage > other.coverage }
            if distance != other.distance { return distance < other.distance }
            let wasPrevious = previous == .remote(group)
            let otherWasPrevious = previous == .remote(other.group)
            if wasPrevious != otherWasPrevious { return wasPrevious }
            if speech != other.speech { return speech > other.speech }
            return group < other.group
        }
    }

    private let voices: [Voice]

    init(activity: [Activity]) {
        voices = Dictionary(grouping: activity, by: \.group).map { Voice(group: $0.key, activity: $0.value) }
    }

    /// Supply all activity for the meeting, including speech outside the word.
    public static func remoteSpeaker(for word: Span, candidates: [Activity]) -> Speaker {
        Attribution(activity: candidates).assignment(for: word, previous: nil).speaker
    }

    func assignment(for word: Span, previous: Speaker?) -> (speaker: Speaker, passesThreshold: Bool) {
        let candidates = voices.map { voice in
            let (coverage, distance) = voice.evidence(for: word)
            return Candidate(group: voice.group, coverage: coverage, distance: distance, speech: voice.speechUS)
        }
        let ranked = candidates.sorted { $0.precedes($1, previous: previous) }
        guard let winner = ranked.first else { return (.remote(1), false) }
        let coverage = winner.coverage
        let runnerUp = ranked.dropFirst().first?.coverage ?? 0
        let duration = Double(word.durationUS)
        let passes = Double(coverage) / duration >= 0.60 && Double(coverage - runnerUp) / duration >= 0.20
        return (.remote(winner.group), passes)
    }
}

/// A derived file starts at the first stored sample. Silence occupies interior
/// gaps, so crossing a part boundary never resets the model clock.
public struct DerivedTimeline: Sendable {
    public let extent: Span

    package init(extent: Span) { self.extent = extent }

    public init?(track: AudioTrack) {
        guard let first = track.parts.first, let last = track.parts.last,
              last.startUS >= 0, last.startUS <= Int64.max / 24_000,
              last.sampleCount > 0, last.sampleCount <= Int64.max / 1_000_000 else { return nil }
        let lastFrame = (last.startUS * 3 + 124) / 125
        let (endFrame, overflow) = lastFrame.addingReportingOverflow(Int64(last.sampleCount))
        guard !overflow, endFrame <= Int64.max / 125,
              let range = Span(first.startUS, endFrame * 125 / 3) else { return nil }
        extent = range
    }

    public func meetingSpan(_ interval: Span) -> Span? {
        guard interval.startUS < extent.durationUS else { return nil }
        return Span(extent.startUS + interval.startUS, extent.startUS + min(interval.endUS, extent.durationUS))
    }
}

package struct EchoPart: Equatable, Sendable {
    package let startUS: Int64
    package let leadUS: Int64
    package let measured: Bool

    package init(startUS: Int64, lagUS: Int64? = nil) {
        self.startUS = startUS
        leadUS = 40_000 - (lagUS ?? 0)
        measured = lagUS != nil
    }
}

public enum EchoProcessing {
    public static let enabled = true
    public static let quietMic = false
    public static let marker = marker(quietMic: quietMic)

    package static func marker(quietMic: Bool) -> String {
        "localvqe-v1.2-256ms lead=per-output-v1 pcm=s16 gate=-60db phrases=3 linear=v1 silent-words=-60db" + (quietMic ? " quiet=mic" : "")
    }

    package static func needsMicrophoneCleanup(_ previous: String?, quietMic: Bool = quietMic) -> Bool {
        previous != marker(quietMic: quietMic)
    }
}
