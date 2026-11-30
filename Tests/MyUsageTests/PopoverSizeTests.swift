import AppKit
import SwiftUI
import XCTest
@testable import MyUsage

/// The popover's size as the app gives it, measured through the hosting controller's preferred content size that
/// `AppDelegate` hands the real popover (issue #16). A development build shows no popover of its own, so the other
/// tests and the snapshots measure a drawing off screen; these tests tie that drawing to the size the app asks for.
@MainActor final class PopoverSizeTests: XCTestCase {
    private let moment = Date(timeIntervalSince1970: 1_795_859_520)

    /// A CodeRabbit model showing a verified reading with its chart.
    private func codeRabbitWithAReading() async -> UsageModel {
        let enrolled = SessionStatus(enrolled: true, owner: "github:1001",
                                     signedInUntil: Date(timeIntervalSince1970: 1_796_058_960))
        let session = ControlledSession(launchStatus: enrolled)
        let defaults = isolatedDefaults()
        let now = moment
        let model = UsageModel(session: session, defaults: defaults, now: { now },
                               cacheFailureDirectory: testCacheDirectory(for: defaults),
                               openInChrome: { _ in .opened }, version: "9.9.9", recordDiagnostic: { _ in })
        let week = [("2026-11-26", 6), ("2026-11-27", 2), ("2026-11-28", 22)]
        let reading = CodeRabbitUsage.UsageReading(
            refill: .bounded(hourly: 10, used: 45, threshold: 50, percent: 90, observed: moment,
                             observedText: "Nov 28, 2026 at 18:51"),
            activity: ActivityReading(period: "Nov 21, 2026 at 18:51 – Nov 28, 2026 at 18:51 (Asia/Tokyo)",
                                      timezone: "Asia/Tokyo",
                                      days: week.map { UsageDay(date: $0.0, within: $0.1, limited: 0, credits: 0) }))
        model.willOpen()
        model.didShow()
        let read = model.refresh()
        await settle { session.pendingCount == 1 }
        session.complete(.ready(reading: reading, account: "github:1001", organization: "laststance"), status: enrolled)
        await read.value
        return model
    }

    /// A provider showing one card per fake account, each with one credit row.
    private func provider(_ text: ProviderText, accounts: Int) async -> ProviderModel {
        let cards = (1...accounts).map { index in
            QuotaCard(id: "fake-org-\(index)", title: "fake-account-\(index)@example.invalid", badge: "Fake",
                      lines: [.meter(label: "Fake credit", usedPercent: 25, value: "$75.00 left",
                                     ends: Date(timeIntervalSince1970: 1_796_600_000), kind: .credit)],
                      retrieved: moment)
        }
        let model = ProviderModel(source: ControlledSource(ProviderSnapshot(cards: cards, problems: [:], connected: true)),
                                  text: text, openInChrome: { _ in .opened }, openSettings: { _ in true },
                                  version: "9.9.9", recordDiagnostic: { _ in })
        await model.restore().value
        return model
    }

    /// The size the app asks the popover for: `AppDelegate`'s content controller, laid out until the sections have
    /// measured themselves.
    ///
    /// It is not `async`: the run loop can only be turned from synchronous code.
    private func sizeTheAppAsksFor(_ model: UsageModel, hub: ProviderHub) -> CGSize {
        let content = AppDelegate.popoverContent(model: model, hub: hub, appearance: PopoverAppearance(defaults: nil),
                                                 cliReviews: CLIReviews(defaults: nil, statusFile: nil))
        content.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        content.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        return content.preferredContentSize
    }

    // Value: protects=the snapshots and the off-screen height tests show the popover at the size the app gives it;
    //   fails_when=the app sizes its popover another way than the off-screen drawing, for example without the
    //   preferred content size or at another width; why_new=issue #16 asked for this measure;
    //   seam=AppDelegate.popoverContent; no_claim=the frame of a popover on a real screen (it is not shown)
    func testThePopoverTheAppShowsIsAsLargeAsItsDrawingOffScreen() async {
        // Arrange
        _ = NSApplication.shared
        let codeRabbit = await codeRabbitWithAReading()
        let hub = ProviderHub(models: [await provider(ClaudeConsole.text, accounts: 2),
                                       await provider(MuseUsage.text, accounts: 1)])
        let offScreen = NSHostingView(rootView: PopoverView(model: codeRabbit, hub: hub)).fittingSize

        // Act
        let asked = sizeTheAppAsksFor(codeRabbit, hub: hub)

        // Assert: the drawing off screen rounds to whole points.
        XCTAssertEqual(asked.width, 350)
        XCTAssertEqual(asked.height, offScreen.height, accuracy: 1)
    }

    // Value: protects=with all three sections filled on a screen 700 pt high the popover the app shows stays within
    //   580 pt and its sections scroll; fails_when=the cap holds off screen only, or the size the app asks for keeps
    //   the cap's room after the sections measured themselves; why_new=issue #16 asked for this measure;
    //   seam=AppDelegate.popoverContent; no_claim=a real NSPopover on a real screen
    func testWithThreeSectionsFilledThePopoverTheAppShowsStaysWithinTheScreen() async {
        // Arrange
        _ = NSApplication.shared
        let codeRabbit = await codeRabbitWithAReading()
        let hub = ProviderHub(models: [await provider(ClaudeConsole.text, accounts: 8),
                                       await provider(MuseUsage.text, accounts: 1)])
        hub.visibleHeight = 700

        // Act
        let asked = sizeTheAppAsksFor(codeRabbit, hub: hub)

        // Assert
        XCTAssertEqual(asked.width, 350)
        XCTAssertLessThanOrEqual(asked.height, 580)
        XCTAssertGreaterThan(asked.height, 480)
    }
}
