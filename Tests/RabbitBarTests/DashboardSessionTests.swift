import Foundation
import WebKit
import XCTest
@testable import RabbitBar

@MainActor private final class RecordingDashboardView: WKWebView {
    var currentURL: URL?
    var fixtureIsLoading = false
    override var isLoading: Bool { fixtureIsLoading }
    var requestedURLs: [URL] = []
    var onLoad: (() -> Void)?
    var documentSample: PageResult?
    var holdsScopeReplies = false
    private var heldScopeReply: (@MainActor @Sendable (Any?, Error?) -> Void)?
    override var url: URL? { currentURL }

    /// Delivers a held scope-only reply, modelling a visible account check that finishes after other work.
    func releaseScopeReply(with sample: PageResult) {
        let reply = heldScopeReply
        heldScopeReply = nil
        reply?(String(decoding: try! JSONEncoder().encode(sample), as: UTF8.self), nil)
    }

    override func load(_ request: URLRequest) -> WKNavigation? {
        if let url = request.url { requestedURLs.append(url) }
        onLoad?()
        return nil
    }

    override func __callAsyncJavaScript(_ functionBody: String, arguments: [String: Any]?,
                                        inFrame frame: WKFrameInfo?, in contentWorld: WKContentWorld,
                                        completionHandler: (@MainActor @Sendable (Any?, Error?) -> Void)?) {
        if holdsScopeReplies, arguments?["scopeOnly"] as? Bool == true {
            heldScopeReply = completionHandler
            return
        }
        guard let sample = documentSample, arguments?["scopeOnly"] != nil else {
            super.__callAsyncJavaScript(functionBody, arguments: arguments, inFrame: frame,
                                        in: contentWorld, completionHandler: completionHandler)
            return
        }
        do {
            completionHandler?(String(decoding: try JSONEncoder().encode(sample), as: UTF8.self), nil)
        } catch { completionHandler?(nil, error) }
    }
}

@MainActor private final class RecordingPopupWindow: NSWindow {
    var presented = true
    override var isVisible: Bool { presented }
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
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let markers = testCacheDirectory(for: defaults)
        let saved = SavedUsage(account: "app-owner", organization: "laststance", rate: rate,
                               rateRetrieved: Date(timeIntervalSince1970: 100), activity: nil,
                               activityRetrieved: nil, previousVisitRate: nil)
        try UsageCache(defaults: defaults, failureDirectory: markers).save(saved, for: .app)
        let session = DashboardSession()
        let model = UsageModel(source: session, chromeSource: SignedInChrome(), defaults: defaults,
                               cacheFailureDirectory: markers)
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

    /// Supplies the current document's reply at the WebKit boundary without network access.
    private func scriptedReader(_ sample: PageResult) -> RecordingDashboardView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = RecordingDashboardView(frame: .zero, configuration: configuration)
        web.currentURL = dashboard
        web.documentSample = sample
        return web
    }

    /// A fixture load starts the same extraction loop as a committed WebKit navigation.
    private func reportNavigation(in web: RecordingDashboardView, to session: DashboardSession) {
        web.onLoad = { [weak session, weak web] in
            if let session, let web { session.webView(web, didFinish: nil) }
        }
    }

    /// Lets fixtures finish all DOM polling immediately while keeping a bounded deadline for a stalled read.
    private func session(for web: RecordingDashboardView) -> DashboardSession {
        let session = DashboardSession(newWebView: { _ in web }, sleep: { duration in
            if duration == .seconds(30) { try await Task.sleep(for: .seconds(4)) }
            else { await Task.yield() }
        })
        reportNavigation(in: web, to: session)
        return session
    }

    func testPollingPublishesEitherFreshPanelAfterWaitingForItsSibling() async throws {
        // Arrange
        let day = UsageDay(date: "2026-11-27", within: 3, limited: 2, credits: 0)
        let chart = ActivityReading(period: "Nov 27", timezone: "Asia/Tokyo", days: [day])
        let rateWeb = scriptedReader(reading(rate: rate))
        let chartWeb = scriptedReader(reading(activity: chart))
        let rateSession = session(for: rateWeb)
        let chartSession = session(for: chartWeb)

        // Act
        let rateOnly = try await rateSession.read(.check, tabID: nil)
        let chartOnly = try await chartSession.read(.check, tabID: nil)

        // Assert
        XCTAssertEqual(rateOnly.rate?.hourly, 10)
        XCTAssertNil(rateOnly.activity)
        XCTAssertNil(chartOnly.rate)
        XCTAssertEqual(chartOnly.activity?.days.first?.total, 5)
    }

    func testOfflineRefreshCannotRestoreUsageAfterACompletedDashboardLosesItsOwner() async throws {
        // Arrange
        let suite = "DashboardSessionTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let markers = testCacheDirectory(for: defaults)
        let web = scriptedReader(reading(rate: rate))
        let source = session(for: web)
        let model = UsageModel(source: source, defaults: defaults, cacheFailureDirectory: markers)
        await model.refresh().value
        XCTAssertEqual(model.rate?.hourly, 10)

        // Act
        web.documentSample = PageResult(state: "loading", account: "", organization: "",
                                        rate: nil, activity: nil, message: nil)
        await model.refresh().value
        web.onLoad = { [weak web, weak source] in
            if let web { source?.webView(web, didFailProvisionalNavigation: nil, withError: URLError(.notConnectedToInternet)) }
        }
        await model.refresh().value

        // Assert
        XCTAssertNil(model.rate)
        XCTAssertNil(model.activity)
        XCTAssertNil(model.account)
        XCTAssertNil(UsageCache(defaults: defaults, failureDirectory: markers).snapshot(for: .app))
    }

    func testLeavingPersonalUsageRevokesOfflineDataEvenWhenWebKitRestoresTheOldAddress() async throws {
        let departures = [
            ("?view=team", "provisional URL", false), ("?view=team", "redirect header", false), ("?view=team", "failing URL", false),
            ("/login", "provisional URL", true), ("/login", "redirect header", true), ("/login", "failing URL", true),
            ("https://github.com/login", "redirect header", true), ("/dashboard/team", "redirect header", false)
        ]
        for (location, signal, needsSignIn) in departures {
            // Arrange
            let destination = try XCTUnwrap(URL(string: location, relativeTo: dashboard)?.absoluteURL)
            let suite = "DashboardSessionTests." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let markers = testCacheDirectory(for: defaults)
            let hidden = scriptedReader(reading(rate: rate))
            let source = session(for: hidden)
            let visible = scriptedReader(reading(rate: rate))
            source.attachVisibleSource(visible)
            let model = UsageModel(source: source, defaults: defaults, cacheFailureDirectory: markers)
            await model.refresh().value
            XCTAssertEqual(model.rate?.hourly, 10)

            // Act
            visible.fixtureIsLoading = true
            if signal == "provisional URL" {
                visible.currentURL = destination
                source.webView(visible, didReceiveServerRedirectForProvisionalNavigation: nil)
            } else if signal == "redirect header" {
                let redirect = try XCTUnwrap(HTTPURLResponse(url: dashboard, statusCode: 302, httpVersion: nil,
                                                            headerFields: ["Location": location]))
                source.observeVisibleResponse(redirect, isMainFrame: true)
            }
            visible.currentURL = dashboard
            let info = signal == "failing URL" ? [NSURLErrorFailingURLErrorKey: destination] : [:]
            let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost, userInfo: info)
            source.webView(visible, didFailProvisionalNavigation: nil, withError: error)
            hidden.onLoad = { [weak hidden, weak source] in
                if let hidden { source?.webView(hidden, didFailProvisionalNavigation: nil, withError: URLError(.notConnectedToInternet)) }
            }
            await model.refresh().value

            // Assert
            XCTAssertNil(model.rate, signal)
            XCTAssertNil(model.activity, signal)
            XCTAssertEqual(model.needsSignIn, needsSignIn, location)
            XCTAssertNil(UsageCache(defaults: defaults, failureDirectory: markers).snapshot(for: .app), signal)
        }
    }

    func testVerifiedAppWindowWithMissingPanelsRetainsOnlyThatOwnersPreviousVisit() async throws {
        // Arrange
        let suite = "DashboardSessionTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let markers = testCacheDirectory(for: defaults)
        let cache = UsageCache(defaults: defaults, failureDirectory: markers)
        let web = scriptedReader(reading(rate: rate))
        let model = UsageModel(source: session(for: web), defaults: defaults, cacheFailureDirectory: markers)
        model.willOpen()
        await model.refresh().value
        model.didShow()
        model.willClose()
        model.didClose()
        model.willOpen()

        // Act
        for state in ["unavailable", "loading"] {
            web.documentSample = PageResult(state: state, account: "app-owner", organization: "laststance",
                                            rate: nil, activity: nil, message: nil)
            await model.refresh().value
            XCTAssertNil(model.rate)
            XCTAssertNil(model.activity)
            XCTAssertEqual(cache.snapshot(for: .app)?.previousVisitRate, 10)
        }
        web.documentSample = reading(rate: RateReading(hourly: 8, used: 2, threshold: 50, percent: 4, observed: nil))
        await model.refresh().value

        // Assert
        XCTAssertEqual(model.rate?.hourly, 8)
        XCTAssertEqual(model.previousRate, 10)
        web.documentSample = PageResult(state: "unavailable", account: "new-owner", organization: "laststance",
                                        rate: nil, activity: nil, message: nil)
        await model.refresh().value
        XCTAssertNil(cache.snapshot(for: .app)?.previousVisitRate)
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

    /// Expires the real read between two polls, after WebKit delivered a sample but before another
    /// snapshot can verify either document. The outer timer bounds a broken test fixture as well.
    private func readAtDeadline(after sample: PageResult, expectedPolls: Int = 1,
                                change: @escaping (RecordingDashboardView, RecordingDashboardView) -> Void)
        async -> Result<PageResult, Error> {
        let hidden = scriptedReader(sample)
        let visible = scriptedReader(reading(rate: rate))
        let expiry = AsyncStream<Void>.makeStream()
        let safety = Task {
            try await Task.sleep(for: .seconds(4))
            expiry.continuation.finish()
        }
        defer { safety.cancel(); expiry.continuation.finish() }
        var ticks = 0
        let session = DashboardSession(newWebView: { _ in hidden }, sleep: { duration in
            if duration == .seconds(30) {
                for await _ in expiry.stream { break }
            } else {
                ticks += 1
                change(hidden, visible)
                expiry.continuation.yield(())
                try await Task.sleep(for: .seconds(4))
            }
        })
        session.attachVisibleSource(visible)
        session.receiveVisibleScope(reading(rate: rate), newerSignalPending: false)
        reportNavigation(in: hidden, to: session)
        let result = await Task { try await session.read(.read, tabID: nil) }.result
        XCTAssertEqual(ticks, expectedPolls)
        return result
    }

    func testDeadlineWithholdsTheEarlierPanelWhenEitherDashboardSilentlyChangesAtTheSameURL() async throws {
        // Arrange
        let signin = PageResult(state: "signin", account: nil, organization: nil, rate: nil, activity: nil, message: nil)
        let other = PageResult(state: "ready", account: "other-owner", organization: "laststance",
                               rate: nil, activity: nil, message: nil)

        // Act
        let hiddenChanged = await readAtDeadline(after: reading(rate: rate)) { hidden, _ in hidden.documentSample = signin }
        let visibleChanged = await readAtDeadline(after: reading(rate: rate)) { _, visible in visible.documentSample = other }

        // Assert
        for result in [hiddenChanged, visibleChanged] {
            let denied = try result.get()
            XCTAssertEqual(denied.state, "scope")
            XCTAssertNil(denied.rate)
            XCTAssertNil(denied.activity)
        }
    }

    func testCancellingWhileAnotherPanelLoadsLetsTheNextReadUseItsOwnDocument() async throws {
        // Arrange
        let web = scriptedReader(reading(rate: rate))
        let firstPanel = expectation(description: "The first read is waiting for its other panel")
        var waitingForFirstPanel = true
        let session = DashboardSession(newWebView: { _ in web }, sleep: { duration in
            if duration == .seconds(30) { try await Task.sleep(for: .seconds(4)) }
            else if waitingForFirstPanel {
                waitingForFirstPanel = false
                firstPanel.fulfill()
                try await Task.sleep(for: .seconds(4))
            } else { await Task.yield() }
        })
        reportNavigation(in: web, to: session)
        let first = Task { try await session.read(.read, tabID: nil) }
        await fulfillment(of: [firstPanel], timeout: 2)

        // Act
        first.cancel()
        let cancelled = await first.result
        web.documentSample = reading(rate: RateReading(hourly: 21, used: 2, threshold: 10, percent: 20, observed: nil))
        let next = try await session.read(.read, tabID: nil)

        // Assert
        guard case .failure(is CancellationError) = cancelled else { return XCTFail("The first read must cancel") }
        XCTAssertEqual(next.rate?.hourly, 21)
    }

    func testExplicitlyDeniedUsageIsRevokedBeforeAnotherLoadingPollCanClearTheDenial() async throws {
        // Arrange
        let denied = PageResult(state: "scope", account: nil, organization: nil, rate: nil, activity: nil,
                                message: "Select your own Personal Usage view.")

        // Act
        let result = try await readAtDeadline(after: denied, expectedPolls: 0) { hidden, _ in
            hidden.documentSample = PageResult(state: "loading", account: nil, organization: nil,
                                               rate: nil, activity: nil, message: nil)
        }.get()

        // Assert
        XCTAssertEqual(result.state, "scope")
        XCTAssertNil(result.rate)
        XCTAssertNil(result.activity)
    }

    func testOpenReturnsToPersonalUsageUnlessAVisiblePopupIsStillASupportedSignIn() throws {
        // Arrange
        _ = NSApplication.shared
        let source = scriptedReader(reading(rate: rate))
        let session = DashboardSession(newWebView: { _ in source })
        let main = session.windowForOpen(among: [])
        let popup = RecordingPopupWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        let page = scriptedReader(reading(rate: rate))
        popup.contentView = page
        page.currentURL = try XCTUnwrap(URL(string: "https://docs.coderabbit.ai/"))

        // Act and assert each Open as the same popup navigates and closes.
        XCTAssertTrue(session.windowForOpen(among: [popup]) === main)
        page.currentURL = try XCTUnwrap(URL(string: "https://github.com/login/oauth/authorize"))
        XCTAssertTrue(session.windowForOpen(among: [popup]) === popup)
        let documentation = RecordingPopupWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        let docs = scriptedReader(reading(rate: rate))
        docs.currentURL = try XCTUnwrap(URL(string: "https://docs.coderabbit.ai/"))
        documentation.contentView = docs
        XCTAssertTrue(session.windowForOpen(among: [documentation, popup]) === popup)
        page.currentURL = try XCTUnwrap(URL(string: "https://docs.coderabbit.ai/"))
        XCTAssertTrue(session.windowForOpen(among: [popup]) === main)
        page.currentURL = try XCTUnwrap(URL(string: "https://github.com/sessions/two-factor/app"))
        popup.presented = false
        XCTAssertTrue(session.windowForOpen(among: [popup]) === main)
    }

    func testOpenRetriesAfterAProviderPopupErrorAndResumesOnlyItsSuccessfulReplacement() throws {
        // Arrange
        _ = NSApplication.shared
        let source = scriptedReader(reading(rate: rate))
        let session = DashboardSession(newWebView: { _ in source })
        let main = session.windowForOpen(among: [])
        let popup = RecordingPopupWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        let page = scriptedReader(reading(rate: rate))
        let provider = try XCTUnwrap(URL(string: "https://github.com/login/oauth/authorize"))
        page.currentURL = provider
        popup.contentView = page
        let first = try XCTUnwrap(page.loadHTMLString("<p>First sign-in</p>", baseURL: nil))
        session.webView(page, didStartProvisionalNavigation: first)
        session.decideResponse(in: page, response: response(503, at: provider), isMainFrame: false) {
            XCTAssertEqual($0, .allow)
        }
        XCTAssertTrue(session.windowForOpen(among: [popup]) === popup)

        // Act
        session.decideResponse(in: page, response: response(503, at: provider), isMainFrame: true) {
            XCTAssertEqual($0, .allow)
        }
        session.webView(page, didCommit: first)
        session.webView(page, didFinish: first)

        // Open during a load must retain the failed popup's retry until the source can navigate.
        source.fixtureIsLoading = true
        XCTAssertTrue(session.windowForOpen(among: [popup]) === main)
        XCTAssertEqual(source.requestedURLs, [dashboard])
        source.fixtureIsLoading = false

        // Assert the error document completing does not restore it or start repeated dashboard requests.
        XCTAssertTrue(session.windowForOpen(among: [popup]) === main)
        XCTAssertEqual(source.requestedURLs, [dashboard, dashboard])
        XCTAssertTrue(session.windowForOpen(among: [popup]) === main)
        XCTAssertEqual(source.requestedURLs, [dashboard, dashboard])
        let replacement = try XCTUnwrap(page.loadHTMLString("<p>Next sign-in</p>", baseURL: nil))
        session.webView(page, didStartProvisionalNavigation: replacement)
        session.decideResponse(in: page, response: response(200, at: provider), isMainFrame: true) { _ in }
        session.webView(page, didFailProvisionalNavigation: first, withError: URLError(.networkConnectionLost))
        XCTAssertTrue(session.windowForOpen(among: [popup]) === main)
        session.webView(page, didCommit: replacement)
        session.webView(page, didFail: first, withError: URLError(.cannotConnectToHost))
        XCTAssertTrue(session.windowForOpen(among: [popup]) === popup)
        session.webView(page, didFailProvisionalNavigation: replacement, withError: URLError(.cancelled))
        XCTAssertTrue(session.windowForOpen(among: [popup]) === popup)
        session.webView(page, didFail: replacement, withError: URLError(.networkConnectionLost))
        XCTAssertTrue(session.windowForOpen(among: [popup]) === main)
    }

    func testATerminatedPopupLeavesAnActiveMainSignInInPlaceAndMainFrame429CanRetry() throws {
        // Arrange
        _ = NSApplication.shared
        let source = scriptedReader(reading(rate: rate))
        let session = DashboardSession(newWebView: { _ in source })
        let main = session.windowForOpen(among: [])
        let provider = try XCTUnwrap(URL(string: "https://github.com/login"))
        source.currentURL = provider
        let popup = RecordingPopupWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        let page = scriptedReader(reading(rate: rate))
        page.currentURL = provider
        popup.contentView = page
        XCTAssertTrue(session.windowForOpen(among: [popup]) === popup)

        // Act
        session.webViewWebContentProcessDidTerminate(page)
        session.decideResponse(in: source, response: response(429, at: provider), isMainFrame: false) { _ in }

        // Assert a healthy main provider is preserved until its own main document fails.
        XCTAssertTrue(session.windowForOpen(among: [popup]) === main)
        XCTAssertEqual(source.requestedURLs, [dashboard])
        session.decideResponse(in: source, response: response(429, at: provider), isMainFrame: true) { _ in }
        XCTAssertTrue(session.windowForOpen(among: [popup]) === main)
        XCTAssertEqual(source.requestedURLs, [dashboard, dashboard])
    }

    func testOpenCanRetryAnExpiredProviderCallbackAfterAClientError() throws {
        // Arrange
        let provider = try XCTUnwrap(URL(string: "https://app.coderabbit.ai/api/auth/callback/github"))
        for status in [404, 410] {
            let (session, web) = visibleSource(at: provider)

            // Act
            session.observeVisibleResponse(response(status, at: provider), isMainFrame: true)
            session.prepareExistingWindowForOpen()

            // Assert
            XCTAssertEqual(web.requestedURLs, [dashboard], "An expired callback should reopen Personal Usage")
        }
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

    func testNavigatingTheVisibleDashboardToABlankPageRevokesItsOfflineData() async throws {
        // Arrange
        let suite = "DashboardSessionTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let markers = testCacheDirectory(for: defaults)
        let hidden = scriptedReader(reading(rate: rate))
        let source = session(for: hidden)
        let visible = scriptedReader(reading(rate: rate))
        source.attachVisibleSource(visible)
        let model = UsageModel(source: source, defaults: defaults, cacheFailureDirectory: markers)
        await model.refresh().value
        XCTAssertEqual(model.rate?.hourly, 10)

        // Act
        visible.currentURL = try XCTUnwrap(URL(string: "about:blank"))
        source.webView(visible, didFinish: nil)
        hidden.onLoad = { [weak hidden, weak source] in
            if let hidden { source?.webView(hidden, didFailProvisionalNavigation: nil, withError: URLError(.notConnectedToInternet)) }
        }
        await model.refresh().value

        // Assert
        XCTAssertNil(model.rate)
        XCTAssertNil(model.activity)
        XCTAssertNil(UsageCache(defaults: defaults, failureDirectory: markers).snapshot(for: .app))
        let blocked = try await source.read(.check, tabID: nil)
        XCTAssertEqual(blocked.state, "scope")
    }

    func testAHiddenReadCannotPublishTheFormerAccountWhileTheVisibleAccountCheckIsPending() async throws {
        let day = UsageDay(date: "2026-11-27", within: 3, limited: 2, credits: 0)
        let chart = ActivityReading(period: "Nov 27", timezone: "Asia/Tokyo", days: [day])
        let former = reading(rate: rate, activity: chart)
        let next = PageResult(state: "ready", account: "next-owner", organization: "laststance",
                              rate: nil, activity: nil, message: nil)
        for accountChanged in [true, false] {
            // Arrange a complete hidden sample for the confirmed account while the visible check is still running.
            let hidden = scriptedReader(former)
            let visible = scriptedReader(former)
            visible.holdsScopeReplies = true
            var polls = 0
            let session = DashboardSession(newWebView: { _ in hidden }, sleep: { duration in
                if duration == .seconds(30) { try await Task.sleep(for: .seconds(4)); return }
                polls += 1
                // The visible check finishes only after a hidden sample was taken, whenever its reply is stored.
                visible.releaseScopeReply(with: accountChanged ? next : former)
                await Task.yield()
            })
            session.attachVisibleSource(visible)
            session.receiveVisibleScope(former, newerSignalPending: false)
            reportNavigation(in: hidden, to: session)
            session.scheduleVisibleProbe()

            // Act
            let result = await Task { try await session.read(.read, tabID: nil) }.result

            // Assert
            if accountChanged {
                guard case .failure(is CancellationError) = result else {
                    return XCTFail("The former account's figures must not be published after the account changed")
                }
            } else {
                let unchanged = try result.get()
                XCTAssertEqual(unchanged.account, "app-owner")
                XCTAssertEqual(unchanged.rate?.hourly, 10)
            }
            XCTAssertGreaterThan(polls, 0)
        }
    }

    func testOpenRetriesAFailedSignInAfterAnotherActiveSignInPopupCloses() throws {
        // Arrange a failed sign-in popup beside a second sign-in popup that is still active.
        _ = NSApplication.shared
        let source = scriptedReader(reading(rate: rate))
        let session = DashboardSession(newWebView: { _ in source })
        let main = session.windowForOpen(among: [])
        let provider = try XCTUnwrap(URL(string: "https://github.com/login/oauth/authorize"))
        let failedPopup = RecordingPopupWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        let failedPage = scriptedReader(reading(rate: rate))
        failedPage.currentURL = provider
        failedPopup.contentView = failedPage
        let attempt = try XCTUnwrap(failedPage.loadHTMLString("<p>Sign-in</p>", baseURL: nil))
        session.webView(failedPage, didStartProvisionalNavigation: attempt)
        session.decideResponse(in: failedPage, response: response(503, at: provider), isMainFrame: true) { _ in }
        let activePopup = RecordingPopupWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        let activePage = scriptedReader(reading(rate: rate))
        activePage.currentURL = provider
        activePopup.contentView = activePage
        XCTAssertTrue(session.windowForOpen(among: [failedPopup, activePopup]) === activePopup)
        XCTAssertEqual(source.requestedURLs, [dashboard])

        // Act
        activePopup.presented = false
        let opened = session.windowForOpen(among: [failedPopup, activePopup])

        // Assert
        XCTAssertTrue(opened === main)
        XCTAssertEqual(source.requestedURLs, [dashboard, dashboard])
    }

    func testAHiddenReadWaitsWhileTheVisibleDashboardIsStillLoadingItsOwner() async throws {
        // Arrange a confirmed account whose visible page is replaced by a loading document.
        let former = reading(rate: rate)
        let loading = PageResult(state: "loading", account: "", organization: "", rate: nil, activity: nil, message: nil)
        let hidden = scriptedReader(former)
        let visible = scriptedReader(former)
        var polls = 0
        let session = DashboardSession(newWebView: { _ in hidden }, sleep: { duration in
            if duration == .seconds(30) { try await Task.sleep(for: .seconds(4)); return }
            polls += 1
            await Task.yield()
        })
        session.attachVisibleSource(visible)
        session.receiveVisibleScope(former, newerSignalPending: false)
        session.receiveVisibleScope(loading, newerSignalPending: false)
        reportNavigation(in: hidden, to: session)

        // Act
        let result = try await session.read(.read, tabID: nil)

        // Assert
        XCTAssertEqual(result.state, "scope")
        XCTAssertEqual(result.message, "Confirm your signed-in account in Personal Usage.")
        XCTAssertNil(result.rate)
        XCTAssertGreaterThan(polls, 7)
    }

    func testOpenStillRetriesAFailedProviderPopupWhoseReplacementWasCancelledBeforeCommitting() throws {
        // Arrange
        _ = NSApplication.shared
        let source = scriptedReader(reading(rate: rate))
        let session = DashboardSession(newWebView: { _ in source })
        let main = session.windowForOpen(among: [])
        let popup = RecordingPopupWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        let page = scriptedReader(reading(rate: rate))
        let provider = try XCTUnwrap(URL(string: "https://github.com/login/oauth/authorize"))
        page.currentURL = provider
        popup.contentView = page
        let first = try XCTUnwrap(page.loadHTMLString("<p>First sign-in</p>", baseURL: nil))
        session.webView(page, didStartProvisionalNavigation: first)
        session.decideResponse(in: page, response: response(503, at: provider), isMainFrame: true) { _ in }
        let replacement = try XCTUnwrap(page.loadHTMLString("<p>Retried sign-in</p>", baseURL: nil))
        session.webView(page, didStartProvisionalNavigation: replacement)
        // While the replacement may still recover the popup, Open leaves the dashboard alone.
        XCTAssertTrue(session.windowForOpen(among: [popup]) === main)
        XCTAssertEqual(source.requestedURLs, [dashboard])

        // Act
        session.webView(page, didFailProvisionalNavigation: replacement, withError: URLError(.cancelled))
        let opened = session.windowForOpen(among: [popup])

        // Assert
        XCTAssertTrue(opened === main)
        XCTAssertEqual(source.requestedURLs, [dashboard, dashboard])
    }
}
