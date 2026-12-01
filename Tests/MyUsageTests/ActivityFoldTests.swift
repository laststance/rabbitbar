import AppKit
import SwiftUI
import XCTest
@testable import MyUsage

/// The fold of the Daily activity chart: unfolded on a new installation, remembered across a relaunch, and what it
/// saves in the popover's height, measured as the app sizes its popover (issue #16).
@MainActor final class ActivityFoldTests: XCTestCase {
    // Value: protects=a new installation shows the Daily activity chart as before; fails_when=the chart starts folded;
    //   why_new=the fold is new; seam=the preferences; no_claim=how the chart looks
    func testANewInstallationShowsTheDailyActivityChartUnfolded() {
        // Arrange
        let defaults = isolatedDefaults()

        // Act
        let appearance = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertFalse(appearance.activityFolded)
    }

    // Value: protects=a folded chart stays folded after MyUsage relaunches, under the key a later version keeps;
    //   fails_when=the choice is not saved or is saved under another key; why_new=the fold is new; seam=the
    //   preferences; no_claim=the drawn chevron
    func testAFoldedChartStaysFoldedAfterARelaunch() {
        // Arrange
        let defaults = isolatedDefaults()
        let folded = PopoverAppearance(defaults: defaults)

        // Act
        folded.activityFolded = true
        let relaunched = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertTrue(relaunched.activityFolded)
        XCTAssertEqual(defaults.object(forKey: "popover-activity-folded-v1") as? Bool, true)
    }

    // Value: protects=folding the chart makes the popover the app shows shorter by the chart and keeps its title;
    //   fails_when=the fold hides nothing, hides the title too, or the app's popover keeps the unfolded height;
    //   why_new=the fold is new; seam=AppDelegate.popoverContent; no_claim=a real NSPopover on a real screen
    func testFoldingTheDailyActivityShortensThePopoverTheAppShowsByTheChart() async {
        // Arrange
        _ = NSApplication.shared
        let moment = Date(timeIntervalSince1970: 1_795_859_520)
        let enrolled = SessionStatus(enrolled: true, owner: "github:1001", signedInUntil: nil)
        let session = ControlledSession(launchStatus: enrolled)
        let defaults = isolatedDefaults()
        let codeRabbit = UsageModel(session: session, defaults: defaults, now: { moment },
                                    cacheFailureDirectory: testCacheDirectory(for: defaults),
                                    openInChrome: { _ in .opened }, version: "9.9.9", recordDiagnostic: { _ in })
        let week = [("2026-11-26", 6), ("2026-11-27", 2), ("2026-11-28", 22)]
        let reading = CodeRabbitUsage.UsageReading(
            refill: .bounded(hourly: 10, used: 45, threshold: 50, percent: 90, observed: moment,
                             observedText: "Nov 28, 2026 at 18:51"),
            activity: ActivityReading(period: "Nov 21, 2026 at 18:51 – Nov 28, 2026 at 18:51 (Asia/Tokyo)",
                                      timezone: "Asia/Tokyo",
                                      days: week.map { UsageDay(date: $0.0, within: $0.1, limited: 0, credits: 0) }))
        codeRabbit.willOpen()
        codeRabbit.didShow()
        let read = codeRabbit.refresh()
        await settle { session.pendingCount == 1 }
        session.complete(.ready(reading: reading, account: "github:1001", organization: "laststance"), status: enrolled)
        await read.value

        // Act
        let unfolded = heightTheAppAsksFor(codeRabbit, folded: false)
        let folded = heightTheAppAsksFor(codeRabbit, folded: true)

        // Assert: the chart, its period, legend and selected day go; the title's line stays.
        XCTAssertGreaterThanOrEqual(unfolded - folded, 150)
        XCTAssertLessThanOrEqual(unfolded - folded, 220)
    }

    /// The popover's height as the app asks for it, with the chart folded or not. Not `async`: the run loop can only
    /// be turned from synchronous code.
    private func heightTheAppAsksFor(_ model: UsageModel, folded: Bool) -> CGFloat {
        let appearance = PopoverAppearance(defaults: nil)
        appearance.activityFolded = folded
        let content = AppDelegate.popoverContent(model: model, hub: ProviderHub(), appearance: appearance,
                                                 cliReviews: CLIReviews(defaults: nil, statusFile: nil))
        content.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        return content.preferredContentSize.height
    }
}
