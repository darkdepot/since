import Darwin
import Foundation
import GRDB
import Testing
@testable import WhisprMeetings

private nonisolated(unsafe) var testCatalogTemplatePath: String?

/// Seeds a fresh test directory from one real migrated v19 catalog so parallel
/// tests do not launch hundreds of simultaneous 19-step F_FULLFSYNC migrations
/// on DispatchQueue.global(qos: .utility). Migration tests that pre-create an
/// older localcalls.sqlite bypass seeding automatically.
enum TestCatalog {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var cachedTemplate: URL?

    private static func templateRoot() throws -> URL {
        try lock.withLock {
            if let cached = cachedTemplate { return cached }
            let root = FileManager.default.temporaryDirectory
                .appending(path: "whispr-test-catalog-seed-\(UUID().uuidString)")
            do {
                let database = try MeetingDatabase(root: root, probe: { _, _ in })
                try database.db.writeWithoutTransaction { db in
                    try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
                }
                try database.close()
            } catch {
                try? FileManager.default.removeItem(at: root)
                throw error
            }
            cachedTemplate = root
            testCatalogTemplatePath = root.path
            atexit {
                if let path = testCatalogTemplatePath {
                    try? FileManager.default.removeItem(atPath: path)
                }
            }
            return root
        }
    }

    static func directory(at root: URL) throws -> LocalCallsDirectory {
        let fm = FileManager.default
        let db = root.appending(path: "localcalls.sqlite")
        if !fm.fileExists(atPath: db.path) {
            let template = try templateRoot()
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            try fm.copyItem(at: template.appending(path: "localcalls.sqlite"), to: db)
            let backups = root.appending(path: "Backups")
            let templateBackups = template.appending(path: "Backups")
            if !fm.fileExists(atPath: backups.path), fm.fileExists(atPath: templateBackups.path) {
                try fm.copyItem(at: templateBackups, to: backups)
            }
        }
        return try LocalCallsDirectory(root: root)
    }

    /// Runs synchronous blocking work (Process.waitUntilExit, synchronous CoreML
    /// inference) off both the Swift cooperative pool and MeetingStore.io's utility pool.
    static func runBlocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { reply in
            DispatchQueue.global(qos: .default).async {
                reply.resume(with: Result(catching: work))
            }
        }
    }
}
