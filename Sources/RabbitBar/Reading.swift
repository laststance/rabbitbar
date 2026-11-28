import Foundation

/// One refill band as reported by the current user's dashboard.
struct RateReading: Codable, Equatable {
    let hourly: Double
    let used: Int
    let threshold: Int
    let percent: Double
    let observed: String?

    var isValid: Bool {
        hourly.isFinite && hourly >= 0 && used >= 0 && threshold > 0 && (0...100).contains(percent)
    }
}

/// Source-local calendar date and mutually exclusive review outcomes.
struct UsageDay: Codable, Equatable, Identifiable {
    let date: String
    let within: Int
    let limited: Int
    let credits: Int
    var id: String { date }
    var total: Int { within + limited + credits }
}

/// One interval from the personal chart. Its boundaries may cover partial days.
struct ActivityReading: Codable, Equatable {
    let period: String
    let timezone: String
    let days: [UsageDay]

    /// The chart opens on the busiest day, breaking ties by the latest source-local date.
    /// While exploring the chart, a chosen date stays selected as long as it is in the interval.
    func selectedDay(for date: String?) -> UsageDay? {
        if let date, let chosen = days.first(where: { $0.date == date }) { return chosen }
        return days.max { ($0.total, $0.date) < ($1.total, $1.date) }
    }

    var isValid: Bool {
        guard !period.isEmpty, !timezone.isEmpty, !days.isEmpty,
              days.count <= 366 else { return false }
        var last = ""
        for day in days {
            // Compare ISO calendar labels without reinterpreting them in the Mac's timezone.
            guard day.date.count == 10, day.date > last,
                  day.date.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil,
                  Self.isCalendarDate(day.date),
                  [day.within, day.limited, day.credits].allSatisfy({ (0...100_000_000).contains($0) })
            else { return false }
            last = day.date
        }
        return true
    }

    /// Rejects labels such as `2026-02-30` that match the ISO shape but name no Gregorian day.
    ///
    /// The page reader applies the same rule. This check protects saved panels restored by the native app.
    ///
    /// @param label - A `YYYY-MM-DD` label whose shape the caller has already checked.
    /// @returns Whether the label names a real day. Leap days such as `2024-02-29` remain valid.
    private static func isCalendarDate(_ label: String) -> Bool {
        let parts = label.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return false }
        var calendar = Calendar(identifier: .gregorian)
        // UTC keeps the check independent of the Mac's timezone and daylight-saving transitions.
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let components = DateComponents(calendar: calendar, year: parts[0], month: parts[1], day: parts[2])
        return components.isValidDate
    }
}

/// Decoded result of one rendered dashboard navigation, before values enter the UI or cache.
struct PageResult: Codable {
    let state: String
    let account: String?
    let organization: String?
    let rate: RateReading?
    let activity: ActivityReading?
    let message: String?
    var tabID: Int? = nil
    var reusedDocument: Bool? = nil
    var documentTimeOrigin: Double? = nil
    // The native Chrome source attaches its observed process launch to the read before the coordinator accepts it.
    var chromeInstance: String? = nil

    /// Both browser readers and the coordinator require the same personal identity before accepting a dashboard result.
    var verifiedIdentity: (account: String, organization: String)? {
        guard state == "ready", let identity = account?.trimmingCharacters(in: .whitespacesAndNewlines),
              !identity.isEmpty, let organization, organization.lowercased() == "laststance" else { return nil }
        return (identity, organization)
    }
}

/// One local identity record. Retrieval dates and the previous visible rate have different lifetimes.
struct SavedUsage: Codable {
    let account: String
    let organization: String
    var rate: RateReading?
    var rateRetrieved: Date?
    var activity: ActivityReading?
    var activityRetrieved: Date?
    var previousVisitRate: Double?
    var tabID: Int? = nil
    var documentTimeOrigin: Double? = nil
}
