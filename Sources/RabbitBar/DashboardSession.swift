import AppKit
import WebKit

/// A confirmed connectivity failure may retain a dated reading. Other failures need a fresh verification.
enum DashboardError: LocalizedError {
    case transport(String)
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .transport(let message), .unavailable(let message): return message
        }
    }
}

/// Owns the official sign-in window and the on-demand reader that shares its persistent website store.
@MainActor
final class DashboardSession: NSObject, UsageSource, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    var onDashboardReady: (() -> Void)?
    var onIdentityInvalidated: (() -> Void)?

    private static let dashboard = URL(string: "https://app.coderabbit.ai/dashboard/review-capacity?view=my")!
    private let store = WKWebsiteDataStore.default()
    private let newWebView: @MainActor (WKWebViewConfiguration) -> WKWebView
    private let sleep: @MainActor (Duration) async throws -> Void
    private var source: WKWebView?
    private var sourceWindow: NSWindow?
    private var popups: [ObjectIdentifier: NSWindow] = [:]
    private let popupLoads = NSMapTable<WKWebView, PopupLoad>.weakToStrongObjects()
    private var visibleURLObservation: NSKeyValueObservation?
    private var sourceRevision = 0
    private var sourceProbe: Task<Void, Never>?
    private var scopeChangedDuringProbe = false
    // The latest visible check saw a page that had not rendered its owner yet, so the account is still unconfirmed.
    private var visibleScopeLoading = false
    private var resumePersonalView = false
    private var needsInitialRead = true
    private var confirmedIdentity: [String]?
    private var sourceBlock: PageResult?
    private var visibleDocumentDenied = false
    private enum VisibleLoad { case ready, failed, recovering }
    private var visibleLoad = VisibleLoad.ready
    private var visibleNavigation: WKNavigation?

    /// WebKit can finish displaying an HTTP error. Only a newer successful navigation restores this popup.
    private final class PopupLoad {
        var navigation: WKNavigation?
        var phase = VisibleLoad.ready
        var needsSourceRetry = false
        private var retryBeforeReplacement = false

        func fail(atProvider: Bool) {
            if phase != .failed { needsSourceRetry = atProvider }
            phase = .failed
        }

        /// A new navigation in a failed popup may recover it, so Open stops retrying the dashboard meanwhile.
        func startReplacement() {
            guard phase == .failed else { return }
            phase = .recovering
            retryBeforeReplacement = needsSourceRetry
            needsSourceRetry = false
        }

        /// A replacement cancelled before it commits leaves the earlier failure, including its pending retry.
        func cancelReplacement() {
            guard phase == .recovering else { return }
            phase = .failed
            needsSourceRetry = retryBeforeReplacement
        }
    }

    /// Navigation callbacks share the state of this popup until WebKit releases its view.
    private func popupLoad(for web: WKWebView) -> PopupLoad {
        if let tracked = popupLoads.object(forKey: web) { return tracked }
        let tracked = PopupLoad()
        popupLoads.setObject(tracked, forKey: web)
        return tracked
    }

    private var reader: WKWebView?
    private var readerHasDocument = false
    private var pending: CheckedContinuation<PageResult, Error>?
    private var readID: UUID?
    private var extraction: Task<Void, Never>?
    private var deadline: Task<Void, Never>?

    init(newWebView: @escaping @MainActor (WKWebViewConfiguration) -> WKWebView = {
        WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 850), configuration: $0)
    }, sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.newWebView = newWebView
        self.sleep = sleep
        super.init()
    }

    private lazy var readerScript: String? = {
        let embedded = Bundle.main.url(forResource: "RabbitBar_RabbitBar", withExtension: "bundle")
            .flatMap(Bundle.init(url:))
        let resource = embedded?.url(forResource: "readUsage", withExtension: "js")
            ?? Bundle.main.url(forResource: "readUsage", withExtension: "js")
            ?? Bundle.module.url(forResource: "readUsage", withExtension: "js")
        return resource.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }()

    /// Opens the visible source or returns focus to a provider sign-in flow already in progress.
    func openDashboard(tabID: Int?) async -> DashboardOpen {
        let window = windowForOpen(among: popups.values)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        return .opened
    }

    /// Resolves the owner's explicit Open request. An active provider keeps focus while other popups
    /// leave the Personal Usage window available, even when a popup has navigated to another site.
    func windowForOpen(among popupWindows: some Sequence<NSWindow>) -> NSWindow {
        if let sourceWindow {
            var provider: NSWindow?
            var failedPopups: [PopupLoad] = []
            for window in popupWindows where window.isVisible {
                guard let web = window.contentView as? WKWebView else { continue }
                if let tracked = popupLoads.object(forKey: web), tracked.phase != .ready {
                    if tracked.needsSourceRetry { failedPopups.append(tracked) }
                } else if provider == nil, let url = web.url, Self.isSignInDestination(url) {
                    provider = window
                }
            }
            // An active provider keeps focus without touching the dashboard, so a failed popup's retry waits for a later Open.
            if let provider { return provider }
            // Keep a failed popup's retry pending while the main window is still navigating.
            if prepareExistingWindowForOpen(retryDashboard: !failedPopups.isEmpty) {
                failedPopups.forEach { $0.needsSourceRetry = false }
            }
            return sourceWindow
        }
        let web = makeWebView()
        attachVisibleSource(web)
        let window = makeWindow(web, title: "CodeRabbit · Personal Usage")
        sourceWindow = window
        loadPersonalPage(in: web)
        return window
    }

    /// Attach the DOM and URL observers as soon as the App Window creates its browsing view.
    func attachVisibleSource(_ web: WKWebView) {
        web.configuration.userContentController.add(
            ScopeSignal(owner: self), contentWorld: .defaultClient, name: "usageScopeChanged"
        )
        source = web
        visibleURLObservation = web.observe(\.url, options: [.new]) { [weak self] observed, change in
            let destination = change.newValue ?? nil
            Task { @MainActor in
                guard let self, self.source === observed else { return }
                // A failed provisional navigation can restore the old URL before this observation runs.
                if observed.url != destination { self.rejectVisibleScope(at: destination) }
                self.visibleLocationChanged()
            }
        }
    }

    /// Returns true when Open can continue sign-in or starts a dashboard load on this visit.
    @discardableResult func prepareExistingWindowForOpen(retryDashboard: Bool = false) -> Bool {
        guard let web = source else { return false }
        switch visibleLoad {
        case .ready:
            guard !web.isLoading, let url = web.url else { return false }
            if Self.isSignInDestination(url) { return true }
            guard retryDashboard || !Self.isDashboard(url) || sourceBlock != nil else { return false }
        case .failed:
            // An offline first navigation has no URL, and an HTTP error can retain the dashboard URL.
            visibleLoad = .recovering
        case .recovering:
            guard !web.isLoading else { return false }
        }
        loadPersonalPage(in: web)
        return true
    }

    private func loadPersonalPage(in web: WKWebView) {
        resumePersonalView = true
        visibleNavigation = web.load(URLRequest(url: Self.dashboard))
    }

    /// Loads a new official document only when the coordinator requests a reading.
    func read(_ intent: DashboardRead, tabID: Int?) async throws -> PageResult {
        if let sourceBlock { return sourceBlock }
        guard reader == nil else { throw DashboardError.unavailable("A dashboard read is already in progress.") }
        guard readerScript != nil else { throw DashboardError.unavailable("The dashboard reader is missing from the app.") }
        let id = UUID()
        let web = makeWebView()
        reader = web
        readID = id
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                guard !Task.isCancelled else { finish(.failure(CancellationError())); return }
                deadline = Task { [weak self, sleep] in
                    try? await sleep(.seconds(30))
                    guard !Task.isCancelled, let self, readID == id else { return }
                    finishWaiting(message: "The dashboard did not finish loading. Open Personal Usage or refresh.")
                }
                let request = URLRequest(url: Self.dashboard, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
                web.load(request)
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                guard let self, self.readID == id else { return }
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        return configure(newWebView(config))
    }

    private func configure(_ web: WKWebView) -> WKWebView {
        web.navigationDelegate = self
        web.uiDelegate = self
        return web
    }

    private func makeWindow(_ web: WKWebView, title: String) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 780),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
        window.delegate = self
        window.contentView = web
        window.center()
        return window
    }

    private static func isApp(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.lowercased() == "app.coderabbit.ai"
            && (url.port == nil || url.port == 443) && url.user == nil && url.password == nil
    }

    private static func isDashboard(_ url: URL) -> Bool {
        isApp(url) && (url.path == dashboard.path || url.path == dashboard.path + "/")
    }

    /// Recognizes only CodeRabbit sign-in and the GitHub sign-in destinations supported by RabbitBar.
    private static func isSignInDestination(_ url: URL) -> Bool {
        let first = url.pathComponents.dropFirst().first?.lowercased()
        if isApp(url) {
            let path = url.path.lowercased()
            if path.hasPrefix("/api/auth/signin/") || path.hasPrefix("/api/auth/callback/") { return true }
            return first == nil || ["login", "sign-in", "signin", "auth"].contains(first ?? "")
        }
        guard url.scheme?.lowercased() == "https", url.host?.lowercased() == "github.com",
              url.port == nil || url.port == 443, url.user == nil, url.password == nil else { return false }
        return ["login", "session", "sessions"].contains(first ?? "")
    }

    /// A hidden read can retain offline history only while it is still navigating to a personal dashboard.
    private static func outsidePersonalView(_ url: URL?) -> URL? {
        guard let url, url.absoluteString != "about:blank" else { return nil }
        if isDashboard(url), let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
           parts.fragment == nil, (parts.queryItems ?? []).allSatisfy({ $0.name == "view" && $0.value == "my" }) { return nil }
        return url
    }

    /// The visible window's own departure test. Unlike the hidden reader's initial empty view,
    /// an explicit `about:blank` navigation leaves the Personal Usage document behind.
    private static func visibleDeparture(_ url: URL?) -> URL? {
        if let url, url.absoluteString == "about:blank" { return url }
        return outsidePersonalView(url)
    }

    private func notice(_ state: String, _ message: String) -> PageResult {
        PageResult(state: state, account: nil, organization: nil, rate: nil, activity: nil, message: message)
    }

    private func finishRedirect(_ url: URL) {
        let login = Self.isSignInDestination(url)
        needsInitialRead = true
        finish(.success(notice(login ? "signin" : "scope", login ? "Sign in to CodeRabbit." : "Open your Personal Usage dashboard.")))
    }

    private func finish(_ result: Result<PageResult, Error>) {
        guard let pending else { return }
        self.pending = nil
        deadline?.cancel(); deadline = nil
        extraction?.cancel(); extraction = nil
        let web = reader
        // After a new document commits, an unreadable identity revokes the preceding owner's offline panels.
        let outcome: Result<PageResult, Error>
        if readerHasDocument, case .failure(let error) = result, !(error is CancellationError) {
            needsInitialRead = true
            outcome = .success(notice("scope", "Confirm your signed-in account in Personal Usage."))
        } else {
            outcome = result
        }
        reader = nil
        readerHasDocument = false
        readID = nil
        web?.navigationDelegate = nil
        web?.stopLoading()
        pending.resume(with: outcome)
    }

    /// An overdue read can return an active access block or a timeout. It never publishes earlier figures.
    private func finishWaiting(message: String) {
        if let value = sourceBlock {
            finish(.success(value))
        } else {
            finish(.failure(DashboardError.unavailable(message)))
        }
    }

    /// Evaluate only inside an isolated JavaScript world on the official main document.
    private func snapshot(_ web: WKWebView, scopeOnly: Bool) async throws -> PageResult {
        guard let url = web.url, Self.isDashboard(url), let readerScript else {
            throw DashboardError.unavailable("Open the official Personal Usage dashboard.")
        }
        let script = """
        if (location.origin !== 'https://app.coderabbit.ai' ||
            !['/dashboard/review-capacity','/dashboard/review-capacity/'].includes(location.pathname)) return null;
        return JSON.stringify(await (\(readerScript.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: ";")))));
        """
        let value = try await web.callAsyncJavaScript(script, arguments: ["scopeOnly": scopeOnly],
                                                      in: nil, contentWorld: .defaultClient)
        guard web.url == url, let value = value as? String else {
            throw DashboardError.unavailable("The dashboard changed while reading. Refresh to try again.")
        }
        return try JSONDecoder().decode(PageResult.self, from: Data(value.utf8))
    }

    private func beginExtraction(_ web: WKWebView) {
        extraction?.cancel()
        guard let url = web.url else { return }
        guard Self.isDashboard(url) else {
            finishRedirect(url)
            return
        }
        extraction = Task { [weak self, weak web] in
            guard let self, let web else { return }
            // A section may hydrate after its sibling. Give it time, then return the valid partial result.
            for attempt in 0..<32 {
                guard !Task.isCancelled, reader === web else { return }
                // A client-side login redirect can change the URL without another didFinish callback.
                guard let location = web.url else { return }
                if !Self.isDashboard(location) { finishRedirect(location); return }
                do {
                    var value = try await snapshot(web, scopeOnly: false)
                    guard !Task.isCancelled, reader === web else { return }
                    if let sourceBlock { finish(.success(sourceBlock)); return }
                    // The official reader checks the owner before either panel. Keep that identity once hydration ends.
                    if (value.state == "unavailable" && attempt >= 7) || (value.state == "loading" && attempt == 31) {
                        value = PageResult(state: "ready", account: value.account, organization: value.organization,
                                           rate: nil, activity: nil, message: "Refill rate and daily activity are unavailable.")
                    }
                    switch value.state {
                    case "ready":
                        guard let (account, org) = value.verifiedIdentity else {
                            needsInitialRead = true
                            finish(.success(notice("scope", "The dashboard identity is unclear."))); return
                        }
                        if let confirmedIdentity, source != nil, confirmedIdentity != [account, org] {
                            blockVisible(notice("scope", "Confirm the account in Personal Usage."))
                            return
                        }
                        // A pending visible check may report another account. Sample again once it settles.
                        if source != nil, sourceProbe != nil || scopeChangedDuringProbe || visibleScopeLoading { break }
                        confirmedIdentity = [account, org]
                        needsInitialRead = false
                        if value.rate != nil && value.activity != nil || attempt >= 7 {
                            finish(.success(value)); return
                        }
                    case "signin":
                        needsInitialRead = true
                        finish(.success(value)); return
                    case "scope":
                        // Revoke a rejected personal view before a loading or offline result can reuse its cache.
                        needsInitialRead = true
                        finish(.success(value)); return
                    default: break
                    }
                } catch {
                    guard !Task.isCancelled, reader === web else { return }
                    if !web.isLoading, attempt >= 7 {
                        finish(.failure(DashboardError.unavailable("The dashboard data could not be read. Open Personal Usage."))); return
                    }
                }
                try? await sleep(.milliseconds(400))
            }
            guard !Task.isCancelled, reader === web else { return }
            finishWaiting(message: "Personal Usage did not provide a verified reading.")
        }
    }

    private func blockVisible(_ result: PageResult) {
        let firstBlock = sourceBlock == nil
        sourceBlock = result
        confirmedIdentity = nil
        needsInitialRead = true
        if reader != nil { finish(.success(result)) }
        if firstBlock { onIdentityInvalidated?() }
    }

    /// A main-frame departure from Personal Usage revokes its offline data, including before a sign-in redirect commits.
    @discardableResult private func rejectVisibleScope(at url: URL?) -> Bool {
        guard let destination = Self.visibleDeparture(url) else { return false }
        cancelVisibleProbe()
        let login = Self.isSignInDestination(destination)
        if login { resumePersonalView = true }
        blockVisible(notice(login ? "signin" : "scope", login ? "Sign in to CodeRabbit." : "Return to your own Personal Usage dashboard."))
        return true
    }

    private func visibleLocationChanged() {
        guard visibleLoad != .failed, let web = source, let url = web.url else { return }
        cancelVisibleProbe()
        sourceWindow?.title = "CodeRabbit · " + (url.host ?? "Personal Usage")
        if Self.isDashboard(url) {
            if rejectVisibleScope(at: url) { return }
            installVisibleObserver(web)
            scheduleVisibleProbe()
        } else if resumePersonalView, Self.isApp(url), url.path.hasPrefix("/dashboard") {
            // Some providers land on the dashboard home. Retry Personal Usage once per sign-in or explicit request.
            rejectVisibleScope(at: url)
            resumePersonalView = false
            visibleNavigation = web.load(URLRequest(url: Self.dashboard))
        } else {
            rejectVisibleScope(at: url)
        }
    }

    private func cancelVisibleProbe() {
        sourceRevision += 1
        sourceProbe?.cancel()
        sourceProbe = nil
        scopeChangedDuringProbe = false
        visibleScopeLoading = false
    }

    /// Observe local DOM changes only while the official source is open. This never navigates or polls the network.
    private func installVisibleObserver(_ web: WKWebView) {
        let script = """
        if (location.origin === 'https://app.coderabbit.ai' && location.pathname.replace(/\\/$/,'') === '/dashboard/review-capacity' &&
            document.documentElement && !globalThis.rabbitScopeObserver) {
          let scheduled = false;
          globalThis.rabbitScopeObserver = new MutationObserver(() => {
            if (scheduled) return;
            scheduled = true;
            setTimeout(() => { scheduled = false; window.webkit.messageHandlers.usageScopeChanged.postMessage(null); }, 150);
          });
          globalThis.rabbitScopeObserver.observe(document.documentElement, {childList:true, subtree:true, characterData:true,
            attributes:true, attributeFilter:['aria-current','aria-selected','aria-label','alt','src','href']});
        }
        """
        web.callAsyncJavaScript(script, arguments: [:], in: nil, in: .defaultClient, completionHandler: { _ in })
    }

    /// Starts a scope-only check of the visible window, or marks a newer DOM signal while one is running.
    ///
    /// Called by the page's DOM observer through `ScopeSignal` and after each visible navigation finishes.
    /// A hidden read waits while this check is pending so it cannot publish a sample older than the window's account.
    func scheduleVisibleProbe() {
        guard visibleLoad == .ready, !visibleDocumentDenied, let web = source, !web.isLoading,
              let url = web.url, Self.isDashboard(url) else { return }
        guard sourceProbe == nil else { scopeChangedDuringProbe = true; return }
        let revision = sourceRevision
        sourceProbe = Task { [weak self, weak web] in
            guard let self, let web else { return }
            defer {
                if sourceRevision == revision {
                    sourceProbe = nil
                    if scopeChangedDuringProbe {
                        scopeChangedDuringProbe = false
                        scheduleVisibleProbe()
                    }
                }
            }
            let value: PageResult
            do { value = try await snapshot(web, scopeOnly: true) } catch { return }
            guard !Task.isCancelled, source === web, revision == sourceRevision else { return }
            receiveVisibleScope(value, newerSignalPending: scopeChangedDuringProbe)
        }
    }

    /// Only the latest DOM observation can clear a scope block or start reading the account's usage.
    func receiveVisibleScope(_ value: PageResult, newerSignalPending: Bool) {
        // The running probe's defer starts the new one after dropping an out-of-date result.
        guard visibleLoad == .ready, !newerSignalPending, !visibleDocumentDenied else { return }
        // Only a ready owner reopens hidden reads. A loading page may still be replacing the former account.
        visibleScopeLoading = value.state == "loading"
        if value.state == "ready", let account = value.account, let org = value.organization {
            let key = [account, org]
            let changed = confirmedIdentity.map { $0 != key } ?? false
            let shouldRead = changed || sourceBlock != nil || needsInitialRead
            sourceBlock = nil
            resumePersonalView = false
            confirmedIdentity = key
            needsInitialRead = false
            if changed {
                // Let the coordinator start a new read immediately, even if an older one was suspended in WebKit.
                finish(.failure(CancellationError()))
                onIdentityInvalidated?()
            }
            if shouldRead { onDashboardReady?() }
        } else if value.state == "signin" || value.state == "scope" {
            blockVisible(value)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if webView === reader {
            extraction?.cancel()
        } else if webView === source {
            cancelVisibleProbe()
            visibleNavigation = navigation
            if visibleLoad == .failed { visibleLoad = .recovering }
        } else {
            let tracked = popupLoad(for: webView)
            tracked.navigation = navigation
            tracked.startReplacement()
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if webView === reader { readerHasDocument = true }
        // A newly committed recovery document can produce fresh scope observations again.
        if webView === source, navigation === visibleNavigation, visibleLoad == .recovering { visibleLoad = .ready }
        if let tracked = popupLoads.object(forKey: webView), navigation === tracked.navigation,
           tracked.phase == .recovering { tracked.phase = .ready }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === reader {
            readerHasDocument = true
            beginExtraction(webView)
        }
        else if webView === source { visibleLocationChanged() }
        else { webView.window?.title = "CodeRabbit Sign In · " + (webView.url?.host ?? "") }
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        if webView === source, navigation === visibleNavigation { rejectVisibleScope(at: webView.url) }
        if webView === reader, let destination = Self.outsidePersonalView(webView.url) { finishRedirect(destination) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // A subframe or a requested popup does not change the hidden reader's main document.
        if webView === reader, action.targetFrame?.isMainFrame == true,
           let destination = Self.outsidePersonalView(action.request.url) {
            decisionHandler(.cancel)
            finishRedirect(destination)
            return
        }
        // Keep top-level document navigation in the official HTTPS sign-in flow and the views it opens.
        let scheme = action.request.url?.scheme?.lowercased()
        let isTopLevel = action.targetFrame?.isMainFrame ?? true
        let allowed = !isTopLevel || scheme == "https" || action.request.url?.absoluteString == "about:blank"
        // A cancelled action leaves the visible Personal Usage document in place.
        if allowed, webView === source, action.targetFrame?.isMainFrame == true {
            rejectVisibleScope(at: action.request.url)
        }
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decideResponse(in: webView, response: response.response, isMainFrame: response.isForMainFrame, decisionHandler: decisionHandler)
    }

    /// WebKit supplies the response and frame scope before it displays or follows the dashboard document.
    func decideResponse(in webView: WKWebView, response: URLResponse, isMainFrame: Bool,
                        decisionHandler: (WKNavigationResponsePolicy) -> Void) {
        if webView === source {
            observeVisibleResponse(response, isMainFrame: isMainFrame)
            decisionHandler(.allow)
            return
        }
        guard isMainFrame else { decisionHandler(.allow); return }
        let http = response as? HTTPURLResponse
        guard webView === reader else {
            if let http, http.statusCode >= 400, let url = http.url, Self.isSignInDestination(url) {
                popupLoad(for: webView).fail(atProvider: true)
            }
            decisionHandler(.allow)
            return
        }
        var destination = Self.outsidePersonalView(response.url)
        // WebKit may expose Location before the redirect target has a committed document or a network connection.
        if destination == nil, let http {
            destination = Self.outsidePersonalView(Self.redirectTarget(of: http))
        }
        if let destination {
            decisionHandler(.cancel)
            finishRedirect(destination)
            return
        }
        guard let http, http.statusCode >= 400 else {
            decisionHandler(.allow); return
        }
        decisionHandler(.cancel)
        if let denial = accessDenial(status: http.statusCode) {
            needsInitialRead = true
            finish(.success(denial))
        } else if http.statusCode == 429 {
            finish(.failure(DashboardError.unavailable("CodeRabbit is limiting dashboard requests. Try again later.")))
        } else {
            finish(.failure(DashboardError.unavailable("CodeRabbit returned HTTP \(http.statusCode). Try again later.")))
        }
    }

    /// The visible window can lose its account while Chrome is selected or a hidden read is suspended.
    func observeVisibleResponse(_ response: URLResponse, isMainFrame: Bool) {
        guard isMainFrame, let http = response as? HTTPURLResponse, let url = http.url else { return }
        guard Self.isDashboard(url) else {
            // A failed provider document can commit successfully. Open retraces the official sign-in entry point.
            if Self.isSignInDestination(url) {
                rejectVisibleScope(at: url)
                if http.statusCode >= 400 { markVisibleLoadFailed() }
            }
            return
        }
        if rejectVisibleScope(at: url) || rejectVisibleScope(at: Self.redirectTarget(of: http)) { return }
        if let denial = accessDenial(status: http.statusCode) {
            visibleDocumentDenied = true
            cancelVisibleProbe()
            blockVisible(denial)
        } else if http.statusCode >= 400 {
            // Error pages can still reach didCommit and didFinish. Only a new navigation can recover.
            markVisibleLoadFailed()
        } else if (200...299).contains(http.statusCode) || http.statusCode == 304 {
            // Only a new successful dashboard response can be probed to confirm access again.
            visibleDocumentDenied = false
        }
    }

    /// A redirect header can identify the destination before either WebKit view commits that document.
    private static func redirectTarget(of response: HTTPURLResponse) -> URL? {
        guard [301, 302, 303, 307, 308].contains(response.statusCode),
              let location = response.value(forHTTPHeaderField: "Location"), let base = response.url else { return nil }
        return URL(string: location, relativeTo: base)?.absoluteURL
    }

    private func accessDenial(status: Int) -> PageResult? {
        switch status {
        case 401: return notice("signin", "Sign in to CodeRabbit.")
        case 403: return notice("scope", "The account cannot access this Personal Usage dashboard.")
        default: return nil
        }
    }

    /// Failed visible documents wait for Open before retrying and cannot publish a stale scope observation.
    private func markVisibleLoadFailed() {
        cancelVisibleProbe()
        visibleLoad = .failed
        needsInitialRead = true
    }

    private func failedNavigation(_ web: WKWebView, navigation: WKNavigation?, error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled {
            // Only the popup's current replacement can hand the earlier failure back to Open.
            if web !== source, web !== reader, let tracked = popupLoads.object(forKey: web),
               navigation === tracked.navigation { tracked.cancelReplacement() }
            return
        }
        // A failed provisional request can leave the web view reporting its previous URL.
        let failedURL = (ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
            ?? (ns.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap(URL.init(string:))
        if web === source {
            // WebKit may deliver the failure of an older load after its replacement has started.
            if navigation === visibleNavigation {
                if !rejectVisibleScope(at: failedURL) { rejectVisibleScope(at: web.url) }
                markVisibleLoadFailed()
            }
            return
        }
        guard web === reader else {
            let tracked = popupLoad(for: web)
            if navigation === tracked.navigation {
                tracked.fail(atProvider: (failedURL ?? web.url).map(Self.isSignInDestination) == true)
            }
            return
        }
        if let destination = Self.outsidePersonalView(failedURL) ?? Self.outsidePersonalView(web.url) {
            finishRedirect(destination)
            return
        }
        if ns.domain == NSURLErrorDomain {
            switch URLError.Code(rawValue: ns.code) {
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                finish(.failure(DashboardError.transport("Unable to reach CodeRabbit. Check your connection and refresh."))); return
            case .timedOut:
                finish(.failure(DashboardError.unavailable("The dashboard request timed out. Try again."))); return
            default: break
            }
        }
        finish(.failure(DashboardError.unavailable("The dashboard could not be loaded. Open Personal Usage to check.")))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failedNavigation(webView, navigation: navigation, error: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failedNavigation(webView, navigation: navigation, error: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === reader {
            finish(.failure(DashboardError.unavailable("The dashboard closed unexpectedly. Refresh to try again.")))
        } else if webView === source {
            markVisibleLoadFailed()
        } else {
            popupLoad(for: webView).fail(atProvider: webView.url.map(Self.isSignInDestination) == true)
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard webView === source || popups[ObjectIdentifier(webView)] != nil,
              navigationAction.targetFrame == nil else { return nil }
        let web = configure(WKWebView(frame: .zero, configuration: configuration))
        let window = makeWindow(web, title: "CodeRabbit Sign In")
        popups[ObjectIdentifier(web)] = window
        window.makeKeyAndOrderFront(nil)
        return web
    }

    func webViewDidClose(_ webView: WKWebView) {
        popups[ObjectIdentifier(webView)]?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === sourceWindow {
            visibleURLObservation = nil
            cancelVisibleProbe()
            visibleDocumentDenied = false
            visibleLoad = .ready
            visibleNavigation = nil
            source?.configuration.userContentController.removeScriptMessageHandler(forName: "usageScopeChanged", contentWorld: .defaultClient)
            source = nil; sourceWindow = nil; sourceBlock = nil
            Array(popups.values).forEach { $0.close() }
        } else if let web = window.contentView as? WKWebView {
            popups.removeValue(forKey: ObjectIdentifier(web))
        }
    }
}

/// WebKit retains its message handler, so this adapter holds a weak owner.
@MainActor
private final class ScopeSignal: NSObject, WKScriptMessageHandler {
    weak var owner: DashboardSession?
    init(owner: DashboardSession) { self.owner = owner }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame else { return }
        owner?.scheduleVisibleProbe()
    }
}
