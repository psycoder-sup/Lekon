import Foundation
import LekonCore

/// The "Carried since" flag on a carried Today row, worded as the iPhone app words it.
enum CarriedFlag {
    /// "Carried since Mon", the date once it is a week or more back, and "· 3rd day" once a task has been carried more than once.
    static func text(_ item: CarriedTask, now: Date = Date(), timeZone: TimeZone = .autoupdatingCurrent) -> String {
        let resolver = DateResolver(timeZone: timeZone)
        guard let since = try? resolver.date(item.since) else { return "" }
        let days = resolver.calendar.dateComponents([.day], from: since, to: resolver.calendar.startOfDay(for: now)).day ?? 0
        var style = Date.FormatStyle.dateTime
        style.timeZone = timeZone
        style.locale = Locale(identifier: "en_US_POSIX")
        let label = days < 7 ? since.formatted(style.weekday(.abbreviated)) : since.formatted(style.month(.abbreviated).day())
        return item.day >= 3 ? "Carried since \(label) · \(ordinal(item.day)) day" : "Carried since \(label)"
    }

    static func ordinal(_ n: Int) -> String {
        let suffix = (11...13).contains(n % 100) ? "th" : [1: "st", 2: "nd", 3: "rd"][n % 10] ?? "th"
        return "\(n)\(suffix)"
    }
}
