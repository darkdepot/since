import XCTest
@testable import SinceKit

final class ParsingTests: XCTestCase {
    func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")))
    }

    func testTimezoneLessMicrosecondsAreUTCAndDurationIsMilliseconds() throws {
        let page = try JSONDecoder().decode(PlaudRecordingsPage.self, from: fixture("recordings"))
        let record = try XCTUnwrap(page.data.first)
        XCTAssertEqual(page.page, 2)
        XCTAssertEqual(page.pageSize, 10)
        XCTAssertEqual(record.duration, 1868.04, accuracy: 0.001)
        XCTAssertEqual(try PlaudTime.duration(record.duration), "31 min")
        XCTAssertEqual(record.durationDescription, "31 min")
        XCTAssertEqual(PlaudTime.display(record.start, timeZone: try XCTUnwrap(TimeZone(identifier: "Etc/GMT-8"))), "2026-11-03 20:32")
    }

    func testUTCWithoutFractionAndExplicitOffsetAreIndependentOfSystemZone() throws {
        for timestamp in ["2026-11-03T12:32:00", "2026-11-03T12:32:00Z", "2026-11-03T20:32:00+08:00"] {
            let date = try XCTUnwrap(PlaudTime.parseUTC(timestamp))
            XCTAssertEqual(PlaudTime.display(date, timeZone: try XCTUnwrap(TimeZone(identifier: "Etc/GMT-8"))), "2026-11-03 20:32")
            XCTAssertEqual(PlaudTime.display(date, timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0))), "2026-11-03 12:32")
        }
        XCTAssertNil(PlaudTime.parseUTC("not-a-date"))
    }

    func testTranscriptKeepsSpeakersAndOpaqueCursorAndConvertsMilliseconds() throws {
        let page = try JSONDecoder().decode(PlaudTranscriptPage.self, from: fixture("transcript"))
        XCTAssertEqual(page.total, 3)
        XCTAssertEqual(page.offset, 0)
        XCTAssertEqual(page.nextCursor, "eyJvIjoyfQ")
        XCTAssertEqual(page.segments[0].start, 42)
        XCTAssertEqual(page.segments[1].end, 51.25)
        XCTAssertEqual(page.segments[0].speaker, "Speaker 1")
        XCTAssertFalse(page.isProcessing)
    }

    func testOlderTranscriptWithoutUIDDecodesContentAndTimes() throws {
        let text = #"{"total":2,"offset":0,"limit":500,"next_cursor":null,"segments":[{"start_time":42000,"end_time":45000,"content":"Older sentence.","speaker":"Speaker 1","original_speaker":null},{"start_time":45000,"end_time":51250,"content":"Closing.","speaker":"Speaker 2"}]}"#
        let page = try toolResult(text).transcript()
        XCTAssertEqual(page.segments.map(\.content), ["Older sentence.", "Closing."])
        XCTAssertEqual(page.segments[0].start, 42)
        XCTAssertEqual(page.segments[1].end, 51.25)
        XCTAssertNotEqual(page.segments[0].id, page.segments[1].id)
    }

    func testDurationConversionRejectsValuesOutsideIntegerRangeWithoutTrapping() throws {
        for seconds in [Double.greatestFiniteMagnitude, .infinity, -.infinity, .nan, -1] {
            XCTAssertThrowsError(try PlaudTime.duration(seconds)) { XCTAssertEqual($0 as? PlaudError, .invalidResponse) }
        }
        XCTAssertEqual(try PlaudTime.duration(0), "0 min")
        XCTAssertEqual(try PlaudTime.duration(3_661), "1 hr 1 min")
    }
}
