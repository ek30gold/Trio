import Foundation

/// Words the spoken IOB/COB answer. Old values get a warning, and values too old to act on are not spoken at all.
enum OnBoardAnswer {
    /// Older than this, the answer starts with a warning.
    static let warningAge: TimeInterval = 15 * 60
    /// Older than this, no value is given.
    static let maximumAge: TimeInterval = 30 * 60
    /// A value dated further ahead than this means the clock changed, so its age is unknown.
    private static let clockTolerance: TimeInterval = 60

    /// Whether the value is recent enough to give at all.
    static func isCurrent(_ reading: OnBoardReading, now: Date = Date()) -> Bool {
        (-clockTolerance ... maximumAge).contains(now.timeIntervalSince(reading.date))
    }

    static func text(
        for metric: OnBoardMetric,
        reading: OnBoardReading?,
        now: Date = Date(),
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        guard let reading else { return unavailable(metric) }

        let age = now.timeIntervalSince(reading.date)
        guard age >= -clockTolerance else { return unavailable(metric) }

        if age > maximumAge {
            let span = Duration.seconds(age).formattedSpokenTimeSpan(.largestTwoUnits, locale: locale)
            return tooOld(metric, span: span)
        }

        let answer = current(metric, value: reading.value, locale: locale)
        guard age > warningAge else { return answer }

        let span = Duration.seconds(age).formattedSpokenTimeSpan(.minutes, locale: locale)
        return String(
            localized: "Warning: this value is \(span) old. \(answer)",
            comment: "Siri answer; first %@ is a duration like \"22 minutes\", second %@ is the full IOB or COB sentence"
        )
    }

    private static func current(_ metric: OnBoardMetric, value: Decimal, locale: Locale) -> String {
        switch metric {
        case .iob:
            let iob = value.rounded(scale: 2)
            let amount = abs(iob).formattedIOB(locale: locale)
            // Spelled out, because a spoken minus sign is easy to miss
            if iob < 0 {
                return String(
                    localized: "You have negative \(amount) units of insulin on board.",
                    comment: "Siri answer; %@ is an amount like \"0.35\", spoken without its minus sign"
                )
            }
            if iob == 1 {
                return String(localized: "You have 1 unit of insulin on board.", comment: "Siri answer")
            }
            return String(
                localized: "You have \(amount) units of insulin on board.",
                comment: "Siri answer; %@ is an amount like \"2.35\""
            )
        case .cob:
            if value == 1 {
                return String(localized: "You have 1 gram of carbs on board.", comment: "Siri answer")
            }
            let amount = value.formatted(.number.precision(.fractionLength(0)).locale(locale))
            return String(
                localized: "You have \(amount) grams of carbs on board.",
                comment: "Siri answer; %@ is a whole number like \"18\""
            )
        }
    }

    private static func tooOld(_ metric: OnBoardMetric, span: String) -> String {
        switch metric {
        case .iob:
            return String(
                localized: "Your current insulin on board is unknown. The last value is \(span) old.",
                comment: "Siri answer; %@ is a duration like \"45 minutes\""
            )
        case .cob:
            return String(
                localized: "Your current carbs on board are unknown. The last value is \(span) old.",
                comment: "Siri answer; %@ is a duration like \"45 minutes\""
            )
        }
    }

    private static func unavailable(_ metric: OnBoardMetric) -> String {
        switch metric {
        case .iob:
            return String(localized: "Your insulin on board is unknown. Open Trio to check.", comment: "Siri answer")
        case .cob:
            return String(localized: "Your carbs on board are unknown. Open Trio to check.", comment: "Siri answer")
        }
    }
}
