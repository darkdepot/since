import Foundation
import GRDB
import WhisprCore

public enum ProcessingStep: Int, CaseIterable, Sendable {
    case prepare, microphone, macAudio, diarization, turns
}
public enum RunStatus: String, Sendable { case queued, running, failed, complete }

public enum RunKind: String, Sendable { case afterStop, trial }
public typealias DiarizationMode = VoiceQualityMode

public struct AnalysisRun: Identifiable, Equatable, Sendable {
    public let key: ReviewKey
    public let step: ProcessingStep?
    public let status: RunStatus
    public let kind: RunKind
    public let mode: DiarizationMode
    public let publication: Int?
    public let baseRunID: UUID?
    public let reprocessingDurationUS: Int64?
    public let echo: String?
    package let rawMicSaved: Bool
    package let canResumeAfterInterruption: Bool
    public var id: UUID { key.runID }
}

extension MeetingDatabase {
    static let versionedRunsSchema = """
        ALTER TABLE runs ADD COLUMN kind TEXT NOT NULL DEFAULT 'afterStop' CHECK(kind IN ('afterStop','trial'));
        ALTER TABLE runs ADD COLUMN mode TEXT NOT NULL DEFAULT 'offline';
        ALTER TABLE runs ADD COLUMN publication INTEGER CHECK(publication > 0);
        ALTER TABLE runs ADD COLUMN baseRun TEXT REFERENCES runs(id);
        ALTER TABLE runs ADD COLUMN reprocessingDurationUS INTEGER CHECK(reprocessingDurationUS >= 0);
        WITH ranked AS (
            SELECT id, row_number() OVER (PARTITION BY meeting ORDER BY rowid) AS number FROM runs
        )
        UPDATE runs SET publication=ranked.number FROM ranked WHERE ranked.id=runs.id;
        CREATE UNIQUE INDEX publishedRuns ON runs(meeting,publication) WHERE publication IS NOT NULL;
        CREATE VIEW visibleRuns AS SELECT r.*, r.rowid AS creationOrder FROM runs r
          WHERE r.publication=(SELECT max(publication) FROM runs WHERE meeting=r.meeting);
        """

    static let analysisSchema = """
        CREATE TABLE runs(id TEXT PRIMARY KEY NOT NULL, meeting TEXT NOT NULL REFERENCES meetings(id),
            stoppedAt REAL NOT NULL, nextStep INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL DEFAULT 'queued');
        CREATE INDEX runsMeeting ON runs(meeting);
        CREATE TABLE attempts(id INTEGER PRIMARY KEY, run TEXT NOT NULL REFERENCES runs(id),
            started REAL NOT NULL, elapsedUS INTEGER, stopToTextUS INTEGER, appRSS INTEGER NOT NULL DEFAULT 0,
            workerRSS INTEGER NOT NULL DEFAULT 0, outcome TEXT);
        CREATE TABLE words(run TEXT NOT NULL REFERENCES runs(id), channel TEXT NOT NULL, ordinal INTEGER NOT NULL,
            text TEXT NOT NULL, startUS INTEGER NOT NULL, endUS INTEGER NOT NULL, PRIMARY KEY(run,channel,ordinal));
        CREATE TABLE activity(run TEXT NOT NULL REFERENCES runs(id), speaker INTEGER NOT NULL, startUS INTEGER NOT NULL, endUS INTEGER NOT NULL);
        CREATE TABLE voiceGroups(run TEXT NOT NULL REFERENCES runs(id), speaker INTEGER NOT NULL, PRIMARY KEY(run,speaker));
        CREATE TABLE turns(run TEXT NOT NULL REFERENCES runs(id), id TEXT NOT NULL, channel TEXT NOT NULL,
            startUS INTEGER NOT NULL, endUS INTEGER NOT NULL, speaker INTEGER, text TEXT NOT NULL, overlap INTEGER NOT NULL,
            PRIMARY KEY(run,id));
        """
}

extension MeetingStore {
    /// One latest run plus older unfinished meetings for the processing screen.
    public func processingRuns() async throws -> [AnalysisRun] {
        try await Self.io {
            try disk.db.read(Self.readRuns)
        }
    }

    public func observeProcessing(_ update: @escaping @Sendable ([AnalysisRun]) async -> Void) async throws {
        do {
            let observation = ValueObservation.tracking(Self.readRuns)
            for try await runs in observation.values(in: disk.db) {
                try Task.checkCancellation()
                await update(runs)
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw MeetingAudioError.unavailable }
    }

    private static func readRuns(_ db: Database) throws -> [AnalysisRun] {
        try Row.fetchAll(db, sql: """
            SELECT * FROM visibleRuns
            WHERE status != 'complete' OR creationOrder=(SELECT max(creationOrder) FROM visibleRuns)
               OR id=(SELECT a.run FROM attempts a JOIN visibleRuns r ON r.id=a.run
                      WHERE a.outcome='complete' ORDER BY a.id DESC LIMIT 1)
            ORDER BY creationOrder DESC
            """).map { try Self.run($0, in: db) }
    }

    /// Also admits recordings made with the earlier catalog schema.
    public func analysisRun(for meeting: UUID) async throws -> AnalysisRun {
        try await Self.io {
            try disk.db.write { db in
                let id = meeting.uuidString
                if let row = try Row.fetchOne(db, sql: "SELECT * FROM visibleRuns WHERE meeting=?", arguments: [id]) {
                    return try Self.run(row, in: db)
                }
                guard let outcome = try String.fetchOne(db, sql: "SELECT outcome FROM meetings WHERE id=?", arguments: [id]),
                      outcome != "recording" else { throw MeetingAudioError.unavailable }
                let key = ReviewKey(meetingID: meeting, runID: UUID())
                try db.execute(sql: "INSERT INTO runs(id,meeting,stoppedAt,mode,publication) VALUES (?,?,?,?,1)",
                               arguments: [key.runID.uuidString, id, Date().timeIntervalSince1970, DiarizationMode.recordingDefault.rawValue])
                return AnalysisRun(key: key, step: .prepare, status: .queued, kind: .afterStop, mode: .recordingDefault,
                                   publication: 1, baseRunID: nil, reprocessingDurationUS: nil, echo: nil, rawMicSaved: false,
                                   canResumeAfterInterruption: false)
            }
        }
    }

    public func createTrial(for meeting: UUID, mode: DiarizationMode,
                            cleanEcho: Bool = false, quietMic: Bool = EchoProcessing.quietMic) async throws -> ReviewKey {
        try await Self.io {
            try disk.db.write { db in
                let key = ReviewKey(meetingID: meeting, runID: UUID())
                let id = key.runID.uuidString
                guard let base = try Row.fetchOne(db, sql: """
                    SELECT r.id,r.echo FROM visibleRuns r JOIN meetings m ON m.id=r.meeting
                    WHERE r.meeting=? AND r.status='complete' AND m.outcome!='recording'
                    """, arguments: [meeting.uuidString]) else { throw MeetingAudioError.unavailable }
                let baseID: String = base["id"]
                let echo: String? = base["echo"]
                let retryEcho = cleanEcho && EchoProcessing.needsMicrophoneCleanup(echo, quietMic: quietMic)
                let first: ProcessingStep = retryEcho ? .microphone : .diarization
                try db.execute(sql: """
                    INSERT INTO runs(id,meeting,stoppedAt,kind,mode,baseRun,nextStep,rawMicSaved,echo)
                    VALUES (?,?,0,'trial',?,?,?,1,?)
                    """, arguments: [id, meeting.uuidString, mode.rawValue, baseID, first.rawValue, retryEcho ? nil : echo])
                try db.execute(sql: """
                    INSERT INTO words(run,channel,ordinal,text,startUS,endUS)
                    SELECT ?,channel,ordinal,text,startUS,endUS FROM words
                    WHERE run=? AND (? OR channel IN ('mic','remote'))
                    """, arguments: [id, baseID, !retryEcho])
                if !retryEcho {
                    try db.execute(sql: """
                        INSERT INTO echoParts(run,startUS,leadUS,measured)
                        SELECT ?,startUS,leadUS,measured FROM echoParts WHERE run=?
                        """, arguments: [id, baseID])
                }
                try MeetingDatabase.inheritCutRows(db, from: baseID, to: id)
                return key
            }
        }
    }

    public func analysisRun(_ key: ReviewKey) async throws -> AnalysisRun {
        try await Self.io {
            try disk.db.read { db in
                guard let row = try Row.fetchOne(db, sql: "SELECT * FROM runs WHERE id=? AND meeting=?",
                                                 arguments: [key.runID.uuidString, key.meetingID.uuidString])
                else { throw MeetingAudioError.missingMeeting }
                return try Self.run(row, in: db)
            }
        }
    }

    /// A later published trial can hide the original recording run in visibleRuns.
    public func firstRecordingStop(for meeting: UUID) async throws -> Date? {
        try await Self.io {
            try disk.db.read { db in
                try Double.fetchOne(db, sql: """
                    SELECT stoppedAt FROM runs
                    WHERE meeting=? AND kind='afterStop' AND stoppedAt>0
                    ORDER BY rowid LIMIT 1
                    """, arguments: [meeting.uuidString]).map(Date.init(timeIntervalSince1970:))
            }
        }
    }

    /// The first attempt includes queue wait, so this is only an upper bound.
    package func stopToQueueUpperBoundUS(for meeting: UUID) async throws -> Int64? {
        try await Self.io {
            try disk.db.read { db in
                try Int64.fetchOne(db, sql: """
                    SELECT CAST((a.started-r.stoppedAt)*1000000 AS INTEGER)
                    FROM runs r JOIN attempts a ON a.run=r.id
                    WHERE r.meeting=? AND r.kind='afterStop' AND r.publication=1
                    AND r.stoppedAt>0 AND a.started>=r.stoppedAt
                    AND a.id=(SELECT min(id) FROM attempts WHERE run=r.id)
                    """, arguments: [meeting.uuidString])
            }
        }
    }

    public func closedMeetingIDs(excludingSynthetic: Bool = false) async throws -> [UUID] {
        let filter = excludingSynthetic ? " AND id NOT IN (SELECT meeting FROM syntheticVoiceMeetings)" : ""
        return try await Self.io { try disk.ids("outcome != 'recording'" + filter) }
    }

    static func run(_ row: Row, in db: Database) throws -> AnalysisRun {
        guard let meeting = UUID(uuidString: row["meeting"]), let id = UUID(uuidString: row["id"]),
              let status = RunStatus(rawValue: row["status"]), let kind = RunKind(rawValue: row["kind"]),
              let mode = DiarizationMode(rawValue: row["mode"]) else { throw MeetingAudioError.unavailable }
        // Allow one automatic restart. A second consecutive crash must leave the catalog usable.
        var canResume = false
        if status == .failed && kind == .afterStop {
            let recent = try String.fetchAll(db, sql: """
                SELECT COALESCE(outcome, '') FROM attempts WHERE run=? ORDER BY id DESC LIMIT 2
                """, arguments: [id.uuidString])
            canResume = recent.prefix { $0 == "interrupted" }.count == 1
        }
        return AnalysisRun(key: ReviewKey(meetingID: meeting, runID: id), step: ProcessingStep(rawValue: row["nextStep"]),
                           status: status, kind: kind, mode: mode, publication: row["publication"],
                           baseRunID: (row["baseRun"] as String?).flatMap(UUID.init(uuidString:)),
                           reprocessingDurationUS: row["reprocessingDurationUS"], echo: row["echo"], rawMicSaved: row["rawMicSaved"],
                           canResumeAfterInterruption: canResume)
    }
}

extension MeetingStore {
    /// Owned by the catalog lease. Recovery removes any interrupted run's temporary WAVs.
    package func analysisScratch(_ key: ReviewKey) async throws -> URL {
        try await Self.io {
            let path = disk.root.appending(path: "AnalysisScratch").appending(path: key.runID.uuidString)
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            return path
        }
    }
}
