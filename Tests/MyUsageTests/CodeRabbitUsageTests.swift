import XCTest
@testable import MyUsage

final class CodeRabbitUsageTests: XCTestCase {
    /// Loads one synthetic response body from `Fixtures/`.
    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"),
                                "Missing fixture \(name).json")
        return try Data(contentsOf: url)
    }

    /// Parses a hard-coded ISO 8601 timestamp with fractional seconds for comparison with decoded dates.
    private func instant(_ text: String) -> Date {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return parser.date(from: text)!
    }

    private let enUS = Locale(identifier: "en_US")

    // MARK: Requests

    func testTheSessionRequestCarriesTheCookieAndUserAgentWithoutInputOrOrganization() {
        // Arrange
        let cookie = "sess_fake_1"

        // Act
        let request = CodeRabbitUsage.sessionRequest(cookie: cookie, userAgent: "MyUsage/2.0")

        // Assert
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString, "https://app.coderabbit.ai/trpc/session.getSession")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "cr-session=sess_fake_1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "MyUsage/2.0")
        XCTAssertNil(request.value(forHTTPHeaderField: "x-coderabbitai-organization"))
    }

    func testTheUserRequestSendsTheCurrentOrganizationAsPercentEncodedInputWithoutTheOrganizationHeader() {
        // Arrange
        let organization = "org_test_1"

        // Act
        let request = CodeRabbitUsage.userRequest(cookie: "sess_fake_1", userAgent: "MyUsage/2.0",
                                                  currentOrgID: organization)

        // Assert
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString,
                       "https://app.coderabbit.ai/trpc/session.getUser?input=%7B%22currentOrgId%22%3A%22org_test_1%22%7D")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "cr-session=sess_fake_1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "MyUsage/2.0")
        XCTAssertNil(request.value(forHTTPHeaderField: "x-coderabbitai-organization"))
    }

    func testTheHistoryRequestSendsTheSevenDayInputAndTheOrganizationHeader() {
        // Arrange
        let zone = "Asia/Tokyo"

        // Act
        let request = CodeRabbitUsage.historyRequest(cookie: "sess_fake_1", userAgent: "MyUsage/2.0",
                                                     userName: "octo-user", organizationID: "org_test_1",
                                                     timeZoneID: zone)

        // Assert
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString,
                       "https://app.coderabbit.ai/trpc/rateLimit.reviewCapacityUserHistory?input="
                       + "%7B%22deferFindings%22%3Atrue%2C%22limit%22%3A500%2C%22timeZone%22%3A%22Asia%2FTokyo%22"
                       + "%2C%22username%22%3A%22octo-user%22%2C%22windowDays%22%3A7%7D")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-coderabbitai-organization"), "org_test_1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "cr-session=sess_fake_1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "MyUsage/2.0")
    }

    // MARK: Session and user

    func testTheSessionDecoderReadsOnlyTheCurrentOrganization() throws {
        // Arrange
        let body = try fixture("session")

        // Act
        let session = try CodeRabbitUsage.session(from: body)

        // Assert
        XCTAssertEqual(session, CodeRabbitUsage.SessionInfo(currentOrgID: "org_test_1"))
    }

    func testTheUserDecoderBuildsTheOwnerAccountStringAndOrganization() throws {
        // Arrange
        let body = try fixture("user")

        // Act
        let user = try CodeRabbitUsage.user(from: body)

        // Assert
        XCTAssertEqual(user, CodeRabbitUsage.UserInfo(account: "github:1000001", userName: "octo-user",
                                                      organizationID: "org_test_1", organizationName: "laststance"))
    }

    // MARK: Mapping

    func testABoundedBandShowsUsedOfThresholdWithPercentAndTheNewestEventTime() throws {
        // Arrange
        let body = try fixture("history_bounded")

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .bounded(hourly: 10, used: 45, threshold: 50, percent: 90,
                                                observed: instant("2026-11-28T09:51:12.345Z"),
                                                observedText: "Nov 28, 2026 at 18:51"))
        XCTAssertEqual(reading.activity, ActivityReading(
            period: "Nov 21, 2026 at 18:51 – Nov 28, 2026 at 18:51 (Asia/Tokyo)",
            timezone: "Asia/Tokyo",
            days: [
                UsageDay(date: "2026-11-21", within: 3, limited: 0, credits: 0),
                UsageDay(date: "2026-11-22", within: 2, limited: 7, credits: 0),
                UsageDay(date: "2026-11-23", within: 0, limited: 0, credits: 0),
                UsageDay(date: "2026-11-24", within: 4, limited: 0, credits: 0),
                UsageDay(date: "2026-11-25", within: 5, limited: 0, credits: 0),
                UsageDay(date: "2026-11-26", within: 6, limited: 0, credits: 0),
                UsageDay(date: "2026-11-27", within: 8, limited: 0, credits: 0),
                UsageDay(date: "2026-11-28", within: 10, limited: 0, credits: 0)
            ]))
        XCTAssertTrue(reading.activity.isValid)
    }

    func testAPayloadWrappedInJsonByATransformerReadsTheSameAsAPlainOne() throws {
        // Arrange
        let body = try fixture("history_json_wrapped")

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .bounded(hourly: 10, used: 45, threshold: 50, percent: 90,
                                                observed: instant("2026-11-28T09:51:12.345Z"),
                                                observedText: "Nov 28, 2026 at 18:51"))
        XCTAssertEqual(reading.activity.days.count, 8)
    }

    func testAnOpenEndedBandShowsTheCountWithoutAThreshold() throws {
        // Arrange
        let body = try fixture("history_open_ended")

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .openEnded(hourly: 4, used: 83,
                                                  observed: instant("2026-11-28T09:51:12.345Z"),
                                                  observedText: "Nov 28, 2026 at 18:51"))
    }

    func testAWeekWithoutEventsOrTransitionsShowsNoActivityAndStillDrawsTheChart() throws {
        // Arrange
        let body = try fixture("history_no_activity")

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .noActivity)
        XCTAssertEqual(reading.activity.days.map(\.date), [
            "2026-11-21", "2026-11-22", "2026-11-23", "2026-11-24",
            "2026-11-25", "2026-11-26", "2026-11-27", "2026-11-28"
        ])
        XCTAssertEqual(reading.activity.days.map(\.total), [0, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertTrue(reading.activity.isValid)
    }

    func testALastTransitionNewerThanTheNewestEventBecomesTheCurrentBand() throws {
        // Arrange
        let body = try fixture("history_transition_newer")

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .bounded(hourly: 8, used: 52, threshold: 60, percent: 87,
                                                observed: instant("2026-11-28T08:30:00.000Z"),
                                                observedText: "Nov 28, 2026 at 17:30"))
    }

    func testATransitionOnADayWithoutDecisionsIsValidAndObservedAtItsChangeTime() throws {
        // Arrange
        let body = try fixture("history_transition_quiet_day")

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .bounded(hourly: 10, used: 30, threshold: 50, percent: 60,
                                                observed: instant("2026-11-28T01:15:00.000Z"),
                                                observedText: "Nov 28, 2026 at 10:15"))
        XCTAssertEqual(reading.activity.days.last, UsageDay(date: "2026-11-28", within: 0, limited: 0, credits: 0))
    }

    // MARK: Rules

    func testAnUnknownBandLabelFailsTheBandLabelRule() throws {
        // Arrange
        let body = try fixture("history_bad_band_label")

        // Act
        XCTAssertThrowsError(try CodeRabbitUsage.reading(from: body, locale: enUS)) { error in
            // Assert
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError, CodeRabbitUsage.FormatError(rule: "band_label"))
        }
    }

    func testANewestEventFromAnEarlierDayThanTheNewestBusyDayFailsTheCurrentRecordDateRule() throws {
        // Arrange
        let body = try fixture("history_event_before_newest_day")

        // Act
        XCTAssertThrowsError(try CodeRabbitUsage.reading(from: body, locale: enUS)) { error in
            // Assert
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError,
                           CodeRabbitUsage.FormatError(rule: "current_record_date"))
        }
    }

    func testADayWhoseOutcomesDoNotAddUpFailsTheDayTotalRule() throws {
        // Arrange
        let body = try fixture("history_day_total_mismatch")

        // Act
        XCTAssertThrowsError(try CodeRabbitUsage.reading(from: body, locale: enUS)) { error in
            // Assert
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError, CodeRabbitUsage.FormatError(rule: "day_total"))
        }
    }

    func testAnEventWithoutItsUsedCountFailsTheMissingFieldRule() throws {
        // Arrange
        let body = try fixture("history_missing_field")

        // Act
        XCTAssertThrowsError(try CodeRabbitUsage.reading(from: body, locale: enUS)) { error in
            // Assert
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError, CodeRabbitUsage.FormatError(rule: "missing_field"))
        }
    }

    func testARefillRateSentAsTextFailsTheWrongTypeRule() throws {
        // Arrange
        let body = try fixture("history_wrong_type")

        // Act
        XCTAssertThrowsError(try CodeRabbitUsage.reading(from: body, locale: enUS)) { error in
            // Assert
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError, CodeRabbitUsage.FormatError(rule: "wrong_type"))
        }
    }

    func testABodyWithoutTheTrpcResultEnvelopeFailsTheEnvelopeRule() throws {
        // Arrange
        let body = try fixture("history_bad_envelope")

        // Act
        XCTAssertThrowsError(try CodeRabbitUsage.reading(from: body, locale: enUS)) { error in
            // Assert
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError, CodeRabbitUsage.FormatError(rule: "envelope"))
        }
    }

    func testASessionWithoutACurrentOrganizationFailsTheMissingFieldRule() throws {
        // Arrange
        let body = try fixture("session_missing_org")

        // Act
        XCTAssertThrowsError(try CodeRabbitUsage.session(from: body)) { error in
            // Assert
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError, CodeRabbitUsage.FormatError(rule: "missing_field"))
        }
    }

    // MARK: Error bodies

    func testAnUnauthorizedErrorBodyYieldsTheUnauthorizedCode() throws {
        // Arrange
        let body = try fixture("error_unauthorized")

        // Act
        let code = CodeRabbitUsage.errorCode(from: body)

        // Assert
        XCTAssertEqual(code, "UNAUTHORIZED")
    }

    func testAMissingOrganizationHeaderErrorBodyYieldsTheBadRequestCode() throws {
        // Arrange
        let body = try fixture("error_bad_request")

        // Act
        let code = CodeRabbitUsage.errorCode(from: body)

        // Assert
        XCTAssertEqual(code, "BAD_REQUEST")
    }

    func testAnErrorCodeThatIsFreeTextIsNotPassedOn() {
        // Arrange
        let body = Data(#"{"error":{"message":"x","data":{"code":"tok_fake_access leaked"}}}"#.utf8)

        // Act
        let code = CodeRabbitUsage.errorCode(from: body)

        // Assert
        XCTAssertNil(code)
    }

    // MARK: Leakage

    func testNoDecoderErrorContainsTextFromTheResponse() throws {
        // Arrange
        let failingBodies: [(name: String, decode: (Data) throws -> Void)] = [
            ("session_missing_org", { _ = try CodeRabbitUsage.session(from: $0) }),
            ("history_bad_band_label", { _ = try CodeRabbitUsage.reading(from: $0, locale: Locale(identifier: "en_US")) }),
            ("history_event_before_newest_day", { _ = try CodeRabbitUsage.reading(from: $0, locale: Locale(identifier: "en_US")) }),
            ("history_day_total_mismatch", { _ = try CodeRabbitUsage.reading(from: $0, locale: Locale(identifier: "en_US")) }),
            ("history_missing_field", { _ = try CodeRabbitUsage.reading(from: $0, locale: Locale(identifier: "en_US")) }),
            ("history_wrong_type", { _ = try CodeRabbitUsage.reading(from: $0, locale: Locale(identifier: "en_US")) }),
            ("history_bad_envelope", { _ = try CodeRabbitUsage.reading(from: $0, locale: Locale(identifier: "en_US")) }),
            ("error_unauthorized", { _ = try CodeRabbitUsage.user(from: $0) })
        ]
        let responseText = ["tok_fake", "octo", "example.invalid", "laststance", "org_test_1", "unlimited",
                            "ten per hour", "Asia/Tokyo", "evt_test", "2026-11", "Cookie session"]

        for (name, decode) in failingBodies {
            // Act
            var caught: Error?
            do { try decode(try fixture(name)) } catch { caught = error }

            // Assert
            let error = try XCTUnwrap(caught, "\(name) should fail")
            let texts = [String(describing: error), String(reflecting: error), error.localizedDescription]
            for text in texts {
                for fragment in responseText {
                    XCTAssertFalse(text.contains(fragment), "\(name) error exposes \(fragment): \(text)")
                }
            }
        }
    }

    // MARK: Found in review

    func testDayCountsNearTheIntegerLimitsAreAFormatChangeAndNotACrash() throws {
        // Arrange
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: try fixture("history_bounded")) as? [String: Any])
        var result = try XCTUnwrap(root["result"] as? [String: Any])
        var data = try XCTUnwrap(result["data"] as? [String: Any])
        var days = try XCTUnwrap(data["days"] as? [[String: Any]])
        days[0]["total_decisions"] = 9_223_372_036_854_775_807
        days[0]["blocked_decisions"] = -1
        data["days"] = days
        result["data"] = data
        root["result"] = result
        let body = try JSONSerialization.data(withJSONObject: root)

        // Act and Assert
        XCTAssertThrowsError(try CodeRabbitUsage.reading(from: body, locale: enUS)) { error in
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError, CodeRabbitUsage.FormatError(rule: "day_total"))
        }
    }

    func testAnOlderEventAndAnEarlierTransitionThatLackFieldsDoNotStopTheReading() throws {
        // Arrange
        let body = try fixture("history_older_records_incomplete")

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .bounded(hourly: 10, used: 45, threshold: 50, percent: 90,
                                                observed: instant("2026-11-28T09:51:12.345Z"),
                                                observedText: "Nov 28, 2026 at 18:51"))
        XCTAssertEqual(reading.activity.days.count, 8)
    }

    // MARK: Follow-ups of the 1.2.0 review (#8)

    /// A history fixture with its `days` changed by `change`, re-encoded in the same envelope.
    private func history(_ name: String, changingDays change: (inout [[String: Any]]) -> Void) throws -> Data {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: try fixture(name)) as? [String: Any])
        var result = try XCTUnwrap(root["result"] as? [String: Any])
        var data = try XCTUnwrap(result["data"] as? [String: Any])
        var days = try XCTUnwrap(data["days"] as? [[String: Any]])
        change(&days)
        data["days"] = days
        result["data"] = data
        root["result"] = result
        return try JSONSerialization.data(withJSONObject: root)
    }

    // Value: protects=a week whose day totals count reviews never reads "No review activity", even when the
    //   history names no event and no transition; fails_when=the refill says no activity beside a busy day;
    //   why_new=decision on #8; seam=none; no_claim=how the live server fills its lists
    func testDayTotalsWithReviewsButNoEventOrTransitionDoNotClaimNoActivity() throws {
        // Arrange
        let body = try history("history_no_activity") { days in
            days[7]["total_decisions"] = 3
            days[7]["within_capacity_decisions"] = 3
        }

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .bandUnknown)
        XCTAssertNil(reading.refill.rate)
        XCTAssertEqual(reading.activity.days.last, UsageDay(date: "2026-11-28", within: 3, limited: 0, credits: 0))
    }

    // Value: protects=a day the history leaves out is drawn as a day without reviews, so every later bar keeps
    //   its date; fails_when=the chart closes the gap and shifts the bars; why_new=decision on #8; seam=none;
    //   no_claim=days missing before the first or after the last day the history names
    func testADayMissingFromTheHistoryIsDrawnAsADayWithoutReviews() throws {
        // Arrange
        let body = try history("history_bounded") { days in days.remove(at: 3) }

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.activity.days.map(\.date), [
            "2026-11-21", "2026-11-22", "2026-11-23", "2026-11-24",
            "2026-11-25", "2026-11-26", "2026-11-27", "2026-11-28"
        ])
        XCTAssertEqual(reading.activity.days[3], UsageDay(date: "2026-11-24", within: 0, limited: 0, credits: 0))
        XCTAssertTrue(reading.activity.isValid)
    }
}
