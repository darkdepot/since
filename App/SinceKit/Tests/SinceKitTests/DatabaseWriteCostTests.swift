import XCTest
import AppKit
import Combine
import GRDB
@testable import SinceKit

/// Diagnostic only: SINCE_WRITE_COST=1 swift test --package-path App/SinceKit --filter DatabaseWriteCostTests
/// Uses temporary files and fake sources, never the owner's database or network.
/// Thresholds are judged on a Release or Since Dev build outside the test sandbox.
@MainActor final class DatabaseWriteCostTests: XCTestCase {
    private enum Mode: String, CaseIterable, Codable { case normal = "NORMAL", durable = "FULL+fullfsync" }
    private struct Stats: Codable {
        let samples: Int
        let p50: Double
        let p95: Double
        let max: Double
        init(_ values: [Double]) {
            let sorted = values.sorted()
            samples = sorted.count
            p50 = sorted[Int(ceil(Double(sorted.count) * 0.50)) - 1]
            p95 = sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1]
            max = sorted.last!
        }
    }
    private struct Measurement: Codable {
        let path: String
        let normal: Stats
        let fullFullfsync: Stats
        let p50Ratio: Double
        let p95Ratio: Double
        let maxRatio: Double
        let withinThreshold: Bool
    }
    private struct Report: Encodable {
        let units = "milliseconds"
        let boundary = "operation start to successful write return; autosave ends on success completion's isDirty=false (includes MainActor scheduling)"
        let judgment = "Headless test observations only. Verify on Since Dev before Release; user p95 <= 5 ms, import p95 ratio <= 2. Max is observational."
        let bodyBytes: Int
        let recordsPerImport: Int
        let userSamples: Int
        let importSamples: Int
        let measurements: [Measurement]
    }
    private enum ProbeError: Error { case saveFailed, incompleteImport }
    private let userSamples = 100
    private let importSamples = 100 // Keep the nearest-rank p95 distinct from the observed maximum.
    private let recordsPerImport = 100
    private let clock = ContinuousClock()
    private let date = Date(timeIntervalSince1970: 1_793_736_000)
    private let paths = ["title", "description", "icon", "iconPicker", "notesAutosave", "pageExit", "calendarImport", "plaudImport"]

    func testRealWritePathsReportNormalAndDurableCosts() async throws {
        guard ProcessInfo.processInfo.environment["SINCE_WRITE_COST"] == "1" else {
            throw XCTSkip("Opt in with SINCE_WRITE_COST=1 to run the database write-cost benchmark")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Since-write-cost-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let body = String(repeating: "Notes text. ", count: 18_619) // Approximately 200 KiB, outside the measured setup.
        var results: [Mode: [String: Stats]] = [:]
        for mode in Mode.allCases {
            var measurements = try await measureUserWrites(mode, directory: directory, body: body)
            for path in ["calendarImport", "plaudImport"] {
                var samples: [Double] = []
                // Each sample starts with a fresh file and identical input. No dedup/no-op imports.
                for sample in 0..<importSamples {
                    let database = try open(mode, at: directory.appendingPathComponent("\(mode.rawValue)-\(path)-\(sample).sqlite"))
                    let elapsed = try await measureImport(path, database: database)
                    samples.append(elapsed)
                    try database.writer.close()
                }
                measurements[path] = Stats(samples)
            }
            results[mode] = measurements
        }
        let comparisons = try paths.map { path in
            let normal = try XCTUnwrap(results[.normal]?[path])
            let full = try XCTUnwrap(results[.durable]?[path])
            let isImport = path.hasSuffix("Import")
            return Measurement(path: path, normal: normal, fullFullfsync: full,
                p50Ratio: full.p50 / normal.p50, p95Ratio: full.p95 / normal.p95, maxRatio: full.max / normal.max,
                withinThreshold: isImport ? full.p95 <= normal.p95 * 2 : full.p95 <= 5)
        }
        let report = Report(bodyBytes: body.utf8.count, recordsPerImport: recordsPerImport,
            userSamples: userSamples, importSamples: importSamples, measurements: comparisons)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        // One complete JSON document per run, easy to retain in the host verification log.
        print(String(decoding: try encoder.encode(report), as: UTF8.self))
    }

    private func open(_ mode: Mode, at url: URL) throws -> AppDatabase {
        let database = try AppDatabase(url: url, profileColor: { .blue })
        try database.writer.writeWithoutTransaction { db in
            // Restore the old connection policy explicitly for the baseline only.
            if mode == .normal { try db.execute(sql: "PRAGMA synchronous=NORMAL; PRAGMA fullfsync=OFF") }
            XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA synchronous"), mode == .normal ? 1 : 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA fullfsync"), mode == .normal ? 0 : 1)
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA journal_mode"), "wal")
        }
        return database
    }

    private func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: clock.now).components
        return Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
    }

    private func measureUserWrites(_ mode: Mode, directory: URL, body: String) async throws -> [String: Stats] {
        let database = try open(mode, at: directory.appendingPathComponent("\(mode.rawValue)-user.sqlite"))
        let record = try PlaudRecording(id: "write-cost", name: "Write cost", start: date, duration: 60)
        let note = try XCTUnwrap(database.save(recording: record, transcript: "Fixture transcript"))
        // Use the real model boundaries, including the callback wired to the icon picker by NoteScreen.
        let notes = NotesModel(database: database, now: { self.date }, schedule: { _, _ in {} })
        database.notesModel = notes
        let model = AppModel(source: ImportSource([[]]), database: database,
            preferences: MemoryFeedPreferences(date.addingTimeInterval(-86_400)), timeZone: .gmt, now: { self.date })
        model.selectedID = note.id
        let defaultsDomain = "Since-write-cost-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsDomain))
        defer { defaults.removePersistentDomain(forName: defaultsDomain) }
        let picker = DSNoteIconPicker(recents: RecentIcons(defaults: defaults), tileColor: .blue, select: model.setCardIcon)
        try notes.setBody(body, for: note.id)
        var result: [String: Stats] = [:]
        for path in paths where !path.hasSuffix("Import") {
            var samples: [Double] = []
            let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
            for sample in 0..<(userSamples + 5) {
                // Prepare drafts outside the write interval, as the app does while typing.
                let value = "\(path) \(sample)"
                var elapsed: Double
                switch path {
                case "title":
                    model.beginRenaming(); model.titleDraft = value
                    let start = clock.now
                    model.saveTitle()
                    elapsed = milliseconds(since: start)
                    guard model.renameError == nil, model.renamingNoteID == nil else { throw ProbeError.saveFailed }
                    let stored = try await database.writer.read { try String.fetchOne($0, sql: "SELECT title FROM noteTitles WHERE id = ?", arguments: [note.id.uuidString]) }
                    XCTAssertEqual(stored, value)
                case "description":
                    model.beginDescriptionEditing(); model.descriptionDraft = value
                    let start = clock.now
                    model.finishDescriptionEditing()
                    elapsed = milliseconds(since: start)
                    guard model.descriptionError == nil, model.editingDescriptionID == nil else { throw ProbeError.saveFailed }
                    XCTAssertEqual(try database.meetingSnapshot().profiles[note.id]?.description, value)
                case "icon", "iconPicker":
                    let icon: CardIcon = path == "icon" ? .emoji(sample.isMultiple(of: 2) ? "🔥" : "📅")
                        : .lucide(sample.isMultiple(of: 2) ? "calendar" : "flame", color: .blue)
                    let start = clock.now
                    if path == "icon" { try database.updateCard(note.id, icon: icon) }
                    else if !picker.select(icon) { throw ProbeError.saveFailed }
                    elapsed = milliseconds(since: start)
                    let expected = path == "icon" ? (sample.isMultiple(of: 2) ? "emoji:🔥" : "emoji:📅")
                        : "lucide:\(sample.isMultiple(of: 2) ? "calendar" : "flame"):blue"
                    XCTAssertEqual(try database.meetingSnapshot().profiles[note.id]?.icon, expected)
                default:
                    if notes.cardID == nil { try notes.mountTestEditor(editor, to: note.id) }
                    let text = body + value
                    editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                    XCTAssertTrue(notes.isDirty)
                    if path == "notesAutosave" {
                        elapsed = try await measureAutosave(notes)
                    } else {
                        let start = clock.now
                        // Same boundary as changing the selected card, including synchronous flush.
                        model.selectedID = nil
                        elapsed = milliseconds(since: start)
                        guard notes.error == nil, notes.cardID == nil else { throw ProbeError.saveFailed }
                        model.selectedID = note.id
                    }
                    let stored = try await database.writer.read { try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [note.id.uuidString]) }
                    XCTAssertEqual(stored, text)
                }
                if sample >= 5 { samples.append(elapsed) } // Warm up each path equally in both modes.
            }
            try notes.closeEditor()
            result[path] = Stats(samples)
        }
        // Model observers release with this scope; closing the writer here would race their reads.
        return result
    }

    private func measureAutosave(_ notes: NotesModel) async throws -> Double {
        let saved = expectation(description: "asyncWrite success completion")
        var elapsed: Double?
        var start = clock.now
        // Called at the moment isDirty changes, with the value being replaced.
        let completion = ObservedValues({ notes.isDirty }, willChange: { wasDirty in
            guard wasDirty, elapsed == nil else { return }
            elapsed = self.milliseconds(since: start)
            saved.fulfill()
        })
        defer { completion.cancel() }
        start = clock.now
        notes.autosave() // Returns after enqueueing. Never stop the clock here.
        await fulfillment(of: [saved], timeout: 10)
        guard let elapsed, !notes.isDirty, notes.error == nil else { throw ProbeError.saveFailed }
        return elapsed
    }

    private func measureImport(_ path: String, database: AppDatabase) async throws -> Double {
        if path == "calendarImport" {
            let events = (0..<recordsPerImport).map { index in
                meetingEvent("event-\(index)", date.addingTimeInterval(-4 * 3_600 + Double(index) * 60))
            }
            let reconciler = MeetingReconciler(source: MeetingTestSource(events), database: database)
            let context = ReconcileContext(now: date, timeZone: .gmt, firstLaunch: date.addingTimeInterval(-86_400),
                lastReconcile: nil, startup: true, disabledIDs: [])
            let start = clock.now
            let completed = try await reconciler.reconcile(context)
            let elapsed = milliseconds(since: start)
            guard completed == date, try database.meetingSnapshot().meetings.count == recordsPerImport else { throw ProbeError.incompleteImport }
            return elapsed
        }
        let records = try (0..<recordsPerImport).map { index in
            try PlaudRecording(id: "record-\(index)", name: "Recording \(index)", start: date.addingTimeInterval(Double(index) * 60), duration: 60)
        }
        let source = ImportSource([records])
        for record in records { await source.setTranscript(record.id, [syntheticTranscript(String(repeating: "Fixture transcript. ", count: 100))]) }
        let importer = PlaudImporter(source: source, database: database)
        let start = clock.now
        try await importer.importPeriod(from: date, through: date, timeZone: .gmt)
        let elapsed = milliseconds(since: start)
        let failures = await importer.failures
        guard failures.isEmpty, try database.notes().filter({ $0.transcriptStatus == .ready }).count == recordsPerImport else { throw ProbeError.incompleteImport }
        return elapsed
    }
}
