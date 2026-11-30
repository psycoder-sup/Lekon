import Foundation

public struct DateResolver: Sendable {
    public let timeZone: TimeZone
    public init(timeZone: TimeZone = .autoupdatingCurrent) { self.timeZone = timeZone }
    public var calendar: Calendar { var value = Calendar(identifier: .gregorian); value.timeZone = timeZone; return value }
    public func day(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }
    public func date(_ day: String) throws -> Date {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, day.count == 10,
              let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])), self.day(date) == day else {
            throw LekonError("Use a valid ISO date such as 2026-11-03.")
        }
        return date
    }
    public func resolve(_ input: String, now: Date) throws -> Due {
        let cleaned = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let phrase = cleaned.lowercased()
        if phrase.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil {
            _ = try date(phrase); return Due(day: phrase, timeZone: timeZone.identifier)
        }
        if phrase.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}t"#, options: .regularExpression) != nil {
            guard phrase.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}t(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?(?:z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])$"#, options: .regularExpression) != nil else {
                throw LekonError("Use an RFC3339 timestamp with seconds and an explicit offset, such as 2026-11-03T09:00:00+09:00.")
            }
            _ = try date(String(phrase.prefix(10)))
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let parsed = iso.date(from: cleaned) ?? ISO8601DateFormatter().date(from: cleaned)
            guard let parsed else { throw LekonError("Use an RFC3339 timestamp with an explicit offset, such as 2026-11-03T09:00:00+09:00.") }
            return Due(instant: parsed, timeZone: timeZone.identifier)
        }
        let regex = try NSRegularExpression(pattern: #"^(today|tomorrow|(?:next )?(?:sun(?:day)?|mon(?:day)?|tue(?:sday)?|wed(?:nesday)?|thu(?:rsday)?|fri(?:day)?|sat(?:urday)?))(?: (?:at )?([0-9]{1,2})(?::([0-9]{2}))?\s*(am|pm)?)?$"#)
        let ns = phrase as NSString
        guard let match = regex.firstMatch(in: phrase, range: NSRange(location: 0, length: ns.length)) else {
            throw LekonError("Unrecognized due date. Use YYYY-MM-DD, an RFC3339 timestamp, today, tomorrow 9am, or next fri 14:30.")
        }
        func group(_ i: Int) -> String? { let r = match.range(at: i); return r.location == NSNotFound ? nil : ns.substring(with: r) }
        let base = group(1)!
        var target = calendar.startOfDay(for: now)
        if base == "tomorrow" { target = calendar.date(byAdding: .day, value: 1, to: target)! }
        else if base != "today" {
            let names = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
            let name = base.replacingOccurrences(of: "next ", with: "")
            let weekday = names.firstIndex(of: String(name.prefix(3)))! + 1
            var distance = (weekday - calendar.component(.weekday, from: target) + 7) % 7
            if distance == 0 { distance = 7 }
            target = calendar.date(byAdding: .day, value: distance, to: target)!
        }
        guard let hourText = group(2) else { return Due(day: day(target), timeZone: timeZone.identifier) }
        guard var hour = Int(hourText), let minute = Int(group(3) ?? "0") else { throw LekonError("Use a valid time from 00:00 to 23:59.") }
        if let meridiem = group(4) {
            guard (1...12).contains(hour) else { throw LekonError("Use a time from 1am to 12pm, or 00:00 to 23:59.") }
            hour = hour % 12 + (meridiem == "pm" ? 12 : 0)
        }
        guard (0...23).contains(hour), (0...59).contains(minute) else { throw LekonError("Use a valid time from 00:00 to 23:59.") }
        var components = calendar.dateComponents([.year, .month, .day], from: target)
        components.hour = hour; components.minute = minute; components.second = 0
        guard let instant = calendar.date(from: components), calendar.component(.hour, from: instant) == hour, calendar.component(.minute, from: instant) == minute else {
            throw LekonError("That local time does not exist because of daylight saving time. Choose another time.")
        }
        return Due(instant: instant, timeZone: timeZone.identifier)
    }
    public func text(_ due: Due) -> String {
        if let day = due.day { return day }
        // Whole seconds are enough for a task due time, and ISO8601DateFormatter drops fractions.
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: due.timeZone) ?? timeZone
        return formatter.string(from: due.instant!)
    }
    public func dueDay(_ due: Due) -> String { due.day ?? day(due.instant!) }
}
