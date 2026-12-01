import Foundation

/// When a backup runs on its own.
public enum BackupSchedule: Codable, Hashable, Sendable {
    case manual
    /// Every N minutes after the last successful backup (the app offers 1–24 hours; 5 minutes in debug builds).
    case interval(minutes: Int)
    case daily(hour: Int, minute: Int)
    /// `weekday` uses Calendar numbering: 1 = Sunday … 7 = Saturday.
    case weekly(weekday: Int, hour: Int, minute: Int)

    /// The first scheduled time after `date`, or nil for manual backups.
    public func nextRun(after date: Date, calendar: Calendar = .current) -> Date? {
        switch self {
        case .manual:
            return nil
        case .interval(let minutes):
            return date.addingTimeInterval(TimeInterval(max(minutes, 1) * 60))
        case .daily(let hour, let minute):
            return calendar.nextDate(after: date, matching: DateComponents(hour: hour, minute: minute), matchingPolicy: .nextTime)
        case .weekly(let weekday, let hour, let minute):
            return calendar.nextDate(after: date, matching: DateComponents(hour: hour, minute: minute, weekday: weekday), matchingPolicy: .nextTime)
        }
    }

    /// When a backup is next due. A time in the past means it was missed (the Mac was asleep
    /// or the app wasn't running) and should run now. After a failure, it waits `retryDelay`
    /// before trying again instead of retrying in a tight loop.
    public func dueDate(
        lastSuccess: Date?,
        lastAttempt: Date?,
        lastAttemptFailed: Bool,
        created: Date,
        retryDelay: TimeInterval = 30 * 60,
        calendar: Calendar = .current
    ) -> Date? {
        guard let scheduled = nextRun(after: lastSuccess ?? created, calendar: calendar) else { return nil }
        if lastAttemptFailed, let lastAttempt {
            // A missed slot retries after the delay; a failed manual run waits for the next slot.
            return max(scheduled, lastAttempt.addingTimeInterval(retryDelay))
        }
        return scheduled
    }

    public var summary: String {
        switch self {
        case .manual:
            return "Manually"
        case .interval(let minutes):
            if minutes < 60 { return "Every \(minutes) minutes" }
            let hours = minutes / 60
            return hours == 1 ? "Every hour" : "Every \(hours) hours"
        case .daily(let hour, let minute):
            return "Daily at \(Self.timeString(hour: hour, minute: minute))"
        case .weekly(let weekday, let hour, let minute):
            let symbols = Calendar.current.weekdaySymbols
            let day = symbols.indices.contains(weekday - 1) ? symbols[weekday - 1] : "?"
            return "\(day)s at \(Self.timeString(hour: hour, minute: minute))"
        }
    }

    static func timeString(hour: Int, minute: Int) -> String {
        let date = Calendar.current.date(from: DateComponents(hour: hour, minute: minute)) ?? .now
        return date.formatted(date: .omitted, time: .shortened)
    }
}
