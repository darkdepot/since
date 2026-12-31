import XCTest
import GRDB
import AppKit
import Combine
@testable import SinceKit

/// Write-cost benchmark on disposable temporary files.
@MainActor final class NoteTextWriteCost275Tests: XCTestCase {
    func testDurableAutosaveAndDescriptionP95WithShortAndLongTranscript() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("text-write-cost-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ContinuousClock()
        let body = String(repeating: "Notes text for search. ", count: 100)
        for long in [false, true] {
            let db = try AppDatabase(url: root.appendingPathComponent("\(long).sqlite"))
            try await db.writer.writeWithoutTransaction { database in
                XCTAssertEqual(try Int.fetchOne(database, sql: "PRAGMA synchronous"), 2)
                XCTAssertEqual(try Int.fetchOne(database, sql: "PRAGMA fullfsync"), 1)
                XCTAssertEqual(try String.fetchOne(database, sql: "PRAGMA journal_mode"), "wal")
            }
            let transcript = String(repeating: "Fixture transcript. ", count: long ? 10_240 : 1)
            let note = try XCTUnwrap(db.save(recording: syntheticRecord("write-cost-text", "2026-11-03T08:00:00"), transcript: transcript))
            let notes = NotesModel(database: db, now: { Date() }, schedule: { _, _ in {} })
            db.notesModel = notes
            let editor = NSTextView(frame: .zero)
            try notes.mountTestEditor(editor, to: note.id)
            var autosave: [Double] = [], description: [Double] = []
            for index in 0..<105 {
                let text = body + "revision\(index)"
                editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                XCTAssertTrue(notes.isDirty)
                let saved = expectation(description: "durable indexed autosave") { !notes.isDirty }
                let start = clock.now
                notes.autosave()
                await fulfillment(of: [saved], timeout: 3)
                let elapsed = milliseconds(start.duration(to: clock.now))
                XCTAssertNil(notes.error)
                let stored = try await db.writer.read { try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id=?", arguments: [note.id.uuidString]) }
                XCTAssertEqual(stored, text)
                if index >= 5 { autosave.append(elapsed) }
                let descriptionStart = clock.now
                try db.updateCard(note.id, description: "Rivet revision\(index)")
                let descriptionElapsed = milliseconds(descriptionStart.duration(to: clock.now))
                if index >= 5 { description.append(descriptionElapsed) }
            }
            try notes.closeEditor()
            for (path, samples) in [("notesAutosave", autosave), ("description", description)] {
                let sorted = samples.sorted()
                let p95 = sorted[94]
                let report: [String: Any] = ["path": path, "samples": samples.count, "units": "milliseconds", "p50": sorted[49],
                    "p95": p95, "max": sorted.last!, "withinSinceDevThreshold": p95 <= 5,
                    "bodyBytes": body.utf8.count, "transcriptBytes": transcript.utf8.count,
                    "mode": "WAL FULL+fullfsync", "boundary": "write start through success return/completion and MainActor scheduling",
                    "judgment": "Headless test observation; repeat on Since Dev before Release"]
                print("I275_WRITE_COST " + String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
            }
        }
    }

    private func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }
}
