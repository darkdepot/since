import Foundation
import WhisprCore

public enum MeetingAudioError: LocalizedError, Hashable {
    case missingReferenceAuthors(count: Int)
    case referenceRequiresCompletedRun
    case unavailable, diskFull, closeTimedOut, busy, invalidBuffer, invalidRange, invalidWAV, missingMeeting, closed, incompatibleSchema, invalidAssignment, outputChanged
    case recordingInProgress, splitWithoutSpeech
    case audioNotDownloaded, invalidPackedAudio

    public var errorDescription: String? {
        if self == .recordingInProgress { return "Сначала остановите запись встречи, затем удалите её." }
        if self == .splitWithoutSpeech { return "В каждой части встречи должно остаться хотя бы одно слово." }
        if self == .invalidAssignment { return "Не удалось сохранить имя или назначение голоса. Изменения отменены." }
        if self == .audioNotDownloaded { return "Звук встречи ещё не скачан на этот Mac." }
        return nil
    }
}

public enum PackedAudioState: String, Sendable, Equatable {
    case remote, ready, removing, removed
}

public struct PackedAudio: Equatable, Sendable {
    public let meeting: UUID
    public let channel: Channel
    public let file: URL
    public let sha256: String
    public let frames: Int64
    public let verifiedAt: TimeInterval?
    public let state: PackedAudioState
    public let keepOriginal: Bool
    public let unreadableParts: Set<Int>

    public init(meeting: UUID, channel: Channel, file: URL, sha256: String, frames: Int64,
                verifiedAt: TimeInterval? = nil, state: PackedAudioState, keepOriginal: Bool = false,
                unreadableParts: Set<Int> = []) {
        self.meeting = meeting
        self.channel = channel
        self.file = file
        self.sha256 = sha256
        self.frames = frames
        self.verifiedAt = verifiedAt
        self.state = state
        self.keepOriginal = keepOriginal
        self.unreadableParts = unreadableParts
    }
}

public struct PackedTrack: Equatable, Sendable {
    public let audio: PackedAudio
    /// Source WAV parts that failed pre-pack integrity checks. Encoded as silence in the m4a;
    /// local catalog rows stay unchanged and `audio.keepOriginal` is true.
    public let unreadableGaps: [AudioGap]

    public init(audio: PackedAudio, unreadableGaps: [AudioGap]) {
        self.audio = audio
        self.unreadableGaps = unreadableGaps
    }
}

/// Sample offsets are exclusive at the right edge. A frame timestamp is rounded down to microseconds.
enum PCMClock {
    static let rate = 24_000
    static let maximumUS = Int64.max / Int64(rate) - 1

    static func frame(_ us: Int64) throws -> Int64 {
        guard (0...maximumUS).contains(us) else { throw MeetingAudioError.invalidRange }
        return (us * 3 + 124) / 125
    }

    static func time(_ frame: Int64) -> Int64 { frame * 125 / 3 }
}

/// Capture reports only these two expected absences on the Mac audio track.
public enum MacAudioGapReason: Sendable {
    case accessDenied, noData

    var kind: AudioGap.Kind { self == .accessDenied ? .macAccessDenied : .macNoData }
}

public enum RecordingOutcome: String, Sendable { case recording, saved, partial }

public struct TrackPosition: Sendable {
    public let channel: Channel
    public let confirmedUS: Int64
    public let closed: Bool
    /// A crash can leave the end of a loss unknown.
    public let unknownTail: Bool
    public let stop: AdmissionStop?
}

public enum AudioAdmission: Sendable, Equatable {
    case accepted, dropped(AudioGap.Reason), stopped(AdmissionStop)
}

/// Positions on the meeting clock, including the position available when the API signaled the caller.
public struct AdmissionStop: Sendable, Equatable {
    public let channel: Channel
    public let confirmedUS: Int64
    public let stoppedUS: Int64
    public let notifiedUS: Int64
}

public struct StoredRecording: Sendable {
    public let id: UUID
    public let outcome: RecordingOutcome
    public let tracks: [AudioTrack]
    public let positions: [TrackPosition]
}

package enum WritePoint: Sendable {
    case splitPrepared, splitStaged, splitCleanup, splitFileRemoved
    case beforeBackupStrip, beforeBackupRename, beforeSaveTurns
    case beforeSeal, afterRename, partRegistered, beforeOverlap, overlapRegistered, beforeOverlapFileWrite
    case beforeDeferredGap, afterDeferredGap, beforeAdmissionStop, admissionStopped, stop
}
package typealias WriteProbe = @Sendable (Channel, WritePoint) throws -> Void
