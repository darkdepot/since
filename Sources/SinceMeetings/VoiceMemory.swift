import CryptoKit
import Foundation
import GRDB
import WhisprCore

/// Stored voice fingerprints and per-person voice memory assembly.
public enum VoiceMemory {
    public static let modelVersion = "wespeaker_v2:\(ModelCatalog.voiceEmbedding.sourceRevision)"

    package static func inputHash(intervals: [Span], parts: [AudioPart]) -> String {
        var digest = SHA256()
        digest.update(data: Data("v1\n".utf8))
        for span in intervals {
            digest.update(data: Data("\(span.startUS):\(span.endUS)\n".utf8))
        }
        digest.update(data: Data("--\n".utf8))
        let sortedParts = parts.sorted { ($0.startUS, $0.number) < ($1.startUS, $1.number) }
        for part in sortedParts {
            guard let partStart = try? PCMClock.frame(part.startUS) else { continue }
            let partEnd = partStart + Int64(part.sampleCount)
            let overlaps = intervals.contains { span in
                guard let from = try? PCMClock.frame(span.startUS), let to = try? PCMClock.frame(span.endUS) else {
                    return false
                }
                return max(from, partStart) < min(to, partEnd)
            }
            if overlaps {
                digest.update(data: Data("\(part.startUS):\(part.sampleCount):\(part.sha256)\n".utf8))
            }
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    package static func encodeVector(_ vector: [Float]) -> Data {
        var data = Data(capacity: vector.count * MemoryLayout<UInt32>.size)
        for value in vector {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data
    }

    package static func decodeVector(_ data: Data) -> [Float]? {
        let stride = MemoryLayout<UInt32>.size
        guard !data.isEmpty, data.count % stride == 0 else { return nil }
        let count = data.count / stride
        var result: [Float] = []
        result.reserveCapacity(count)
        let ok = data.withUnsafeBytes { raw -> Bool in
            for i in 0..<count {
                let bits = raw.loadUnaligned(fromByteOffset: i * stride, as: UInt32.self)
                let value = Float(bitPattern: UInt32(littleEndian: bits))
                guard value.isFinite else { return false }
                result.append(value)
            }
            return true
        }
        return ok ? result : nil
    }
}

package struct VoiceFingerprintKey: Hashable, Sendable {
    package let run: UUID
    package let voice: Int
}

package struct VoiceFingerprintWork: Sendable {
    package let key: VoiceFingerprintKey
    package let meeting: UUID
    package let inputHash: String
    package let intervals: [Span]
    package let parts: [AudioPart]
    package let packedAudio: PackedAudio?
}

package struct StoredVoiceFingerprint: Equatable, Sendable {
    package let run: UUID
    package let voice: Int
    package let modelVersion: String
    package let inputHash: String
    package let mixed: Bool
    package let vector: [Float]
}

extension MeetingStore {
    /// True when any live recording (excluding unreadable recoveries skipped on open) is active.
    package func hasActiveRecording() async throws -> Bool {
        try await Self.io {
            try disk.db.read { db in try Self.hasActiveRecording(db, skipped: disk.skippedOnOpen.withLock { $0 }) }
        }
    }

    private static func hasActiveRecording(_ db: Database, skipped: Set<UUID>) throws -> Bool {
        let active = try String.fetchAll(db, sql: "SELECT id FROM meetings WHERE outcome='recording'")
        return active.contains { id in
            guard let uuid = UUID(uuidString: id) else { return true }
            return !skipped.contains(uuid)
        }
    }

    /// Computes expected `inputHash` for every eligible signed or actively rejected voice in a
    /// completed, non-synthetic visible run using SQLite rows only (never reads audio files, U10).
    /// When `excludingRemoteParts` is non-empty, computes the hash over the surviving remote parts
    /// (matching what a peer receives after unreadable-part gap projection).
    package static func desiredFingerprintInputHashes(
        in db: Database,
        meeting: UUID,
        run: UUID,
        audioRoot: URL,
        excludingRemoteParts: Set<Int> = []
    ) throws -> [Int: String] {
        guard try Int.fetchOne(db, sql: "SELECT 1 FROM syntheticVoiceMeetings WHERE meeting=?",
                               arguments: [meeting.uuidString]) == nil else {
            return [:]
        }
        guard let row = try Row.fetchOne(db, sql: """
            SELECT r.id, n.number FROM visibleRuns r
            JOIN meetings m ON m.id = r.meeting
            JOIN meetingNumbers n ON n.meeting = r.meeting
            WHERE r.id = ? AND r.meeting = ? AND m.outcome != 'recording' AND r.status = 'complete'
            """, arguments: [run.uuidString, meeting.uuidString]) else {
            return [:]
        }
        func filteredParts(_ parts: [AudioPart]) -> [AudioPart] {
            excludingRemoteParts.isEmpty ? parts : parts.filter { !excludingRemoteParts.contains($0.number) }
        }
        var desired: [Int: String] = [:]
        let signed = try Self.signedVoices(in: db, meeting: meeting, run: run,
                                           number: row["number"], audioRoot: audioRoot).voices
        for voice in signed where !VoiceChunks.fingerprint(voice.intervals).isEmpty {
            desired[voice.voice] = VoiceMemory.inputHash(intervals: voice.intervals, parts: filteredParts(voice.parts))
        }
        for voice in try Self.rejectedVoices(in: db, meeting: meeting, run: run, audioRoot: audioRoot)
            where !VoiceChunks.fingerprint(voice.intervals).isEmpty {
            guard desired[voice.voice] == nil else { continue }
            desired[voice.voice] = VoiceMemory.inputHash(intervals: voice.intervals, parts: filteredParts(voice.parts))
        }
        return desired
    }

    /// Prunes stale/orphaned fingerprints and returns the voices whose fingerprints need computing.
    package func voiceFingerprintPlan(excluding: Set<UUID> = [],
                                      modelVersion: String = VoiceMemory.modelVersion) async throws -> [VoiceFingerprintWork] {
        try await Self.io {
            let (work, pruned) = try disk.db.write { db -> ([VoiceFingerprintWork], Bool) in
                let synthetic = Set(try String.fetchAll(db, sql: "SELECT meeting FROM syntheticVoiceMeetings")
                    .compactMap(UUID.init(uuidString:)))
                // Defer meetings with an unfinished split/trim/restore/merge until WAV folders finish swapping.
                let editing = Set(try String.fetchAll(db, sql: """
                    SELECT source FROM splitJournal WHERE kind!='expire'
                    UNION
                    SELECT target FROM splitJournal WHERE kind!='expire'
                    """).compactMap(UUID.init(uuidString:)))
                let deferred = excluding.subtracting(synthetic).union(editing)
                let signed = try Self.signedVoices(db, audioRoot: disk.root).voices
                var desired: [VoiceFingerprintKey: VoiceFingerprintWork] = [:]
                for voice in signed where !VoiceChunks.fingerprint(voice.intervals).isEmpty {
                    let key = VoiceFingerprintKey(run: voice.run, voice: voice.voice)
                    let hash = VoiceMemory.inputHash(intervals: voice.intervals, parts: voice.parts)
                    desired[key] = VoiceFingerprintWork(key: key, meeting: voice.meeting, inputHash: hash,
                                                        intervals: voice.intervals, parts: voice.parts,
                                                        packedAudio: voice.packedAudio)
                }
                for voice in try Self.rejectedVoices(db, audioRoot: disk.root)
                    where !VoiceChunks.fingerprint(voice.intervals).isEmpty {
                    let key = VoiceFingerprintKey(run: voice.run, voice: voice.voice)
                    guard desired[key] == nil else { continue }
                    let hash = VoiceMemory.inputHash(intervals: voice.intervals, parts: voice.parts)
                    desired[key] = VoiceFingerprintWork(key: key, meeting: voice.meeting, inputHash: hash,
                                                        intervals: voice.intervals, parts: voice.parts,
                                                        packedAudio: voice.packedAudio)
                }
                let rows = try Row.fetchAll(db, sql: """
                    SELECT vf.run, vf.voice, vf.modelVersion, vf.inputHash, r.meeting
                    FROM voiceFingerprints vf
                    JOIN runs r ON r.id = vf.run
                    """)
                var upToDate = Set<VoiceFingerprintKey>()
                var pruned = false
                for row in rows {
                    guard let run = UUID(uuidString: row["run"]), let meeting = UUID(uuidString: row["meeting"]) else { continue }
                    let voice: Int = row["voice"]
                    let key = VoiceFingerprintKey(run: run, voice: voice)
                    if deferred.contains(meeting) {
                        upToDate.insert(key)
                        continue
                    }
                    if let target = desired[key],
                       row["modelVersion"] as String == modelVersion,
                       row["inputHash"] as String == target.inputHash {
                        upToDate.insert(key)
                    } else {
                        try db.execute(sql: "DELETE FROM voiceFingerprints WHERE run=? AND voice=?",
                                       arguments: [run.uuidString, voice])
                        if db.changesCount > 0 { pruned = true }
                    }
                }
                let missing = desired.values
                    .filter { !deferred.contains($0.meeting) && !upToDate.contains($0.key) }
                    .sorted { ($0.meeting.uuidString, $0.key.voice) < ($1.meeting.uuidString, $1.key.voice) }
                return (missing, pruned)
            }
            if pruned {
                try disk.db.writeWithoutTransaction { db in _ = try db.checkpoint(.truncate) }
            }
            return work
        }
    }

    /// Saves a computed fingerprint only if the voice is still current, visible, non-synthetic, and not editing.
    /// Background passes yield to active recordings (`yieldToRecording == true`); inline naming before `.turns` does not.
    @discardableResult
    package func saveVoiceFingerprint(_ work: VoiceFingerprintWork,
                                      modelVersion: String = VoiceMemory.modelVersion,
                                      mixed: Bool,
                                      vector: [Float],
                                      yieldToRecording: Bool = true) async throws -> Bool {
        try await Self.io {
            try disk.db.write { db in
                if yieldToRecording {
                    guard try !Self.hasActiveRecording(db, skipped: disk.skippedOnOpen.withLock { $0 }) else { return false }
                }
                guard try !MeetingDatabase.hasConflictingJournal(db, meetings: [work.meeting.uuidString]) else { return false }
                guard let row = try Row.fetchOne(db, sql: """
                    SELECT r.id, n.number FROM visibleRuns r
                    JOIN meetings m ON m.id = r.meeting
                    JOIN meetingNumbers n ON n.meeting = r.meeting
                    WHERE r.id = ? AND r.meeting = ? AND m.outcome != 'recording' AND r.status = 'complete'
                      AND r.meeting NOT IN (SELECT meeting FROM syntheticVoiceMeetings)
                    """, arguments: [work.key.run.uuidString, work.meeting.uuidString]) else { return false }
                let signed = try Self.signedVoices(in: db, meeting: work.meeting, run: work.key.run,
                                                   number: row["number"], audioRoot: disk.root).voices
                let target: (intervals: [Span], parts: [AudioPart])?
                if let current = signed.first(where: { $0.voice == work.key.voice }) {
                    target = (current.intervals, current.parts)
                } else if let rejected = try Self.rejectedVoices(in: db, meeting: work.meeting, run: work.key.run,
                                                                 audioRoot: disk.root).first(where: { $0.voice == work.key.voice }) {
                    target = (rejected.intervals, rejected.parts)
                } else {
                    target = nil
                }
                guard let target,
                      !VoiceChunks.fingerprint(target.intervals).isEmpty,
                      VoiceMemory.inputHash(intervals: target.intervals, parts: target.parts) == work.inputHash
                else { return false }
                try db.execute(sql: """
                    INSERT OR REPLACE INTO voiceFingerprints(run, voice, modelVersion, inputHash, mixed, vector)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """, arguments: [work.key.run.uuidString, work.key.voice, modelVersion, work.inputHash,
                                     mixed ? 1 : 0, VoiceMemory.encodeVector(vector)])
                return true
            }
        }
    }

    /// Per-person unit voice memory assembled from stored fingerprints and current owner signatures.
    /// Voices of one person within a single meeting are averaged first so every meeting weighs equally.
    public func voiceMemory(modelVersion: String = VoiceMemory.modelVersion) async throws -> [String: [Float]] {
        try await Self.io {
            try disk.db.read { db in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT r.meeting, p.externalID, vf.vector
                    FROM visibleRuns r
                    JOIN meetings m ON m.id = r.meeting
                    JOIN voiceFingerprints vf ON vf.run = r.id
                    JOIN assignments a ON a.run = r.id AND a.voice = vf.voice
                      AND a.id = (SELECT max(b.id) FROM assignments b WHERE b.run = r.id AND b.voice = vf.voice)
                    JOIN people p ON p.id = a.person
                    WHERE m.outcome != 'recording'
                      AND r.status = 'complete'
                      AND r.meeting NOT IN (SELECT meeting FROM syntheticVoiceMeetings)
                      AND vf.modelVersion = ?
                      AND vf.mixed = 0
                      AND p.externalID IS NOT NULL
                    ORDER BY r.meeting, vf.voice
                    """, arguments: [modelVersion])
                var perMeeting: [String: [String: [[Float]]]] = [:]
                for row in rows {
                    guard let person: String = row["externalID"],
                          let meeting: String = row["meeting"],
                          let data: Data = row["vector"],
                          let vector = VoiceMemory.decodeVector(data) else { continue }
                    perMeeting[person, default: [:]][meeting, default: []].append(vector)
                }
                var memory: [String: [Float]] = [:]
                for (person, meetings) in perMeeting {
                    let meetingVectors = meetings.keys.sorted().compactMap { meeting in
                        VoiceMatching.mean(meetings[meeting] ?? [])
                    }
                    if let combined = VoiceMatching.mean(meetingVectors) {
                        memory[person] = combined
                    }
                }
                return memory
            }
        }
    }

    /// Stored fingerprints of voices rejected as "Not <person>", keyed by person externalID.
    /// Rejected voices never teach `voiceMemory` and only suppress false matches to the rejected person.
    public func voiceRejections(modelVersion: String = VoiceMemory.modelVersion) async throws -> [String: [[Float]]] {
        try await Self.io {
            try disk.db.read { db in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT vr.externalID, vf.vector
                    FROM visibleRuns r
                    JOIN meetings m ON m.id = r.meeting
                    JOIN voiceRejections vr ON vr.run = r.id
                    JOIN voiceFingerprints vf ON vf.run = r.id AND vf.voice = vr.voice
                    WHERE m.outcome != 'recording'
                      AND r.status = 'complete'
                      AND r.meeting NOT IN (SELECT meeting FROM syntheticVoiceMeetings)
                      AND vf.modelVersion = ?
                      AND vf.mixed = 0
                      AND \(Self.activeVoiceRejectionSQL)
                    ORDER BY r.meeting, vr.voice, vr.id
                    """, arguments: [modelVersion])
                var result: [String: [[Float]]] = [:]
                for row in rows {
                    guard let person: String = row["externalID"],
                          let data: Data = row["vector"],
                          let vector = VoiceMemory.decodeVector(data) else { continue }
                    result[person, default: []].append(vector)
                }
                return result
            }
        }
    }

    package func storedVoiceFingerprints() async throws -> [StoredVoiceFingerprint] {
        try await Self.io {
            try disk.db.read { db in
                try Row.fetchAll(db, sql: "SELECT * FROM voiceFingerprints ORDER BY run, voice").compactMap { row in
                    guard let run = UUID(uuidString: row["run"]),
                          let data: Data = row["vector"],
                          let vector = VoiceMemory.decodeVector(data) else { return nil }
                    return StoredVoiceFingerprint(run: run, voice: row["voice"], modelVersion: row["modelVersion"],
                                                  inputHash: row["inputHash"], mixed: row["mixed"], vector: vector)
                }
            }
        }
    }

    /// Fires whenever any table that feeds voice memory changes (excludes `voiceFingerprints` itself).
    package func observeVoiceMemoryInputs(_ update: @escaping @Sendable () async -> Void) async throws {
        do {
            let observation = ValueObservation.tracking(Self.touchVoiceMemoryInputs)
            for try await _ in observation.values(in: disk.db) {
                try Task.checkCancellation()
                await update()
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw MeetingAudioError.unavailable }
    }

    private static func touchVoiceMemoryInputs(_ db: Database) throws -> Int {
        for table in ["assignments", "people", "runs", "meetings", "syntheticVoiceMeetings", "activity", "parts", "packedAudio", "recordingRanges", "splitJournal", "voiceRejections"] {
            _ = try Int.fetchOne(db, sql: "SELECT 1 FROM \(table) LIMIT 1")
        }
        return 0
    }
}
