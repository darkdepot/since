import XCTest
@testable import MeetKit

final class DateRangePickerTests: XCTestCase {
    private let calendar = MeetRangeCalendar.make(timeZone: TimeZone(identifier: "America/Los_Angeles")!)
    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 0) -> Date {
        calendar.date(from: .init(year: year, month: month, day: day, hour: hour))!
    }
    func testPresetsIncludeTodayAndThirtyDaysCrossesMonthAndYear() throws {
        for (now, from) in [(date(2026, 11, 4, hour: 18), date(2026, 10, 6)), (date(2027, 1, 4), date(2026, 12, 6))] {
            let range = try XCTUnwrap(MeetRangePreset.last30.range(now: now, calendar: calendar))
            XCTAssertEqual(range.from, from); XCTAssertEqual(range.through, calendar.startOfDay(for: now))
            XCTAssertEqual(range.days(calendar: calendar), 30)
        }
        let three = try XCTUnwrap(MeetRangePreset.last90.range(now: date(2026, 5, 31), calendar: calendar))
        XCTAssertEqual(three.from, date(2026, 3, 3));
        XCTAssertEqual(three.days(calendar: calendar), 90); XCTAssertEqual(three.through, date(2026, 5, 31))
        XCTAssertEqual(MeetRangePreset.thisYear.range(now: date(2027, 1, 4), calendar: calendar)?.from, date(2027, 1, 1))
        XCTAssertEqual(MeetRangePreset.all.range(now: date(2026, 11, 4), calendar: calendar)?.from, date(2000, 1, 1))
        XCTAssertNil(MeetRangePreset.custom.range(now: Date(), calendar: calendar))
    }
    func testSevenAndNinetyDaysUseCalendarDaysAcrossDSTLeapYearAndYearBoundary() throws {
        for now in [date(2026, 3, 9), date(2026, 11, 2), date(2028, 3, 1), date(2027, 1, 4)] {
            for (preset, days) in [(MeetRangePreset.last7, 7), (.last30, 30), (.last90, 90)] {
                let range = try XCTUnwrap(preset.range(now: now, calendar: calendar))
                XCTAssertEqual(range.days(calendar: calendar), days)
                XCTAssertEqual(range.through, calendar.startOfDay(for: now))
            }
        }
    }
    func testInclusiveDayCountUsesCalendarAcrossDaylightSavingAndLeapDay() {
        XCTAssertEqual(MeetDateRange(from: date(2026, 3, 7), through: date(2026, 3, 9), calendar: calendar).days(calendar: calendar), 3)
        XCTAssertEqual(MeetDateRange(from: date(2026, 10, 31), through: date(2026, 11, 2), calendar: calendar).days(calendar: calendar), 3)
        XCTAssertEqual(MeetDateRange(from: date(2028, 2, 28), through: date(2028, 3, 1), calendar: calendar).days(calendar: calendar), 3)
        let sample = MeetDateRange(from: date(2026, 9, 1), through: date(2026, 10, 19), calendar: calendar)
        XCTAssertEqual(sample.days(calendar: calendar), 49)
        XCTAssertEqual(sample.label(calendar: calendar), "Sep 1 – Oct 19, 2026")
    }
    func testDraftReverseSelectionCancelAndApplyDoNotStartImportOrMutateOriginal() {
        let original = MeetDateRange.initial(now: date(2026, 11, 4), calendar: calendar)
        XCTAssertEqual(original.from, date(2026, 10, 4))
        var state = MeetRangePickerState(value: original, now: date(2026, 11, 4), calendar: calendar)
        state.select(day: date(2027, 1, 3)); state.select(day: date(2026, 12, 29))
        XCTAssertEqual(state.draft.from, date(2026, 12, 29)); XCTAssertEqual(state.draft.through, date(2027, 1, 3))
        XCTAssertEqual(state.cancel(), original)
        XCTAssertEqual(state.apply(), MeetDateRange(from: date(2026, 12, 29), through: date(2027, 1, 3), calendar: calendar))
        state.select(.last30)
        XCTAssertEqual(state.cancel(), original); XCTAssertEqual(state.apply().days(calendar: calendar), 30)
        state.select(day: date(2026, 11, 4)); state.select(day: date(2026, 11, 4))
        XCTAssertEqual(state.apply().days(calendar: calendar), 1, "Today must remain selectable")
    }
    func testCalendarStartsMondayIncludesAllMonthDaysAndMovesAcrossYear() {
        let value = MeetDateRange.initial(now: date(2026, 10, 19), calendar: calendar)
        var state = MeetRangePickerState(value: value, now: date(2026, 10, 19), calendar: calendar)
        let september = state.cells(month: date(2026, 9, 1))
        XCTAssertNil(september[0]); XCTAssertEqual(september[1], date(2026, 9, 1))
        XCTAssertEqual(september.compactMap { $0 }.count, 30)
        let october = state.cells(month: date(2026, 10, 1))
        XCTAssertEqual(october.count, 35); XCTAssertEqual(october[3], date(2026, 10, 1)); XCTAssertEqual(october[33], date(2026, 10, 31))
        state.leftMonth = date(2026, 12, 1); state.moveMonth(1)
        XCTAssertEqual(state.leftMonth, date(2027, 1, 1))
        state.moveMonth(-1); XCTAssertEqual(state.leftMonth, date(2026, 12, 1))
    }
}
