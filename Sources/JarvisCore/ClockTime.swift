import Foundation

public enum ClockTime {
    /// The next moment at which the clock shows `text`, for example "15:40": today, or else tomorrow.
    public static func next(_ text: String, after now: Date = .now, in calendar: Calendar = .current) -> Date? {
        let parts = text.split(whereSeparator: { ":.".contains($0) }).map { Int($0) }
        guard parts.count == 2, let hour = parts[0], let minute = parts[1], (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        return calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: minute, second: 0), matchingPolicy: .nextTime)
    }
}
