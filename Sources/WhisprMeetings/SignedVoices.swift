import Foundation
import GRDB
import WhisprCore

/// One remote voice the owner named, in the visible run of a real meeting.
package struct SignedVoice: Sendable {
    package let meeting: UUID
    package let run: UUID
    /// Screen number; later meetings have larger numbers.
    package let number: Int
    /// `recordingRanges` origins. Pieces of one cut recording share one.
    package let origins: [String]
    package let voice: Int
    /// The stable Meet person (`people.externalID`), never shown.
    package let person: String
    /// Voice activity rows (replies) without the lines the owner gave another person through «Only this line».
    package let intervals: [Span]
    package let parts: [AudioPart]
}

extension MeetingStore {
    /// Reads a closed catalog copy. Meetings marked `syntheticVoiceMeetings` never count.
    /// Only the latest group name of each voice counts; names without a Meet person are counted apart.
    /// A named voice without activity in this run (a name inherited by a cut piece) is skipped.
    package static func signedVoices(_ db: Database, audioRoot: URL) throws -> (voices: [SignedVoice], unlinked: Int) {
        guard try db.tableExists("recordingRanges"), try db.tableExists("syntheticVoiceMeetings") else {
            throw MeetingAudioError.incompatibleSchema
        }
        let runs = try Row.fetchAll(db, sql: """
            SELECT r.id,r.meeting,n.number FROM visibleRuns r JOIN meetings m ON m.id=r.meeting
            JOIN meetingNumbers n ON n.meeting=r.meeting
            WHERE m.outcome!='recording' AND r.status='complete'
              AND r.meeting NOT IN (SELECT meeting FROM syntheticVoiceMeetings)
            ORDER BY n.number
            """)
        var voices: [SignedVoice] = [], unlinked = 0
        for row in runs {
            guard let meeting = UUID(uuidString: row["meeting"]), let run = UUID(uuidString: row["id"])
            else { throw MeetingAudioError.unavailable }
            let result = try signedVoices(in: db, meeting: meeting, run: run, number: row["number"], audioRoot: audioRoot)
            voices.append(contentsOf: result.voices)
            unlinked += result.unlinked
        }
        return (voices, unlinked)
    }

    private struct VoiceRunAudio {
        let lines: [TranscriptLines.Line]
        let activity: [Int: [Span]]
        let parts: [AudioPart]

        init(_ db: Database, meeting: UUID, run: UUID, audioRoot: URL) throws {
            lines = try MeetingStore.readLines(ReviewKey(meetingID: meeting, runID: run), db).transcript.lines
            var bySpeaker: [Int: [Span]] = [:]
            for item in try Row.fetchAll(db, sql: "SELECT speaker,startUS,endUS FROM activity WHERE run=?",
                                         arguments: [run.uuidString]) {
                guard let span = Span(item["startUS"], item["endUS"]) else { throw MeetingAudioError.invalidRange }
                bySpeaker[item["speaker"], default: []].append(span)
            }
            activity = bySpeaker
            parts = try MeetingStore.remoteParts(db, meeting: meeting, root: audioRoot)
        }

        func intervals(for voice: Int, excluding renamed: (String) -> Bool) -> [Span] {
            let excluded = lines.flatMap { line -> [Span] in
                guard line.channel == .remote, case .person(let id) = line.author, renamed(id) else { return [] }
                return line.speakerSpans.compactMap { segment in
                    segment.speaker == .remote(voice) ? segment.span : nil
                }
            }
            return VoiceChunks.subtract(activity[voice] ?? [], excluded)
        }
    }

    static func signedVoices(in db: Database, meeting: UUID, run: UUID, number: Int, audioRoot: URL) throws
        -> (voices: [SignedVoice], unlinked: Int) {
        let names = try Row.fetchAll(db, sql: """
            SELECT a.voice,p.externalID FROM assignments a JOIN people p ON p.id=a.person
            WHERE a.run=? AND a.voice IS NOT NULL
              AND a.id=(SELECT max(b.id) FROM assignments b WHERE b.run=a.run AND b.voice=a.voice)
            """, arguments: [run.uuidString])
        guard !names.isEmpty else { return ([], 0) }
        let external = Dictionary(try Row.fetchAll(db, sql: "SELECT id,externalID FROM people WHERE meeting=?",
                                                   arguments: [meeting.uuidString]).map { ($0["id"] as String, $0["externalID"] as String?) },
                                  uniquingKeysWith: { a, _ in a })
        let audio = try VoiceRunAudio(db, meeting: meeting, run: run, audioRoot: audioRoot)
        var origins = try String.fetchAll(db, sql: "SELECT DISTINCT origin FROM recordingRanges WHERE meeting=? AND piece='' ORDER BY origin",
                                          arguments: [meeting.uuidString])
        if origins.isEmpty { origins = [meeting.uuidString] }
        var voices: [SignedVoice] = [], unlinked = 0
        for name in names {
            let voice: Int = name["voice"]
            guard let person: String = name["externalID"] else {
                unlinked += 1
                continue
            }
            // A name copied onto a piece where this voice never speaks is no appearance.
            let intervals = audio.intervals(for: voice) { (external[$0] ?? nil) != person }
            guard !intervals.isEmpty else { continue }
            voices.append(SignedVoice(meeting: meeting, run: run, number: number, origins: origins, voice: voice,
                                      person: person, intervals: intervals, parts: audio.parts))
        }
        return (voices, unlinked)
    }

    package struct RejectedVoice: Sendable {
        package let meeting: UUID
        package let run: UUID
        package let voice: Int
        package let intervals: [Span]
        package let parts: [AudioPart]
    }

    /// Rejected remote voices in visible completed non-synthetic runs that still need a fingerprint.
    package static func rejectedVoices(_ db: Database, audioRoot: URL) throws -> [RejectedVoice] {
        let runs = try Row.fetchAll(db, sql: """
            SELECT DISTINCT r.id, r.meeting FROM visibleRuns r
            JOIN meetings m ON m.id=r.meeting
            JOIN voiceRejections vr ON vr.run=r.id
            WHERE m.outcome!='recording' AND r.status='complete'
              AND r.meeting NOT IN (SELECT meeting FROM syntheticVoiceMeetings)
              AND \(Self.activeVoiceRejectionSQL)
            """)
        var result: [RejectedVoice] = []
        for row in runs {
            guard let meeting = UUID(uuidString: row["meeting"]), let run = UUID(uuidString: row["id"])
            else { throw MeetingAudioError.unavailable }
            result.append(contentsOf: try rejectedVoices(in: db, meeting: meeting, run: run, audioRoot: audioRoot))
        }
        return result
    }

    static func rejectedVoices(in db: Database, meeting: UUID, run: UUID, audioRoot: URL) throws -> [RejectedVoice] {
        let voices = try Int.fetchAll(db, sql: """
            SELECT DISTINCT vr.voice FROM voiceRejections vr
            WHERE vr.run=? AND \(Self.activeVoiceRejectionSQL)
            ORDER BY vr.voice
            """, arguments: [run.uuidString])
        guard !voices.isEmpty else { return [] }
        let audio = try VoiceRunAudio(db, meeting: meeting, run: run, audioRoot: audioRoot)
        var result: [RejectedVoice] = []
        for voice in voices {
            let intervals = audio.intervals(for: voice) { _ in true }
            guard !intervals.isEmpty else { continue }
            result.append(RejectedVoice(meeting: meeting, run: run, voice: voice, intervals: intervals, parts: audio.parts))
        }
        return result
    }

    private static func remoteParts(_ db: Database, meeting: UUID, root: URL) throws -> [AudioPart] {
        let folder = root.appending(path: "Meetings").appending(path: meeting.uuidString).appending(path: Channel.remote.rawValue)
        return try Row.fetchAll(db, sql: "SELECT number,startUS,samples,sha256 FROM parts WHERE meeting=? AND channel='remote' ORDER BY startUS",
                                arguments: [meeting.uuidString]).map {
            let number: Int = $0["number"], start: Int64 = $0["startUS"]
            return AudioPart(number: number, startUS: start, sampleCount: $0["samples"],
                             file: folder.appending(path: PartFile.name(.remote, number, start)), sha256: $0["sha256"])
        }
    }

    /// 24 kHz samples recorded inside the spans, read in place. Gaps, mismatched digests, and unreadable parts add nothing.
    package static func remoteSamples(_ parts: [AudioPart], spans: [Span]) -> (samples: [Int16], unreadable: Int) {
        var samples: [Int16] = [], unreadable = 0
        var verified: [URL: Bool] = [:]
        for span in spans {
            guard let from = try? PCMClock.frame(span.startUS), let to = try? PCMClock.frame(span.endUS) else { continue }
            for part in parts {
                guard let first = try? PCMClock.frame(part.startUS) else { continue }
                let lo = max(from, first), hi = min(to, first + Int64(part.sampleCount))
                guard lo < hi else { continue }
                let matches: Bool
                if let cached = verified[part.file] {
                    matches = cached
                } else {
                    let ok = (try? PartFile.inspect(part.file, channel: .remote).sha256) == part.sha256
                    verified[part.file] = ok
                    matches = ok
                }
                guard matches else {
                    unreadable += 1
                    continue
                }
                do { samples += try PartFile.samples(part, offset: Int(lo - first), count: Int(hi - lo)) }
                catch { unreadable += 1 }
            }
        }
        return (samples, unreadable)
    }
}
