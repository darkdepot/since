import XCTest
@testable import MeetKit

final class TranscriptRecoveryTests: XCTestCase {
    private func page(offset: Int, total: Int = 3, cursor: String? = nil, uids: [String?]) throws -> PlaudTranscriptPage {
        let rows = uids.enumerated().map { index, uid -> [String: Any] in
            var row: [String: Any] = ["start_time": (offset + index) * 1000, "end_time": (offset + index + 1) * 1000,
                "content": "Sentence \(offset + index)", "speaker": "Speaker 1"]
            if let uid { row["segment_uid"] = uid }
            return row
        }
        let data = try JSONSerialization.data(withJSONObject: ["total": total, "offset": offset, "limit": 500,
            "next_cursor": cursor as Any? ?? NSNull(), "segments": rows])
        return try toolResult(String(decoding: data, as: UTF8.self)).transcript()
    }

    func testMixedUIDsUseStableAbsolutePositionsAcrossPagesAndDropRepeatedUIDs() async throws {
        let first = try page(offset: 0, cursor: "1", uids: ["position:1", nil])
        let last = try page(offset: 2, uids: [nil])
        let together = try page(offset: 0, uids: ["position:1", nil, nil])
        XCTAssertEqual((first.segments + last.segments).map(\.id), together.segments.map(\.id))
        XCTAssertEqual(Set(together.segments.map(\.id)).count, 3)
        let record = try syntheticRecord("mixed", "2026-11-03T10:00:00")
        let source = ImportSource([[record]])
        await source.setTranscript(record.id, [first, last])
        let store = try MeetDatabase(url: nil), importer = PlaudImporter(source: source, database: store)
        try await importer.importPeriod(from: record.start, through: record.start, timeZone: .gmt)
        let notes = try store.notes()
        let note = try XCTUnwrap(notes.first)
        let text = try store.transcript(for: note)
        XCTAssertEqual(text, .ready("**Speaker 1** · 00:00\nSentence 0\n\n**Speaker 1** · 00:01\nSentence 1\n\n**Speaker 1** · 00:02\nSentence 2\n"))
        await source.setTranscript(record.id, [try page(offset: 0, total: 2, cursor: "1", uids: ["same"]),
            try page(offset: 1, total: 2, uids: ["same"])])
        try await importer.importPeriod(from: record.start, through: record.start, timeZone: .gmt)
        let failures = await importer.failures
        XCTAssertTrue(failures.isEmpty)
        let deduped = try store.transcript(for: note)
        XCTAssertEqual(deduped, .ready("**Speaker 1** · 00:00\nSentence 0\n"))
    }

    func testMissingFieldsAreToleratedAndOnlyATranscriptWithoutTextIsUnreadableInImporterAndProbe() async throws {
        let valid: [String: Any] = ["start_time": 0, "end_time": 1000, "content": "Synthetic", "speaker": "Speaker 1"]
        for missing in ["start_time", "end_time", "content", "speaker"] {
            var row = valid; row.removeValue(forKey: missing)
            let data = try JSONSerialization.data(withJSONObject: ["total": 1, "offset": 0, "limit": 500, "segments": [row]])
            let record = try syntheticRecord("bad", "2026-11-03T10:00:00")
            let list = #"{"data":[{"id":"bad","name":"Synthetic","start_at":"2026-11-03T10:00:00","duration":60000}],"page":1,"page_size":100}"#
            let unreadable = missing == "content"
            for probe in [false, true] {
                let transport = StubTransport(try [toolResult(list), toolResult(String(decoding: data, as: UTF8.self))])
                let source = MCPPlaudSource(transport: transport)
                if probe {
                    do {
                        let result = try await PlaudProbe(source: source).run()
                        if unreadable { XCTFail("Missing \(missing) accepted") }
                        else { XCTAssertEqual(result.segments.map(\.content), ["Synthetic"]) }
                    } catch {
                        XCTAssertTrue(unreadable, "Missing \(missing) rejected")
                        XCTAssertEqual(error as? PlaudError, .unreadableTranscript)
                    }
                } else {
                    let importer = PlaudImporter(source: source, database: try MeetDatabase(url: nil))
                    _ = try? await importer.sync(policy: SyncPolicy(firstLaunch: record.start, lastSync: nil, lastFullScan: nil), now: record.start)
                    let failures = await importer.failures
                    XCTAssertEqual(failures.first?.error as? PlaudError, unreadable ? .unreadableTranscript : nil, missing)
                }
                let calls = await transport.calls
                XCTAssertEqual(calls.map(\.tool), [.listFiles, .transcript])
            }
        }
    }

    func testInvalidTimesAndCountersAreRepairedButRepeatedCursorIsUnreadableInSharedReader() async throws {
        let record = try syntheticRecord("bad", "2026-11-03T10:00:00")
        let source = ImportSource([[record]])
        let badSegments = [
            PlaudSegment(id: nil, startMilliseconds: -1, endMilliseconds: 10, content: "Bad", speaker: "Speaker 1"),
            PlaudSegment(id: nil, startMilliseconds: .infinity, endMilliseconds: 0, content: "Bad", speaker: "Speaker 1"),
            PlaudSegment(id: nil, startMilliseconds: .nan, endMilliseconds: 0, content: "Bad", speaker: "Speaker 1"),
            PlaudSegment(id: nil, startMilliseconds: 1e300, endMilliseconds: 1e301, content: "Bad", speaker: "Speaker 1")]
        for bad in badSegments {
            await source.setTranscript(record.id, [PlaudTranscriptPage(total: 1, offset: 0, limit: 500, nextCursor: nil, segments: [bad])])
            let result = try await PlaudProbe(source: source).run()
            XCTAssertEqual(result.segments.map(\.startMilliseconds), [0])
            XCTAssertEqual(result.segments.map(\.content), ["Bad"])
        }
        // A wrong total or offset is a hint, not a reason to drop the transcript.
        await source.setTranscript(record.id, [.init(total: 1, offset: Int.max, limit: 500, nextCursor: nil, segments: syntheticTranscript().segments)])
        let shifted = try await PlaudProbe(source: source).run()
        XCTAssertEqual(shifted.segments.map(\.content), ["Synthetic sentence."])
        // No segments and a nonsense total is still a transcript Plaud has not written yet.
        await source.setTranscript(record.id, [.init(total: -1, offset: 0, limit: 500, nextCursor: nil, segments: [])])
        let empty = try await PlaudProbe(source: source).run()
        XCTAssertTrue(empty.transcriptProcessing)
        let repeated = [try page(offset: 0, total: 3, cursor: "1", uids: [nil]),
                        try page(offset: 1, total: 3, cursor: "1", uids: [nil])]
        await source.setTranscript(record.id, repeated)
        do { _ = try await PlaudProbe(source: source).run(); XCTFail("Repeated cursor accepted") }
        catch { XCTAssertEqual(error as? PlaudError, .unreadableTranscript) }
    }

    func testTranscriptToolErrorsKeepTheirWholeOperationClassificationBeforePayloadDecode() async throws {
        let cases: [(String, PlaudError)] = [("HTTP 429", .rateLimited), ("401 Unauthorized", .authenticationExpired),
            ("network fetch failed", .network), ("ETIMEDOUT", .timeout), ("unexpected exit", .processFailed)]
        for (text, expected) in cases {
            let response = try toolResult(text, isError: true)
            XCTAssertThrowsError(try response.transcript()) { XCTAssertEqual($0 as? PlaudError, expected) }
            let transport = StubTransport([response])
            do { _ = try await MCPPlaudSource(transport: transport).transcript(recordingID: "synthetic"); XCTFail("Tool error accepted") }
            catch { XCTAssertEqual(error as? PlaudError, expected) }
            let calls = await transport.calls
            XCTAssertEqual(calls.map(\.tool), [.transcript])
        }
    }

    func testRateLimitRecognitionPreservesSpecificErrorsAndRequiresStandalone429() {
        let cases: [(String, PlaudError)] = [
            ("timed out after 4290ms", .timeout), ("fetch failed after 4290ms", .network),
            ("HTTP 429", .rateLimited), ("429", .rateLimited), ("status=(429)", .rateLimited),
            ("TOO MANY REQUESTS", .rateLimited), ("Rate Limit exceeded", .rateLimited),
            ("request ended after 4290ms", .processFailed), ("response size 1429", .processFailed),
            ("recording_id429", .processFailed), ("429recording", .processFailed),
            ("ETIMEDOUT HTTP 429", .timeout), ("Network request failed: 429", .network),
            ("401 Unauthorized, rate limit", .authenticationExpired), ("Please login, too many requests", .notSignedIn)
        ]
        for (message, expected) in cases { XCTAssertEqual(MCPToolResult.classify(message), expected, message) }
    }

    func testEndBeforeStartIsDecodedAndLoadsRecordingInSyncPeriodAndProbe() async throws {
        let decoded = try toolResult(#"{"total":1,"offset":0,"limit":500,"next_cursor":null,"segments":[{"start_time":42000,"end_time":0,"content":"Older recording text.","speaker":"Speaker 1"}]}"#).transcript()
        XCTAssertEqual(decoded.segments[0].start, 42)
        XCTAssertEqual(decoded.segments[0].end, 0)
        let record = try syntheticRecord("legacy-end", "2026-11-03T10:00:00")
        for period in [false, true] {
            let source = ImportSource([[record]])
            await source.setTranscript(record.id, [decoded])
            let store = try MeetDatabase(url: nil), importer = PlaudImporter(source: source, database: store)
            if period { try await importer.importPeriod(from: record.start, through: record.start, timeZone: .gmt) }
            else {
                let result = try await importer.sync(policy: SyncPolicy(firstLaunch: record.start, lastSync: nil, lastFullScan: nil), now: record.start)
                XCTAssertEqual(result.completedAt, record.start)
            }
            let notes = try store.notes()
            let note = try XCTUnwrap(notes.first)
            XCTAssertEqual(note.transcriptStatus, .ready)
            let text = try store.transcript(for: note)
            XCTAssertEqual(text, .ready("**Speaker 1** · 00:42\nOlder recording text.\n"))
            let failures = await importer.unreadableRecordings
            XCTAssertTrue(failures.isEmpty)
            let probe = try await PlaudProbe(source: source).run()
            XCTAssertEqual(probe.segments[0].end, 0)
        }
    }

    func testRateLimitVocabularyAndOwnerErrorCopy() {
        for text in ["HTTP 429", "TOO MANY REQUESTS", "Rate Limit exceeded", "Status: (429)"] {
            XCTAssertEqual(MCPToolResult.classify(text), .rateLimited)
        }
        XCTAssertEqual(MCPToolResult.classify("unexpected exit"), .processFailed)
        let errors: [PlaudError] = [.notSignedIn, .authenticationExpired, .network, .timeout, .cancelled,
            .invalidResponse, .invalidRequest, .processFailed, .outputTooLarge, .incompleteRange,
            .incompleteSync, .incompleteTranscript, .unreadableTranscript, .rateLimited]
        for error in errors {
            for word in ["pagination", "transcript files", "listing", "cursor", "mcp", "tool"] {
                XCTAssertFalse(error.localizedDescription.lowercased().contains(word), "\(error): \(word)")
            }
        }
    }

    func testRateLimitStopsFurtherTranscriptRequestsInSyncAndPeriod() async throws {
        for period in [false, true] {
            let records = try [syntheticRecord("one", "2026-11-03T09:00:00"), syntheticRecord("two", "2026-11-03T10:00:00")]
            let source = ImportSource([records])
            for record in records { await source.failTranscript(record.id, .rateLimited) }
            let importer = PlaudImporter(source: source, database: try MeetDatabase(url: nil))
            do {
                if period { try await importer.importPeriod(from: records[0].start, through: records[1].start, timeZone: .gmt) }
                else { _ = try await importer.sync(policy: SyncPolicy(firstLaunch: records[0].start, lastSync: nil, lastFullScan: nil), now: records[1].start) }
                XCTFail("Rate limit must fail operation")
            } catch { XCTAssertEqual(error as? PlaudError, .rateLimited) }
            let calls = await source.transcriptIDs
            XCTAssertEqual(calls.count, 1)
        }
    }

    func testRateLimitOnSecondPeriodListPageStopsBeforeAnyTranscript() async throws {
        let records: [[String: Any]] = (0..<100).map { ["id": "r-\($0)", "name": "Synthetic", "start_at": "2026-11-03T10:00:00", "duration": 60000] }
        let bytes = try JSONSerialization.data(withJSONObject: ["data": records, "page": 1, "page_size": 100])
        let transport = StubTransport(try [toolResult(String(decoding: bytes, as: UTF8.self)), toolResult("HTTP 429 too many requests", isError: true)])
        let importer = PlaudImporter(source: MCPPlaudSource(transport: transport), database: try MeetDatabase(url: nil))
        let date = try XCTUnwrap(PlaudTime.parseUTC("2026-11-03T10:00:00"))
        do { try await importer.importPeriod(from: date, through: date, timeZone: .gmt); XCTFail("Rate limit hidden in page.errors") }
        catch { XCTAssertEqual(error as? PlaudError, .rateLimited) }
        let calls = await transport.calls
        XCTAssertEqual(calls.map(\.tool), [.listFiles, .listFiles])
    }
}

@MainActor final class TranscriptRecoveryModelTests: XCTestCase {
    func testPartialSyncAndPeriodKeepFailureRowsUntilThatRecordingSucceedsAndRetryAllCursors() async throws {
        for cached in [false, true] {
            let records = try [syntheticRecord("first", "2026-11-03T11:00:00"), syntheticRecord("bad", "2026-11-03T10:00:00", title: "Older recording"), syntheticRecord("last", "2026-11-03T09:00:00")]
            let source = ImportSource([records]), store = try MeetDatabase(url: nil)
            if cached { _ = try store.save(recording: records[1], transcript: "Keep cached text") }
            for record in records { await source.setTranscript(record.id, [syntheticTranscript()]) }
            // First page succeeds, second page points back to itself. The next traversal must restart at page zero.
            let first = PlaudTranscriptPage(total: 2, offset: 0, limit: 1, nextCursor: "1", segments: syntheticTranscript().segments)
            let last = PlaudTranscriptPage(total: 2, offset: 1, limit: 1, nextCursor: nil,
                segments: [PlaudSegment(id: nil, startMilliseconds: 46000, endMilliseconds: 47000, content: "Closing", speaker: "Speaker 2")])
            await source.setTranscript("bad", [first, .init(total: 2, offset: 1, limit: 1, nextCursor: "1", segments: last.segments)])
            let now = records[0].start.addingTimeInterval(3600)
            let preferences = MemoryFeedPreferences(records[2].start)
            let model = MeetModel(source: source, database: store, preferences: preferences, timeZone: .gmt, now: { now })
            await model.sync(manual: true)
            XCTAssertNil(model.syncError); XCTAssertEqual(model.lastSync, now); XCTAssertEqual(preferences.lastSync, now)
            XCTAssertEqual(model.authentication, .signedIn)
            XCTAssertEqual(model.unreadableRecordings, [records[1]])
            XCTAssertEqual(PlaudScreen(model: model).connectionStatus, .connected)
            XCTAssertTrue(PlaudScreen(model: model).statusDetail.hasPrefix("Last synced "))
            XCTAssertEqual(PlaudScreen(model: model).failureDescription(records[1]), "Couldn't load \"Older recording\" (Nov 3, 2026, 10:00, 1 min). Plaud sent a transcript Since can't read.")
            await model.waitForNotes { $0.count == 3 && $0.filter { $0.transcriptStatus == .ready }.count == (cached ? 3 : 2) }
            XCTAssertEqual(model.notes.filter { $0.transcriptStatus == .ready }.count, cached ? 3 : 2)
            let badNote = try XCTUnwrap(model.notes.first { $0.plaudID == "bad" })
            if cached {
                model.selectedID = badNote.id
                await model.waitForTranscript(.ready("Keep cached text"))
            } else { XCTAssertEqual(badNote.transcriptStatus, .processing) }
            await model.sync(manual: false)
            XCTAssertEqual(model.unreadableRecordings.map(\.id), ["bad"])
            var calls = await source.transcriptIDs
            XCTAssertEqual(calls.filter { $0 == "bad" }.count, 4)
            await source.setFailure(.network)
            await model.sync(manual: false)
            XCTAssertEqual(model.unreadableRecordings.map(\.id), ["bad"])
            XCTAssertEqual(model.lastSync, now)
            await source.setFailure(nil)
            await model.performImport(from: records[2].start, through: records[0].start)
            XCTAssertEqual(model.importMessage, "Import complete. 1 recording couldn't be loaded.")
            XCTAssertNil(model.syncError)
            XCTAssertEqual(model.unreadableRecordings.map(\.id), ["bad"])
            await source.setTranscript("bad", [first, last])
            await model.performImport(from: records[2].start, through: records[0].start)
            XCTAssertEqual(model.importMessage, "Import complete")
            XCTAssertTrue(model.unreadableRecordings.isEmpty)
            await model.waitForNotes { $0.count == 3 && $0.allSatisfy { $0.transcriptStatus == .ready } }
            XCTAssertEqual(model.notes.filter { $0.transcriptStatus == .ready }.count, 3)
            calls = await source.transcriptIDs
            XCTAssertEqual(calls.filter { $0 == "bad" }.count, 8)
        }
    }

    func testPeriodAddsMultipleFailuresRateLimitPreservesThemAndSyncRemovesOnlySuccessfulIDs() async throws {
        let records = try [syntheticRecord("one", "2026-11-03T10:00:00"), syntheticRecord("two", "2026-11-03T11:00:00")]
        let source = ImportSource([records])
        for record in records {
            await source.setTranscript(record.id, [.init(total: 1, offset: 0, limit: 500, nextCursor: nil, segments: [])])
        }
        let now = records[1].start.addingTimeInterval(3600)
        let model = MeetModel(source: source, database: try MeetDatabase(url: nil), preferences: MemoryFeedPreferences(records[0].start), now: { now })
        await model.performImport(from: records[0].start, through: records[1].start)
        XCTAssertEqual(model.importMessage, "Import complete. 2 recordings couldn't be loaded.")
        XCTAssertEqual(Set(model.unreadableRecordings.map(\.id)), ["one", "two"])
        await source.setFailure(.rateLimited)
        await model.sync(manual: false)
        XCTAssertEqual(model.syncError, PlaudError.rateLimited.localizedDescription)
        XCTAssertNil(model.lastSync)
        XCTAssertEqual(Set(model.unreadableRecordings.map(\.id)), ["one", "two"])
        await source.setFailure(nil)
        await source.setTranscript("one", [syntheticTranscript()])
        await model.sync(manual: false)
        XCTAssertEqual(model.unreadableRecordings.map(\.id), ["two"])
        XCTAssertEqual(model.lastSync, now)
        await source.setTranscript("two", [syntheticTranscript()])
        await model.sync(manual: false)
        XCTAssertTrue(model.unreadableRecordings.isEmpty)
        XCTAssertNil(model.syncError)
    }

    func testWholeSyncFailuresIncludingTransportDoNotAdvanceLastSync() async throws {
        for error: PlaudError in [.invalidResponse, .network, .timeout, .authenticationExpired, .notSignedIn, .rateLimited, .processFailed] {
            // On one recording's transcript, a timeout or process failure is isolated to that
            // recording (PlaudStuckRecordingsTests); on the list call it still fails the sync.
            for transcriptFailure in error.isRecordingScoped ? [false] : [false, true] {
                let record = try syntheticRecord("bad", "2026-11-03T10:00:00")
                let source = ImportSource([[record]])
                if transcriptFailure { await source.failTranscript(record.id, error) }
                else { await source.setFailure(error) }
                let preferences = MemoryFeedPreferences(record.start)
                preferences.lastSync = record.start.addingTimeInterval(-3600)
                let model = MeetModel(source: source, database: try MeetDatabase(url: nil), preferences: preferences, now: { record.start })
                await model.sync(manual: true)
                XCTAssertNotNil(model.syncError, "\(error)")
                XCTAssertEqual(model.lastSync, record.start.addingTimeInterval(-3600))
                XCTAssertEqual(preferences.lastSync, model.lastSync)
                XCTAssertEqual(PlaudScreen(model: model).connectionStatus, .failed)
                XCTAssertTrue(model.unreadableRecordings.isEmpty)
            }
        }
    }
}
