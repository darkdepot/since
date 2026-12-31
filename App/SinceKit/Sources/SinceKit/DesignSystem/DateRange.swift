import Foundation

struct MeetDateRange: Equatable {
    let from: Date
    let through: Date
    init(from: Date, through: Date, calendar: Calendar = MeetRangeCalendar.current) {
        let a = calendar.startOfDay(for: from), b = calendar.startOfDay(for: through)
        self.from = min(a, b); self.through = max(a, b)
    }
    func days(calendar: Calendar) -> Int { (calendar.dateComponents([.day], from: from, to: through).day ?? 0) + 1 }
    func label(calendar: Calendar) -> String {
        MeetDisplay.period(.init(from: from, through: through), timeZone: calendar.timeZone)
    }
    static func initial(now: Date, calendar: Calendar) -> Self {
        .init(from: calendar.date(byAdding: .month, value: -1, to: now)!, through: now, calendar: calendar)
    }
}
enum MeetRangeCalendar {
    static var current: Calendar { make(timeZone: .current) }
    static func make(timeZone: TimeZone) -> Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = timeZone; value.locale = Locale(identifier: "en_US_POSIX"); value.firstWeekday = 2
        return value
    }
    static func month(_ date: Date, calendar: Calendar) -> Date {
        calendar.date(from: calendar.dateComponents([.year, .month], from: date))!
    }
    // Inclusive lower bound required by the existing importPeriod API (no open lower boundary).
    static func allRecordingsStart(calendar: Calendar) -> Date { calendar.date(from: .init(year: 2000, month: 1, day: 1))! }
}
enum MeetRangePreset: String, CaseIterable {
    case last7 = "Last 7 days", last30 = "Last 30 days", last90 = "Last 90 days", thisYear = "This year", all = "All recordings", custom = "Custom"
    func range(now: Date, calendar: Calendar) -> MeetDateRange? {
        let today = calendar.startOfDay(for: now)
        let from: Date
        switch self {
        case .last7: from = calendar.date(byAdding: .day, value: -6, to: today)!
        case .last30: from = calendar.date(byAdding: .day, value: -29, to: today)!
        case .last90: from = calendar.date(byAdding: .day, value: -89, to: today)!
        case .thisYear: from = calendar.date(from: .init(year: calendar.component(.year, from: today), month: 1, day: 1))!
        case .all: from = MeetRangeCalendar.allRecordingsStart(calendar: calendar)
        case .custom: return nil
        }
        return .init(from: from, through: today, calendar: calendar)
    }
}
struct MeetRangePickerState {
    let original: MeetDateRange
    let calendar: Calendar
    let today: Date
    private(set) var draft: MeetDateRange
    private(set) var preset: MeetRangePreset = .custom
    private(set) var selectingEnd = false
    var leftMonth: Date
    init(value: MeetDateRange, now: Date = Date(), calendar: Calendar = MeetRangeCalendar.current) {
        original = value; draft = value; today = calendar.startOfDay(for: now); self.calendar = calendar
        leftMonth = calendar.date(byAdding: .month, value: -1, to: MeetRangeCalendar.month(value.through, calendar: calendar))!
    }
    mutating func select(_ preset: MeetRangePreset) {
        self.preset = preset; selectingEnd = false
        if let range = preset.range(now: today, calendar: calendar) {
            draft = range
            leftMonth = calendar.date(byAdding: .month, value: -1, to: MeetRangeCalendar.month(range.through, calendar: calendar))!
        }
    }
    mutating func select(day: Date) {
        let day = calendar.startOfDay(for: day)
        preset = .custom
        draft = .init(from: selectingEnd ? draft.from : day, through: day, calendar: calendar)
        selectingEnd.toggle()
    }
    mutating func moveMonth(_ delta: Int) { leftMonth = calendar.date(byAdding: .month, value: delta, to: leftMonth)! }
    func apply() -> MeetDateRange { draft }
    func cancel() -> MeetDateRange { original }
    func cells(month: Date, rows: Int? = nil) -> [Date?] {
        let start = MeetRangeCalendar.month(month, calendar: calendar)
        let count = calendar.range(of: .day, in: .month, for: start)!.count
        let offset = (calendar.component(.weekday, from: start) + 5) % 7
        let length = (rows ?? ((offset + count + 6) / 7)) * 7
        return (0..<length).map { index in
            let day = index - offset
            return day >= 0 && day < count ? calendar.date(byAdding: .day, value: day, to: start) : nil
        }
    }
}
