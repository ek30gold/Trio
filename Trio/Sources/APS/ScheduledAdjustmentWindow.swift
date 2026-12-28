import Foundation

/// The time a scheduled Override or Temp Target is meant to run.
struct ScheduledAdjustmentWindow: Equatable {
    /// How far ahead a start can be scheduled.
    static let maxLeadTime: TimeInterval = 72 * 3600

    let start: Date
    /// Nil for an indefinite Override, which runs until it is stopped.
    let end: Date?

    init(start: Date, durationMinutes: Decimal, indefinite: Bool = false) {
        self.start = start
        end = indefinite ? nil : start.addingTimeInterval(Double(truncating: durationMinutes as NSNumber) * 60)
    }

    /// Two scheduled adjustments of one kind must not overlap, or the later start would cut the earlier one short.
    /// One that starts exactly when another ends does not overlap it.
    func overlaps(_ other: ScheduledAdjustmentWindow) -> Bool {
        start < (other.end ?? .distantFuture) && other.start < (end ?? .distantFuture)
    }

    /// Why this start cannot be scheduled, or nil when it can.
    func startProblem(now: Date = Date()) -> String? {
        if start <= now {
            return String(localized: "Choose a start time in the future.")
        }
        if start > now.addingTimeInterval(Self.maxLeadTime) {
            return String(localized: "Choose a start time within the next 72 hours.")
        }
        return nil
    }

    /// Drops the seconds. The pickers only show minutes, so 6:30:47 would start visibly late.
    static func wholeMinute(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60)
    }

    /// The starts a picker offers: from the next minute up to `maxLeadTime` ahead.
    static func selectableStarts(now: Date = Date()) -> ClosedRange<Date> {
        wholeMinute(now).addingTimeInterval(60) ... now.addingTimeInterval(maxLeadTime)
    }

    // MARK: - Display

    /// "Tomorrow, 6:30 AM – 8:00 AM", or "Tomorrow, 6:30 AM, until stopped" for an indefinite Override.
    var rangeText: String {
        guard let end else {
            return String(
                localized: "\(Self.dayAndTimeText(start)), until stopped",
                comment: "Scheduled override without an end; the value is a day and time, e.g. Tomorrow, 6:30 AM"
            )
        }
        return Self.dayText(start) + ", " + start.formattedTimeRange(to: end)
    }

    /// "Tomorrow, 8:00 AM", or "When you stop it" for an indefinite Override.
    var endText: String {
        end.map(Self.dayAndTimeText) ?? String(localized: "When you stop it", comment: "End of an indefinite override")
    }

    private static func dayAndTimeText(_ date: Date) -> String {
        dayText(date) + ", " + date.formatted(.timeOfDay)
    }

    /// "Today", "Tomorrow", else the weekday: no start is more than three days away.
    private static func dayText(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return String(localized: "Today") }
        if Calendar.current.isDateInTomorrow(date) { return String(localized: "Tomorrow") }
        return date.formatted(.dateTime.weekday(.abbreviated))
    }
}
