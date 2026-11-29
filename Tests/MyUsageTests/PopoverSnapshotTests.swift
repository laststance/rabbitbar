import AppKit
import SwiftUI
import XCTest
@testable import MyUsage

/// Draws the popover in every state to PNG files, for pull request screenshots.
///
/// It exists because the real app can only reach most states with a real CodeRabbit sign-in, Keychain prompt or
/// network failure. Here a scripted session puts the model into each state and the real `PopoverView` is drawn off
/// screen with synthetic numbers. Nothing on the screen is captured.
///
/// It is skipped unless `MYUSAGE_SNAPSHOT_DIR` names a folder (`RABBITBAR_SNAPSHOT_DIR`, the variable's earlier
/// name, is read when the new one is unset):
/// `MYUSAGE_SNAPSHOT_DIR=/tmp/myusage-shots swift test --filter PopoverSnapshotTests`
@MainActor final class PopoverSnapshotTests: XCTestCase {
    /// The moment every snapshot is taken at, so retrieval dates are the same in each run.
    private let moment = Date(timeIntervalSince1970: 1_795_859_520)

    /// A week of synthetic review activity: quiet days, one day that hit the rate limit and one with credits.
    private var chart: ActivityReading {
        let days = [("2026-11-21", 1, 0, 0), ("2026-11-22", 7, 7, 0), ("2026-11-23", 4, 0, 0), ("2026-11-24", 9, 0, 2),
                    ("2026-11-25", 3, 0, 0), ("2026-11-26", 6, 1, 0), ("2026-11-27", 2, 0, 0), ("2026-11-28", 22, 0, 0)]
        return ActivityReading(period: "Nov 21, 2026 at 18:51 – Nov 28, 2026 at 18:51 (Asia/Tokyo)", timezone: "Asia/Tokyo",
                               days: days.map { UsageDay(date: $0.0, within: $0.1, limited: $0.2, credits: $0.3) })
    }

    /// A reading in a band with an upper bound: "45 out of 50 reviews used".
    private var bounded: CodeRabbitUsage.UsageReading {
        CodeRabbitUsage.UsageReading(
            refill: .bounded(hourly: 10, used: 45, threshold: 50, percent: 90, observed: moment,
                             observedText: "Nov 28, 2026 at 18:51"),
            activity: chart)
    }

    /// The owner every scripted reading belongs to.
    private let enrolled = SessionStatus(enrolled: true, owner: "github:1001",
                                         signedInUntil: Date(timeIntervalSince1970: 1_796_058_960))

    /// Builds a model on its own preferences whose session and pauses the scenario controls.
    private func makeModel(_ session: ControlledSession) -> UsageModel {
        let defaults = isolatedDefaults()
        let now = moment
        return UsageModel(session: session, defaults: defaults, now: { now },
                          cacheFailureDirectory: testCacheDirectory(for: defaults),
                          openInChrome: { _ in .opened },
                          // The wait never gets to its first look, so a waiting popover stays as it is.
                          pause: { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) }, version: "1.2.0",
                          recordDiagnostic: { _ in })
    }

    /// Completes the read the model just started and waits until its result is on the model.
    private func finish(_ read: Task<Void, Never>, of session: ControlledSession, with outcome: UsageOutcome,
                        status: SessionStatus? = nil) async {
        // The read reaches the session on a later turn of the main actor.
        while session.pendingCount == 0 { await Task.yield() }
        session.complete(outcome, status: status)
        await read.value
    }

    /// Puts a verified reading on the model, as a visit that ended in the Ready state would.
    private func showReading(_ reading: CodeRabbitUsage.UsageReading, on model: UsageModel,
                             session: ControlledSession) async {
        model.willOpen()
        model.didShow()
        await finish(model.refresh(), of: session,
                     with: .ready(reading: reading, account: "github:1001", organization: "laststance"), status: enrolled)
    }

    /// Draws the popover for a model into `<folder>/<name>.png`.
    private func snapshot(_ model: UsageModel, named name: String, in folder: URL, dark: Bool = false) throws {
        _ = NSApplication.shared
        let view = PopoverView(model: model)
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

    func testDrawsThePopoverInEveryStateForPullRequestScreenshots() async throws {
        // Arrange
        let environment = ProcessInfo.processInfo.environment
        // The earlier name still works, so notes written for RabbitBar keep drawing the states.
        let named = [environment["MYUSAGE_SNAPSHOT_DIR"], environment["RABBITBAR_SNAPSHOT_DIR"]]
        guard let path = named.compactMap({ $0 }).first(where: { !$0.isEmpty }) else {
            throw XCTSkip("Set MYUSAGE_SNAPSHOT_DIR to a folder to draw the popover states.")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let notEnrolled = SessionStatus(enrolled: false, owner: nil, signedInUntil: nil)

        // Act: first launch, and the read that Use Chrome Sign-In starts.
        let firstSession = ControlledSession(launchStatus: notEnrolled)
        let first = makeModel(firstSession)
        first.willOpen()
        try snapshot(first, named: "01-first-launch", in: folder)
        let press = first.useChromeSignIn()
        while firstSession.pendingCount == 0 { await Task.yield() }
        try snapshot(first, named: "02-reading-sign-in", in: folder)
        await finish(press, of: firstSession, with: .noSignIn,
                     status: SessionStatus(enrolled: true, owner: nil, signedInUntil: nil))
        try snapshot(first, named: "03-no-sign-in", in: folder)
        await first.signInToCodeRabbit().value
        try snapshot(first, named: "04-waiting-for-sign-in", in: folder)

        // Act: the three forms of a verified reading.
        let readySession = ControlledSession(launchStatus: enrolled)
        let ready = makeModel(readySession)
        await showReading(bounded, on: ready, session: readySession)
        try snapshot(ready, named: "05-ready", in: folder)
        try snapshot(ready, named: "06-ready-dark", in: folder, dark: true)

        let openSession = ControlledSession(launchStatus: enrolled)
        let open = makeModel(openSession)
        await showReading(CodeRabbitUsage.UsageReading(
            refill: .openEnded(hourly: 1, used: 84, observed: moment, observedText: "Nov 28, 2026 at 18:51"),
            activity: chart), on: open, session: openSession)
        try snapshot(open, named: "07-ready-open-ended-band", in: folder)

        let quietSession = ControlledSession(launchStatus: enrolled)
        let quiet = makeModel(quietSession)
        let noDays = ActivityReading(period: chart.period, timezone: "Asia/Tokyo",
                                     days: chart.days.map { UsageDay(date: $0.date, within: 0, limited: 0, credits: 0) })
        await showReading(CodeRabbitUsage.UsageReading(refill: .noActivity, activity: noDays),
                          on: quiet, session: quietSession)
        try snapshot(quiet, named: "08-ready-no-activity", in: folder)

        // Act: each state a later read can end in, with a verified reading already saved.
        let outcomes: [(String, UsageOutcome)] = [
            ("09-sign-in-expired", .signInExpired),
            ("10-permission-needed", .permissionNeeded),
            ("11-different-account", .differentAccount),
            ("12-format-changed", .formatChanged(rule: "band_label")),
            ("13-unavailable", .unavailable(status: "503", retryAfter: nil)),
            ("14-offline", .offline),
            ("15-unexpected", .unexpected(code: "chrome:load_failed")),
            ("16-chrome-data-blocked", .chromeDataBlocked)
        ]
        for (name, outcome) in outcomes {
            let session = ControlledSession(launchStatus: enrolled)
            let model = makeModel(session)
            await showReading(bounded, on: model, session: session)
            await finish(model.refresh(), of: session, with: outcome)
            try snapshot(model, named: name, in: folder)
        }

        // Act: the same block at the first press, before any read got through.
        let blockedSession = ControlledSession(launchStatus: notEnrolled)
        let blocked = makeModel(blockedSession)
        await finish(blocked.useChromeSignIn(), of: blockedSession, with: .chromeDataBlocked, status: notEnrolled)
        try snapshot(blocked, named: "17-chrome-data-blocked-first-press", in: folder)

        // Assert
        let written = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".png") }
        XCTAssertEqual(written.count, 17)
    }
}
