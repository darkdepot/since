import XCTest
import GRDB
@testable import SinceKit

final class AgentReadTests: XCTestCase {
    func testMissingDatabaseGivesActionWithoutCreatingAnything() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(try AppDatabase(readOnlyAt: root.appendingPathComponent("since.sqlite"))) {
            XCTAssertTrue($0.localizedDescription.contains("Open Since"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
}

extension AgentReadTests {
    func testCompatibleFileIsReadOnlyAndDoesNotChangeStorage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("since.sqlite")
        let id = try seedFile(url)
        let before = try storage(root)
        do {
            let reader = try AppDatabase(readOnlyAt: url)
            XCTAssertFalse(reader.wasCreated)
            XCTAssertEqual(try reader.note(id)?.transcript, "Сохранённый текст")
            XCTAssertEqual(try reader.search("сохран").count, 1)
            XCTAssertEqual(try reader.writer.read { try Int.fetchOne($0, sql: "PRAGMA busy_timeout") }, 5000)
            XCTAssertThrowsError(try reader.rename(id, to: "Forbidden"))
            XCTAssertThrowsError(try reader.writer.write { try $0.execute(sql: "INSERT INTO notes(id) VALUES ('forbidden')") })
            XCTAssertEqual(try reader.note(id)?.title, "Original")
        }
        try assertUnchangedData(before, at: root)
    }

    func testOldUnknownAndUnversionedSchemasGiveActionsWithoutMigration() throws {
        for version in ["old", "new", "unversioned"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("since.sqlite")
            _ = try seedFile(url)
            do {
                let db = try DatabaseQueue(path: url.path)
                try db.write {
                    if version == "old" { try $0.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='v4-note-titles'") }
                    if version == "new" { try $0.execute(sql: "INSERT INTO grdb_migrations VALUES ('future-migration')") }
                    if version == "unversioned" { try $0.execute(sql: "DROP TABLE grdb_migrations") }
                }
            }
            let before = try storage(root)
            XCTAssertThrowsError(try AppDatabase(readOnlyAt: url)) {
                XCTAssertTrue($0.localizedDescription.contains(version == "new" ? "Update the helper" : "Open Since"))
            }
            try assertUnchangedData(before, at: root)
        }
    }

    func testClosedAppWithoutSidecarsCanBeReadThenAppCanWrite() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("since.sqlite")
        let app = try AppDatabase(url: url)
        let note = try XCTUnwrap(app.save(recording: syntheticRecord("closed", "2026-11-03T08:00:00"), transcript: "Текст закрытого Since"))
        try app.writer.writeWithoutTransaction { try $0.checkpoint(.truncate) }
        try app.writer.close()
        // No open connections: these empty coordination files can safely be removed.
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: url.path + suffix)
            if FileManager.default.fileExists(atPath: sidecar.path) { try FileManager.default.removeItem(at: sidecar) }
        }
        let before = try storage(root)
        XCTAssertEqual(Set(before.keys), ["since.sqlite"])
        let server = MCPServer(url: url)
        for name in ["list_meetings", "get_meeting", "get_transcript"] {
            let args: [String: Any] = name == "list_meetings" ? [:] : ["meeting": note.id.uuidString]
            let result = try server.call(name, args)
            if name == "get_transcript" { XCTAssertEqual(result["text"] as? String, note.transcript) }
        }
        try assertUnchangedData(before, at: root)
        let reopenedApp = try AppDatabase(url: url)
        try reopenedApp.rename(note.id, to: "After helper")
        XCTAssertEqual(try reopenedApp.note(note.id)?.title, "After helper")
    }

    func testSurvivingWALWithoutSHMReadsCommittedTextWithoutChangingData() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source/since.sqlite")
        let app = try AppDatabase(url: source)
        let note = try XCTUnwrap(app.save(recording: syntheticRecord("surviving", "2026-11-03T08:00:00"), transcript: "Before WAL"))
        try app.writer.writeWithoutTransaction { try $0.checkpoint(.truncate) }
        try app.writer.write { try $0.execute(sql: "UPDATE notes SET transcript='Текст только в WAL' WHERE id=?", arguments: [note.id.uuidString]) }
        let copy = root.appendingPathComponent("copy")
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        // App is idle while copying main + WAL; the copy has no live writer or SHM.
        let url = copy.appendingPathComponent("since.sqlite")
        for suffix in ["", "-wal"] {
            try FileManager.default.copyItem(atPath: source.path + suffix, toPath: url.path + suffix)
        }
        let before = try storage(copy)
        XCTAssertEqual(Set(before.keys), ["since.sqlite", "since.sqlite-wal"])
        XCTAssertGreaterThan(try XCTUnwrap(before["since.sqlite-wal"]).count, 0)
        do {
            let reader = try AppDatabase(readOnlyAt: url)
            XCTAssertEqual(try reader.note(note.id)?.transcript, "Текст только в WAL")
            XCTAssertEqual(try reader.search("текст").count, 1)
        }
        try assertUnchangedData(before, at: copy)
    }

    func testTwentyFiveReadsDuringConcurrentWALWrites() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("since.sqlite")
        let writer = try AppDatabase(url: url)
        let note = try XCTUnwrap(writer.save(recording: syntheticRecord("wal", "2026-11-03T08:00:00"), transcript: "Встречи"))
        let reader = try AppDatabase(readOnlyAt: url)
        let committed = DispatchSemaphore(value: 0), read = DispatchSemaphore(value: 0)
        let finished = expectation(description: "concurrent WAL writer")
        DispatchQueue.global().async {
            defer { finished.fulfill() }
            do {
                for i in 0..<25 {
                    try writer.writer.write { try $0.execute(sql: "UPDATE notes SET title=?", arguments: ["Update \(i)"]) }
                    committed.signal()
                    guard read.wait(timeout: .now() + 10) == .success else { throw CardReadError.invalid("Test reader did not finish") }
                }
            } catch { XCTFail("WAL writer failed: \(error)") }
        }
        for i in 0..<25 {
            XCTAssertEqual(committed.wait(timeout: .now() + 10), .success)
            XCTAssertEqual(try reader.note(note.id)?.transcript, "Встречи")
            XCTAssertEqual(try reader.note(note.id)?.title, "Update \(i)")
            XCTAssertEqual(try reader.search("встреч*").count, 1)
            XCTAssertEqual(try reader.meetingSnapshot().notes.count, 1)
            read.signal()
        }
        wait(for: [finished], timeout: 10)
        // Keeping the helper open must not pin a snapshot and prevent a writer checkpoint.
        try writer.writer.writeWithoutTransaction { try $0.checkpoint(.truncate) }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: url.path + "-wal")).count, 0)
        XCTAssertEqual(try reader.note(note.id)?.title, "Update 24")
    }

    private func seedFile(_ url: URL) throws -> UUID {
        let db = try AppDatabase(url: url)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("read", "2026-11-03T08:00:00", title: "Original"), transcript: "Сохранённый текст"))
        return note.id
    }
    private func storage(_ root: URL) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }
    private func assertUnchangedData(_ before: [String: Data], at root: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let after = try storage(root)
        XCTAssertEqual(after["since.sqlite"], before["since.sqlite"], "Main database changed", file: file, line: line)
        if let wal = before["since.sqlite-wal"] {
            XCTAssertEqual(after["since.sqlite-wal"], wal, "Existing WAL changed", file: file, line: line)
        } else {
            XCTAssertTrue(after["since.sqlite-wal"]?.isEmpty ?? true, "Only an empty new WAL is allowed", file: file, line: line)
        }
        XCTAssertTrue(Set(after.keys).isSubset(of: ["since.sqlite", "since.sqlite-wal", "since.sqlite-shm"]), file: file, line: line)
    }
}
