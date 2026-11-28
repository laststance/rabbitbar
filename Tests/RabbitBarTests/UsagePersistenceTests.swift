import XCTest
@testable import RabbitBar

extension XCTestCase {
    /// Tracks both boot-scoped grants for an isolated preferences suite and removes a generated directory at teardown.
    func testCacheDirectory(for defaults: UserDefaults, at directory: URL? = nil) -> URL {
        precondition(defaults !== UserDefaults.standard, "Cache fixtures require an isolated preferences suite.")
        let markers = directory ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = UsageCache(defaults: defaults, failureDirectory: markers)
        addTeardownBlock {
            cache.discard(.app)
            cache.discard(.chrome)
            if directory == nil { try? FileManager.default.removeItem(at: markers) }
        }
        return markers
    }
}

/// Forces the failed preference commit even when the platform has no further buffered writes.
private final class RevocationPreferences: UserDefaults {
    var rejectWrites = false
    private(set) var rejectedCommits = 0

    override func synchronize() -> Bool {
        guard rejectWrites else { return super.synchronize() }
        rejectedCommits += 1
        return false
    }
}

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

    func openDashboard(tabID: Int?) async -> DashboardOpen { .opened }
}

@MainActor final class UsagePersistenceTests: XCTestCase {
    /// Produces a complete, verified dashboard reading for either fixture source.
    private func reading(_ hourly: Double, account: String = "fixture-private-handle") -> PageResult {
        let day = UsageDay(date: "2026-11-27", within: 2, limited: 0, credits: 0)
        return PageResult(state: "ready", account: account, organization: "laststance",
                          rate: RateReading(hourly: hourly, used: 4, threshold: 25, percent: 16, observed: nil),
                          activity: ActivityReading(period: "Nov 27", timezone: "Asia/Tokyo", days: [day]),
                          message: "fixture private page text", tabID: 517)
    }

    /// Seeds an isolated App Window cache and launches a new model at a fixed time.
    private func relaunch(rateTime: TimeInterval?, chartTime: TimeInterval?, source: FixtureUsageSource,
                          now: @escaping () -> Date = { Date(timeIntervalSince1970: 300) }) throws -> UsageModel {
        let suite = "RabbitBarPanelDates-" + UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { store.removePersistentDomain(forName: suite) }
        let markers = testCacheDirectory(for: store)
        let cache = UsageCache(defaults: store, failureDirectory: markers)
        let sample = reading(7)
        let saved = SavedUsage(account: "fixture-private-handle", organization: "laststance", rate: sample.rate,
            rateRetrieved: rateTime.map(Date.init(timeIntervalSince1970:)), activity: sample.activity,
            activityRetrieved: chartTime.map(Date.init(timeIntervalSince1970:)), previousVisitRate: 6)
        try cache.save(saved, for: .app)
        return UsageModel(source: source, defaults: store, now: now, cacheFailureDirectory: markers)
    }

    func testOfflineRelaunchKeepsDatedActivityWhenTheRateDateIsMissingOrInTheFuture() async throws {
        // Arrange
        for invalidRateTime: TimeInterval? in [nil, 301] {
            let source = FixtureUsageSource(.failure(DashboardError.transport("Dashboard offline")))
            let model = try relaunch(rateTime: invalidRateTime, chartTime: 100, source: source)

            // Act
            model.willOpen()
            XCTAssertNil(model.activity)
            await model.refresh().value

            // Assert
            XCTAssertNil(model.rate)
            XCTAssertNil(model.rateRetrieved)
            XCTAssertEqual(model.activity?.days.first?.within, 2)
            XCTAssertEqual(model.activityRetrieved, Date(timeIntervalSince1970: 100))
            XCTAssertEqual(model.status, "Offline · Showing the last saved reading. Refresh to retry.")
            XCTAssertNil(model.previousRate)

            // The separately saved rate from a previous visit still supports the next verified comparison.
            source.result = .success(reading(4))
            await model.refresh().value
            XCTAssertEqual(model.previousRate, 6)
        }
    }

    func testOfflineRelaunchKeepsDatedRateWhenTheActivityDateIsMissingOrInTheFuture() async throws {
        // Arrange
        for invalidChartTime: TimeInterval? in [nil, 301] {
            let source = FixtureUsageSource(.failure(DashboardError.transport("Dashboard offline")))
            let model = try relaunch(rateTime: 300, chartTime: invalidChartTime, source: source)

            // Act
            model.willOpen()
            XCTAssertNil(model.rate)
            await model.refresh().value

            // Assert
            XCTAssertEqual(model.rate?.hourly, 7)
            XCTAssertEqual(model.rateRetrieved, Date(timeIntervalSince1970: 300))
            XCTAssertNil(model.activity)
            XCTAssertNil(model.activityRetrieved)
            XCTAssertEqual(model.status, "Offline · Showing the last saved reading. Refresh to retry.")
        }
    }

    func testColdOfflineReadWithBothDatesInvalidKeepsSavedValuesAndIdentityPrivate() async throws {
        // Arrange
        for (rateTime, chartTime): (TimeInterval?, TimeInterval?) in [(nil, nil), (301, nil), (301, 302)] {
            let source = FixtureUsageSource(.failure(DashboardError.transport("Dashboard offline")))
            let model = try relaunch(rateTime: rateTime, chartTime: chartTime, source: source)

            // Act
            model.willOpen()
            XCTAssertNil(model.account)
            await model.refresh().value

            // Assert
            XCTAssertNil(model.account)
            XCTAssertNil(model.organization)
            XCTAssertNil(model.rate)
            XCTAssertNil(model.rateRetrieved)
            XCTAssertNil(model.activity)
            XCTAssertNil(model.activityRetrieved)
            XCTAssertNil(model.previousRate)
            XCTAssertEqual(model.status, "Dashboard offline")
        }
    }

    func testOfflineReadRechecksEachSavedDateWhenTheClockMovesBackAfterLaunch() async throws {
        // Arrange
        var clock = Date(timeIntervalSince1970: 300)
        let source = FixtureUsageSource(.failure(DashboardError.transport("Dashboard offline")))
        let model = try relaunch(rateTime: 300, chartTime: 100, source: source, now: { clock })

        // Act
        clock = Date(timeIntervalSince1970: 200)
        await model.refresh().value

        // Assert
        XCTAssertNil(model.rate)
        XCTAssertNil(model.rateRetrieved)
        XCTAssertEqual(model.activity?.days.first?.within, 2)
        XCTAssertEqual(model.activityRetrieved, Date(timeIntervalSince1970: 100))
    }

    func testSignInOrPrivateScopeRevokesEvenTheIndependentlyDatedSavedPanel() async throws {
        // Arrange
        for state in ["signin", "scope"] {
            let source = FixtureUsageSource(.success(PageResult(state: state, account: nil, organization: nil,
                rate: nil, activity: nil, message: nil)))
            let model = try relaunch(rateTime: nil, chartTime: 100, source: source)

            // Act
            model.willOpen()
            await model.refresh().value
            source.result = .failure(DashboardError.transport("Dashboard offline"))
            await model.refresh().value

            // Assert
            XCTAssertNil(model.account)
            XCTAssertNil(model.activity)
            XCTAssertNil(model.activityRetrieved)
            XCTAssertNil(model.rate)
            XCTAssertEqual(model.status, "Dashboard offline")
        }
    }

    func testFailedPreferenceWriteKeepsLiveUsageAndRejectsTheOlderDeltaAfterRelaunch() async throws {
        // Arrange an existing installed-format cache and a nonzero comparison from an earlier visit.
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("RabbitBarCache-" + UUID().uuidString)
        let preferences = root.appendingPathComponent("preferences")
        let archived = root.appendingPathComponent("last-disk-contents")
        let markers = root.appendingPathComponent("markers")
        try files.createDirectory(at: preferences, withIntermediateDirectories: true)
        addTeardownBlock { try? files.removeItem(at: root) }
        let store = try XCTUnwrap(UserDefaults(suiteName: preferences.appendingPathComponent("original").path))
        let previous = reading(12)
        let oldRecord = SavedUsage(account: "fixture-private-handle", organization: "laststance", rate: previous.rate,
                                   rateRetrieved: Date(timeIntervalSince1970: 100), activity: previous.activity,
                                   activityRetrieved: Date(timeIntervalSince1970: 100), previousVisitRate: 10)
        let cache = UsageCache(defaults: store, failureDirectory: testCacheDirectory(for: store, at: markers))
        try cache.save(oldRecord, for: .app)
        XCTAssertTrue(files.fileExists(atPath: preferences.appendingPathComponent("original.plist").path),
                      "The write-failure fixture requires the original preference file at the directory being moved.")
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
        let diskValues = try XCTUnwrap(PropertyListSerialization.propertyList(from: diskPlist, format: nil) as? [String: Any])
        let survivingData = try XCTUnwrap(diskValues[UsageBrowser.app.cacheKey] as? Data)
        XCTAssertEqual(try JSONDecoder().decode(SavedUsage.self, from: survivingData).previousVisitRate, 10)
        let restored = root.appendingPathComponent("relaunched")
        let reopened = try XCTUnwrap(UserDefaults(suiteName: restored.path))
        for (key, value) in diskValues { reopened.set(value, forKey: key) }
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

    func testUnmarkedLegacyUsageNeedsALiveReadingAfterMarkerPermissionsRecover() throws {
        // Arrange
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("RabbitBarLegacy-" + UUID().uuidString)
        let parent = root.appendingPathComponent("support")
        let markers = parent.appendingPathComponent("markers")
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        addTeardownBlock { try? files.removeItem(at: root) }
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.path)
        }
        let store = try XCTUnwrap(UserDefaults(suiteName: root.appendingPathComponent("preferences").path))
        let sample = reading(7)
        let saved = SavedUsage(account: "fixture-private-handle", organization: "laststance", rate: sample.rate,
                               rateRetrieved: Date(timeIntervalSince1970: 100), activity: nil,
                               activityRetrieved: nil, previousVisitRate: nil)
        store.set(try JSONEncoder().encode(saved), forKey: UsageBrowser.app.cacheKey)
        XCTAssertTrue(store.synchronize())
        let cache = UsageCache(defaults: store, failureDirectory: testCacheDirectory(for: store, at: markers))

        // Act and assert that a missing directory under an unwritable parent cannot establish trust.
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
        XCTAssertNil(cache.snapshot(for: .app))

        // Repaired permissions alone cannot attest to this legacy account.
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        XCTAssertNil(cache.snapshot(for: .app)?.rate)
        try cache.save(saved, for: .app)
        XCTAssertEqual(cache.snapshot(for: .app)?.rate?.hourly, 7)
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: markers.path)

        // The receipt in a readable 0555 directory cannot override the inability to record a storage fault.
        XCTAssertFalse(files.fileExists(atPath: markers.appendingPathComponent("app").path))
        XCTAssertThrowsError(try Data().write(to: markers.appendingPathComponent("probe")))
        XCTAssertNil(cache.snapshot(for: .app))
    }

    func testFailedPreferencesAndReadOnlyMarkersHideTheSurvivingOldRateBeforeAndAfterPermissionsRecover() async throws {
        // Arrange an installed-format snapshot with a known comparison.
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("RabbitBarDoubleFault-" + UUID().uuidString)
        let preferences = root.appendingPathComponent("preferences")
        let archived = root.appendingPathComponent("prior-disk-contents")
        let markers = root.appendingPathComponent("markers")
        try files.createDirectory(at: preferences, withIntermediateDirectories: true)
        try files.createDirectory(at: markers, withIntermediateDirectories: true)
        addTeardownBlock { try? files.removeItem(at: root) }
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.path)
        }
        let store = try XCTUnwrap(UserDefaults(suiteName: preferences.appendingPathComponent("original").path))
        let earlier = reading(10)
        let old = SavedUsage(account: "fixture-private-handle", organization: "laststance", rate: earlier.rate,
                             rateRetrieved: Date(timeIntervalSince1970: 100), activity: earlier.activity,
                             activityRetrieved: Date(timeIntervalSince1970: 100), previousVisitRate: 10)
        let cache = UsageCache(defaults: store, failureDirectory: testCacheDirectory(for: store, at: markers))
        try cache.save(old, for: .app)
        XCTAssertTrue(files.fileExists(atPath: preferences.appendingPathComponent("original.plist").path),
                      "The double-failure fixture requires its saved preference file in the directory being moved.")
        let source = FixtureUsageSource(.success(reading(7)))
        var events: [UsageReadDiagnostic] = []
        let model = UsageModel(source: source, defaults: store, cacheFailureDirectory: markers,
                               recordDiagnostic: { events.append($0) })
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: markers.path)
        try files.moveItem(at: preferences, to: archived)
        try Data().write(to: preferences)

        // Act with a real ENOTDIR preference failure and EACCES when creating the marker.
        model.willOpen()
        await model.refresh().value

        // Assert the live reading remains available and the unusable marker location is distinguishable.
        XCTAssertEqual(model.rate?.hourly, 7)
        XCTAssertNil(model.previousRate)
        XCTAssertEqual(model.status, "Couldn’t save this reading. Check that RabbitBar can write to its Application Support folder.")
        XCTAssertEqual(events.map(\.outcome), [.cacheMarkerUnavailable])
        XCTAssertFalse(files.fileExists(atPath: markers.appendingPathComponent("app").path))
        let disk = try Data(contentsOf: archived.appendingPathComponent("original.plist"))
        let oldValues = try XCTUnwrap(PropertyListSerialization.propertyList(from: disk, format: nil) as? [String: Any])
        let surviving = try XCTUnwrap(oldValues[UsageBrowser.app.cacheKey] as? Data)
        XCTAssertEqual(try JSONDecoder().decode(SavedUsage.self, from: surviving).previousVisitRate, 10)
        let restored = try XCTUnwrap(UserDefaults(suiteName: root.appendingPathComponent("restored").path))
        for (key, value) in oldValues { restored.set(value, forKey: key) }
        XCTAssertTrue(restored.synchronize())
        source.result = .failure(DashboardError.transport("Dashboard offline"))

        // Act and assert a relaunch while the marker directory is still readable but unwritable.
        let blocked = UsageModel(source: source, defaults: restored, cacheFailureDirectory: markers)
        await blocked.refresh().value
        XCTAssertNil(blocked.rate)
        XCTAssertNil(blocked.previousRate)

        // Act and assert repairing permissions alone cannot resurrect the old observation.
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.path)
        let repaired = UsageModel(source: source, defaults: restored, cacheFailureDirectory: markers)
        repaired.willOpen()
        await repaired.refresh().value
        XCTAssertNil(repaired.rate)
        XCTAssertNil(repaired.previousRate)

        // Act and assert a new verified observation recommits the cache without inheriting the old baseline.
        source.result = .success(reading(9))
        await repaired.refresh().value
        XCTAssertEqual(repaired.rate?.hourly, 9)
        XCTAssertNil(repaired.previousRate)
        XCTAssertEqual(repaired.status, "")
        source.result = .failure(DashboardError.transport("Dashboard offline"))
        let nextLaunch = UsageModel(source: source, defaults: restored, cacheFailureDirectory: markers)
        await nextLaunch.refresh().value
        XCTAssertEqual(nextLaunch.rate?.hourly, 9)
    }

    func testSignOutWithUnwritablePreferencesAndBothMarkerLocationsCannotRestoreTheFormerAccount() async throws {
        // Sign-out must also revoke a previous boot's receipt if this boot has not yet committed a new reading.
        try await assertUnwritableSignOutRevokesComparison(priorBoot: nil)
        try await assertUnwritableSignOutRevokesComparison(priorBoot: UUID(uuidString: "B88D7E04-1975-4F61-B69F-46D0496906E5"))
    }

    private func assertUnwritableSignOutRevokesComparison(priorBoot: UUID?) async throws {
        // Arrange a genuinely committed reading, then make every filesystem revocation path fail.
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("RabbitBarRevocation-" + UUID().uuidString)
        let preferences = root.appendingPathComponent("preferences")
        let archived = root.appendingPathComponent("surviving-preferences")
        let support = root.appendingPathComponent("support")
        let markers = support.appendingPathComponent("markers")
        try files.createDirectory(at: preferences, withIntermediateDirectories: true)
        try files.createDirectory(at: markers, withIntermediateDirectories: true)
        addTeardownBlock { try? files.removeItem(at: root) }
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path)
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.path)
        }
        let defaults = try XCTUnwrap(RevocationPreferences(suiteName: preferences.appendingPathComponent("before").path))
        let source = FixtureUsageSource(.success(reading(12)))
        let before = UsageModel(source: source, defaults: defaults,
                                cacheFailureDirectory: testCacheDirectory(for: defaults, at: markers))
        before.willOpen()
        await before.refresh().value
        before.didShow()
        before.willClose()
        before.didClose()
        XCTAssertEqual(before.rate?.hourly, 12)
        if let priorBoot {
            let savedBytes = try XCTUnwrap(defaults.data(forKey: UsageBrowser.app.cacheKey))
            let saved = try JSONDecoder().decode(SavedUsage.self, from: savedBytes)
            XCTAssertEqual(saved.previousVisitRate, 12)
            try UsageCache(defaults: defaults, failureDirectory: markers, bootSessionID: priorBoot).save(saved, for: .app)
            // A real restart also drops the kernel grant. Keep the receipt and preferences, as the restart test does.
            let keys = [UsageBrowser.app.cacheKey, UsageBrowser.app.cacheKey + "-offline-grant-v1",
                        UsageBrowser.app.cacheKey + "-boot-session-v1"]
            let persisted = keys.map { defaults.object(forKey: $0) }
            let receipt = markers.appendingPathComponent("app-offline-receipt")
            let receiptBytes = try Data(contentsOf: receipt)
            UsageCache(defaults: defaults, failureDirectory: markers).discard(.app)
            for (key, value) in zip(keys, persisted) { defaults.set(value, forKey: key) }
            XCTAssertTrue(defaults.synchronize())
            try receiptBytes.write(to: receipt)
            // This boot may use the former visit as a comparison, but it cannot restore the panels.
            let restarted = UsageCache(defaults: defaults, failureDirectory: markers).snapshot(for: .app)
            XCTAssertEqual(restarted?.previousVisitRate, 12)
            XCTAssertNil(restarted?.rate)
            XCTAssertNil(restarted?.activity)
        }
        let plist = preferences.appendingPathComponent("before.plist")
        XCTAssertTrue(files.fileExists(atPath: plist.path), "The fixture needs the physical preference snapshot before the fault.")
        try files.moveItem(at: preferences, to: archived)
        try Data().write(to: preferences)
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: markers.path)
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: support.path)
        XCTAssertThrowsError(try Data().write(to: markers.appendingPathComponent("probe")))
        XCTAssertThrowsError(try Data().write(to: support.appendingPathComponent("probe")))

        // Act from a new process's empty preference view. Revocation cannot rely on reading the former snapshot.
        let disconnected = try XCTUnwrap(RevocationPreferences(suiteName: preferences.appendingPathComponent("disconnected").path))
        disconnected.rejectWrites = true
        XCTAssertNil(disconnected.data(forKey: UsageBrowser.app.cacheKey))
        let signedOut = UsageModel(source: source, defaults: disconnected, cacheFailureDirectory: markers)
        source.result = .success(PageResult(state: "signin", account: nil, organization: nil, rate: nil, activity: nil, message: nil))
        await signedOut.refresh().value
        XCTAssertTrue(signedOut.needsSignIn)
        XCTAssertNil(signedOut.rate)
        XCTAssertGreaterThan(disconnected.rejectedCommits, 0)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.path)
        let bytes = try Data(contentsOf: archived.appendingPathComponent("before.plist"))
        let surviving = try XCTUnwrap(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
        XCTAssertNotNil(surviving[UsageBrowser.app.cacheKey])
        let next = try XCTUnwrap(UserDefaults(suiteName: root.appendingPathComponent("after").path))
        for (key, value) in surviving { next.set(value, forKey: key) }
        XCTAssertTrue(next.synchronize())
        source.result = .failure(DashboardError.transport("Offline"))
        let after = UsageModel(source: source, defaults: next, cacheFailureDirectory: markers)
        after.willOpen()
        await after.refresh().value

        // Assert
        XCTAssertNil(after.account)
        XCTAssertNil(after.rate)
        XCTAssertNil(after.activity)
        XCTAssertEqual(after.status, "Offline")
        source.result = .success(reading(4))
        await after.refresh().value
        XCTAssertEqual(after.rate?.hourly, 4)
        XCTAssertNil(after.previousRate)
    }

    func testMacRestartWithholdsOfflineUsageAndRestoresTheLastVisitOnlyForTheFreshlyVerifiedOwner() async throws {
        // Arrange a prior boot's committed snapshot for each independently relaunched account.
        for (currentOwner, expectedPrevious): (String, Double?) in [("fixture-private-handle", 6), ("different-owner", nil)] {
            let suite = "RabbitBarBoot-" + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
            let markers = testCacheDirectory(for: defaults)
            let oldBoot = try XCTUnwrap(UUID(uuidString: "B88D7E04-1975-4F61-B69F-46D0496906E5"))
            let previous = UsageCache(defaults: defaults, failureDirectory: markers, bootSessionID: oldBoot)
            let saved = SavedUsage(account: "fixture-private-handle", organization: "laststance", rate: reading(10).rate,
                                   rateRetrieved: Date(timeIntervalSince1970: 100), activity: reading(10).activity,
                                   activityRetrieved: Date(timeIntervalSince1970: 100), previousVisitRate: 6)
            try previous.save(saved, for: .app)
            let sameBoot = UsageCache(defaults: defaults, failureDirectory: markers, bootSessionID: oldBoot)
            XCTAssertEqual(sameBoot.snapshot(for: .app)?.rate?.hourly, 10)

            // A Mac restart retains the exact disk state and loses the kernel semaphore.
            let persisted = try XCTUnwrap(defaults.persistentDomain(forName: suite))
            let receipt = markers.appendingPathComponent("app-offline-receipt")
            let bytes = try Data(contentsOf: receipt)
            previous.discard(.app)
            defaults.setPersistentDomain(persisted, forName: suite)
            try bytes.write(to: receipt)
            let source = FixtureUsageSource(.failure(DashboardError.transport("Offline")))
            let relaunched = UsageModel(source: source, defaults: defaults, cacheFailureDirectory: markers)

            // Act and assert the offline state before any account has been confirmed in the new boot.
            relaunched.willOpen()
            await relaunched.refresh().value
            XCTAssertNil(relaunched.account)
            XCTAssertNil(relaunched.rate)
            XCTAssertNil(relaunched.activity)
            XCTAssertNil(relaunched.previousRate)
            source.result = .success(reading(4, account: currentOwner))
            await relaunched.refresh().value

            // Assert the fresh reading and the comparison the current owner is entitled to see.
            XCTAssertEqual(relaunched.account, currentOwner)
            XCTAssertEqual(relaunched.rate?.hourly, 4)
            XCTAssertEqual(relaunched.previousRate, expectedPrevious)
        }
    }

    func testOfflineUsageRestoresThroughAnEquivalentCustomCacheDirectoryPath() throws {
        // Arrange
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RabbitBarAlias-" + UUID().uuidString)
        let store = try XCTUnwrap(UserDefaults(suiteName: root.appendingPathComponent("preferences").path))
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let markers = testCacheDirectory(for: store, at: root.appendingPathComponent("markers"))
        let cache = UsageCache(defaults: store, failureDirectory: markers)
        let saved = SavedUsage(account: "fixture", organization: "laststance", rate: reading(7).rate,
                               rateRetrieved: Date(timeIntervalSince1970: 100), activity: nil,
                               activityRetrieved: nil, previousVisitRate: nil)
        try cache.save(saved, for: .app)

        // Act
        let alias = URL(fileURLWithPath: root.path + "/./markers/..//markers/", isDirectory: true)
        let restored = UsageCache(defaults: store, failureDirectory: alias).snapshot(for: .app)

        // Assert
        XCTAssertEqual(restored?.rate?.hourly, 7)
    }

    func testANewerVerifiedSaveCannotAuthorizeThePreviousPreferenceSnapshot() throws {
        // Arrange
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RabbitBarGrant-" + UUID().uuidString)
        let store = try XCTUnwrap(UserDefaults(suiteName: root.appendingPathComponent("preferences").path))
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let markers = testCacheDirectory(for: store, at: root.appendingPathComponent("markers"))
        let cache = UsageCache(defaults: store, failureDirectory: markers)
        var saved = SavedUsage(account: "fixture", organization: "laststance", rate: reading(12).rate,
                               rateRetrieved: Date(timeIntervalSince1970: 100), activity: nil,
                               activityRetrieved: nil, previousVisitRate: nil)
        try cache.save(saved, for: .app)
        let earlier = try XCTUnwrap(store.data(forKey: UsageBrowser.app.cacheKey))
        let evidenceKey = UsageBrowser.app.cacheKey + "-offline-grant-v1"
        let earlierNonce = try XCTUnwrap(store.string(forKey: evidenceKey))
        saved.rate = reading(7).rate
        try cache.save(saved, for: .app)
        XCTAssertEqual(cache.snapshot(for: .app)?.rate?.hourly, 7)

        // Act
        store.set(earlier, forKey: UsageBrowser.app.cacheKey)
        store.set(earlierNonce, forKey: evidenceKey)

        // Assert
        XCTAssertNil(cache.snapshot(for: .app))
    }

    func testBothBrowsersReportOneTimedDiagnosticPerReadWithFreshRequestIDs() async throws {
        // Arrange
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RabbitBarDiagnostics-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = try XCTUnwrap(UserDefaults(suiteName: root.appendingPathComponent("preferences").path))
        store.set(UsageBrowser.app.rawValue, forKey: "personal-usage-browser")
        let app = FixtureUsageSource(.failure(DashboardError.transport("fixture private error text")))
        let chrome = FixtureUsageSource(.success(reading(7)))
        app.wait = .milliseconds(15)
        chrome.wait = .milliseconds(15)
        var events: [UsageReadDiagnostic] = []
        let model = UsageModel(source: app, chromeSource: chrome, defaults: store,
                               cacheFailureDirectory: testCacheDirectory(for: store, at: root.appendingPathComponent("markers")),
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
