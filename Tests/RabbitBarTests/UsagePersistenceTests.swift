import XCTest
@testable import RabbitBar

/// Supplies an isolated browser result for the coordinator's real read and persistence paths.
@MainActor private final class FixtureUsageSource: UsageSource {
    var onDashboardReady: (() -> Void)?
    var onIdentityInvalidated: (() -> Void)?
    var result: Result<PageResult, Error>
    var wait: Duration = .zero

    init(_ result: Result<PageResult, Error>) { self.result = result }

    func read(_ intent: DashboardRead, tabID: Int?) async throws -> PageResult {
        try await Task.sleep(for: wait)
        return try result.get()
    }

    func openDashboard(tabID: Int?) {}
}

@MainActor final class UsagePersistenceTests: XCTestCase {
    /// Produces a complete, verified dashboard reading for either fixture source.
    private func reading(_ hourly: Double) -> PageResult {
        let day = UsageDay(date: "2026-11-27", within: 2, limited: 0, credits: 0)
        return PageResult(state: "ready", account: "fixture-private-handle", organization: "laststance",
                          rate: RateReading(hourly: hourly, used: 4, threshold: 25, percent: 16, observed: nil),
                          activity: ActivityReading(period: "Nov 27", timezone: "Asia/Tokyo", days: [day]),
                          message: "fixture private page text", tabID: 517)
    }

    func testFailedPreferenceWriteKeepsLiveUsageAndRejectsTheOlderDeltaAfterRelaunch() async throws {
        // Arrange an existing installed-format cache and a nonzero comparison from an earlier visit.
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("RabbitBarCache-" + UUID().uuidString)
        let preferences = root.appendingPathComponent("preferences")
        let archived = root.appendingPathComponent("last-disk-contents")
        let markers = root.appendingPathComponent("markers")
        try files.createDirectory(at: preferences, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let store = try XCTUnwrap(UserDefaults(suiteName: preferences.appendingPathComponent("original").path))
        let previous = reading(12)
        let oldRecord = SavedUsage(account: "fixture-private-handle", organization: "laststance", rate: previous.rate,
                                   rateRetrieved: Date(timeIntervalSince1970: 100), activity: previous.activity,
                                   activityRetrieved: Date(timeIntervalSince1970: 100), previousVisitRate: 10)
        store.set(try JSONEncoder().encode(oldRecord), forKey: UsageBrowser.app.cacheKey)
        XCTAssertTrue(store.synchronize())
        let source = FixtureUsageSource(.success(reading(7)))
        var events: [UsageReadDiagnostic] = []
        let model = UsageModel(source: source, defaults: store, now: { Date(timeIntervalSince1970: 300) },
                               cacheFailureDirectory: markers, recordDiagnostic: { events.append($0) })
        // A regular file at the preference directory makes the actual macOS write fail with ENOTDIR.
        try files.moveItem(at: preferences, to: archived)
        try Data().write(to: preferences)

        // Act
        model.willOpen()
        await model.refresh().value

        // Assert the verified live value and both dates survive the failed write without an old delta.
        XCTAssertEqual(model.rate?.hourly, 7)
        XCTAssertEqual(model.activity?.days.last?.total, 2)
        XCTAssertEqual(model.rateRetrieved, Date(timeIntervalSince1970: 300))
        XCTAssertEqual(model.activityRetrieved, Date(timeIntervalSince1970: 300))
        XCTAssertNil(model.previousRate)
        XCTAssertEqual(model.status, "Couldn’t save this reading for the next visit.")
        XCTAssertEqual(events.map(\.outcome), [.cacheWriteFailed])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: markers.path), ["app"])
        XCTAssertEqual(try Data(contentsOf: markers.appendingPathComponent("app")), Data())

        // Act on a later outage in the same session.
        source.result = .failure(DashboardError.transport("Dashboard offline"))
        await model.refresh().value

        // Assert the live-only observation is still dated and identified as unsaved.
        XCTAssertEqual(model.rate?.hourly, 7)
        XCTAssertEqual(model.status, "Offline · Showing the last reading from this session. Refresh to retry. Couldn’t save this reading for the next visit.")

        // Arrange a fresh domain from the actual surviving plist, bypassing the old domain's in-process cache.
        let diskPlist = try Data(contentsOf: archived.appendingPathComponent("original.plist"))
        let diskValues = try XCTUnwrap(PropertyListSerialization.propertyList(from: diskPlist, format: nil) as? [String: Data])
        let survivingData = try XCTUnwrap(diskValues[UsageBrowser.app.cacheKey])
        XCTAssertEqual(try JSONDecoder().decode(SavedUsage.self, from: survivingData).previousVisitRate, 10)
        let restored = root.appendingPathComponent("relaunched")
        let reopened = try XCTUnwrap(UserDefaults(suiteName: restored.path))
        reopened.set(survivingData, forKey: UsageBrowser.app.cacheKey)
        XCTAssertTrue(reopened.synchronize())
        let relaunch = UsageModel(source: source, defaults: reopened, cacheFailureDirectory: markers)

        // Act
        relaunch.willOpen()
        await relaunch.refresh().value

        // Assert a relaunch cannot present the surviving older snapshot as the last saved observation.
        XCTAssertNil(relaunch.rate)
        XCTAssertNil(relaunch.previousRate)
        XCTAssertEqual(relaunch.status, "Dashboard offline")

        // Act on a verified read after the preferences directory becomes writable.
        source.result = .success(reading(9))
        await relaunch.refresh().value

        // Assert the healthy cache starts from the real value without reviving the stale comparison.
        XCTAssertEqual(relaunch.rate?.hourly, 9)
        XCTAssertNil(relaunch.previousRate)
        XCTAssertEqual(relaunch.status, "")
        let recoveredData = try XCTUnwrap(reopened.data(forKey: UsageBrowser.app.cacheKey))
        XCTAssertNil(try JSONDecoder().decode(SavedUsage.self, from: recoveredData).previousVisitRate)
        let nextLaunch = UsageModel(source: source, defaults: reopened, cacheFailureDirectory: markers)
        source.result = .failure(DashboardError.transport("Dashboard offline"))
        await nextLaunch.refresh().value
        XCTAssertEqual(nextLaunch.rate?.hourly, 9)
    }

    func testBothBrowsersReportOneTimedDiagnosticPerReadWithFreshRequestIDs() async throws {
        // Arrange
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RabbitBarDiagnostics-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try XCTUnwrap(UserDefaults(suiteName: root.appendingPathComponent("preferences").path))
        store.set(UsageBrowser.app.rawValue, forKey: "personal-usage-browser")
        let app = FixtureUsageSource(.failure(DashboardError.transport("fixture private error text")))
        let chrome = FixtureUsageSource(.success(reading(7)))
        app.wait = .milliseconds(15)
        chrome.wait = .milliseconds(15)
        var events: [UsageReadDiagnostic] = []
        let model = UsageModel(source: app, chromeSource: chrome, defaults: store,
                               cacheFailureDirectory: root.appendingPathComponent("markers"),
                               recordDiagnostic: { events.append($0) })

        // Act by joining each in-flight operation with a refresh.
        model.willOpen()
        await model.refresh().value
        model.chooseBrowser(.chrome)
        await model.refresh().value
        chrome.result = .success(PageResult(state: "chooseTab", account: nil, organization: nil,
                                            rate: nil, activity: nil, message: "fixture private tab text"))
        model.chooseCurrentChromeTab()
        await model.refresh().value

        // Assert
        XCTAssertEqual(events.map(\.browser), [.app, .chrome, .chrome])
        XCTAssertEqual(events.map(\.operation), [.check, .read, .pick])
        XCTAssertEqual(events.map(\.outcome), [.offline, .ready, .chooseTab])
        XCTAssertTrue(events.allSatisfy { $0.durationMilliseconds >= 15 })
        XCTAssertEqual(Set(events.map(\.requestID)).count, 3)
        XCTAssertFalse(String(describing: events).contains("fixture private"))
        XCTAssertFalse(String(describing: events).contains("fixture-private-handle"))
    }
}
