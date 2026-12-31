import Foundation
import GRDB
import SinceCore

/// Local owner commands use a separate SQLite connection. They do not acquire the
/// recording lease, run recovery or inspect transcript, people or audio content.
public struct ReviewMetrics: Sendable {
    private let catalog: URL

    public init(in directory: EngineDirectory) {
        catalog = directory.root.appending(path: EngineDirectory.databaseFileName)
    }

    private func connection(readOnly: Bool) throws -> DatabaseQueue {
        guard FileManager.default.fileExists(atPath: catalog.path) else { throw MeetingAudioError.missingMeeting }
        var config = Configuration()
        config.readonly = readOnly
        config.busyMode = .timeout(3)
        return try DatabaseQueue(path: catalog.path, configuration: config)
    }

    public func recordWrongAuthors(_ count: Int, meetingNumber: Int) async throws {
        guard count >= 0, meetingNumber > 0 else { throw MeetingAudioError.invalidRange }
        try await MeetingStore.io {
            try connection(readOnly: false).write { db in
                try db.execute(sql: "UPDATE meetingNumbers SET wrongAuthors=? WHERE number=?", arguments: [count, meetingNumber])
                guard db.changesCount == 1 else { throw MeetingAudioError.missingMeeting }
            }
        }
    }

    // Recording and review durations use seconds. Ratios are weighted by recording duration.
    // Both queries use meetingNumbers aliased as n.
    static let durationSQL = """
            max(COALESCE((SELECT max(confirmed) FROM tracks WHERE meeting=n.meeting),0),
                COALESCE((SELECT max(endUS) FROM gaps WHERE meeting=n.meeting),0))
            """
    static let editsSQL = """
            (SELECT count(*) FROM reviewEvents e JOIN runs r ON e.run=r.id
              WHERE r.meeting=n.meeting AND r.publication IS NOT NULL AND e.kind IN ('group','turn','undo'))
            """

    private static let rows = """
        WITH selected AS (SELECT * FROM meetingNumbers WHERE meeting IN (SELECT id FROM meetings WHERE outcome!='recording')),
        processingRuns AS (SELECT * FROM runs r WHERE kind='afterStop' AND publication=(
            SELECT max(publication) FROM runs WHERE meeting=r.meeting AND kind='afterStop')),
        metrics AS (
          SELECT n.number, n.wrongAuthors,
            \(durationSQL)/1000000.0 AS seconds,
            (SELECT stopToTextUS/1000000.0 FROM attempts a JOIN processingRuns r ON a.run=r.id
              WHERE r.meeting=n.meeting AND a.outcome='complete' ORDER BY a.id DESC LIMIT 1) AS latency,
            (SELECT max(appRSS) FROM attempts a JOIN processingRuns r ON a.run=r.id WHERE r.meeting=n.meeting) AS appPeak,
            (SELECT max(workerRSS) FROM attempts a JOIN processingRuns r ON a.run=r.id WHERE r.meeting=n.meeting) AS workerPeak,
            (SELECT sum(max(0,c.instant-o.instant)) FROM reviewEvents o JOIN reviewEvents c USING(session)
              JOIN runs r ON o.run=r.id WHERE r.meeting=n.meeting AND r.publication IS NOT NULL
                AND o.kind='opened' AND c.kind='closed') AS review,
            \(editsSQL) AS edits,
            (SELECT count(*) FROM gaps WHERE meeting=n.meeting AND kind='loss') AS losses,
            (SELECT count(*) FROM tracks WHERE meeting=n.meeting AND unknownTail=1) AS unknownTails,
            (SELECT count(*) FROM gaps WHERE meeting=n.meeting AND kind!='loss') AS gaps
          FROM selected n
        )
        """

    /// Inventory only. Never open the writer or recover interrupted recordings here.
    package func meetingList() async throws -> [(number: Int, date: Date?, seconds: Int64)] {
        try await MeetingStore.io {
            let folder = catalog.deletingLastPathComponent().appending(path: "Meetings")
            return try connection(readOnly: true).read { db in
                try Row.fetchAll(db, sql: """
                    SELECT n.number, n.meeting, \(Self.durationSQL) AS duration
                    FROM meetingNumbers n JOIN meetings m ON m.id=n.meeting ORDER BY n.number
                    """).map { row in
                    guard let id = UUID(uuidString: row["meeting"]) else { throw MeetingAudioError.unavailable }
                    let parts = try Row.fetchAll(db, sql: "SELECT channel,number,startUS FROM parts WHERE meeting=?",
                                                 arguments: [id.uuidString])
                    let first = parts.compactMap { part -> Date? in
                        guard let channel = Channel(rawValue: part["channel"]) else { return nil }
                        let name = PartFile.name(channel, part["number"], part["startUS"])
                        let file = folder.appending(path: id.uuidString).appending(path: channel.rawValue).appending(path: name)
                        return try? file.resourceValues(forKeys: [.creationDateKey]).creationDate
                    }.min()
                    return (row["number"], first, (row["duration"] as Int64) / 1_000_000)
                }
            }
        }
    }

    public func ownerRows() async throws -> [[Double]] {
        try await MeetingStore.io {
            try connection(readOnly: true).read { db in
                try Self.numbers(db, sql: Self.rows + """
                     SELECT number,seconds,latency,appPeak,workerPeak,review*3600/seconds,
                        edits*3600.0/seconds,wrongAuthors*3600.0/seconds,losses,unknownTails,gaps
                     FROM metrics ORDER BY number
                    """)
            }
        }
    }

    public func summary(meetings numbers: [Int]) async throws -> [Double] {
        let selected = Set(numbers)
        guard selected.count >= 2, selected.count == numbers.count, selected.allSatisfy({ $0 > 0 })
        else { throw MeetingAudioError.invalidRange }
        return try await MeetingStore.io {
            try connection(readOnly: true).read { db in
                let marks = Array(repeating: "?", count: selected.count).joined(separator: ",")
                let sql = Self.rows + """
                     SELECT count(*),sum(seconds),
                        CASE WHEN count(latency)>=2 THEN avg(latency) END,
                        CASE WHEN count(appPeak)>=2 THEN max(appPeak) END,
                        CASE WHEN count(workerPeak)>=2 THEN max(workerPeak) END,
                        CASE WHEN count(review)>=2 THEN sum(review)*3600/sum(CASE WHEN review IS NOT NULL THEN seconds END) END,
                        sum(edits)*3600.0/sum(seconds),
                        CASE WHEN count(wrongAuthors)>=2 THEN sum(wrongAuthors)*3600.0/sum(CASE WHEN wrongAuthors IS NOT NULL THEN seconds END) END,
                        sum(losses),sum(unknownTails),sum(gaps),count(latency),count(review),count(wrongAuthors)
                     FROM metrics WHERE number IN (\(marks))
                    """
                let rows = try Self.numbers(db, sql: sql, arguments: StatementArguments(selected.sorted()))
                guard let row = rows.first, row.first == Double(selected.count) else { throw MeetingAudioError.missingMeeting }
                return row
            }
        }
    }

    private static func numbers(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> [[Double]] {
        try Row.fetchAll(db, sql: sql, arguments: arguments).map { row in
            (0..<row.count).map { (row[$0] as Double?) ?? -1 }
        }
    }
}
