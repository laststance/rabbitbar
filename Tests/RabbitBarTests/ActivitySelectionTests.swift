import XCTest
@testable import RabbitBar

final class ActivitySelectionTests: XCTestCase {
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
}
