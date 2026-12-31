import Foundation

/// en_US_POSIX formatters by pattern and time zone. People and Promises format a
/// few dates per row on every body; a new DateFormatter each time cost ~20–40 µs.
enum DisplayDateFormatters {
    private struct Key: Hashable { let pattern: String; let zone: TimeZone }
    private static let lock = NSLock()
    private static var formatters: [Key: DateFormatter] = [:]

    static func formatter(_ pattern: String, timeZone: TimeZone) -> DateFormatter {
        let key = Key(pattern: pattern, zone: timeZone)
        lock.lock(); defer { lock.unlock() }
        if let hit = formatters[key] { return hit }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = timeZone; formatter.dateFormat = pattern
        formatters[key] = formatter
        return formatter
    }
    static func string(_ date: Date, _ pattern: String, timeZone: TimeZone) -> String {
        formatter(pattern, timeZone: timeZone).string(from: date)
    }
    static func date(_ value: String, _ pattern: String, timeZone: TimeZone) -> Date? {
        formatter(pattern, timeZone: timeZone).date(from: value)
    }
}
