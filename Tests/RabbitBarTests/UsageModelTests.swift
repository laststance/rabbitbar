import Combine
import ServiceManagement
import XCTest
@testable import RabbitBar

@MainActor private final class ControlledDashboard: UsageSource {
    var onDashboardReady: (() -> Void)?
    var onIdentityInvalidated: (() -> Void)?
    var reads: [CheckedContinuation<PageResult, Error>] = []
    var requests: [(DashboardRead, Int?)] = []
    var open: (Int?) async -> DashboardOpen = { _ in .opened }
    func openDashboard(tabID: Int?) async -> DashboardOpen { await open(tabID) }
    func read(_ intent: DashboardRead, tabID: Int?) async throws -> PageResult {
        requests.append((intent, tabID))
        return try await withCheckedThrowingContinuation { reads.append($0) }
    }
}

private final class ControlledLoginItem: LoginItemService {
    var status: SMAppService.Status = .notRegistered
    var registration: Result<SMAppService.Status, Error> = .success(.requiresApproval)
    var registrations = 0
    var cancellations = 0

    func register() throws {
        registrations += 1
        status = try registration.get()
    }

    func unregister() throws {
        cancellations += 1
        status = .notRegistered
    }
}

@MainActor final class UsageModelTests: XCTestCase {
    private let source = ControlledDashboard()
    private var defaults: UserDefaults {
        let suite = "RabbitBarTests." + UUID().uuidString
        let store = UserDefaults(suiteName: suite)!
        addTeardownBlock { store.removePersistentDomain(forName: suite) }
        return store
    }

    /// All coordinator fixtures release their browser grants; relaunch scenarios share an explicitly tracked directory.
    private func makeModel(source: UsageSource, chromeSource: UsageSource? = nil, defaults: UserDefaults,
                           now: @escaping () -> Date = Date.init, loginItem: LoginItemService = SMAppService.mainApp,
                           cacheFailureDirectory: URL? = nil) -> UsageModel {
        UsageModel(source: source, chromeSource: chromeSource, defaults: defaults, now: now, loginItem: loginItem,
                   cacheFailureDirectory: cacheFailureDirectory ?? testCacheDirectory(for: defaults))
    }

    private func reading(_ hourly: Double, account: String = "fixture-A", chart: Bool = true,
                         tabID: Int? = nil, origin: Double? = nil) -> PageResult {
        let day = UsageDay(date: "2026-11-27", within: 0, limited: 0, credits: 0)
        return PageResult(state: "ready", account: account, organization: "laststance",
                          rate: RateReading(hourly: hourly, used: 0, threshold: 50, percent: 0, observed: nil),
                          activity: chart ? ActivityReading(period: "Nov 27", timezone: "Asia/Tokyo", days: [day]) : nil,
                          message: nil, tabID: tabID, documentTimeOrigin: origin)
    }

    private func waitUntil(_ condition: () -> Bool, line: UInt = #line) async throws {
        let limit = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < limit else {
                XCTFail("The expected state did not become observable", line: line)
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 500_000)
        }
    }

    func testRepeatedOpenAndRefreshShareOneLoadAndZeroActivityIsVisible() async throws {
        // Arrange
        let model = makeModel(source: source, defaults: defaults)
        // Act
        model.willOpen()
        model.refresh()
        try await waitUntil { !self.source.reads.isEmpty }
        XCTAssertEqual(source.reads.count, 1)
        source.reads.removeFirst().resume(returning: reading(10))
        try await waitUntil { !model.busy }
        model.willOpen()
        // Assert
        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertEqual(model.activity?.days.last?.total, 0)
        XCTAssertNil(model.previousRate)
    }

    func testExpiredAppWindowUsageStaysHiddenUntilTheCurrentAccountIsVerified() async throws {
        // Arrange
        var clock = Date(timeIntervalSince1970: 1_000)
        let model = makeModel(source: source, defaults: defaults, now: { clock })
        model.willOpen()
        try await waitUntil { !self.source.reads.isEmpty }
        source.reads.removeFirst().resume(returning: reading(10))
        try await waitUntil { !model.busy }
        model.didShow()
        model.willClose()
        model.didClose()

        // Act and assert: an authenticated reading still within the minute is immediately available.
        clock = Date(timeIntervalSince1970: 1_060)
        model.willOpen()
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertFalse(model.busy)
        model.didShow()
        model.willClose()
        model.didClose()

        // Act and assert: the next visit crosses the freshness limit while its session check is pending.
        clock = Date(timeIntervalSince1970: 1_061)
        model.willOpen()
        try await waitUntil { !self.source.reads.isEmpty }
        XCTAssertNil(model.account)
        XCTAssertNil(model.rate)
        XCTAssertNil(model.activity)
        model.didShow()
        source.reads.removeFirst().resume(returning: reading(8))
        try await waitUntil { !model.busy }
        XCTAssertEqual(model.rate?.hourly, 8)
        XCTAssertEqual(model.previousRate, 10)
        model.willClose()
        model.didClose()

        // Act and assert: a later expired session never restores the last verified person's numbers.
        clock = Date(timeIntervalSince1970: 2_000)
        model.willOpen()
        try await waitUntil { !self.source.reads.isEmpty }
        XCTAssertNil(model.rate)
        source.reads.removeFirst().resume(returning: PageResult(state: "signin", account: nil, organization: nil,
                                                               rate: nil, activity: nil, message: nil))
        try await waitUntil { !model.busy }
        XCTAssertTrue(model.needsSignIn)
        XCTAssertNil(model.previousRate)
        XCTAssertNil(model.activity)
    }

    func testRefreshFinishingAfterCloseKeepsTheActuallyViewedComparisonRate() async throws {
        // Arrange
        let model = makeModel(source: source, defaults: defaults)
        model.willOpen()
        try await waitUntil { !self.source.reads.isEmpty }
        source.reads.removeFirst().resume(returning: reading(10))
        try await waitUntil { !model.busy }
        model.didShow()
        model.refresh()
        try await waitUntil { !self.source.reads.isEmpty }
        // Act
        model.willClose()
        model.didClose()
        source.reads.removeFirst().resume(returning: reading(8))
        try await waitUntil { !model.busy }
        model.notePresentedRate(try XCTUnwrap(model.rate))
        model.willOpen()
        // Assert
        XCTAssertEqual(model.previousRate, 10)
        XCTAssertEqual(model.rate?.hourly, 8)
    }

    func testALateChromeTabChoiceFromThePreviousVisitKeepsTheNewVisitsVerifiedUsageVisible() async throws {
        // Arrange
        let chrome = ControlledDashboard()
        var pendingOpen: CheckedContinuation<DashboardOpen, Never>?
        chrome.open = { tab in
            XCTAssertEqual(tab, 42)
            return await withCheckedContinuation { pendingOpen = $0 }
        }
        let model = makeModel(source: source, chromeSource: chrome, defaults: defaults)
        model.willOpen()
        model.didShow()
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: reading(10, tabID: 42))
        try await waitUntil { !model.busy }
        let firstOpen = model.openDashboard()
        try await waitUntil { pendingOpen != nil }

        // Act: reopen on the same confirmed tab before Chrome finishes the first Open.
        model.willClose()
        model.didClose()
        model.willOpen()
        model.didShow()
        try await waitUntil { chrome.reads.count == 1 }
        XCTAssertEqual(chrome.requests.last?.1, 42)
        chrome.reads.removeFirst().resume(returning: reading(7, tabID: 42))
        try await waitUntil { !model.busy }
        try XCTUnwrap(pendingOpen).resume(returning: .chooseTab("Previous visit"))
        pendingOpen = nil
        await firstOpen.value

        // Assert
        XCTAssertEqual(model.rate?.hourly, 7)
        XCTAssertFalse(model.needsChromeTab)
        XCTAssertEqual(model.status, "")

        // A choice from this visit still reaches the popover.
        let currentOpen = model.openDashboard()
        try await waitUntil { pendingOpen != nil }
        try XCTUnwrap(pendingOpen).resume(returning: .chooseTab("Choose the current tab"))
        await currentOpen.value
        XCTAssertTrue(model.needsChromeTab)
        XCTAssertNil(model.rate)
        XCTAssertEqual(model.status, "Choose the current tab")
    }

    func testReopeningDuringATimedOutChromeTabPickShowsTheTimeoutRecovery() async throws {
        // Arrange
        let chrome = ControlledDashboard()
        let model = makeModel(source: source, chromeSource: chrome, defaults: defaults)
        model.chooseCurrentChromeTab()
        try await waitUntil { chrome.reads.count == 1 }
        let pendingPick = model.refresh()

        // Act
        model.willClose()
        model.didClose()
        model.willOpen()
        chrome.reads.removeFirst().resume(throwing: DashboardError.unavailable("Chrome timed out. Refresh to retry."))
        await pendingPick.value

        // Assert
        XCTAssertEqual(model.status, "Chrome timed out. Refresh to retry.")
        XCTAssertFalse(model.needsChromeTab)
        XCTAssertFalse(model.busy)
        XCTAssertEqual(chrome.requests.count, 1)
    }

    func testAnOlderOpenCannotClearANewerVerifiedRefreshOfTheSameChromeTab() async throws {
        // Arrange
        let chrome = ControlledDashboard()
        var pendingOpen: CheckedContinuation<DashboardOpen, Never>?
        chrome.open = { _ in await withCheckedContinuation { pendingOpen = $0 } }
        let model = makeModel(source: source, chromeSource: chrome, defaults: defaults)
        let first = model.refresh()
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: reading(10, tabID: 42))
        await first.value
        let open = model.openDashboard()
        try await waitUntil { pendingOpen != nil }

        // Act
        let refresh = model.refresh()
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: reading(7, tabID: 42))
        await refresh.value
        try XCTUnwrap(pendingOpen).resume(returning: .chooseTab("Previously unavailable tab"))
        await open.value

        // Assert
        XCTAssertEqual(model.rate?.hourly, 7)
        XCTAssertEqual(model.status, "")
        XCTAssertFalse(model.needsChromeTab)
    }

    func testAnOlderOpenCannotCancelTheNewVisitCheckAfterPickingTheSameChromeTab() async throws {
        // Arrange
        let chrome = ControlledDashboard()
        var pendingOpen: CheckedContinuation<DashboardOpen, Never>?
        chrome.open = { _ in await withCheckedContinuation { pendingOpen = $0 } }
        let model = makeModel(source: source, chromeSource: chrome, defaults: defaults)
        let first = model.refresh()
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: reading(10, tabID: 42))
        await first.value
        model.chooseCurrentChromeTab()
        try await waitUntil { chrome.reads.count == 1 }
        model.willClose()
        model.didClose()
        model.willOpen()
        let open = model.openDashboard()
        try await waitUntil { pendingOpen != nil }

        // Act
        chrome.reads.removeFirst().resume(returning: reading(9, tabID: 42))
        try await waitUntil { chrome.reads.count == 1 }
        let check = model.refresh()
        try XCTUnwrap(pendingOpen).resume(returning: .chooseTab("Select the tab again."))
        await open.value
        chrome.reads.removeFirst().resume(returning: reading(7, tabID: 42))
        await check.value

        // Assert
        XCTAssertEqual(chrome.requests.map(\.0), [.read, .pick, .check])
        XCTAssertFalse(model.needsChromeTab)
        XCTAssertEqual(model.rate?.hourly, 7)
    }

    func testAnOlderFailedOpenKeepsTheTabChoiceThatANewerRefreshRequested() async throws {
        // Arrange an Open that is still waiting on Chrome when a newer Refresh finds no single dashboard tab.
        let chrome = ControlledDashboard()
        var pendingOpen: CheckedContinuation<DashboardOpen, Never>?
        chrome.open = { _ in await withCheckedContinuation { pendingOpen = $0 } }
        let model = makeModel(source: source, chromeSource: chrome, defaults: defaults)
        let open = model.openDashboard()
        try await waitUntil { pendingOpen != nil }
        let refresh = model.refresh()
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: PageResult(
            state: "chooseTab", account: nil, organization: nil, rate: nil, activity: nil,
            message: "Select one Personal Usage tab."))
        await refresh.value
        XCTAssertTrue(model.needsChromeTab)

        // Act
        try XCTUnwrap(pendingOpen).resume(returning: .failed("Chrome could not open the dashboard."))
        await open.value

        // Assert
        XCTAssertEqual(model.status, "Select one Personal Usage tab.")
        XCTAssertTrue(model.needsChromeTab)
    }

    func testAnOlderFailedOpenKeepsTheSignInInstructionsThatANewerRefreshShowed() async throws {
        // Arrange an Open that is still waiting on Chrome when a newer Refresh finds the user signed out.
        let chrome = ControlledDashboard()
        var pendingOpen: CheckedContinuation<DashboardOpen, Never>?
        chrome.open = { _ in await withCheckedContinuation { pendingOpen = $0 } }
        let model = makeModel(source: source, chromeSource: chrome, defaults: defaults)
        let open = model.openDashboard()
        try await waitUntil { pendingOpen != nil }
        let refresh = model.refresh()
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: PageResult(
            state: "signin", account: nil, organization: nil, rate: nil, activity: nil,
            message: "Sign in to CodeRabbit in Chrome."))
        await refresh.value
        XCTAssertTrue(model.needsSignIn)

        // Act
        try XCTUnwrap(pendingOpen).resume(returning: .failed("Chrome could not open the dashboard."))
        await open.value

        // Assert
        XCTAssertEqual(model.status, "Sign in to CodeRabbit in Chrome.")
        XCTAssertTrue(model.needsSignIn)
    }

    func testFailedOpenPreservesTheVerifiedReadingAndShowsTheBrowserRecovery() async throws {
        // Arrange
        let chrome = ControlledDashboard()
        let model = makeModel(source: source, chromeSource: chrome, defaults: defaults)
        let first = model.refresh()
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: reading(7, tabID: 42))
        await first.value
        chrome.open = { _ in .failed("Chrome could not open the dashboard.") }

        // Act
        await model.openDashboard().value

        // Assert
        XCTAssertEqual(model.rate?.hourly, 7)
        XCTAssertEqual(model.status, "Chrome could not open the dashboard.")
        XCTAssertFalse(model.needsChromeTab)
    }

    func testAccountChangeHidesBothPanelsAndAnOldResponseCannotRestoreThem() async throws {
        // Arrange
        let model = makeModel(source: source, defaults: defaults)
        model.refresh()
        try await waitUntil { !self.source.reads.isEmpty }
        source.reads.removeFirst().resume(returning: reading(10))
        try await waitUntil { !model.busy }
        let oldRefresh = model.refresh()
        try await waitUntil { !self.source.reads.isEmpty }
        // Act
        source.onIdentityInvalidated?()
        XCTAssertNil(model.rate)
        XCTAssertNil(model.activity)
        let staleRead = source.reads.removeFirst()
        model.refresh()
        try await waitUntil { !self.source.reads.isEmpty }
        source.reads.removeFirst().resume(returning: reading(4, account: "fixture-B"))
        try await waitUntil { !model.busy }
        staleRead.resume(returning: reading(10))
        await oldRefresh.value
        // Assert
        XCTAssertEqual(model.account, "fixture-B")
        XCTAssertEqual(model.rate?.hourly, 4)
        XCTAssertNil(model.previousRate)
    }

    // /gstack-ship coverage audit
    // Value: protects=an offline relaunch cannot display an expired, damaged, or foreign-organization cache;
    // fails_when=the new process trusts an invalid cached reading after a transport failure;
    // why_new=the current offline assertions inspect valid cache data and an in-memory sign-in transition;
    // seam=none; no_claim=the network outage is simulated using a controlled dashboard.
    func testOfflineRelaunchKeepsVerifiedDatesAndRejectsExpiredOrInvalidSavedUsage() async throws {
        // Arrange
        let store = defaults
        let observed = Date(timeIntervalSince1970: 12345)
        let markers = testCacheDirectory(for: store)
        let first = makeModel(source: source, defaults: store, now: { observed }, cacheFailureDirectory: markers)
        first.refresh()
        try await waitUntil { !self.source.reads.isEmpty }
        source.reads.removeFirst().resume(returning: reading(10))
        try await waitUntil { !first.busy }
        let second = makeModel(source: source, defaults: store, cacheFailureDirectory: markers)
        XCTAssertNil(second.rate)
        // Act
        second.refresh()
        try await waitUntil { !self.source.reads.isEmpty }
        source.reads.removeFirst().resume(throwing: DashboardError.transport("Offline"))
        try await waitUntil { !second.busy }
        // Assert
        XCTAssertEqual(second.rateRetrieved, Date(timeIntervalSince1970: 12345))
        XCTAssertEqual(second.rate?.hourly, 10)
        XCTAssertTrue(second.status.contains("Offline"))
        second.refresh()
        try await waitUntil { !self.source.reads.isEmpty }
        source.reads.removeFirst().resume(returning: PageResult(state: "signin", account: nil, organization: nil, rate: nil, activity: nil, message: nil))
        try await waitUntil { !second.busy }
        XCTAssertTrue(second.needsSignIn)
        XCTAssertNil(second.rate)
        XCTAssertNil(second.activityRetrieved)

        // Arrange a cold start after expiry and a damaged record.
        XCTAssertNil(store.data(forKey: UsageBrowser.app.cacheKey))
        for invalidData: Data? in [nil, Data("invalid-json".utf8)] {
            store.set(invalidData, forKey: UsageBrowser.app.cacheKey)
            let relaunch = makeModel(source: source, defaults: store, cacheFailureDirectory: markers)

            // Act
            let pending = relaunch.refresh()
            try await waitUntil { self.source.reads.count == 1 }
            source.reads.removeFirst().resume(throwing: DashboardError.transport("Unable to reach dashboard"))
            await pending.value

            // Assert
            XCTAssertNil(relaunch.account)
            XCTAssertNil(relaunch.rate)
            XCTAssertNil(relaunch.activity)
            XCTAssertNil(relaunch.rateRetrieved)
            XCTAssertEqual(relaunch.status, "Unable to reach dashboard")
        }
    }

    func testAnOfflineRelaunchRefusesARestorableSnapshotFromAnotherOrganization() async throws {
        // Arrange a committed snapshot whose panels the cache itself would restore.
        let store = defaults
        let markers = testCacheDirectory(for: store)
        let observed = Date()
        let foreign = SavedUsage(account: "fixture-A", organization: "other-organization", rate: reading(10).rate,
                                 rateRetrieved: observed, activity: reading(10).activity, activityRetrieved: observed,
                                 previousVisitRate: nil)
        let cache = UsageCache(defaults: store, failureDirectory: markers)
        try cache.save(foreign, for: .app)
        XCTAssertEqual(cache.snapshot(for: .app)?.rate?.hourly, 10)
        XCTAssertNotNil(cache.snapshot(for: .app)?.activity)
        let relaunch = makeModel(source: source, defaults: store, cacheFailureDirectory: markers)

        // Act
        let pending = relaunch.refresh()
        try await waitUntil { self.source.reads.count == 1 }
        source.reads.removeFirst().resume(throwing: DashboardError.transport("Unable to reach dashboard"))
        await pending.value

        // Assert
        XCTAssertNil(relaunch.account)
        XCTAssertNil(relaunch.organization)
        XCTAssertNil(relaunch.rate)
        XCTAssertNil(relaunch.activity)
        XCTAssertEqual(relaunch.status, "Unable to reach dashboard")
    }

    func testUnreadableChartKeepsVerifiedRefillRateAndDoesNotInventChartDate() async throws {
        // Arrange
        let model = makeModel(source: source, defaults: defaults)
        // Act
        model.refresh()
        try await waitUntil { !self.source.reads.isEmpty }
        source.reads.removeFirst().resume(returning: reading(10, chart: false))
        try await waitUntil { !model.busy }
        // Assert
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertNotNil(model.rateRetrieved)
        XCTAssertNil(model.activity)
        XCTAssertNil(model.activityRetrieved)
        XCTAssertTrue(model.status.contains("Daily activity unavailable"))
    }

    func testReopeningRabbitInChromeWaitsForTheCurrentVisitsAccount() async throws {
        // Arrange
        let chrome = ControlledDashboard()
        let model = makeModel(source: source, chromeSource: chrome, defaults: defaults)
        model.willOpen()
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: reading(10))
        try await waitUntil { !model.busy }
        XCTAssertEqual(model.rate?.hourly, 10)
        model.refresh()
        try await waitUntil { chrome.reads.count == 1 }

        // Act
        model.willClose()
        model.didClose()
        model.willOpen()
        XCTAssertNil(model.rate)
        chrome.reads.removeFirst().resume(returning: reading(9))
        try await waitUntil { chrome.reads.count == 1 }
        XCTAssertNil(model.account)
        chrome.reads.removeFirst().resume(returning: reading(4, account: "fixture-B"))
        try await waitUntil { !model.busy }

        // Assert
        XCTAssertTrue(model.needsChromeTab)
        XCTAssertNil(model.rate)
        model.chooseCurrentChromeTab()
        try await waitUntil { chrome.reads.count == 1 }
        XCTAssertEqual(chrome.requests.last?.0, .pick)
        chrome.reads.removeFirst().resume(returning: reading(4, account: "fixture-B"))
        try await waitUntil { !model.busy }
        XCTAssertEqual(model.account, "fixture-B")
        XCTAssertEqual(model.rate?.hourly, 4)
        XCTAssertNil(model.previousRate)
        XCTAssertEqual(model.activity?.days.last?.total, 0)
        XCTAssertTrue(source.reads.isEmpty)
    }

    func testReopeningRecentChromeDataVerifiesThePinnedTabAndPreservesItsRetrievalTime() async throws {
        // Arrange
        let chrome = ControlledDashboard()
        let firstDate = Date(timeIntervalSince1970: 1_700_000_000)
        var clock = firstDate
        let model = makeModel(source: source, chromeSource: chrome, defaults: defaults, now: { clock })
        var sample = reading(10, tabID: 42, origin: 1_699_999_999_000.25)
        model.refresh()
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: sample)
        try await waitUntil { !model.busy }

        // Act
        clock = firstDate.addingTimeInterval(15)
        model.willOpen()
        XCTAssertNil(model.rate)
        try await waitUntil { chrome.reads.count == 1 }
        XCTAssertEqual(chrome.requests.last?.0, .check)
        XCTAssertEqual(chrome.requests.last?.1, 42)
        sample.reusedDocument = true
        chrome.reads.removeFirst().resume(returning: sample)
        try await waitUntil { !model.busy }

        // Assert
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertEqual(model.rateRetrieved, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(model.activityRetrieved, Date(timeIntervalSince1970: 1_700_000_000))

        // A single panel may change without a page navigation.
        clock = firstDate.addingTimeInterval(22)
        var changedRate = reading(8, tabID: 42, origin: 1_699_999_999_000.25)
        changedRate.reusedDocument = true
        model.willOpen()
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: changedRate)
        try await waitUntil { !model.busy }
        XCTAssertEqual(model.rateRetrieved, Date(timeIntervalSince1970: 1_700_000_022))
        XCTAssertEqual(model.activityRetrieved, Date(timeIntervalSince1970: 1_700_000_000))
    }

    func testAChromeReloadGivesUnchangedPanelsTheNewDocumentsRetrievalTime() async throws {
        // Arrange
        let chrome = ControlledDashboard()
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        var clock = first
        let store = defaults
        let model = makeModel(source: source, chromeSource: chrome, defaults: store, now: { clock })
        model.refresh()
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: reading(10, tabID: 42, origin: 1_699_999_999_000.25))
        try await waitUntil { !model.busy }

        // Act
        clock = first.addingTimeInterval(15)
        var reloaded = reading(10, tabID: 42, origin: 1_700_000_012_000.5)
        reloaded.reusedDocument = true
        model.willOpen()
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: reloaded)
        try await waitUntil { !model.busy }

        // Assert
        XCTAssertEqual(model.rateRetrieved, Date(timeIntervalSince1970: 1_700_000_015))
        XCTAssertEqual(model.activityRetrieved, Date(timeIntervalSince1970: 1_700_000_015))
        let saved = try JSONDecoder().decode(SavedUsage.self, from: XCTUnwrap(store.data(forKey: UsageBrowser.chrome.cacheKey)))
        XCTAssertEqual(saved.tabID, 42)
        XCTAssertEqual(saved.documentTimeOrigin, 1_700_000_012_000.5)
    }

    func testAChromeSnapshotFromAnotherTabOrALegacyCacheCannotSupplyCurrentRetrievalDates() async throws {
        // Arrange a current document and legacy or different-tab records with exactly the same panel values.
        var sample = reading(10, tabID: 42, origin: 1_699_999_999_000.25)
        sample.reusedDocument = true
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        let now = Date(timeIntervalSince1970: 1_700_000_015)
        for savedTab: Int? in [nil, 41] {
            let store = defaults
            let saved = SavedUsage(account: "fixture-A", organization: "laststance",
                                  rate: sample.rate, rateRetrieved: old, activity: sample.activity,
                                  activityRetrieved: old, previousVisitRate: 7,
                                  tabID: savedTab, documentTimeOrigin: savedTab == nil ? nil : 1_699_999_999_000.25)
            let markers = testCacheDirectory(for: store)
            if let savedTab {
                // Commit the different-tab record so the cache keeps its tab and dates; only the tab ID differs.
                let cache = UsageCache(defaults: store, failureDirectory: markers)
                try cache.save(saved, for: .chrome)
                XCTAssertEqual(cache.snapshot(for: .chrome)?.tabID, savedTab)
                XCTAssertEqual(cache.snapshot(for: .chrome)?.rateRetrieved, old)
            } else {
                store.set(try JSONEncoder().encode(saved), forKey: UsageBrowser.chrome.cacheKey)
            }
            let chrome = ControlledDashboard()
            let model = makeModel(source: source, chromeSource: chrome, defaults: store, now: { now },
                                  cacheFailureDirectory: markers)

            // Act
            model.willOpen()
            try await waitUntil { chrome.reads.count == 1 }
            chrome.reads.removeFirst().resume(returning: sample)
            try await waitUntil { !model.busy }

            // Assert
            XCTAssertEqual(model.rateRetrieved, Date(timeIntervalSince1970: 1_700_000_015))
            XCTAssertEqual(model.activityRetrieved, Date(timeIntervalSince1970: 1_700_000_015))
            XCTAssertEqual(model.previousRate, 7)
        }
    }

    func testSwitchingToChromeKeepsItsOwnReadingAcrossRelaunchAndIgnoresLateAppResults() async throws {
        // Arrange
        let store = defaults
        let markers = testCacheDirectory(for: store)
        let original = makeModel(source: source, defaults: store, cacheFailureDirectory: markers)
        original.refresh()
        try await waitUntil { self.source.reads.count == 1 }
        source.reads.removeFirst().resume(returning: reading(8))
        try await waitUntil { !original.busy }
        let chrome = ControlledDashboard()
        let upgrade = makeModel(source: source, chromeSource: chrome, defaults: store, cacheFailureDirectory: markers)
        XCTAssertEqual(upgrade.browser, .app)
        let oldAppRefresh = upgrade.refresh()
        try await waitUntil { self.source.reads.count == 1 }

        // Act
        upgrade.chooseBrowser(.chrome)
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: reading(3, account: "fixture-B"))
        try await waitUntil { !upgrade.busy }
        source.reads.removeFirst().resume(returning: reading(99))
        await oldAppRefresh.value
        let relaunch = makeModel(source: source, chromeSource: chrome, defaults: store, cacheFailureDirectory: markers)
        XCTAssertNil(relaunch.rate)
        // An offline first read on the relaunched model shows only Chrome's own saved reading.
        let offline = relaunch.refresh()
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(throwing: DashboardError.transport("Offline"))
        await offline.value

        // Assert
        XCTAssertEqual(relaunch.browser, .chrome)
        XCTAssertEqual(relaunch.account, "fixture-B")
        XCTAssertEqual(relaunch.rate?.hourly, 3)
        XCTAssertEqual(upgrade.rate?.hourly, 3)
        let appRecord = try JSONDecoder().decode(SavedUsage.self, from: XCTUnwrap(store.data(forKey: UsageBrowser.app.cacheKey)))
        let chromeRecord = try JSONDecoder().decode(SavedUsage.self, from: XCTUnwrap(store.data(forKey: UsageBrowser.chrome.cacheKey)))
        XCTAssertEqual(appRecord.rate?.hourly, 8)
        XCTAssertEqual(chromeRecord.account, "fixture-B")
    }

    func testSigningOutOfInactiveAppWindowRemovesItsOfflineReadingAndKeepsChromeRefreshing() async throws {
        // Arrange
        let chrome = ControlledDashboard()
        let store = defaults
        let model = makeModel(source: source, chromeSource: chrome, defaults: store)
        model.chooseBrowser(.app)
        try await waitUntil { self.source.reads.count == 1 }
        source.reads.removeFirst().resume(returning: reading(8))
        try await waitUntil { !model.busy }
        model.chooseBrowser(.chrome)
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: reading(3, account: "fixture-B", tabID: 42))
        try await waitUntil { !model.busy }
        model.refresh()
        try await waitUntil { chrome.reads.count == 1 }
        XCTAssertNotNil(store.data(forKey: UsageBrowser.app.cacheKey))

        // Act
        source.onIdentityInvalidated?()

        // Assert
        XCTAssertNil(store.data(forKey: UsageBrowser.app.cacheKey))
        XCTAssertTrue(model.busy)
        XCTAssertEqual(model.account, "fixture-B")
        XCTAssertEqual(model.rate?.hourly, 3)
        chrome.reads.removeFirst().resume(returning: reading(4, account: "fixture-B", tabID: 42))
        try await waitUntil { !model.busy }
        XCTAssertEqual(model.rate?.hourly, 4)
        XCTAssertNotNil(store.data(forKey: UsageBrowser.chrome.cacheKey))
        model.chooseBrowser(.app)
        try await waitUntil { self.source.reads.count == 1 }
        source.reads.removeFirst().resume(throwing: DashboardError.transport("Offline"))
        try await waitUntil { !model.busy }
        XCTAssertNil(model.account)
        XCTAssertNil(model.rate)
        XCTAssertNil(model.activity)
        XCTAssertEqual(model.status, "Offline")
    }

    func testSwitchingSourcesRecordsTheLastRateShownInTheOutgoingSource() async throws {
        // Arrange
        let store = defaults
        let sample = reading(8)
        let earlier = SavedUsage(account: "fixture-A", organization: "laststance", rate: sample.rate,
                                 rateRetrieved: Date(timeIntervalSince1970: 100), activity: sample.activity,
                                 activityRetrieved: Date(timeIntervalSince1970: 100), previousVisitRate: 8)
        store.set(try JSONEncoder().encode(earlier), forKey: UsageBrowser.app.cacheKey)
        let chrome = ControlledDashboard()
        let model = makeModel(source: source, chromeSource: chrome, defaults: store)
        model.willOpen()
        try await waitUntil { self.source.reads.count == 1 }
        source.reads.removeFirst().resume(returning: reading(12))
        try await waitUntil { !model.busy }
        model.didShow()
        model.refresh()
        try await waitUntil { self.source.reads.count == 1 }
        source.reads.removeFirst().resume(returning: reading(40))
        try await waitUntil { !model.busy }

        // Act before the new rate has been presented to the user.
        model.chooseBrowser(.chrome)
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: reading(5, account: "fixture-B", tabID: 42))
        try await waitUntil { !model.busy }
        model.chooseBrowser(.app)
        try await waitUntil { self.source.reads.count == 1 }
        source.reads.removeFirst().resume(returning: reading(9))
        try await waitUntil { !model.busy }

        // Assert
        XCTAssertEqual(model.rate?.hourly, 9)
        XCTAssertEqual(model.previousRate, 12)
        let saved = try JSONDecoder().decode(SavedUsage.self, from: XCTUnwrap(store.data(forKey: UsageBrowser.app.cacheKey)))
        XCTAssertEqual(saved.previousVisitRate, 12)
        let other = try JSONDecoder().decode(SavedUsage.self, from: XCTUnwrap(store.data(forKey: UsageBrowser.chrome.cacheKey)))
        XCTAssertNil(other.previousVisitRate)
    }

    func testReopeningDuringAnExplicitChromeTabChangeChecksTheChosenTabBeforeShowingItsUsage() async throws {
        // Arrange
        let chrome = ControlledDashboard()
        let store = defaults
        let model = makeModel(source: source, chromeSource: chrome, defaults: store)
        model.willOpen()
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: reading(10, tabID: 41))
        try await waitUntil { !model.busy }
        model.didShow()
        model.chooseCurrentChromeTab()
        try await waitUntil { chrome.reads.count == 1 }
        XCTAssertEqual(chrome.requests.last?.0, .pick)

        // Act
        model.willClose()
        model.didClose()
        model.willOpen()
        var displayedRates: [Double] = []
        let subscription = model.$rate.compactMap { $0?.hourly }.sink { displayedRates.append($0) }
        defer { subscription.cancel() }
        chrome.reads.removeFirst().resume(returning: reading(50, account: "fixture-B", tabID: 42))
        try await waitUntil { chrome.reads.count == 1 }

        // Assert
        XCTAssertEqual(chrome.requests.last?.0, .check)
        XCTAssertEqual(chrome.requests.last?.1, 42)
        XCTAssertNil(store.data(forKey: UsageBrowser.chrome.cacheKey))
        XCTAssertNil(model.account)
        XCTAssertNil(model.rate)
        chrome.reads.removeFirst().resume(returning: reading(4, account: "fixture-B", tabID: 42))
        try await waitUntil { !model.busy }
        XCTAssertEqual(model.account, "fixture-B")
        XCTAssertEqual(model.rate?.hourly, 4)
        XCTAssertEqual(displayedRates, [4])
        XCTAssertNil(model.previousRate)
        XCTAssertFalse(model.needsChromeTab)
    }

    func testReopeningAfterChromeLosesTheChosenTabAsksForAnotherChoice() async throws {
        // Arrange
        let chrome = ControlledDashboard()
        let model = makeModel(source: source, chromeSource: chrome, defaults: defaults)
        model.willOpen()
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: reading(10, tabID: 41))
        try await waitUntil { !model.busy }
        model.chooseCurrentChromeTab()
        try await waitUntil { chrome.reads.count == 1 }

        // Act
        model.willClose()
        model.didClose()
        model.willOpen()
        let closedTab = PageResult(state: "chooseTab", account: nil, organization: nil,
                                   rate: nil, activity: nil, message: nil)
        chrome.reads.removeFirst().resume(returning: closedTab)
        try await waitUntil { !model.busy }

        // Assert
        XCTAssertEqual(chrome.requests.count, 2)
        XCTAssertTrue(model.needsChromeTab)
        XCTAssertNil(model.rate)
        XCTAssertNil(model.account)
    }

    func testSwitchingToAppWindowDuringAChromeTabPickKeepsThePreviouslyConfirmedTab() async throws {
        // Arrange
        let chrome = ControlledDashboard()
        let model = makeModel(source: source, chromeSource: chrome, defaults: defaults)
        model.willOpen()
        try await waitUntil { chrome.reads.count == 1 }
        chrome.reads.removeFirst().resume(returning: reading(10, tabID: 41))
        try await waitUntil { !model.busy }
        model.chooseCurrentChromeTab()
        try await waitUntil { chrome.reads.count == 1 }
        let pendingPick = model.refresh() // A refresh shares the running tab selection.
        model.willClose()
        model.didClose()
        model.willOpen()

        // Act
        model.chooseBrowser(.app)
        try await waitUntil { self.source.reads.count == 1 }
        source.reads.removeFirst().resume(returning: reading(7, account: "fixture-App"))
        try await waitUntil { !model.busy }
        chrome.reads.removeFirst().resume(returning: reading(50, account: "fixture-B", tabID: 42))
        await pendingPick.value

        // Assert
        XCTAssertEqual(model.account, "fixture-App")
        XCTAssertEqual(model.rate?.hourly, 7)
        model.chooseBrowser(.chrome)
        try await waitUntil { chrome.reads.count == 1 }
        XCTAssertEqual(chrome.requests.last?.1, 41)
        chrome.reads.removeFirst().resume(returning: reading(11, tabID: 41))
        try await waitUntil { !model.busy }
        XCTAssertEqual(model.account, "fixture-A")
        XCTAssertEqual(model.rate?.hourly, 11)
    }

    // /gstack-ship coverage audit
    // Value: protects=a sign-in completed during a pending read gets one fresh check;
    // fails_when=an older sign-in result strands the user or repeated notifications queue extra reads;
    // why_new=other session tests stop at the callback or complete the first read before reopening;
    // seam=none; no_claim=provider sign-in UI and network are represented by the controlled dashboard.
    func testSignInCompletedDuringAnOlderReadShowsUsageAfterOneFreshCheck() async throws {
        // Arrange
        let model = makeModel(source: source, defaults: defaults)
        let first = model.refresh()
        try await waitUntil { self.source.reads.count == 1 }
        let signedOut = PageResult(state: "signin", account: nil, organization: nil,
                                   rate: nil, activity: nil, message: nil)

        // Act
        source.onDashboardReady?()
        source.onDashboardReady?()
        source.reads.removeFirst().resume(returning: signedOut)
        await first.value
        try await waitUntil { self.source.reads.count == 1 }
        source.onDashboardReady?()
        source.reads.removeFirst().resume(returning: reading(12))
        try await waitUntil { !model.busy }

        // Assert
        XCTAssertEqual(source.requests.map { $0.0 }, [.read, .check])
        XCTAssertEqual(model.rate?.hourly, 12)
        XCTAssertFalse(model.needsSignIn)
        XCTAssertEqual(model.status, "")
    }

    func testSignInDuringARefreshThatFailsOfflineStillGetsOneFreshCheck() async throws {
        // Arrange a verified earlier reading, then a refresh that is pending when sign-in completes.
        let model = makeModel(source: source, defaults: defaults)
        let first = model.refresh()
        try await waitUntil { self.source.reads.count == 1 }
        source.reads.removeFirst().resume(returning: reading(10))
        await first.value
        let refresh = model.refresh()
        try await waitUntil { self.source.reads.count == 1 }

        // Act
        source.onDashboardReady?()
        source.reads.removeFirst().resume(throwing: DashboardError.transport("The network connection was lost."))
        await refresh.value
        try await waitUntil { self.source.reads.count == 1 }
        source.reads.removeFirst().resume(returning: reading(12))
        try await waitUntil { !model.busy }

        // Assert
        XCTAssertEqual(source.requests.map { $0.0 }, [.read, .read, .check])
        XCTAssertEqual(model.rate?.hourly, 12)
        XCTAssertEqual(model.status, "")
    }

    func testLaunchAtLoginCanBeCancelledWhileMacOSApprovalIsPending() {
        // Arrange
        let item = ControlledLoginItem()
        let model = makeModel(source: source, defaults: defaults, loginItem: item)
        model.toggleLogin(true)
        XCTAssertTrue(model.loginEnabled)
        XCTAssertTrue(model.loginMessage.contains("System Settings"))

        // Act
        model.toggleLogin(!model.loginEnabled)

        // Assert
        XCTAssertEqual(item.registrations, 1)
        XCTAssertEqual(item.cancellations, 1)
        XCTAssertFalse(model.loginEnabled)
        XCTAssertEqual(model.loginMessage, "")
    }

    func testAChartOnlyVisitKeepsItsOwnDateAndTheLastDisplayedRateWhenTheRabbitReopens() async throws {
        // Arrange
        var now = Date(timeIntervalSince1970: 100)
        let model = makeModel(source: ControlledDashboard(), chromeSource: source, defaults: defaults, now: { now })
        model.willOpen()
        model.didShow()
        try await waitUntil { self.source.reads.count == 1 }
        source.reads.removeFirst().resume(returning: reading(10, tabID: 42, origin: 99_000))
        try await waitUntil { !model.busy }
        model.notePresentedRate(try XCTUnwrap(model.rate))
        model.willClose()
        model.didClose()
        let day = UsageDay(date: "2026-11-28", within: 2, limited: 1, credits: 3)
        let chart = ActivityReading(period: "Nov 28", timezone: "Asia/Tokyo", days: [day])
        let chartOnly = PageResult(state: "ready", account: "fixture-A", organization: "laststance",
                                   rate: nil, activity: chart, message: nil, tabID: 42, documentTimeOrigin: 149_000)

        // Act
        now = Date(timeIntervalSince1970: 150)
        model.willOpen()
        model.didShow()
        XCTAssertNil(model.rate)
        try await waitUntil { self.source.reads.count == 1 }
        source.reads.removeFirst().resume(returning: chartOnly)
        try await waitUntil { !model.busy }

        // Assert
        XCTAssertNil(model.rate)
        XCTAssertNil(model.rateRetrieved)
        XCTAssertEqual(model.activity, chart)
        XCTAssertEqual(model.activityRetrieved, Date(timeIntervalSince1970: 150))
        XCTAssertTrue(model.status.contains("Refill rate unavailable"))

        // Reopen after the chart-only result and compare the next verified rate with the displayed 10.
        model.willClose()
        model.didClose()
        model.willOpen()
        model.didShow()
        try await waitUntil { self.source.reads.count == 1 }
        source.reads.removeFirst().resume(returning: reading(8, tabID: 42, origin: 150_000))
        try await waitUntil { !model.busy }
        XCTAssertEqual(model.rate?.hourly, 8)
        XCTAssertEqual(model.previousRate, 10)
    }

    func testFailedLaunchAtLoginRegistrationLeavesTheSwitchOffAndShowsTheSystemSettingsRecovery() {
        // Arrange
        let item = ControlledLoginItem()
        item.registration = .failure(CocoaError(.fileWriteNoPermission))
        let model = makeModel(source: source, defaults: defaults, loginItem: item)

        // Act
        model.toggleLogin(true)

        // Assert
        XCTAssertEqual(item.registrations, 1)
        XCTAssertEqual(item.cancellations, 0)
        XCTAssertFalse(model.loginEnabled)
        XCTAssertEqual(model.loginMessage, "Check this app in System Settings → General → Login Items & Extensions.")
    }

    func testLaunchAtLoginReflectsEnabledRegistrationAndExternalChangesWhenTheRabbitReopens() async throws {
        // Arrange
        let item = ControlledLoginItem()
        item.registration = .success(.enabled)
        let model = makeModel(source: source, defaults: defaults, loginItem: item)
        model.willOpen()
        model.didShow()
        try await waitUntil { self.source.reads.count == 1 }
        source.reads.removeFirst().resume(returning: reading(10))
        try await waitUntil { !model.busy }
        XCTAssertFalse(model.loginEnabled)
        XCTAssertEqual(item.registrations, 0)

        // Act
        model.toggleLogin(true)
        XCTAssertTrue(model.loginEnabled)
        XCTAssertEqual(model.loginMessage, "")
        model.willClose()
        model.didClose()
        item.status = .requiresApproval
        model.willOpen()
        model.didShow()
        XCTAssertTrue(model.loginEnabled)
        XCTAssertEqual(model.loginMessage, "Allow this app in System Settings → General → Login Items & Extensions.")
        model.willClose()
        model.didClose()
        item.status = .notRegistered
        model.willOpen()

        // Assert
        XCTAssertFalse(model.loginEnabled)
        XCTAssertEqual(model.loginMessage, "")
        XCTAssertEqual(item.registrations, 1)
        XCTAssertEqual(item.cancellations, 0)
    }
}
