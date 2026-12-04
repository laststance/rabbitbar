import Foundation

/// How a meter's numbers are judged for colour.
///
/// An allowance warns as it fills up. A credit warns when it is about to expire with money left.
enum MeterKind: String, Codable, Sendable {
    /// A quota that resets, such as a weekly limit: the used share is what matters.
    case allowance
    /// A grant of credit that expires: what is left and how soon it ends is what matters.
    case credit
}

/// One row of a provider card. ``ProviderSection`` draws it.
enum QuotaLine: Equatable, Codable, Sendable {
    /// label | bar (the used share) | value | countdown to `ends`.
    case meter(label: String, usedPercent: Double, value: String, ends: Date?, kind: MeterKind)
    /// label | value.
    case amount(label: String, value: String)
}

/// One account's last reading in the form the popover draws: a title, a plan badge and rows.
///
/// A ``QuotaSource`` builds it from a response, keeps it in preferences and hands it to ``ProviderModel``. It
/// holds nothing of the sign-in: numbers, labels and dates only.
struct QuotaCard: Equatable, Codable, Sendable, Identifiable {
    /// The organization uuid for Claude Console, `muse` for Muse.
    let id: String
    /// The account label shown above the rows.
    var title: String
    /// A line of its own under the title that tells this card from another with the same title: the organization's
    /// name, a part of its id, or both. The provider sets it when it lists its cards; a stored reading has none.
    var subtitle: String? = nil
    /// The plan name shown beside the title, when the service names one.
    var badge: String?
    var lines: [QuotaLine]
    /// When this reading was taken.
    var retrieved: Date
}

/// Why a card could not be refreshed. The card keeps its last reading and is drawn dimmed with one caption.
enum QuotaProblem: Equatable, Codable, Sendable {
    /// The stored sign-in was rejected, or its Keychain item is gone.
    case signInEnded
    /// The sign-in works and may not read this organization's billing.
    case accessDenied
    /// A response broke the validation rule named here, one of ``ProviderRule``.
    case formatChanged(rule: String)
    /// The server refused, was busy, or answered with a bot challenge.
    case unavailable(status: String)
    /// No reply arrived in time.
    case offline
    /// macOS would have had to ask before it released the stored sign-in: the login keychain is locked, or an
    /// earlier build that was signed ad hoc wrote the item, which no later build may read.
    case keychainLocked
    /// The Keychain or Chrome's store could not be read or written.
    case unexpected(code: String)

    /// Whether the card asks for the provider's own button.
    ///
    /// That press reads the sign-in from Chrome again and stores it anew. Refresh cannot repair an ended
    /// sign-in, and it repairs one the Keychain kept back only when the login keychain was merely locked, so
    /// ``ProviderModel`` draws the button for a provider whose only card has such a problem.
    var needsPress: Bool {
        switch self {
        case .signInEnded, .keychainLocked: return true
        case .accessDenied, .formatChanged, .unavailable, .offline, .unexpected: return false
        }
    }

    /// The log code of a read that ended in this problem.
    var logCode: ReadLogCode {
        switch self {
        case .signInEnded: return .signInExpired
        case .accessDenied, .unavailable: return .unavailable
        case .formatChanged: return .formatChanged
        case .offline: return .offline
        case .unexpected, .keychainLocked: return .unexpected
        }
    }

    /// The extra log field that names the cause, without any text from a response.
    var logDetail: String? {
        switch self {
        case .accessDenied: return "status=billing_denied"
        case .formatChanged(let rule): return "rule=\(rule)"
        case .unavailable(let status): return "status=\(status)"
        case .unexpected(let code): return "error=\(code)"
        // The name the log already used for this cause, so that the README's explanation of it still holds.
        case .keychainLocked: return "error=keychain:locked"
        case .signInEnded, .offline: return nil
        }
    }
}

/// The validation rules a response of a new provider can break.
///
/// The raw value is what the log line carries after `rule=` and what the popover shows. A test checks that the
/// README has a row for every case, so the list cannot drift from the documentation.
enum ProviderRule: String, CaseIterable {
    /// The organization list is not a JSON array of objects.
    case consoleOrganizations = "console_organizations"
    /// An organization's `uuid` is missing or has an unexpected form.
    case consoleOrganizationID = "console_organization_id"
    /// The credits response is not a JSON object.
    case consoleCredits = "console_credits"
    /// `amount` is missing or not a whole number.
    case consoleAmount = "console_amount"
    /// `currency` is not three letters.
    case consoleCurrency = "console_currency"
    /// `balance.credits.exponent` is not a whole number from 0 to 4.
    case consoleExponent = "console_exponent"
    /// `promo_tranches` or `tranches` is neither an array nor null.
    case consoleTranches = "console_tranches"
    /// A grant's granted or remaining amount is missing or not a whole number.
    case consoleGrantAmount = "console_grant_amount"
    /// The subscription action of muse.ai could not be found, or the one found was refused as well.
    case museAction = "muse_action"
    /// The subscription response has no success row with a percentage.
    case museResponse = "muse_response"
    /// Antigravity's reply has no group with a weekly or five-hour limit.
    case antigravityResponse = "antigravity_response"
}

/// Formats and colour rules shared by every provider card.
enum Quota {
    /// The colour a bar or a countdown is drawn in.
    enum Tint: Equatable {
        case normal, warning, critical
    }

    /// The time left until `end`, in at most two units: `16d 8h`, `4h 12m`, `38m`.
    ///
    /// Minutes are rounded up, so the text never promises less time than is left by more than a minute. A unit
    /// that is zero is left out, from 100 days on the hours are left out too, and an end that is not in the
    /// future reads `now`.
    ///
    /// - Parameters:
    ///   - end: When the allowance resets or the credit expires.
    ///   - now: The moment the countdown is read at.
    static func countdown(to end: Date, now: Date) -> String {
        let seconds = end.timeIntervalSince(now)
        guard seconds > 0 else { return "now" }
        let minutes = Int((seconds / 60).rounded(.up))
        let days = minutes / 1440
        let hours = (minutes % 1440) / 60
        let rest = minutes % 60
        // With a day or more left the minutes are noise, and so are the hours of a span of months.
        if days >= 100 { return "\(days)d" }
        if days > 0 { return hours > 0 ? "\(days)d \(hours)h" : "\(days)d" }
        if hours > 0 { return rest > 0 ? "\(hours)h \(rest)m" : "\(hours)h" }
        return "\(rest)m"
    }

    /// An amount of money given in minor units, such as `$200.00` or `-$0.44`.
    ///
    /// - Parameters:
    ///   - minor: The amount in the currency's minor unit, cents for USD.
    ///   - exponent: How many decimal places the minor unit has; 2 for cents.
    ///   - currency: The ISO 4217 code.
    static func money(minor: Int, exponent: Int, currency: String) -> String {
        var amount = Decimal(minor)
        for _ in 0..<max(0, exponent) { amount /= 10 }
        // One fixed locale, so the text is the same on every Mac and in every test.
        return amount.formatted(.currency(code: currency).locale(Locale(identifier: "en_US")))
    }

    /// A share as a whole percentage, such as `9%`.
    static func percent(_ value: Double) -> String {
        "\(Int(value.rounded()))%"
    }

    /// The colour of a meter's bar: an allowance turns orange from 70 % used and red from 90 %.
    static func barTint(usedPercent: Double, kind: MeterKind) -> Tint {
        guard kind == .allowance else { return .normal }
        if usedPercent >= 90 { return .critical }
        return usedPercent >= 70 ? .warning : .normal
    }

    /// The colour of a meter's countdown: a credit with money left turns orange in its last 72 hours.
    static func countdownTint(usedPercent: Double, ends: Date?, kind: MeterKind, now: Date) -> Tint {
        guard kind == .credit, usedPercent < 100, let ends else { return .normal }
        let left = ends.timeIntervalSince(now)
        return left > 0 && left < 72 * 3600 ? .warning : .normal
    }

    /// Parses an ISO 8601 timestamp with or without fractional seconds.
    ///
    /// A timestamp that names no time zone is read as UTC: the Console's grants end at midnight UTC.
    ///
    /// - Returns: The moment, or `nil` when the text is not such a timestamp.
    static func timestamp(_ text: String) -> Date? {
        var text = text
        // `2026-12-16T00:00:00` and `2026-12-16T00:00:00.000` carry no zone.
        if text.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?$"#, options: .regularExpression) != nil {
            text += "Z"
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }
}
