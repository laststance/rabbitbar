import Foundation
import WebKit
import XCTest
@testable import RabbitBar

@MainActor private final class RecordingDashboardView: WKWebView {
    var currentURL: URL?
    var fixtureIsLoading = false
    override var isLoading: Bool { fixtureIsLoading }
    var requestedURLs: [URL] = []
    override var url: URL? { currentURL }

    override func load(_ request: URLRequest) -> WKNavigation? {
        if let url = request.url { requestedURLs.append(url) }
        return nil
    }
}

@MainActor private final class SignedInChrome: UsageSource {
    var onDashboardReady: (() -> Void)?
    var onIdentityInvalidated: (() -> Void)?

    func read(_ intent: DashboardRead, tabID: Int?) async throws -> PageResult {
        PageResult(state: "ready", account: "chrome-owner", organization: "laststance",
                   rate: RateReading(hourly: 5, used: 0, threshold: 50, percent: 0, observed: nil),
                   activity: nil, message: nil, tabID: 42)
    }

    func openDashboard(tabID: Int?) async -> DashboardOpen { .opened }
}

@MainActor final class DashboardSessionTests: XCTestCase {
    private let dashboard = URL(string: "https://app.coderabbit.ai/dashboard/review-capacity?view=my")!
    private let identity = ["app-owner", "laststance"]
    private let rate = RateReading(hourly: 10, used: 29, threshold: 50, percent: 58, observed: nil)

    private func response(_ status: Int, at url: URL) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    }

    private func reading(rate: RateReading? = nil, activity: ActivityReading? = nil) -> PageResult {
        PageResult(state: "ready", account: "app-owner", organization: "laststance",
                   rate: rate, activity: activity, message: nil)
    }

    /// Creates a visible-source stand-in that records explicit loads without opening a window or making requests.
    private func visibleSource(at url: URL? = nil) -> (DashboardSession, RecordingDashboardView) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = RecordingDashboardView(frame: .zero, configuration: configuration)
        web.currentURL = url
        let session = DashboardSession()
        session.attachVisibleSource(web)
        return (session, web)
    }

    func testVisibleDashboard401ClearsOnlyTheAppWindowCacheWhileChromeIsActive() async throws {
        // Arrange
        let suite = "DashboardSessionTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = SavedUsage(account: "app-owner", organization: "laststance", rate: rate,
                               rateRetrieved: Date(timeIntervalSince1970: 100), activity: nil,
                               activityRetrieved: nil, previousVisitRate: nil)
        defaults.set(try JSONEncoder().encode(saved), forKey: UsageBrowser.app.cacheKey)
        let session = DashboardSession()
        let model = UsageModel(source: session, chromeSource: SignedInChrome(), defaults: defaults)
        model.chooseBrowser(.chrome)
        await model.refresh().value

        // Act
        session.observeVisibleResponse(response(401, at: dashboard), isMainFrame: true)
        let denied = try await session.read(.check, tabID: nil)

        // Assert
        XCTAssertEqual(denied.state, "signin")
        XCTAssertNil(defaults.data(forKey: UsageBrowser.app.cacheKey))
        XCTAssertNotNil(defaults.data(forKey: UsageBrowser.chrome.cacheKey))
        XCTAssertEqual(model.account, "chrome-owner")
        XCTAssertEqual(model.rate?.hourly, 5)
    }

    func testOnlyTheOfficialMainFrameDashboardCanInvalidateTheAccountOnHTTP403() async throws {
        // Arrange
        let session = DashboardSession()
        var invalidations = 0
        session.onIdentityInvalidated = { invalidations += 1 }
        let otherHost = URL(string: "https://example.org/dashboard/review-capacity")!
        let otherPage = URL(string: "https://app.coderabbit.ai/help")!
        session.observeVisibleResponse(response(403, at: dashboard), isMainFrame: false)
        session.observeVisibleResponse(response(403, at: otherHost), isMainFrame: true)
        session.observeVisibleResponse(response(403, at: otherPage), isMainFrame: true)
        session.observeVisibleResponse(response(429, at: dashboard), isMainFrame: true)
        XCTAssertEqual(invalidations, 0)

        // Act
        session.observeVisibleResponse(response(403, at: dashboard), isMainFrame: true)
        let denied = try await session.read(.check, tabID: nil)

        // Assert
        XCTAssertEqual(invalidations, 1)
        XCTAssertEqual(denied.state, "scope")
        XCTAssertNil(denied.rate)
        XCTAssertNil(denied.activity)
        // A later HTTP success still needs the dashboard to confirm the signed-in identity.
        session.observeVisibleResponse(response(200, at: dashboard), isMainFrame: true)
        let awaitingIdentity = try await session.read(.check, tabID: nil)
        XCTAssertEqual(awaitingIdentity.state, "scope")
    }

    func testDeadlineReturnsTheVerifiedRateOrActivityWhenItsSiblingIsStillLoading() {
        // Arrange
        let day = UsageDay(date: "2026-11-27", within: 3, limited: 2, credits: 0)
        let chart = ActivityReading(period: "Nov 27", timezone: "Asia/Tokyo", days: [day])
        var document = DashboardSession.PendingDocumentReading()

        // Act
        document.observe(reading(rate: rate), at: dashboard)
        let rateOnly = document.result(at: dashboard, confirmedIdentity: identity)
        document.beginVerification()
        document.observe(reading(activity: chart), at: dashboard)
        let chartOnly = document.result(at: dashboard, confirmedIdentity: identity)

        // Assert
        XCTAssertEqual(rateOnly?.rate?.hourly, 10)
        XCTAssertNil(rateOnly?.activity)
        XCTAssertNil(chartOnly?.rate)
        XCTAssertEqual(chartOnly?.activity?.days.first?.total, 5)
    }

    func testAReadyVisibleSnapshotCannotRestartUsageWhileANewerScopeSignalIsPending() async throws {
        // Arrange
        let session = DashboardSession()
        var readyCount = 0
        session.onDashboardReady = { readyCount += 1 }
        session.observeVisibleResponse(response(403, at: dashboard), isMainFrame: true)
        session.observeVisibleResponse(response(200, at: dashboard), isMainFrame: true)
        let ready = reading(rate: rate)

        // Act
        session.receiveVisibleScope(ready, newerSignalPending: true)
        XCTAssertEqual(readyCount, 0)
        let signin = PageResult(state: "signin", account: nil, organization: nil,
                                rate: nil, activity: nil, message: nil)
        session.receiveVisibleScope(signin, newerSignalPending: false)
        let blocked = try await session.read(.check, tabID: nil)

        // Assert
        XCTAssertEqual(blocked.state, "signin")
        XCTAssertEqual(readyCount, 0)
        session.receiveVisibleScope(ready, newerSignalPending: false)
        XCTAssertEqual(readyCount, 1)
    }

    func testOpeningATerminatedDashboardNavigatesAgainAndIgnoresTheDeadDocumentsScope() {
        // Arrange a healthy dashboard without showing a window or making network requests.
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = RecordingDashboardView(frame: .zero, configuration: configuration)
        web.currentURL = dashboard
        let session = DashboardSession()
        session.attachVisibleSource(web)
        var readyCount = 0
        session.onDashboardReady = { readyCount += 1 }
        session.prepareExistingWindowForOpen()
        XCTAssertTrue(web.requestedURLs.isEmpty)

        // Act
        session.webViewWebContentProcessDidTerminate(web)
        session.receiveVisibleScope(reading(rate: rate), newerSignalPending: false)
        XCTAssertTrue(web.requestedURLs.isEmpty)
        session.prepareExistingWindowForOpen()

        // Assert
        XCTAssertEqual(readyCount, 0)
        XCTAssertEqual(web.requestedURLs, [URL(string: "https://app.coderabbit.ai/dashboard/review-capacity?view=my")!])
        session.receiveVisibleScope(reading(rate: rate), newerSignalPending: false)
        XCTAssertEqual(readyCount, 0)
        session.webView(web, didCommit: nil)
        session.receiveVisibleScope(reading(rate: rate), newerSignalPending: false)
        session.prepareExistingWindowForOpen()
        XCTAssertEqual(readyCount, 1)
        XCTAssertEqual(web.requestedURLs.count, 1)
    }

    func testReloadingTheSameURLOrLosingScopeDiscardsThePreviousPartialReading() {
        // Arrange
        var document = DashboardSession.PendingDocumentReading()
        let moved = URL(string: "https://app.coderabbit.ai/dashboard/review-capacity?view=team")!
        let signin = PageResult(state: "signin", account: nil, organization: nil,
                                rate: nil, activity: nil, message: nil)
        let partial = reading(rate: rate)
        document.observe(partial, at: dashboard)

        // Act and assert each way a previously observed panel can lose its verification.
        XCTAssertNil(document.result(at: moved, confirmedIdentity: identity))
        XCTAssertNil(document.result(at: dashboard, confirmedIdentity: ["new-owner", "laststance"]))
        document.beginVerification()
        XCTAssertNil(document.result(at: dashboard, confirmedIdentity: identity))
        document.observe(partial, at: dashboard)
        document.discard()
        XCTAssertNil(document.result(at: dashboard, confirmedIdentity: identity))
        document.observe(partial, at: dashboard)
        document.observe(signin, at: dashboard)
        XCTAssertNil(document.result(at: dashboard, confirmedIdentity: identity))
    }

    func testOpenRetriesTheFirstOfflineNavigationAndPreservesANewerProviderSignIn() throws {
        // Arrange
        let (session, web) = visibleSource()
        let failed = try XCTUnwrap(web.loadHTMLString("<p>First navigation</p>", baseURL: nil))
        session.webView(web, didStartProvisionalNavigation: failed)
        session.webView(web, didFailProvisionalNavigation: failed, withError: URLError(.notConnectedToInternet))
        XCTAssertTrue(web.requestedURLs.isEmpty)

        // Act
        session.prepareExistingWindowForOpen()

        // Assert
        XCTAssertEqual(web.requestedURLs, [dashboard])
        let provider = try XCTUnwrap(web.loadHTMLString("<p>Provider sign-in</p>", baseURL: nil))
        session.webView(web, didStartProvisionalNavigation: provider)
        web.currentURL = URL(string: "https://github.com/login")!
        session.webView(web, didCommit: provider)
        // An old failure or cancellation must not send a healthy sign-in window back to the dashboard.
        session.webView(web, didFail: failed, withError: URLError(.networkConnectionLost))
        session.webView(web, didFailProvisionalNavigation: provider, withError: URLError(.cancelled))
        session.prepareExistingWindowForOpen()
        XCTAssertEqual(web.requestedURLs, [dashboard])
    }

    func testOpenReturnsFromDocumentationAndPreservesAnActiveLoadOrSupportedSignIn() async throws {
        // Arrange
        let docs = try XCTUnwrap(URL(string: "https://docs.coderabbit.ai/"))
        let (session, web) = visibleSource(at: docs)
        session.webView(web, didFinish: nil)
        let state = try await session.read(.check, tabID: nil)

        // Act
        web.fixtureIsLoading = true
        session.prepareExistingWindowForOpen()
        XCTAssertEqual(web.requestedURLs, [])
        web.fixtureIsLoading = false
        session.prepareExistingWindowForOpen()

        // Assert
        XCTAssertEqual(state.state, "scope")
        XCTAssertEqual(web.requestedURLs, [dashboard])
        for address in ["https://github.com/login/oauth/authorize", "https://github.com/sessions/two-factor/app",
                        "https://app.coderabbit.ai/auth/callback/github", "https://app.coderabbit.ai/api/auth/callback/github"] {
            let (provider, view) = visibleSource(at: try XCTUnwrap(URL(string: address)))
            provider.webView(view, didFinish: nil)
            let signIn = try await provider.read(.check, tabID: nil)
            provider.prepareExistingWindowForOpen()
            XCTAssertEqual(signIn.state, "signin")
            XCTAssertEqual(view.requestedURLs, [])
        }
    }

    func testOpenReloadsAVisibleDashboardHTTPFailureButLeavesAHealthyDashboardInPlace() throws {
        // Arrange
        let (session, web) = visibleSource(at: dashboard)
        let failed = try XCTUnwrap(web.loadHTMLString("<p>Service unavailable</p>", baseURL: nil))
        session.webView(web, didStartProvisionalNavigation: failed)
        session.observeVisibleResponse(response(503, at: dashboard), isMainFrame: true)
        // An HTTP error page can still commit and finish successfully from WebKit's perspective.
        session.webView(web, didCommit: failed)
        session.webView(web, didFinish: failed)
        XCTAssertTrue(web.requestedURLs.isEmpty)

        // Act
        session.prepareExistingWindowForOpen()

        // Assert
        XCTAssertEqual(web.requestedURLs, [dashboard])
        let recovered = try XCTUnwrap(web.loadHTMLString("<p>Dashboard</p>", baseURL: nil))
        session.webView(web, didStartProvisionalNavigation: recovered)
        session.observeVisibleResponse(response(200, at: dashboard), isMainFrame: true)
        session.webView(web, didCommit: recovered)
        session.observeVisibleResponse(response(503, at: dashboard), isMainFrame: false)
        session.prepareExistingWindowForOpen()
        XCTAssertEqual(web.requestedURLs, [dashboard])
    }
}
