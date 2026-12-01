import ServiceManagement
import XCTest
@testable import MyUsage

/// Preferences whose commit to disk fails on demand, the way a full disk or a broken preference file fails.
///
/// `UsageCache` treats a `false` from `synchronize()` as a failed write. The persistence tests switch
/// ``rejectWrites`` on to make a save or a discard fail while the in-process values still change.
private final class UnwritablePreferences: UserDefaults {
    var rejectWrites = false
    private(set) var rejectedCommits = 0

    override func synchronize() -> Bool {
        guard rejectWrites else { return super.synchronize() }
        rejectedCommits += 1
        return false
    }
}

/// A Launch at Login registration that never reaches `SMAppService`, so a test model cannot change the real one.
private struct UnregisteredLoginItem: LoginItemService {
    var status: SMAppService.Status { .notRegistered }
    func register() throws {}
    func unregister() throws {}
}

@MainActor final class UsagePersistenceTests: XCTestCase {
    /// The preference keys 1.1.1 wrote for its Google Chrome source, which this version keeps.
    private let recordKey = "verified-chrome-personal-usage-v1"
    private let grantKey = "verified-chrome-personal-usage-v1-offline-grant-v1"
    private let bootKey = "verified-chrome-personal-usage-v1-boot-session-v1"

    // MARK: Helpers

    /// A verified live reading as the session hands it to the model: a bounded band and one day of activity.
    private func liveReading(hourly: Double) -> CodeRabbitUsage.UsageReading {
        CodeRabbitUsage.UsageReading(
            refill: .bounded(hourly: hourly, used: 4, threshold: 25, percent: 16,
                             observed: Date(timeIntervalSince1970: 0), observedText: "Nov 27, 2026 at 10:00"),
            activity: ActivityReading(period: "Nov 27", timezone: "Asia/Tokyo",
                                      days: [UsageDay(date: "2026-11-27", within: 2, limited: 0, credits: 0)]))
    }

    /// A saved record of the fixture owner. A `nil` date leaves that panel out, as a record with one panel has it.
    private func savedRecord(hourly: Double = 7, rateRetrieved: TimeInterval?, activityRetrieved: TimeInterval?,
                             previousVisitRate: Double? = 6) -> SavedUsage {
        SavedUsage(account: "github:1001", organization: "laststance",
                   rate: rateRetrieved == nil ? nil
                       : RateReading(hourly: hourly, used: 4, threshold: 25, percent: 16, observed: "Nov 27, 2026 at 10:00"),
                   rateRetrieved: rateRetrieved.map(Date.init(timeIntervalSince1970:)),
                   activity: activityRetrieved == nil ? nil
                       : ActivityReading(period: "Nov 27", timezone: "Asia/Tokyo",
                                         days: [UsageDay(date: "2026-11-27", within: 2, limited: 0, credits: 0)]),
                   activityRetrieved: activityRetrieved.map(Date.init(timeIntervalSince1970:)),
                   previousVisitRate: previousVisitRate)
    }

    /// Like ``savedRecord(hourly:rateRetrieved:activityRetrieved:previousVisitRate:)``, but keeps both panels and
    /// lets each date be missing or in the future, for the date-validity tests.
    private func recordWithBothPanels(rateRetrieved: TimeInterval?, activityRetrieved: TimeInterval?) -> SavedUsage {
        SavedUsage(account: "github:1001", organization: "laststance",
                   rate: RateReading(hourly: 7, used: 4, threshold: 25, percent: 16, observed: "Nov 27, 2026 at 10:00"),
                   rateRetrieved: rateRetrieved.map(Date.init(timeIntervalSince1970:)),
                   activity: ActivityReading(period: "Nov 27", timezone: "Asia/Tokyo",
                                             days: [UsageDay(date: "2026-11-27", within: 2, limited: 0, credits: 0)]),
                   activityRetrieved: activityRetrieved.map(Date.init(timeIntervalSince1970:)),
                   previousVisitRate: 6)
    }

    /// Launches a model on an isolated cache, the way `AppDelegate` does, but without the schedule, the real login
    /// item, Chrome or the system log.
    private func launchModel(_ session: ControlledSession, defaults: UserDefaults, markers: URL,
                             now: @escaping () -> Date = { Date(timeIntervalSince1970: 300) },
                             recordDiagnostic: @escaping (UsageReadDiagnostic) -> Void = { _ in }) -> UsageModel {
        UsageModel(session: session, defaults: defaults, now: now, loginItem: UnregisteredLoginItem(),
                   cacheFailureDirectory: markers, openInChrome: { _ in .opened }, pause: { _ in },
                   version: "1.2.0", recordDiagnostic: recordDiagnostic)
    }

    /// Waits until the model's read reaches the session, completes it with `outcome`, and waits for the model to
    /// apply the result.
    private func finish(_ read: Task<Void, Never>, on session: ControlledSession, with outcome: UsageOutcome) async throws {
        guard try await readReachesSession(session) else { return XCTFail("The model never started its read.") }
        session.complete(outcome)
        await read.value
    }

    /// Waits up to two seconds for the model's read to reach the session.
    ///
    /// - Returns: Whether a read is waiting in the session. `false` means the model started none.
    private func readReachesSession(_ session: ControlledSession) async throws -> Bool {
        var polls = 0
        // The read starts on the main actor and reaches the session on another executor.
        while session.pendingCount == 0, polls < 2_000 {
            try await Task.sleep(nanoseconds: 1_000_000)
            polls += 1
        }
        return session.pendingCount > 0
    }

    /// Creates preferences that can be made to fail their commit, removed at teardown.
    private func unwritablePreferences() throws -> UnwritablePreferences {
        try XCTUnwrap(UnwritablePreferences(suiteName: isolatedSuite()))
    }

    /// The record, grant and boot values as they stand in `defaults`, standing in for what is on disk.
    private func storedKeys(in defaults: UserDefaults) -> [String: Any] {
        var values: [String: Any] = [:]
        for key in [recordKey, grantKey, bootKey] { values[key] = defaults.object(forKey: key) }
        return values
    }

    /// Fresh preferences holding only `values`, as a new process reads them from disk after a relaunch.
    private func preferences(holding values: [String: Any]) -> UserDefaults {
        let reopened = isolatedDefaults()
        for (key, value) in values { reopened.set(value, forKey: key) }
        return reopened
    }

    /// Models a Mac restart: files and preferences stay exactly as they are, and the kernel drops the named semaphore.
    ///
    /// The semaphore's name depends only on the marker directory, so a discard through scratch preferences unlinks
    /// it. That discard also removes the receipt, which is written back byte for byte.
    private func restartMac(markers: URL) throws {
        let receipt = markers.appendingPathComponent("chrome-offline-receipt")
        let bytes = try Data(contentsOf: receipt)
        UsageCache(defaults: isolatedDefaults(), failureDirectory: markers).discard()
        try bytes.write(to: receipt)
    }

    // MARK: R4 – saved panels need valid dates

    func testSavedChartStaysOnScreenWhenTheSavedRateHasNoDateOrAFutureDate() async throws {
        // Arrange
        for invalidRateTime: TimeInterval? in [nil, 301] {
            let defaults = isolatedDefaults()
            let markers = testCacheDirectory(for: defaults)
            try UsageCache(defaults: defaults, failureDirectory: markers)
                .save(recordWithBothPanels(rateRetrieved: invalidRateTime, activityRetrieved: 100))
            let session = ControlledSession()
            let model = launchModel(session, defaults: defaults, markers: markers)

            // Act
            try await finish(model.refresh(), on: session, with: .offline)

            // Assert: the chart is shown with its date and the refill card reads "Refill rate unavailable".
            XCTAssertNil(model.rate)
            XCTAssertNil(model.rateRetrieved)
            XCTAssertFalse(model.noActivity)
            XCTAssertEqual(model.activity?.days.first?.within, 2)
            XCTAssertEqual(model.activityRetrieved, Date(timeIntervalSince1970: 100))
            XCTAssertEqual(model.message, "Offline · Showing the last saved reading. Refresh to retry.")
            XCTAssertNil(model.previousRate)

            // Act: the saved previous-visit rate still backs the next verified comparison.
            try await finish(model.refresh(), on: session,
                             with: .ready(reading: liveReading(hourly: 4), account: "github:1001", organization: "laststance"))

            // Assert
            XCTAssertEqual(model.previousRate, 6)
        }
    }

    func testSavedRateStaysOnScreenWhenTheSavedChartHasNoDateOrAFutureDate() async throws {
        // Arrange
        for invalidChartTime: TimeInterval? in [nil, 301] {
            let defaults = isolatedDefaults()
            let markers = testCacheDirectory(for: defaults)
            try UsageCache(defaults: defaults, failureDirectory: markers)
                .save(recordWithBothPanels(rateRetrieved: 300, activityRetrieved: invalidChartTime))
            let session = ControlledSession()
            let model = launchModel(session, defaults: defaults, markers: markers)

            // Act
            try await finish(model.refresh(), on: session, with: .offline)

            // Assert: the refill card is shown with its date and the chart reads "Daily activity unavailable".
            XCTAssertEqual(model.rate?.hourly, 7)
            XCTAssertEqual(model.rateRetrieved, Date(timeIntervalSince1970: 300))
            XCTAssertFalse(model.noActivity)
            XCTAssertNil(model.activity)
            XCTAssertNil(model.activityRetrieved)
            XCTAssertEqual(model.message, "Offline · Showing the last saved reading. Refresh to retry.")
        }
    }

    func testSavedReadingWithNoValidDateShowsNoNumbersAndNoIdentity() async throws {
        // Arrange
        for (rateTime, chartTime): (TimeInterval?, TimeInterval?) in [(nil, nil), (301, nil), (301, 302)] {
            let defaults = isolatedDefaults()
            let markers = testCacheDirectory(for: defaults)
            try UsageCache(defaults: defaults, failureDirectory: markers)
                .save(recordWithBothPanels(rateRetrieved: rateTime, activityRetrieved: chartTime))
            let session = ControlledSession()
            let model = launchModel(session, defaults: defaults, markers: markers)

            // Act
            try await finish(model.refresh(), on: session, with: .offline)

            // Assert
            XCTAssertNil(model.account)
            XCTAssertNil(model.organization)
            XCTAssertNil(model.rate)
            XCTAssertNil(model.rateRetrieved)
            XCTAssertNil(model.activity)
            XCTAssertNil(model.activityRetrieved)
            XCTAssertNil(model.previousRate)
            XCTAssertFalse(model.showsReading)
            XCTAssertEqual(model.message, "Couldn’t reach CodeRabbit. Check your connection, then press Refresh.")
        }
    }

    func testSavedRateDisappearsWhenTheClockMovesBackBeforeItsDate() async throws {
        // Arrange
        var clock = Date(timeIntervalSince1970: 300)
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        try UsageCache(defaults: defaults, failureDirectory: markers)
            .save(recordWithBothPanels(rateRetrieved: 300, activityRetrieved: 100))
        let session = ControlledSession()
        let model = launchModel(session, defaults: defaults, markers: markers, now: { clock })
        XCTAssertEqual(model.rate?.hourly, 7)

        // Act
        clock = Date(timeIntervalSince1970: 200)
        try await finish(model.refresh(), on: session, with: .offline)

        // Assert
        XCTAssertNil(model.rate)
        XCTAssertNil(model.rateRetrieved)
        XCTAssertEqual(model.activity?.days.first?.within, 2)
        XCTAssertEqual(model.activityRetrieved, Date(timeIntervalSince1970: 100))
    }

    // MARK: Each shape of a saved record

    func testSavedReadingWithBothPanelsIsShownAtLaunch() throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        try UsageCache(defaults: defaults, failureDirectory: markers)
            .save(savedRecord(rateRetrieved: 100, activityRetrieved: 200))

        // Act
        let model = launchModel(ControlledSession(), defaults: defaults, markers: markers)

        // Assert
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(model.account, "github:1001")
        XCTAssertEqual(model.rate?.hourly, 7)
        XCTAssertEqual(model.rateRetrieved, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(model.activity?.days.first?.within, 2)
        XCTAssertEqual(model.activityRetrieved, Date(timeIntervalSince1970: 200))
        XCTAssertFalse(model.noActivity)
        XCTAssertNil(model.previousRate)
    }

    func testSavedReadingWithTheRateOnlyIsShownWithTheChartUnavailable() throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        try UsageCache(defaults: defaults, failureDirectory: markers)
            .save(savedRecord(rateRetrieved: 100, activityRetrieved: nil))

        // Act
        let model = launchModel(ControlledSession(), defaults: defaults, markers: markers)

        // Assert
        XCTAssertEqual(model.rate?.hourly, 7)
        XCTAssertEqual(model.rateRetrieved, Date(timeIntervalSince1970: 100))
        XCTAssertNil(model.activity)
        XCTAssertNil(model.activityRetrieved)
        XCTAssertFalse(model.noActivity)
        XCTAssertTrue(model.showsReading)
    }

    func testSavedReadingWithTheChartOnlyIsShownWithTheRateUnavailable() throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        try UsageCache(defaults: defaults, failureDirectory: markers)
            .save(savedRecord(rateRetrieved: nil, activityRetrieved: 200))

        // Act
        let model = launchModel(ControlledSession(), defaults: defaults, markers: markers)

        // Assert
        XCTAssertNil(model.rate)
        XCTAssertNil(model.rateRetrieved)
        XCTAssertFalse(model.noActivity)
        XCTAssertEqual(model.activity?.days.first?.within, 2)
        XCTAssertEqual(model.activityRetrieved, Date(timeIntervalSince1970: 200))
        XCTAssertTrue(model.showsReading)
    }

    func testSavedComparisonAloneShowsNothingButTheNextVerifiedRateIsComparedWithIt() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        try UsageCache(defaults: defaults, failureDirectory: markers)
            .save(savedRecord(rateRetrieved: nil, activityRetrieved: nil, previousVisitRate: 6))
        let session = ControlledSession()
        let model = launchModel(session, defaults: defaults, markers: markers)
        XCTAssertFalse(model.showsReading)
        XCTAssertNil(model.account)

        // Act
        try await finish(model.refresh(), on: session,
                         with: .ready(reading: liveReading(hourly: 4), account: "github:1001", organization: "laststance"))

        // Assert
        XCTAssertEqual(model.rate?.hourly, 4)
        XCTAssertEqual(model.previousRate, 6)
    }

    // MARK: R5 – failed writes and discards never restore an older record

    func testFailedPreferenceWriteKeepsTheLiveReadingAndARelaunchCannotShowTheOlderRecord() async throws {
        // Arrange an existing record with a comparison from an earlier visit.
        let store = try unwritablePreferences()
        let markers = testCacheDirectory(for: store)
        try UsageCache(defaults: store, failureDirectory: markers)
            .save(savedRecord(hourly: 12, rateRetrieved: 100, activityRetrieved: 100, previousVisitRate: 10))
        let onDisk = storedKeys(in: store)
        let session = ControlledSession()
        var events: [UsageReadDiagnostic] = []
        let model = launchModel(session, defaults: store, markers: markers, recordDiagnostic: { events.append($0) })
        store.rejectWrites = true

        // Act
        try await finish(model.refresh(), on: session,
                         with: .ready(reading: liveReading(hourly: 7), account: "github:1001", organization: "laststance"))

        // Assert the verified live value and both dates survive the failed write, without the old comparison.
        XCTAssertEqual(model.rate?.hourly, 7)
        XCTAssertEqual(model.activity?.days.last?.total, 2)
        XCTAssertEqual(model.rateRetrieved, Date(timeIntervalSince1970: 300))
        XCTAssertEqual(model.activityRetrieved, Date(timeIntervalSince1970: 300))
        XCTAssertNil(model.previousRate)
        XCTAssertEqual(model.cacheWarning, "Couldn’t save this reading for the next visit.")
        XCTAssertEqual(events.map(\.outcome), [.cacheWriteFailed])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: markers.path), ["chrome"])
        XCTAssertEqual(try Data(contentsOf: markers.appendingPathComponent("chrome")), Data())

        // Act on a later outage in the same run.
        try await finish(model.refresh(), on: session, with: .offline)

        // Assert the unsaved reading stays and says it lasts only for this run.
        XCTAssertEqual(model.rate?.hourly, 7)
        XCTAssertEqual(model.message, "Offline · Showing the last reading from this session. Refresh to retry.")

        // Arrange a relaunch that reads the older record still on disk.
        let reopened = preferences(holding: onDisk)
        _ = testCacheDirectory(for: reopened, at: markers)
        XCTAssertEqual(try JSONDecoder().decode(SavedUsage.self, from: XCTUnwrap(reopened.data(forKey: recordKey))).previousVisitRate, 10)
        let relaunchSession = ControlledSession()

        // Act
        let relaunch = launchModel(relaunchSession, defaults: reopened, markers: markers)

        // Assert a relaunch cannot present the older record as the last saved reading.
        XCTAssertNil(relaunch.rate)
        XCTAssertNil(relaunch.activity)
        XCTAssertNil(relaunch.previousRate)

        // Act on a verified read once preferences are writable again.
        try await finish(relaunch.refresh(), on: relaunchSession,
                         with: .ready(reading: liveReading(hourly: 9), account: "github:1001", organization: "laststance"))

        // Assert the healthy cache starts from the real value without reviving the stale comparison.
        XCTAssertEqual(relaunch.rate?.hourly, 9)
        XCTAssertNil(relaunch.previousRate)
        XCTAssertNil(relaunch.cacheWarning)
        XCTAssertNil(try JSONDecoder().decode(SavedUsage.self, from: XCTUnwrap(reopened.data(forKey: recordKey))).previousVisitRate)
        let nextLaunch = launchModel(ControlledSession(), defaults: reopened, markers: markers)
        XCTAssertEqual(nextLaunch.rate?.hourly, 9)
    }

    // Value: protects=a dimmed reading whose save failed is called the last reading from this session, never the
    //   last saved one, beside the warning that it could not be saved; fails_when=the label says "Last saved
    //   reading"; why_new=finding of #8; seam=UnwritablePreferences; no_claim=the label's look
    func testAnEndedSignInCallsAReadingWhoseSaveFailedTheLastReadingFromThisSession() async throws {
        // Arrange
        let store = try unwritablePreferences()
        let markers = testCacheDirectory(for: store)
        let session = ControlledSession()
        let model = launchModel(session, defaults: store, markers: markers)
        store.rejectWrites = true
        try await finish(model.refresh(), on: session,
                         with: .ready(reading: liveReading(hourly: 7), account: "github:1001", organization: "laststance"))

        // Act
        try await finish(model.refresh(), on: session, with: .signInExpired)

        // Assert
        XCTAssertTrue(model.dimsReading)
        XCTAssertEqual(model.cacheWarning, "Couldn’t save this reading for the next visit.")
        XCTAssertEqual(model.lastReadingLabel, "Last reading from this session")
    }

    // Value: protects=the blocked state, too, calls a reading whose save failed the last reading from this session;
    //   fails_when=it says "Last saved reading" over a reading that could not be saved; why_new=finding of the
    //   review of #11 (#8); seam=UnwritablePreferences; no_claim=the label's look
    func testTheBlockedStateCallsAReadingWhoseSaveFailedTheLastReadingFromThisSession() async throws {
        // Arrange
        let store = try unwritablePreferences()
        let markers = testCacheDirectory(for: store)
        let session = ControlledSession()
        let model = launchModel(session, defaults: store, markers: markers)
        store.rejectWrites = true
        try await finish(model.refresh(), on: session,
                         with: .ready(reading: liveReading(hourly: 7), account: "github:1001", organization: "laststance"))

        // Act
        try await finish(model.refresh(), on: session, with: .chromeDataBlocked)

        // Assert
        XCTAssertEqual(model.state, .chromeDataBlocked)
        XCTAssertTrue(model.dimsReading)
        XCTAssertEqual(model.lastReadingLabel, "Last reading from this session")
    }

    func testRecordWithoutAGrantShowsNoPanelsUntilALiveSaveAndAnUnwritableMarkerFolderWithholdsIt() throws {
        // Arrange a record saved before grants existed, under a marker folder whose parent refuses writes.
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("MyUsageLegacy-" + UUID().uuidString)
        let parent = root.appendingPathComponent("support")
        let markers = parent.appendingPathComponent("markers")
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        addTeardownBlock { try? files.removeItem(at: root) }
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.path)
        }
        let store = isolatedDefaults()
        let saved = savedRecord(rateRetrieved: 100, activityRetrieved: nil, previousVisitRate: nil)
        store.set(try JSONEncoder().encode(saved), forKey: recordKey)
        let cache = UsageCache(defaults: store, failureDirectory: testCacheDirectory(for: store, at: markers))

        // Act and assert that a missing marker folder under an unwritable parent cannot establish trust.
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
        XCTAssertNil(cache.snapshot())

        // Act and assert that repaired permissions alone yield the comparison, never the panels.
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        XCTAssertNotNil(cache.snapshot())
        XCTAssertNil(cache.snapshot()?.rate)

        // Act and assert that a verified save makes the panels available.
        try cache.save(saved)
        XCTAssertEqual(cache.snapshot()?.rate?.hourly, 7)

        // Act and assert that a receipt in a readable 0555 folder cannot override the inability to record a fault.
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: markers.path)
        XCTAssertFalse(files.fileExists(atPath: markers.appendingPathComponent("chrome").path))
        XCTAssertThrowsError(try Data().write(to: markers.appendingPathComponent("probe")))
        XCTAssertNil(cache.snapshot())
    }

    func testFailedPreferencesAndReadOnlyMarkersKeepTheOlderRecordHiddenBeforeAndAfterPermissionsRecover() async throws {
        // Arrange a saved record with a known comparison.
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("MyUsageDoubleFault-" + UUID().uuidString)
        let markers = root.appendingPathComponent("markers")
        try files.createDirectory(at: markers, withIntermediateDirectories: true)
        addTeardownBlock { try? files.removeItem(at: root) }
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.path) }
        let store = try unwritablePreferences()
        try UsageCache(defaults: store, failureDirectory: testCacheDirectory(for: store, at: markers))
            .save(savedRecord(hourly: 10, rateRetrieved: 100, activityRetrieved: 100, previousVisitRate: 10))
        let onDisk = storedKeys(in: store)
        let session = ControlledSession()
        var events: [UsageReadDiagnostic] = []
        let model = launchModel(session, defaults: store, markers: markers, recordDiagnostic: { events.append($0) })
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: markers.path)
        store.rejectWrites = true

        // Act with a failed preference commit and EACCES when creating the marker.
        try await finish(model.refresh(), on: session,
                         with: .ready(reading: liveReading(hourly: 7), account: "github:1001", organization: "laststance"))

        // Assert the live reading stays and the unusable marker folder is named.
        XCTAssertEqual(model.rate?.hourly, 7)
        XCTAssertNil(model.previousRate)
        XCTAssertEqual(model.cacheWarning, "Couldn’t save this reading. Check that MyUsage can write to its Application Support folder.")
        XCTAssertEqual(events.map(\.outcome), [.cacheMarkerUnavailable])
        XCTAssertFalse(files.fileExists(atPath: markers.appendingPathComponent("chrome").path))

        // Arrange a relaunch that reads the older record still on disk, while the marker folder is still read-only.
        let restored = preferences(holding: onDisk)
        _ = testCacheDirectory(for: restored, at: markers)
        XCTAssertEqual(try JSONDecoder().decode(SavedUsage.self, from: XCTUnwrap(restored.data(forKey: recordKey))).previousVisitRate, 10)

        // Act
        let blocked = launchModel(ControlledSession(), defaults: restored, markers: markers)

        // Assert
        XCTAssertNil(blocked.rate)
        XCTAssertNil(blocked.previousRate)

        // Act: repairing permissions alone cannot bring the old reading back.
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.path)
        let repairedSession = ControlledSession()
        let repaired = launchModel(repairedSession, defaults: restored, markers: markers)

        // Assert
        XCTAssertNil(repaired.rate)
        XCTAssertNil(repaired.previousRate)

        // Act: a new verified reading commits the cache without inheriting the old comparison.
        try await finish(repaired.refresh(), on: repairedSession,
                         with: .ready(reading: liveReading(hourly: 9), account: "github:1001", organization: "laststance"))

        // Assert
        XCTAssertEqual(repaired.rate?.hourly, 9)
        XCTAssertNil(repaired.previousRate)
        XCTAssertNil(repaired.cacheWarning)
        let nextLaunch = launchModel(ControlledSession(), defaults: restored, markers: markers)
        XCTAssertEqual(nextLaunch.rate?.hourly, 9)
    }

    func testUnwrittenDiscardWithholdsTheRecordForTheRestOfThisBootEvenForTheSameOwner() async throws {
        // A discard must also revoke a previous boot's receipt when this boot has not committed a new reading.
        try await assertUnwrittenDiscardWithholdsTheRecord(priorBoot: nil)
        try await assertUnwrittenDiscardWithholdsTheRecord(priorBoot: UUID(uuidString: "B88D7E04-1975-4F61-B69F-46D0496906E5"))
    }

    /// Commits a record, makes every path of a discard fail, discards through a launch with no bound owner, and
    /// checks that the same boot cannot show the record again. With `priorBoot` the record was saved before a restart.
    private func assertUnwrittenDiscardWithholdsTheRecord(priorBoot: UUID?) async throws {
        // Arrange a committed record, then make preferences and both marker locations refuse writes.
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("MyUsageRevocation-" + UUID().uuidString)
        let support = root.appendingPathComponent("support")
        let markers = support.appendingPathComponent("markers")
        try files.createDirectory(at: markers, withIntermediateDirectories: true)
        addTeardownBlock { try? files.removeItem(at: root) }
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path)
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.path)
        }
        let defaults = try unwritablePreferences()
        _ = testCacheDirectory(for: defaults, at: markers)
        let record = savedRecord(hourly: 12, rateRetrieved: 100, activityRetrieved: 100, previousVisitRate: 12)
        if let priorBoot {
            try UsageCache(defaults: defaults, failureDirectory: markers, bootSessionID: priorBoot).save(record)
            try restartMac(markers: markers)
            // After the restart the record is whole again (D2).
            XCTAssertEqual(UsageCache(defaults: defaults, failureDirectory: markers).snapshot()?.rate?.hourly, 12)
        } else {
            try UsageCache(defaults: defaults, failureDirectory: markers).save(record)
        }
        let onDisk = storedKeys(in: defaults)
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: markers.path)
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: support.path)
        XCTAssertThrowsError(try Data().write(to: markers.appendingPathComponent("probe")))
        XCTAssertThrowsError(try Data().write(to: support.appendingPathComponent("probe")))

        // Act: a launch with no bound owner discards, from a new process's empty preference view.
        let disconnected = try unwritablePreferences()
        disconnected.rejectWrites = true
        let unbound = launchModel(ControlledSession(launchStatus: SessionStatus(enrolled: false, owner: nil, signedInUntil: nil)),
                                  defaults: disconnected, markers: markers)

        // Assert
        XCTAssertNil(unbound.rate)
        XCTAssertGreaterThan(disconnected.rejectedCommits, 0)

        // Arrange a relaunch in the same boot from the preferences that survived on disk.
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.path)
        let next = preferences(holding: onDisk)
        XCTAssertNotNil(next.data(forKey: recordKey))
        let session = ControlledSession()

        // Act
        let after = launchModel(session, defaults: next, markers: markers)

        // Assert
        XCTAssertNil(after.account)
        XCTAssertNil(after.rate)
        XCTAssertNil(after.activity)
        try await finish(after.refresh(), on: session,
                         with: .ready(reading: liveReading(hourly: 4), account: "github:1001", organization: "laststance"))
        XCTAssertEqual(after.rate?.hourly, 4)
        XCTAssertNil(after.previousRate)
    }

    /// Commits a record under `bootA`, lets its discard fail completely, then restarts the Mac.
    ///
    /// Used by the two tests of outside-voice finding 1: after the restart the cache vouches for the record again,
    /// so only the owner binding keeps it off screen.
    ///
    /// - Returns: The preferences as a process reads them after the restart, and the marker folder.
    private func preferencesAfterARestartFollowingAnUnwrittenDiscard() throws -> (UserDefaults, URL) {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("MyUsageRestart-" + UUID().uuidString)
        let support = root.appendingPathComponent("support")
        let markers = support.appendingPathComponent("markers")
        try files.createDirectory(at: markers, withIntermediateDirectories: true)
        addTeardownBlock { try? files.removeItem(at: root) }
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path)
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.path)
        }
        let bootA = try XCTUnwrap(UUID(uuidString: "B88D7E04-1975-4F61-B69F-46D0496906E5"))
        let defaults = try unwritablePreferences()
        _ = testCacheDirectory(for: defaults, at: markers)
        let cache = UsageCache(defaults: defaults, failureDirectory: markers, bootSessionID: bootA)
        try cache.save(savedRecord(hourly: 10, rateRetrieved: 100, activityRetrieved: 100, previousVisitRate: 6))
        let onDisk = storedKeys(in: defaults)
        // Every write of the discard fails: preferences, the marker and its fallback, and the receipt removal.
        defaults.rejectWrites = true
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: markers.path)
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: support.path)
        cache.discard()
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.path)
        XCTAssertTrue(files.fileExists(atPath: markers.appendingPathComponent("chrome-offline-receipt").path))
        XCTAssertFalse(files.fileExists(atPath: markers.appendingPathComponent("chrome").path))
        try restartMac(markers: markers)
        let afterRestart = preferences(holding: onDisk)
        _ = testCacheDirectory(for: afterRestart, at: markers)
        return (afterRestart, markers)
    }

    func testRestartAfterAnUnwrittenDiscardShowsNoReadingWhenNoOwnerIsBound() throws {
        // Arrange
        let (defaults, markers) = try preferencesAfterARestartFollowingAnUnwrittenDiscard()
        let bootB = try XCTUnwrap(UUID(uuidString: "0C6E0D2A-5B8F-4C1E-9A57-3F2D1B0E4C77"))
        // The cache alone vouches for the record again after the restart (outside-voice finding 1).
        XCTAssertEqual(UsageCache(defaults: defaults, failureDirectory: markers, bootSessionID: bootB).snapshot()?.rate?.hourly, 10)

        // Act
        let model = launchModel(ControlledSession(launchStatus: SessionStatus(enrolled: false, owner: nil, signedInUntil: nil)),
                                defaults: defaults, markers: markers)

        // Assert
        XCTAssertEqual(model.state, .firstLaunch)
        XCTAssertNil(model.account)
        XCTAssertNil(model.rate)
        XCTAssertNil(model.activity)
        XCTAssertFalse(model.showsReading)
        XCTAssertNil(UsageCache(defaults: defaults, failureDirectory: markers, bootSessionID: bootB).snapshot())
    }

    func testRestartAfterAnUnwrittenDiscardShowsNoReadingWhenAnotherAccountIsTheOwner() throws {
        // Arrange
        let (defaults, markers) = try preferencesAfterARestartFollowingAnUnwrittenDiscard()
        let bootB = try XCTUnwrap(UUID(uuidString: "0C6E0D2A-5B8F-4C1E-9A57-3F2D1B0E4C77"))
        XCTAssertEqual(UsageCache(defaults: defaults, failureDirectory: markers, bootSessionID: bootB).snapshot()?.rate?.hourly, 10)

        // Act
        let model = launchModel(ControlledSession(launchStatus: SessionStatus(enrolled: true, owner: "github:2002", signedInUntil: nil)),
                                defaults: defaults, markers: markers)

        // Assert
        XCTAssertNil(model.account)
        XCTAssertNil(model.rate)
        XCTAssertNil(model.activity)
        XCTAssertFalse(model.showsReading)
    }

    func testOfflineReadingRestoresThroughAnEquivalentCustomCacheDirectoryPath() throws {
        // Arrange
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MyUsageAlias-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = isolatedDefaults()
        let markers = testCacheDirectory(for: store, at: root.appendingPathComponent("markers"))
        try UsageCache(defaults: store, failureDirectory: markers)
            .save(savedRecord(rateRetrieved: 100, activityRetrieved: nil, previousVisitRate: nil))

        // Act
        let alias = URL(fileURLWithPath: root.path + "/./markers/..//markers/", isDirectory: true)
        let restored = UsageCache(defaults: store, failureDirectory: alias).snapshot()

        // Assert
        XCTAssertEqual(restored?.rate?.hourly, 7)
    }

    func testNewerVerifiedSaveCannotAuthorizeThePreviousPreferenceValues() throws {
        // Arrange
        let store = isolatedDefaults()
        let markers = testCacheDirectory(for: store)
        let cache = UsageCache(defaults: store, failureDirectory: markers)
        try cache.save(savedRecord(hourly: 12, rateRetrieved: 100, activityRetrieved: nil, previousVisitRate: nil))
        let earlier = try XCTUnwrap(store.data(forKey: recordKey))
        let earlierNonce = try XCTUnwrap(store.string(forKey: grantKey))
        try cache.save(savedRecord(hourly: 7, rateRetrieved: 100, activityRetrieved: nil, previousVisitRate: nil))
        XCTAssertEqual(cache.snapshot()?.rate?.hourly, 7)

        // Act
        store.set(earlier, forKey: recordKey)
        store.set(earlierNonce, forKey: grantKey)

        // Assert
        XCTAssertNil(cache.snapshot())
    }

    // MARK: C1 – a sign-in that ended keeps the dated reading

    func testEndedSignInKeepsTheDatedReadingDimmedAndARelaunchStillShowsIt() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        let session = ControlledSession()
        let model = launchModel(session, defaults: defaults, markers: markers)
        try await finish(model.refresh(), on: session,
                         with: .ready(reading: liveReading(hourly: 7), account: "github:1001", organization: "laststance"))

        // Act
        try await finish(model.refresh(), on: session, with: .signInExpired)

        // Assert
        XCTAssertEqual(model.state, .signInExpired)
        XCTAssertTrue(model.dimsReading)
        XCTAssertEqual(model.rate?.hourly, 7)
        XCTAssertEqual(model.rateRetrieved, Date(timeIntervalSince1970: 300))
        XCTAssertEqual(model.activity?.days.first?.within, 2)
        XCTAssertEqual(model.activityRetrieved, Date(timeIntervalSince1970: 300))
        XCTAssertEqual(model.message, "Your CodeRabbit sign-in has ended. Sign in again in Chrome.")

        // Act
        let relaunch = launchModel(ControlledSession(), defaults: defaults, markers: markers)

        // Assert
        XCTAssertEqual(relaunch.rate?.hourly, 7)
        XCTAssertEqual(relaunch.rateRetrieved, Date(timeIntervalSince1970: 300))
        XCTAssertEqual(relaunch.activity?.days.first?.within, 2)
        XCTAssertEqual(relaunch.activityRetrieved, Date(timeIntervalSince1970: 300))
    }

    func testRelaunchWithTheEnrollmentMarkAndNoStoredSessionShowsTheDatedReadingDimmed() async throws {
        // Arrange: the owner signed out in Chrome, so the session is gone but the owner and the mark stay.
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        try UsageCache(defaults: defaults, failureDirectory: markers)
            .save(savedRecord(rateRetrieved: 100, activityRetrieved: 200))
        let session = ControlledSession(launchStatus: SessionStatus(enrolled: true, owner: "github:1001", signedInUntil: nil))
        let model = launchModel(session, defaults: defaults, markers: markers)

        // Act: the read at launch.
        let launchRead = try XCTUnwrap(model.scheduledRead())
        try await finish(launchRead, on: session, with: .signInExpired)

        // Assert
        XCTAssertEqual(session.triggers, [.scheduled])
        XCTAssertEqual(model.state, .signInExpired)
        XCTAssertTrue(model.dimsReading)
        XCTAssertEqual(model.rate?.hourly, 7)
        XCTAssertEqual(model.rateRetrieved, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(model.activity?.days.first?.within, 2)
        XCTAssertEqual(model.activityRetrieved, Date(timeIntervalSince1970: 200))
    }

    // MARK: C2 – after a restart the saved reading is shown

    func testMacRestartReturnsTheWholeSavedRecordAndTheOwnerSeesIt() async throws {
        // Arrange a committed record of the previous boot.
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        let oldBoot = try XCTUnwrap(UUID(uuidString: "B88D7E04-1975-4F61-B69F-46D0496906E5"))
        let newBoot = try XCTUnwrap(UUID(uuidString: "0C6E0D2A-5B8F-4C1E-9A57-3F2D1B0E4C77"))
        try UsageCache(defaults: defaults, failureDirectory: markers, bootSessionID: oldBoot)
            .save(savedRecord(hourly: 10, rateRetrieved: 100, activityRetrieved: 100, previousVisitRate: 6))
        XCTAssertEqual(UsageCache(defaults: defaults, failureDirectory: markers, bootSessionID: oldBoot).snapshot()?.rate?.hourly, 10)

        // Act: a restart keeps the disk and drops the semaphore.
        try restartMac(markers: markers)
        let restored = UsageCache(defaults: defaults, failureDirectory: markers, bootSessionID: newBoot).snapshot()

        // Assert
        XCTAssertEqual(restored?.account, "github:1001")
        XCTAssertEqual(restored?.rate?.hourly, 10)
        XCTAssertEqual(restored?.rateRetrieved, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(restored?.activity?.days.first?.within, 2)
        XCTAssertEqual(restored?.activityRetrieved, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(restored?.previousVisitRate, 6)

        // Act: the app relaunches in the new boot.
        let session = ControlledSession()
        let relaunched = launchModel(session, defaults: defaults, markers: markers)

        // Assert the dated reading is on screen, with no comparison until a verified read.
        XCTAssertEqual(relaunched.account, "github:1001")
        XCTAssertEqual(relaunched.rate?.hourly, 10)
        XCTAssertEqual(relaunched.rateRetrieved, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(relaunched.activity?.days.first?.within, 2)
        XCTAssertNil(relaunched.previousRate)

        // Act
        try await finish(relaunched.refresh(), on: session,
                         with: .ready(reading: liveReading(hourly: 4), account: "github:1001", organization: "laststance"))

        // Assert
        XCTAssertEqual(relaunched.rate?.hourly, 4)
        XCTAssertEqual(relaunched.previousRate, 6)
    }

    // MARK: Upgrade from 1.1.1

    func testRecordWrittenBy111DecodesUnderTheFixedNamesAsTheComparisonOnly() throws {
        // Arrange: the exact bytes 1.1.1's JSONEncoder wrote, with its tab and document fields, and no grant or boot key.
        // Dates are seconds since 2001-01-01: -978307100 is 100 seconds after 1970-01-01.
        let bytes = Data("""
        {"account":"github:1001","organization":"laststance",\
        "rate":{"hourly":7,"used":4,"threshold":25,"percent":16,"observed":"Nov 27, 2026 at 10:00"},\
        "rateRetrieved":-978307100,\
        "activity":{"period":"Nov 27","timezone":"Asia/Tokyo","days":[{"date":"2026-11-27","within":2,"limited":0,"credits":0}]},\
        "activityRetrieved":-978307100,"previousVisitRate":6,"tabID":517,"documentTimeOrigin":1764229200000.5}
        """.utf8)
        let defaults = isolatedDefaults()
        defaults.set(bytes, forKey: "verified-chrome-personal-usage-v1")
        let markers = testCacheDirectory(for: defaults)

        // Act
        let restored = UsageCache(defaults: defaults, failureDirectory: markers).snapshot()

        // Assert
        XCTAssertEqual(restored?.account, "github:1001")
        XCTAssertEqual(restored?.organization, "laststance")
        XCTAssertEqual(restored?.previousVisitRate, 6)
        XCTAssertNil(restored?.rate)
        XCTAssertNil(restored?.rateRetrieved)
        XCTAssertNil(restored?.activity)
        XCTAssertNil(restored?.activityRetrieved)
        XCTAssertNil(restored?.noActivity)
    }

    func testUpgradeCleanupRemovesTheAppWindowRecordAndKeepsTheCurrentRecord() throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        let cache = UsageCache(defaults: defaults, failureDirectory: markers)
        try cache.save(savedRecord(rateRetrieved: 100, activityRetrieved: 100))
        defaults.set(Data("{}".utf8), forKey: "verified-personal-usage-v1")
        defaults.set("6F1D3C2B-0A9E-4D8C-B7A6-5E4F3D2C1B0A", forKey: "verified-personal-usage-v1-offline-grant-v1")
        defaults.set("B88D7E04-1975-4F61-B69F-46D0496906E5", forKey: "verified-personal-usage-v1-boot-session-v1")
        let appReceipt = markers.appendingPathComponent("app-offline-receipt")
        try Data("fixture receipt".utf8).write(to: appReceipt)

        // Act
        cache.discardAppWindowRecord()

        // Assert
        XCTAssertNil(defaults.object(forKey: "verified-personal-usage-v1"))
        XCTAssertNil(defaults.object(forKey: "verified-personal-usage-v1-offline-grant-v1"))
        XCTAssertNil(defaults.object(forKey: "verified-personal-usage-v1-boot-session-v1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: appReceipt.path))
        XCTAssertNotNil(defaults.data(forKey: "verified-chrome-personal-usage-v1"))
        XCTAssertEqual(cache.snapshot()?.rate?.hourly, 7)
        XCTAssertEqual(cache.snapshot()?.activity?.days.first?.within, 2)
    }

    // MARK: R9 – one diagnostic per read

    func testEveryReadReportsOneTimedDiagnosticWithAFreshRequestIDAndNoIdentity() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        let session = ControlledSession()
        var events: [UsageReadDiagnostic] = []
        let model = launchModel(session, defaults: defaults, markers: markers, recordDiagnostic: { events.append($0) })
        let outcomes: [UsageOutcome] = [
            .offline,
            .ready(reading: liveReading(hourly: 7), account: "github:1001", organization: "laststance"),
            .unavailable(status: "503", retryAfter: nil),
        ]

        // Act: each read waits 15 ms in the session before it ends.
        for outcome in outcomes {
            let read = model.refresh()
            guard try await readReachesSession(session) else { return XCTFail("The model never started its read.") }
            // gstack-timing-ok: only a lower bound is asserted below, and a sleep never ends early.
            try await Task.sleep(nanoseconds: 15_000_000)
            try await finish(read, on: session, with: outcome)
        }

        // Assert
        XCTAssertEqual(events.map(\.trigger), [.refresh, .refresh, .refresh])
        XCTAssertEqual(events.map(\.outcome), [.offline, .ready, .unavailable])
        XCTAssertEqual(events.map(\.detail), [nil, nil, "status=503"])
        XCTAssertTrue(events.allSatisfy { $0.durationMilliseconds >= 15 })
        XCTAssertEqual(Set(events.map(\.requestID)).count, 3)
        let pattern = #"^provider=coderabbit trigger=refresh outcome=[a-z_]+( status=503)? duration_ms=\d+ request_id=[0-9A-F-]{36} version=1\.2\.0$"#
        for event in events {
            XCTAssertNotNil(event.line.range(of: pattern, options: .regularExpression), event.line)
        }
        XCTAssertFalse(String(describing: events).contains("github:1001"))
        XCTAssertFalse(String(describing: events).contains("laststance"))
    }

    // Generated by /gstack-ship test coverage audit, pass 1.
    // Value: protects=a saved record whose rate is out of range is not restored at launch, so no impossible numbers
    //   or identity appear; fails_when=the isValid check before restoring the record in UsageModel.init is removed;
    //   why_new=launch tests use only valid saved rates; seam=none; no_claim=none beyond protects (isolated defaults)
    func testASavedRecordWithAnImpossibleRatePercentageShowsNoNumbersAtLaunch() throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        let corrupt = SavedUsage(
            account: "github:1001", organization: "laststance",
            rate: RateReading(hourly: 7, used: 4, threshold: 25, percent: 150, observed: "Nov 27, 2026 at 10:00"),
            rateRetrieved: Date(timeIntervalSince1970: 100),
            activity: ActivityReading(period: "Nov 27", timezone: "Asia/Tokyo",
                                      days: [UsageDay(date: "2026-11-27", within: 2, limited: 0, credits: 0)]),
            activityRetrieved: Date(timeIntervalSince1970: 200),
            previousVisitRate: 6)
        try UsageCache(defaults: defaults, failureDirectory: markers).save(corrupt)

        // Act
        let model = launchModel(ControlledSession(), defaults: defaults, markers: markers)

        // Assert
        XCTAssertNil(model.account)
        XCTAssertNil(model.rate)
        XCTAssertNil(model.activity)
        XCTAssertFalse(model.showsReading)
    }
}
