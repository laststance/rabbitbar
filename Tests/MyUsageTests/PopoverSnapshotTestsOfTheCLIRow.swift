import AppKit
import SwiftUI
import XCTest
@testable import MyUsage

/// Draws the CLI reviews row of the CodeRabbit section (issue #2) and the folded Daily activity chart (issue #16) to
/// PNG files, for pull request screenshots.
///
/// It is a class of its own so that `PopoverSnapshotTests` keeps its count of images, and it writes into the subfolder
/// `cli-row` of `MYUSAGE_SNAPSHOT_DIR` for the same reason. Its name begins like that class's, so the command in the
/// README draws both: `MYUSAGE_SNAPSHOT_DIR=/tmp/myusage-shots swift test --filter PopoverSnapshotTests`. A scripted
/// read stands in for the CLI; nothing runs it and nothing on the screen is captured.
@MainActor final class PopoverSnapshotTestsOfTheCLIRow: XCTestCase {
    /// The moment every snapshot is taken at, so the countdown is the same in each run.
    private let moment = Date(timeIntervalSince1970: 1_795_859_520)

    /// A CodeRabbit model showing a verified reading with a week of synthetic activity.
    private func readyModel() async -> UsageModel {
        let enrolled = SessionStatus(enrolled: true, owner: "github:1001",
                                     signedInUntil: Date(timeIntervalSince1970: 1_796_058_960))
        let session = ControlledSession(launchStatus: enrolled)
        let defaults = isolatedDefaults()
        let now = moment
        let model = UsageModel(session: session, defaults: defaults, now: { now },
                               cacheFailureDirectory: testCacheDirectory(for: defaults), openInChrome: { _ in .opened },
                               version: "1.2.0", recordDiagnostic: { _ in })
        let days = [("2026-11-25", 3), ("2026-11-26", 6), ("2026-11-27", 2), ("2026-11-28", 22)]
        let reading = CodeRabbitUsage.UsageReading(
            refill: .bounded(hourly: 10, used: 45, threshold: 50, percent: 90, observed: moment,
                             observedText: "Nov 28, 2026 at 18:51"),
            activity: ActivityReading(period: "Nov 21, 2026 at 18:51 – Nov 28, 2026 at 18:51 (Asia/Tokyo)",
                                      timezone: "Asia/Tokyo",
                                      days: days.map { UsageDay(date: $0.0, within: $0.1, limited: 0, credits: 0) }))
        model.willOpen()
        model.didShow()
        let read = model.refresh()
        while session.pendingCount == 0 { await Task.yield() }
        session.complete(.ready(reading: reading, account: "github:1001", organization: "laststance"), status: enrolled)
        await read.value
        return model
    }

    /// A CLI reviews row for a repository named `fake-repository`, showing what a read of it came to.
    private func cliReviews(showing reading: CLIReviewsReading) async throws -> CLIReviews {
        let repository = FileManager.default.temporaryDirectory.appendingPathComponent("fake-repository")
        let now = moment
        let model = CLIReviews(defaults: nil, statusFile: nil, read: { _ in reading }, chooseFolder: { repository },
                               now: { now })
        await model.chooseRepository().value
        return model
    }

    /// Draws the popover into `<folder>/<name>.png`, off screen, at the size it asks for.
    private func snapshot(_ model: UsageModel, cliReviews: CLIReviews, named name: String, in folder: URL,
                          dark: Bool = false, theme: PopoverAppearance.Theme = .liquidGlass,
                          foldsActivity: Bool = false) throws {
        _ = NSApplication.shared
        // A look that saves nothing. The frosted blur needs a live window behind it, so the images draw the tint.
        let appearance = PopoverAppearance(defaults: nil)
        appearance.theme = theme
        appearance.frosted = false
        appearance.opacity = 0.85
        appearance.activityFolded = foldsActivity
        let view = PopoverView(model: model, hub: ProviderHub(), appearance: appearance, cliReviews: cliReviews)
            .background(Color(nsColor: .windowBackgroundColor))
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 350, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        // SwiftUI lays out and draws over a few turns of the run loop.
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        hosting.frame = NSRect(origin: .zero, size: hosting.fittingSize)
        window.setContentSize(hosting.fittingSize)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: folder.appendingPathComponent(name + ".png"))
    }

    // Value: protects=the CLI reviews row can be drawn in both themes and both appearances, with a number and with
    //   one of its short lines, for review; fails_when=drawing the row traps or a state can no longer be reached;
    //   why_new=the CLI row is new; seam=the scripted read; no_claim=what the images show (a person reads them), and
    //   nothing at all when MYUSAGE_SNAPSHOT_DIR is unset, where the test is skipped
    func testDrawsTheCLIRowForPullRequestScreenshots() async throws {
        // Arrange
        guard let path = ProcessInfo.processInfo.environment["MYUSAGE_SNAPSHOT_DIR"], !path.isEmpty else {
            throw XCTSkip("Set MYUSAGE_SNAPSHOT_DIR to a folder to draw the CLI reviews row.")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("cli-row")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ready = await readyModel()
        let refilling = try await cliReviews(showing: .allowance(CLIAllowance(
            repository: "fake-owner/fake-repository", limit: 3, remaining: 1, fullCapacityInMs: 2_520_000,
            rollingWindowMs: 3_600_000)))
        let noneLeft = try await cliReviews(showing: .allowance(CLIAllowance(
            repository: "fake-owner/fake-repository", limit: 3, remaining: 0, fullCapacityInMs: 900_000,
            rollingWindowMs: 3_600_000)))
        let outside = try await cliReviews(showing: .unavailable(reason: "not_git_repository"))

        // Act
        try snapshot(ready, cliReviews: refilling, named: "01-liquid-glass-light", in: folder)
        try snapshot(ready, cliReviews: refilling, named: "02-liquid-glass-dark", in: folder, dark: true)
        try snapshot(ready, cliReviews: refilling, named: "03-classic-light", in: folder, theme: .classic)
        try snapshot(ready, cliReviews: refilling, named: "04-classic-dark", in: folder, dark: true, theme: .classic)
        try snapshot(ready, cliReviews: noneLeft, named: "05-none-left", in: folder)
        try snapshot(ready, cliReviews: outside, named: "06-not-a-git-repository", in: folder)
        try snapshot(ready, cliReviews: refilling, named: "07-daily-activity-folded", in: folder, foldsActivity: true)
        try snapshot(ready, cliReviews: refilling, named: "08-daily-activity-folded-classic", in: folder,
                     theme: .classic, foldsActivity: true)

        // Assert
        let written = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".png") }
        XCTAssertEqual(written.count, 8)
    }
}
