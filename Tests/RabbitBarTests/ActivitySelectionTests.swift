import XCTest
@testable import RabbitBar

final class ActivitySelectionTests: XCTestCase {
    @MainActor func testDateRangeNamesBothYearsAcrossNewYearAndOnlyOneYearWithinTheSameYear() {
        // Arrange
        func period(_ first: String, _ last: String) -> String {
            let days = [first, last].map { UsageDay(date: $0, within: 1, limited: 0, credits: 0) }
            let activity = ActivityReading(period: "", timezone: "Asia/Tokyo", days: days)
            return DailyActivityView(activity: activity, showsPeriod: .constant(false))
                .shortPeriod(locale: Locale(identifier: "en_US@calendar=gregorian"))
        }

        // Act
        let acrossNewYear = period("2025-12-31", "2026-01-01")
        let withinOneYear = period("2026-01-01", "2026-01-02")

        // Assert
        XCTAssertEqual(acrossNewYear, "Dec 31, 2025 – Jan 1, 2026 · Asia/Tokyo")
        XCTAssertEqual(withinOneYear, "Jan 1 – Jan 2, 2026 · Asia/Tokyo")
    }

    @MainActor func testHijriNewYearShowsBothYearsEvenWhenBothDashboardDatesAreInJune() {
        // Arrange
        let days = ["2025-06-25", "2025-06-27"].map { UsageDay(date: $0, within: 1, limited: 0, credits: 0) }
        let activity = ActivityReading(period: "", timezone: "Asia/Tokyo", days: days)
        let view = DailyActivityView(activity: activity, showsPeriod: .constant(false))

        // Act
        let calendarLocale = Locale(identifier: "en_US@calendar=islamic-umalqura")
        let label = view.shortPeriod(locale: calendarLocale)
        let ticks = days.map { view.dayTick($0.date, locale: calendarLocale) }

        // Assert
        XCTAssertTrue(label.contains("1446"))
        XCTAssertTrue(label.contains("1447"))
        XCTAssertEqual(ticks, ["29", "2"])
    }

    @MainActor func testLongDateAxisKeepsTheFinalLabelClearOfItsNeighbor() {
        // Arrange
        let dayCount = 65

        // Act
        let labels = DailyActivityView.dateLabelIndices(dayCount: dayCount).sorted()

        // Assert
        XCTAssertEqual(labels, [0, 9, 18, 27, 37, 46, 55, 64])
    }

    func testChartOpensOnTheLargestCombinedStackEvenWhenAnotherDayHasMoreIncludedReviews() {
        // Arrange
        let activity = ActivityReading(period: "March 1–3", timezone: "Asia/Tokyo", days: [
            UsageDay(date: "2026-03-01", within: 8, limited: 0, credits: 0),
            UsageDay(date: "2026-03-02", within: 2, limited: 4, credits: 3),
            UsageDay(date: "2026-03-03", within: 1, limited: 0, credits: 0)
        ])

        // Act
        let selected = activity.selectedDay(for: nil)

        // Assert
        XCTAssertEqual(selected?.date, "2026-03-02")
        XCTAssertEqual(selected?.total, 9)
    }

    func testChartHighlightsTheLaterOfTwoEquallyBusyDays() {
        // Arrange
        let activity = ActivityReading(period: "March 1–3", timezone: "Asia/Tokyo", days: [
            UsageDay(date: "2026-03-01", within: 4, limited: 0, credits: 0),
            UsageDay(date: "2026-03-02", within: 1, limited: 2, credits: 1),
            UsageDay(date: "2026-03-03", within: 0, limited: 0, credits: 0)
        ])

        // Act
        let selected = activity.selectedDay(for: nil)

        // Assert
        XCTAssertEqual(selected?.date, "2026-03-02")
    }

    func testAnAllZeroPeriodOpensOnTheLatestDateAndAllowsAnOlderDateToBeInspected() {
        // Arrange
        let activity = ActivityReading(period: "March 1–2", timezone: "Asia/Tokyo", days: [
            UsageDay(date: "2026-03-01", within: 0, limited: 0, credits: 0),
            UsageDay(date: "2026-03-02", within: 0, limited: 0, credits: 0)
        ])

        // Act
        let initial = activity.selectedDay(for: nil)
        let chosen = activity.selectedDay(for: "2026-03-01")
        let expiredChoice = activity.selectedDay(for: "2026-02-28")

        // Assert
        XCTAssertEqual(initial?.date, "2026-03-02")
        XCTAssertEqual(initial?.total, 0)
        XCTAssertEqual(chosen?.date, "2026-03-01")
        XCTAssertEqual(expiredChoice?.date, "2026-03-02")
    }

    func testASavedChartNamingAnImpossibleDateCannotBeRestoredWhileARealLeapDayCan() {
        // Arrange
        func chart(_ date: String) -> ActivityReading {
            ActivityReading(period: "Feb", timezone: "Asia/Tokyo",
                            days: [UsageDay(date: date, within: 1, limited: 0, credits: 0)])
        }

        // Act
        let impossible = chart("2026-02-30")
        let nonLeapDay = chart("2026-02-29")
        let zeroMonth = chart("2026-00-10")
        let leapDay = chart("2024-02-29")

        // Assert
        XCTAssertFalse(impossible.isValid)
        XCTAssertFalse(nonLeapDay.isValid)
        XCTAssertFalse(zeroMonth.isValid)
        XCTAssertTrue(leapDay.isValid)
        XCTAssertEqual(leapDay.days.first?.date, "2024-02-29")
    }
}
