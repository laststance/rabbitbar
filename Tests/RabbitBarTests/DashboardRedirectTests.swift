import WebKit
import XCTest
@testable import RabbitBar

@MainActor private final class RedirectReader: WKWebView {
    var currentURL: URL?
    var requests: [URL] = []
    var onLoad: (() -> Void)?
    override var url: URL? { currentURL }

    override func load(_ request: URLRequest) -> WKNavigation? {
        if let url = request.url { requests.append(url) }
        onLoad?()
        return nil
    }
}

@MainActor private final class ActionCapture: NSObject, WKNavigationDelegate {
    var record: ((WKNavigationAction) -> Void)?
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(.cancel)
        record?(action)
    }
}

@MainActor final class DashboardRedirectTests: XCTestCase {
    private let personal = URL(string: "https://app.coderabbit.ai/dashboard/review-capacity?view=my")!
    private let login = URL(string: "https://app.coderabbit.ai/login")!
    private let provider = URL(string: "https://github.com/login")!

    /// Obtain WebKit's actual main-frame action while cancelling it before a network request.
    private func navigationAction(to url: URL) async throws -> WKNavigationAction {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: configuration)
        let delegate = ActionCapture()
        let captured = expectation(description: "WebKit sends the main-frame action")
        var result: WKNavigationAction?
        delegate.record = { result = $0; captured.fulfill() }
        web.navigationDelegate = delegate
        web.load(URLRequest(url: url))
        await fulfillment(of: [captured], timeout: 5)
        withExtendedLifetime((web, delegate)) {}
        return try XCTUnwrap(result)
    }

    /// Drive the real source, model and saved-record policy with only the WebKit network response controlled.
    private func readWithCache(_ event: @escaping (DashboardSession, RedirectReader) -> Void) async throws -> (UsageModel, Bool) {
        let suite = "RabbitBarRedirect-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let markers = testCacheDirectory(for: defaults, at: directory)
        let rate = RateReading(hourly: 7, used: 1, threshold: 4, percent: 25, observed: nil)
        let saved = SavedUsage(account: "fixture", organization: "laststance", rate: rate,
                               rateRetrieved: Date(timeIntervalSince1970: 100), activity: nil,
                               activityRetrieved: nil, previousVisitRate: 5)
        try UsageCache(defaults: defaults, failureDirectory: markers).save(saved, for: .app)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = RedirectReader(frame: .zero, configuration: configuration)
        web.currentURL = personal
        let session = DashboardSession(newWebView: { _ in web })
        web.onLoad = { [weak session, weak web] in
            if let session, let web { event(session, web) }
        }
        let model = UsageModel(source: session, defaults: defaults, cacheFailureDirectory: markers)
        await model.refresh().value
        XCTAssertEqual(web.requests, [personal])
        return (model, defaults.data(forKey: UsageBrowser.app.cacheKey) != nil)
    }

    func testAppWindowKeepsPersonalUsageForACancelledLinkAndRevokesItForAnAllowedSignIn() async throws {
        // Arrange
        let rejected = try await navigationAction(to: XCTUnwrap(URL(string: "http://example.org/help")))
        let signIn = try await navigationAction(to: provider)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = RedirectReader(frame: .zero, configuration: configuration)
        web.currentURL = personal
        let session = DashboardSession()
        session.attachVisibleSource(web)
        var invalidations = 0
        session.onIdentityInvalidated = { invalidations += 1 }

        // Act and assert at each policy decision while the original document is still visible.
        session.webView(web, decidePolicyFor: rejected) { policy in
            XCTAssertEqual(policy, .cancel)
            XCTAssertEqual(invalidations, 0)
        }
        XCTAssertFalse(session.prepareExistingWindowForOpen())
        session.webView(web, decidePolicyFor: signIn) { policy in
            XCTAssertEqual(policy, .allow)
            XCTAssertEqual(invalidations, 1)
        }
    }

    func testMainFrameSignInActionHidesTheSavedReadingBeforeTheDestinationCanFailOffline() async throws {
        // Arrange
        let action = try await navigationAction(to: provider)
        XCTAssertEqual(action.targetFrame?.isMainFrame, true)

        // Act
        let (model, cached) = try await readWithCache { session, web in
            session.webView(web, decidePolicyFor: action) { XCTAssertEqual($0, .cancel) }
            session.webView(web, didFailProvisionalNavigation: nil, withError: URLError(.notConnectedToInternet))
        }

        // Assert
        XCTAssertTrue(model.needsSignIn)
        XCTAssertNil(model.rate)
        XCTAssertFalse(cached)
    }

    func testRedirectLocationAndProvisionalFailureDestinationClearExpiredPersonalUsage() async throws {
        // Arrange and act with each signal WebKit can provide before a document commits.
        let moved = try XCTUnwrap(HTTPURLResponse(url: personal, statusCode: 302, httpVersion: "HTTP/1.1",
                                                  headerFields: ["Location": "/login"]))
        let afterHeader = try await readWithCache { session, web in
            session.decideResponse(in: web, response: moved, isMainFrame: true) { XCTAssertEqual($0, .cancel) }
            session.webView(web, didFailProvisionalNavigation: nil, withError: URLError(.networkConnectionLost))
        }
        let afterFailure = try await readWithCache { session, web in
            let error = URLError(.notConnectedToInternet, userInfo: [NSURLErrorFailingURLStringErrorKey: self.provider.absoluteString])
            session.webView(web, didFailProvisionalNavigation: nil, withError: error)
        }

        // Assert
        for (model, cached) in [afterHeader, afterFailure] {
            XCTAssertTrue(model.needsSignIn)
            XCTAssertNil(model.rate)
            XCTAssertNil(model.account)
            XCTAssertFalse(cached)
        }
    }

    func testOnlyARealDashboardConnectionFailureCanRestoreTheDatedReading() async throws {
        // Arrange
        let serverError = try XCTUnwrap(HTTPURLResponse(url: personal, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil))
        let subframeLogin = try XCTUnwrap(HTTPURLResponse(url: login, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))

        // Act
        let (offline, offlineCache) = try await readWithCache { session, web in
            session.decideResponse(in: web, response: subframeLogin, isMainFrame: false) { XCTAssertEqual($0, .allow) }
            let error = URLError(.notConnectedToInternet, userInfo: [NSURLErrorFailingURLErrorKey: self.personal])
            session.webView(web, didFailProvisionalNavigation: nil, withError: error)
        }
        let (unavailable, serverCache) = try await readWithCache { session, web in
            session.decideResponse(in: web, response: serverError, isMainFrame: true) { XCTAssertEqual($0, .cancel) }
        }

        // Assert
        XCTAssertEqual(offline.rate?.hourly, 7)
        XCTAssertEqual(offline.rateRetrieved, Date(timeIntervalSince1970: 100))
        XCTAssertTrue(offlineCache)
        XCTAssertNil(unavailable.rate)
        XCTAssertFalse(unavailable.needsSignIn)
        XCTAssertTrue(unavailable.status.contains("503"))
        XCTAssertTrue(serverCache)
    }

    func testServerRedirectToSignInAndFinalTeamResponseBothWithdrawSavedPersonalUsage() async throws {
        // Arrange
        let team = try XCTUnwrap(URL(string: "https://app.coderabbit.ai/dashboard/review-capacity?view=team"))
        let teamResponse = try XCTUnwrap(HTTPURLResponse(url: team, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))

        // Act
        let (signIn, signInCache) = try await readWithCache { session, web in
            web.currentURL = self.login
            session.webView(web, didReceiveServerRedirectForProvisionalNavigation: nil)
            session.webView(web, didFailProvisionalNavigation: nil, withError: URLError(.networkConnectionLost))
        }
        let (scope, scopeCache) = try await readWithCache { session, web in
            session.decideResponse(in: web, response: teamResponse, isMainFrame: true) { XCTAssertEqual($0, .cancel) }
            session.webView(web, didFailProvisionalNavigation: nil, withError: URLError(.networkConnectionLost))
        }

        // Assert
        XCTAssertTrue(signIn.needsSignIn)
        XCTAssertNil(signIn.rate)
        XCTAssertFalse(signInCache)
        XCTAssertFalse(scope.needsSignIn)
        XCTAssertNil(scope.rate)
        XCTAssertTrue(scope.status.contains("Personal Usage"))
        XCTAssertFalse(scopeCache)
    }

    func testOpenRetriesAFailedSignInMainDocumentWhilePreservingHealthySignInAndSubframes() {
        // Arrange
        for url in [login, provider] {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let web = RedirectReader(frame: .zero, configuration: configuration)
            web.currentURL = url
            let session = DashboardSession()
            session.attachVisibleSource(web)
            let failed = HTTPURLResponse(url: url, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
            let healthy = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!

            // Act
            session.observeVisibleResponse(healthy, isMainFrame: true)
            session.observeVisibleResponse(failed, isMainFrame: false)
            session.prepareExistingWindowForOpen()
            XCTAssertEqual(web.requests, [])
            session.observeVisibleResponse(failed, isMainFrame: true)
            session.prepareExistingWindowForOpen()

            // Assert
            XCTAssertEqual(web.requests, [personal])
        }
    }
}
