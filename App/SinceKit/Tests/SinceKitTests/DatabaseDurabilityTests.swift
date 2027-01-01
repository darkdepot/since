import XCTest
import GRDB
@testable import SinceKit

final class DatabaseDurabilityTests: XCTestCase {
    func testFileWriterUsesFullDiskSyncInWALAfterOpeningAndReopening() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Since-durability-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("since.sqlite")

        for opening in 0..<2 {
            let database = try AppDatabase(url: url)
            try database.writer.writeWithoutTransaction { db in
                XCTAssertFalse(db.isInsideTransaction)
                XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA synchronous"), 2, "Opening \(opening): FULL must survive GRDB's WAL setup")
                XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA fullfsync"), 1, "Opening \(opening): macOS must also flush the drive cache")
                XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA journal_mode"), "wal")
            }
            if opening == 0 {
                try database.writer.write { db in
                    try db.execute(sql: "INSERT INTO noteTitles (id, title) VALUES (?, ?)", arguments: [UUID().uuidString, "Committed title"])
                }
            } else {
                XCTAssertEqual(try database.writer.read { try String.fetchOne($0, sql: "SELECT title FROM noteTitles") }, "Committed title")
            }
            try database.writer.close()
        }
    }

    func testMemoryAndReadOnlyConnectionsKeepTheirExistingConfiguration() throws {
        let memory = try AppDatabase(url: nil)
        let reference = try DatabaseQueue()
        let defaults = try reference.writeWithoutTransaction { db in
            (try Int.fetchOne(db, sql: "PRAGMA synchronous"), try Int.fetchOne(db, sql: "PRAGMA fullfsync"))
        }
        try memory.writer.writeWithoutTransaction { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA journal_mode"), "memory")
            XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA synchronous"), defaults.0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA fullfsync"), defaults.1)
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Since-readonly-durability-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("since.sqlite")
        let writable = try AppDatabase(url: url)
        let readOnly = try AppDatabase(readOnlyAt: url)
        try readOnly.writer.writeWithoutTransaction { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA fullfsync"), 0, "Durability is configured only on the application's writable pool")
            XCTAssertThrowsError(try db.execute(sql: "INSERT INTO noteTitles (id, title) VALUES ('readonly', 'Rejected')"))
        }
        try readOnly.writer.close()
        try writable.writer.close()
    }
}
