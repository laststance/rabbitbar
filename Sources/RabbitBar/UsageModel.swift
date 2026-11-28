import AppKit
import Combine
import OSLog
import ServiceManagement

enum DashboardRead: String {
    case read, check, pick
}

enum DashboardOpen {
    case opened
    case chooseTab(String)
    case failed(String)
}

/// Both browser sources return the same verified dashboard reading.
@MainActor protocol UsageSource: AnyObject {
    var onDashboardReady: (() -> Void)? { get set }
    var onIdentityInvalidated: (() -> Void)? { get set }
    func read(_ intent: DashboardRead, tabID: Int?) async throws -> PageResult
    func openDashboard(tabID: Int?) async -> DashboardOpen
}

/// The settings switch reads registration and changes it only after an explicit user action.
protocol LoginItemService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemService {}

private extension SavedUsage {
    /// Cache restoration and offline display require each panel's retrieval date to be at or before the current time.
    mutating func discardPanelsWithoutValidDates(asOf time: Date) {
        if rate == nil || rateRetrieved.map({ $0 <= time }) != true {
            rate = nil
            rateRetrieved = nil
        }
        if activity == nil || activityRetrieved.map({ $0 <= time }) != true {
            activity = nil
            activityRetrieved = nil
        }
    }
}

private extension PageResult {
    /// Chrome reports the tab and the sampled document's performance.timeOrigin for each verified reading.
    var chromeDocument: (tabID: Int, timeOrigin: Double)? {
        guard let tabID, tabID > 0, let origin = documentTimeOrigin, origin.isFinite, origin > 0 else { return nil }
        return (tabID, origin)
    }
}

enum UsageBrowser: String {
    case chrome, app

    var cacheKey: String {
        switch self {
        case .app: return "verified-personal-usage-v1"
        case .chrome: return "verified-chrome-personal-usage-v1"
        }
    }
}

/// One local event per source read. Its fields cannot contain dashboard text, identities or tab IDs.
struct UsageReadDiagnostic {
    enum Outcome: String {
        case ready, partial, unavailable, signIn, unverified, chooseTab, offline, cancelled, superseded
        case cacheWriteFailed, cacheMarkerUnavailable
    }

    let browser: UsageBrowser
    let operation: DashboardRead
    let outcome: Outcome
    let durationMilliseconds: UInt64
    let requestID: UUID

    private static let logger = Logger(subsystem: "io.laststance.RabbitBar", category: "UsageRead")

    /// Emits the coordinator's final outcome once a real browser read completes.
    func log() {
        Self.logger.notice("""
            source=\(browser.rawValue, privacy: .public) operation=\(operation.rawValue, privacy: .public) \
            outcome=\(outcome.rawValue, privacy: .public) duration_ms=\(durationMilliseconds) \
            request_id=\(requestID.uuidString, privacy: .public)
            """)
    }
}

/// Coordinates verified readings, local cache and the rate actually seen on the previous visit.
@MainActor final class UsageModel: ObservableObject {
    @Published private(set) var rate: RateReading?
    @Published private(set) var activity: ActivityReading?
    @Published private(set) var rateRetrieved: Date?
    @Published private(set) var activityRetrieved: Date?
    @Published private(set) var previousRate: Double?
    @Published private(set) var account: String?
    @Published private(set) var organization: String?
    @Published private var readStatus = ""
    @Published private var cacheFailure: UsageCache.Failure?
    private(set) var status: String {
        get {
            guard let cacheFailure, account != nil else { return readStatus }
            let warning = cacheFailure == .markerUnavailable
                ? "Couldn’t save this reading. Check that RabbitBar can write to its Application Support folder."
                : "Couldn’t save this reading for the next visit."
            return readStatus.isEmpty ? warning : "\(readStatus) \(warning)"
        }
        set { readStatus = newValue }
    }
    @Published private(set) var needsSignIn = false
    @Published private(set) var needsChromeTab = false
    @Published private(set) var busy = false
    @Published private(set) var visitID = 0
    @Published private(set) var loginEnabled = false
    @Published private(set) var loginMessage = ""

    @Published private(set) var browser: UsageBrowser
    private let nativeSource: UsageSource
    private let chromeSource: UsageSource?
    var canChooseBrowser: Bool { chromeSource != nil }
    private var source: UsageSource { browser == .chrome ? chromeSource ?? nativeSource : nativeSource }
    private let defaults: UserDefaults
    private let cache: UsageCache
    private let recordDiagnostic: (UsageReadDiagnostic) -> Void
    private let now: () -> Date
    private let loginItem: LoginItemService
    private static let preference = "personal-usage-browser"
    private var record: SavedUsage?
    private var generation = 0
    private var task: Task<Void, Never>?
    private var visitVisible = false
    private var displayedRate: Double?
    private var visitAnchor: Double?
    private var verifiedThisRun = false
    private var canRecordVisibleRate = false
    private var signInCompletedDuringRead = false
    // Counts verified readings, so a finished read can tell whether it verified the session itself.
    private var verifiedReadCount = 0
    private var boundChromeTab: Int?
    private var latestOpen: UUID?
    private var verifiedChromeReadRevision = 0
    static let chromeOwnerKey = "confirmed-chrome-personal-owner"

    /// The installed app reuses a source-only failure marker across launches alongside its existing preferences.
    convenience init(source: UsageSource, chromeSource: UsageSource? = nil) {
        self.init(source: source, chromeSource: chromeSource, defaults: .standard,
                  cacheFailureDirectory: URL.applicationSupportDirectory.appending(path: "io.laststance.RabbitBar/FailedCacheWrites"))
    }

    /// An injected preferences suite stays isolated. Reopen it with the same marker directory to model a relaunch.
    init(source: UsageSource, chromeSource: UsageSource? = nil, defaults: UserDefaults,
         now: @escaping () -> Date = Date.init, loginItem: LoginItemService = SMAppService.mainApp,
         cacheFailureDirectory: URL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
         recordDiagnostic: @escaping (UsageReadDiagnostic) -> Void = { $0.log() }) {
        nativeSource = source
        self.chromeSource = chromeSource
        (chromeSource as? ChromeDashboardSource)?.selectionDefaults = defaults
        self.defaults = defaults
        self.cache = UsageCache(defaults: defaults, failureDirectory: cacheFailureDirectory)
        self.recordDiagnostic = recordDiagnostic
        self.now = now
        self.loginItem = loginItem
        // Preserve a working app-owned session on upgrade. New installations use the passkey-capable browser.
        let stored = defaults.string(forKey: Self.preference).flatMap(UsageBrowser.init(rawValue:))
        let firstBrowser: UsageBrowser = defaults.data(forKey: UsageBrowser.app.cacheKey) == nil ? .chrome : .app
        browser = chromeSource == nil ? .app : stored ?? firstBrowser
        // An open browser window can sign out even while its usage is not on screen.
        source.onIdentityInvalidated = { [weak self] in self?.invalidateSession(for: .app) }
        chromeSource?.onIdentityInvalidated = { [weak self] in self?.invalidateSession(for: .chrome) }
        attachSource()
    }

    private func attachSource() {
        record = nil
        cacheFailure = nil
        if var saved = cache.snapshot(for: browser),
           !saved.account.isEmpty, saved.organization.lowercased() == "laststance" {
            saved.discardPanelsWithoutValidDates(asOf: now())
            if saved.rate?.isValid != false, saved.activity?.isValid != false { record = saved }
        }
        source.onDashboardReady = { [weak self] in self?.checkAfterSignIn() }
    }

    /// Switching profiles or browser stores must never publish a result left in flight by the old source.
    func chooseBrowser(_ choice: UsageBrowser) {
        guard choice != browser, choice == .app || canChooseBrowser else { return }
        saveDisplayedRate()
        source.onDashboardReady = nil
        generation += 1
        task?.cancel()
        task = nil
        busy = false
        signInCompletedDuringRead = false
        clearPresentation()
        status = ""
        needsSignIn = false
        needsChromeTab = false
        browser = choice
        defaults.set(choice.rawValue, forKey: Self.preference)
        attachSource()
        visitAnchor = record?.previousVisitRate
        refresh()
    }

    /// AppKit starts a visit here. Chrome must reconfirm its external session before showing any figures.
    func willOpen() {
        visitID += 1
        visitAnchor = record?.previousVisitRate
        displayedRate = nil
        // Chrome can change accounts externally. The App Window may reuse a verified reading for one minute.
        let expiredReading = (rate != nil || activity != nil) && !isFresh
        if browser == .chrome || expiredReading {
            clearPresentation()
            needsSignIn = false
            needsChromeTab = false
            status = ""
        }
        updateDelta()
        updateLoginState()
        if !isFresh { load(.check) }
    }

    func didShow() {
        visitVisible = true
        if let rate { notePresentedRate(rate) }
    }

    /// SwiftUI reports the reading it put on screen. Results delivered after willClose cannot advance it.
    func notePresentedRate(_ presented: RateReading) {
        guard visitVisible, canRecordVisibleRate, rate == presented else { return }
        displayedRate = presented.hourly
    }

    func willClose() { visitVisible = false }

    func didClose() { saveDisplayedRate() }

    /// Closing or leaving a source records only the verified rate the owner actually saw there.
    private func saveDisplayedRate() {
        if let displayedRate, var saved = record {
            saved.previousVisitRate = displayedRate
            record = saved
            persist()
        }
        displayedRate = nil
    }

    /// Coalesces refresh requests. Await the returned task to observe when this read was applied or discarded.
    @discardableResult func refresh() -> Task<Void, Never> { load(.read) }

    /// Settings and the source-recovery button let the owner explicitly bind the active official Chrome tab.
    func chooseCurrentChromeTab() {
        guard browser == .chrome, !busy else { return }
        latestOpen = nil
        load(.pick)
    }

    @discardableResult private func load(_ intent: DashboardRead) -> Task<Void, Never> {
        if let task { return task }
        busy = true
        let owner = generation
        let readingBrowser = browser
        let chromeVisit = browser == .chrome ? visitID : nil
        let tabID = browser == .chrome ? boundChromeTab : nil
        let started = Task { [weak self, source] in
            guard let self else { return }
            let requestID = UUID()
            let verifiedBefore = self.verifiedReadCount
            let start = DispatchTime.now().uptimeNanoseconds
            var outcome = UsageReadDiagnostic.Outcome.superseded
            // Discarded generations still performed a read. Coalesced callers never create another event.
            defer {
                let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                self.recordDiagnostic(UsageReadDiagnostic(browser: readingBrowser, operation: intent,
                    outcome: outcome, durationMilliseconds: elapsed, requestID: requestID))
            }
            let observation: Result<PageResult, Error>
            do { observation = .success(try await source.read(intent, tabID: tabID)) }
            catch { observation = .failure(error) }
            guard owner == self.generation else { return }

            // A reopened Chrome visit may belong to another profile even if the first load is still pending.
            let reopened = chromeVisit.map { $0 != self.visitID } ?? false
            var recheckVisit = reopened
            defer {
                // A sign-in during this read needs one check unless this read itself verified the session.
                let retry = recheckVisit || (self.signInCompletedDuringRead && self.verifiedReadCount == verifiedBefore)
                self.signInCompletedDuringRead = false
                self.busy = false
                self.task = nil
                if retry { self.load(.check) }
            }
            if reopened {
                guard intent == .pick else { return }
                // Only a completed selection can bind a tab for the new visit. Preserve errors from the attempted pick.
                if case .success(let result) = observation {
                    guard let identity = result.verifiedIdentity,
                          let tabID = result.tabID, tabID > 0 else {
                        recheckVisit = false
                        self.requestChromeTab(result.message ?? "Select your Personal Usage tab in Chrome, then choose Use Current Chrome Tab.")
                        outcome = .chooseTab
                        return
                    }
                    if !self.bindChromeTab(result, account: identity.account) {
                        recheckVisit = false
                        outcome = .chooseTab
                    }
                    return
                }
                recheckVisit = false
            }
            switch observation {
            case .success(let result):
                outcome = self.receive(result, intent: intent)
            case .failure(let error):
                switch error {
                case DashboardError.transport(let reason):
                    self.showOffline(reason)
                    outcome = .offline
                case DashboardError.unavailable(let reason):
                    self.clearPresentation()
                    self.needsSignIn = false
                    self.needsChromeTab = false
                    self.status = reason
                    outcome = .unavailable
                default:
                    self.clearPresentation()
                    self.status = "Couldn’t read Personal Usage. Open the dashboard or refresh to try again."
                    outcome = error is CancellationError ? .cancelled : .unavailable
                }
            }
        }
        task = started
        return started
    }

    /// Opens the active source and presents an explicit Chrome tab choice in the requesting session.
    @discardableResult func openDashboard() -> Task<Void, Never> {
        let request = UUID()
        latestOpen = request
        let owner = generation
        let visit = visitID
        let revision = verifiedChromeReadRevision
        let tab = browser == .chrome ? boundChromeTab : nil
        return Task { [weak self, source] in
            let result = await source.openDashboard(tabID: tab)
            guard let self, latestOpen == request, generation == owner, visitID == visit,
                  verifiedChromeReadRevision == revision, browser == .chrome, boundChromeTab == tab else { return }
            switch result {
            case .opened: return
            case .failed(let message):
                status = message
            case .chooseTab(let message):
                // A reading already in flight for that missing or ambiguous tab can no longer restore its figures.
                generation += 1
                task?.cancel()
                task = nil
                busy = false
                signInCompletedDuringRead = false
                requestChromeTab(message)
            }
        }
    }
    func quit() { NSApp.terminate(nil) }

    /// Changes the login item only from the user's switch. Read back macOS's effective setting.
    func toggleLogin(_ enabled: Bool) {
        do {
            if enabled { try loginItem.register() }
            else { try loginItem.unregister() }
            updateLoginState()
        } catch {
            updateLoginState()
            loginMessage = "Check this app in System Settings → General → Login Items & Extensions."
        }
    }

    private func updateLoginState() {
        let value = loginItem.status
        // A pending login item is already registered and its switch must still allow cancellation.
        loginEnabled = value == .enabled || value == .requiresApproval
        loginMessage = value == .requiresApproval
            ? "Allow this app in System Settings → General → Login Items & Extensions." : ""
    }

    private var isFresh: Bool {
        guard verifiedThisRun, status.isEmpty, let rateRetrieved, let activityRetrieved else { return false }
        let elapsed = now().timeIntervalSince(min(rateRetrieved, activityRetrieved))
        return (0...60).contains(elapsed)
    }

    private func checkAfterSignIn() {
        if task != nil { signInCompletedDuringRead = true }
        else if !isFresh { refresh() }
    }

    private func invalidateSession(for owner: UsageBrowser) {
        // Discard a signed-out store's saved identity without disturbing another store's live read.
        guard owner == browser else {
            cache.discard(owner)
            return
        }
        generation += 1
        task?.cancel()
        task = nil
        busy = false
        signInCompletedDuringRead = false
        forgetIdentity()
        status = "Confirm your laststance account in Personal Usage."
    }

    /// A confirmed explicit selection may switch accounts before the reopened popover gets its own reading.
    private func bindChromeTab(_ sample: PageResult, account: String) -> Bool {
        // Chrome may exit between delivering the sample and the coordinator accepting it.
        if let chrome = chromeSource as? ChromeDashboardSource, !chrome.confirmSelection(sample, account: account) {
            requestChromeTab("Chrome changed while reading. Select your Personal Usage tab, then choose Use Current Chrome Tab.")
            return false
        }
        // A connection error on the next read must never bring the former owner's figures back.
        if let record, record.account != account { forgetIdentity() }
        boundChromeTab = sample.tabID
        verifiedChromeReadRevision += 1
        defaults.set(account, forKey: Self.chromeOwnerKey)
        return true
    }

    private func receive(_ result: PageResult, intent: DashboardRead) -> UsageReadDiagnostic.Outcome {
        if browser == .chrome, result.state == "chooseTab" {
            requestChromeTab(result.message ?? "Select your Personal Usage tab in Chrome, then choose Use Current Chrome Tab.")
            return .chooseTab
        }
        guard let (identity, org) = result.verifiedIdentity else {
            forgetIdentity()
            needsSignIn = result.state == "signin"
            status = result.message ?? (needsSignIn ? "Sign in to see your Personal Usage." : "Open Personal Usage and confirm your laststance account.")
            if needsSignIn { return .signIn }
            return result.state == "scope" || result.state == "ready" ? .unverified : .unavailable
        }
        if browser == .chrome {
            // A browser may reuse a tab after a profile change. Only an explicit choice can replace its owner.
            let expected = defaults.string(forKey: Self.chromeOwnerKey) ?? record?.account
            if let expected, expected != identity, intent != .pick {
                requestChromeTab("The Chrome account changed. Select your Personal Usage tab, then choose Use Current Chrome Tab.")
                return .chooseTab
            }
            guard bindChromeTab(result, account: identity) else { return .chooseTab }
        }
        // Keep a prior-visit comparison only across observations of precisely the same person and organization.
        let same = record?.account == identity && record?.organization.lowercased() == org.lowercased()
        if !same { visitAnchor = nil; displayedRate = nil }
        let validRate = result.rate.flatMap { $0.isValid ? $0 : nil }
        let validActivity = result.activity.flatMap { $0.isValid ? $0 : nil }
        let timestamp = now()
        let document = browser == .chrome ? result.chromeDocument : nil
        // The helper may reuse a document that Chrome reloaded after our previous visit.
        let matchesSavedDocument = document.map {
            $0.tabID == record?.tabID && $0.timeOrigin == record?.documentTimeOrigin
        } ?? false
        let sameDocument = same && result.reusedDocument == true && matchesSavedDocument
        func retrievalDate(_ previous: Date?, unchanged: Bool) -> Date {
            guard sameDocument, unchanged, let previous, (0...60).contains(timestamp.timeIntervalSince(previous)) else {
                return timestamp
            }
            return previous
        }
        let rateTime = retrievalDate(record?.rateRetrieved, unchanged: validRate == record?.rate)
        let chartTime = retrievalDate(record?.activityRetrieved, unchanged: validActivity == record?.activity)
        let snapshot = SavedUsage(account: identity, organization: org,
                                  rate: validRate, rateRetrieved: validRate == nil ? nil : rateTime,
                                  activity: validActivity, activityRetrieved: validActivity == nil ? nil : chartTime,
                                  previousVisitRate: same ? record?.previousVisitRate : nil,
                                  tabID: document?.tabID, documentTimeOrigin: document?.timeOrigin)
        record = snapshot
        verifiedThisRun = true
        verifiedReadCount += 1
        canRecordVisibleRate = validRate != nil
        needsSignIn = false
        needsChromeTab = false
        let outcome: UsageReadDiagnostic.Outcome
        switch (validRate, validActivity) {
        case (nil, nil):
            status = result.message ?? "Refill rate and daily activity are unavailable."
            outcome = .unavailable
        case (nil, _):
            status = "Refill rate unavailable. You can inspect the official dashboard."
            outcome = .partial
        case (_, nil):
            status = "Daily activity unavailable. You can inspect the official dashboard."
            outcome = .partial
        default:
            status = ""
            outcome = .ready
        }
        // A failed commit clears the old comparison before the new reading becomes visible.
        persist()
        show(snapshot)
        switch cacheFailure {
        case .markerUnavailable: return .cacheMarkerUnavailable
        case .write: return .cacheWriteFailed
        case nil: return outcome
        }
    }

    private func show(_ snapshot: SavedUsage) {
        account = snapshot.account
        organization = snapshot.organization
        rate = snapshot.rate
        rateRetrieved = snapshot.rateRetrieved
        activity = snapshot.activity
        activityRetrieved = snapshot.activityRetrieved
        updateDelta()
    }

    private func updateDelta() {
        previousRate = rate != nil && rate?.hourly != visitAnchor ? visitAnchor : nil
    }

    private func showOffline(_ reason: String) {
        // The system clock may have moved back since this snapshot was restored or read.
        record?.discardPanelsWithoutValidDates(asOf: now())
        if let record, record.rate != nil || record.activity != nil {
            show(record)
        } else {
            clearPresentation()
        }
        canRecordVisibleRate = false
        previousRate = nil
        needsSignIn = false
        let cached = rate != nil || activity != nil
        if cached, cacheFailure != nil { status = "Offline · Showing the last reading from this session. Refresh to retry." }
        else { status = cached ? "Offline · Showing the last saved reading. Refresh to retry." : reason }
    }

    private func clearPresentation() {
        account = nil
        organization = nil
        rate = nil
        activity = nil
        rateRetrieved = nil
        activityRetrieved = nil
        previousRate = nil
        verifiedThisRun = false
        canRecordVisibleRate = false
    }

    private func requestChromeTab(_ message: String) {
        // An Open started before this choice was required can no longer replace its instructions.
        verifiedChromeReadRevision += 1
        clearPresentation()
        displayedRate = nil
        needsSignIn = false
        needsChromeTab = true
        status = message
    }

    private func forgetIdentity() {
        // An Open started for the revoked identity can no longer replace the recovery instructions.
        verifiedChromeReadRevision += 1
        clearPresentation()
        needsSignIn = false
        needsChromeTab = false
        record = nil
        visitAnchor = nil
        displayedRate = nil
        cache.discard(browser)
        cacheFailure = nil
    }

    private func persist() {
        guard let record else { return }
        do {
            try cache.save(record, for: browser)
            cacheFailure = nil
        } catch {
            // Keep the verified live reading, but a failed save cannot vouch for the preceding visit.
            self.record?.previousVisitRate = nil
            visitAnchor = nil
            previousRate = nil
            cacheFailure = error as? UsageCache.Failure ?? .write
        }
    }
}
