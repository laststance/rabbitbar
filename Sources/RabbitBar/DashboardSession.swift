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
    private var source: WKWebView?
    private var sourceWindow: NSWindow?
    private var popups: [ObjectIdentifier: NSWindow] = [:]
    private var visibleURLObservation: NSKeyValueObservation?
    private var sourceRevision = 0
    private var sourceProbe: Task<Void, Never>?
    private var scopeChangedDuringProbe = false
    private var resumePersonalView = false
    private var needsInitialRead = true
    private var confirmedIdentity: [String]?
    private var sourceBlock: PageResult?
    private var visibleDocumentDenied = false
    private enum VisibleLoad { case ready, failed, recovering }
    private var visibleLoad = VisibleLoad.ready
    private var visibleNavigation: WKNavigation?

    private var reader: WKWebView?
    private var pending: CheckedContinuation<PageResult, Error>?
    private var readID: UUID?
    private var extraction: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var pendingDocument = PendingDocumentReading()

    init(newWebView: @escaping @MainActor (WKWebViewConfiguration) -> WKWebView = {
        WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 850), configuration: $0)
    }) {
        self.newWebView = newWebView
        super.init()
    }

    /// Holds the current document's last observation while the reader waits for a second panel.
    struct PendingDocumentReading {
        private var latest: (url: URL, value: PageResult)?

        mutating func observe(_ value: PageResult, at url: URL) {
            latest = (url, value)
        }

        /// A new verification may be suspended when the deadline fires. Keep an explicit scope denial.
        mutating func beginVerification() {
            if latest?.value.state == "ready" { latest = nil }
        }

        mutating func discard() { latest = nil }

        /// A deadline may return one panel only while the document and verified owner still match.
        func result(at url: URL?, confirmedIdentity: [String]?) -> PageResult? {
            guard let latest, latest.url == url else { return nil }
            let value = latest.value
            if value.state == "scope" { return value }
            guard value.state == "ready", let account = value.account, !account.isEmpty,
                  let org = value.organization, org.lowercased() == "laststance",
                  confirmedIdentity == [account, org],
                  value.rate?.isValid == true || value.activity?.isValid == true else { return nil }
            return value
        }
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
        let providerWindow = popups.values.first(where: \.isVisible)
        if sourceWindow == nil {
            let web = makeWebView()
            attachVisibleSource(web)
            sourceWindow = makeWindow(web, title: "CodeRabbit · Personal Usage")
            resumePersonalView = true
            visibleNavigation = web.load(URLRequest(url: Self.dashboard))
        } else if providerWindow == nil {
            prepareExistingWindowForOpen()
        }
        NSApp.activate(ignoringOtherApps: true)
        (providerWindow ?? sourceWindow)?.makeKeyAndOrderFront(nil)
        return .opened
    }

    /// Attach the DOM and URL observers as soon as the App Window creates its browsing view.
    func attachVisibleSource(_ web: WKWebView) {
        web.configuration.userContentController.add(
            ScopeSignal(owner: self), contentWorld: .defaultClient, name: "usageScopeChanged"
        )
        source = web
        visibleURLObservation = web.observe(\.url, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.visibleLocationChanged() }
        }
    }

    /// A healthy dashboard or provider sign-in page only needs to regain focus on Open.
    func prepareExistingWindowForOpen() {
        guard let web = source else { return }
        switch visibleLoad {
        case .ready:
            guard let url = web.url, Self.isApp(url), !Self.isLogin(url),
                  !Self.isDashboard(url) || sourceBlock != nil else { return }
        case .failed:
            // An offline first navigation has no URL, and an HTTP error can retain the exact dashboard URL.
            visibleLoad = .recovering
        case .recovering:
            // Leave an in-progress recovery, including a provider redirect, in its current window.
            guard !web.isLoading else { return }
        }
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
                deadline = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    guard !Task.isCancelled, let self, readID == id else { return }
                    finishWaiting(in: web, message: "The dashboard did not finish loading. Open Personal Usage or refresh.")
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

    private static func isLogin(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        return !isApp(url) || path.isEmpty || path == "/" || path.contains("login")
            || path.contains("sign-in") || path.contains("signin") || path.hasPrefix("/auth")
    }

    /// Recognizes only CodeRabbit sign-in and the GitHub sign-in destinations supported by RabbitBar.
    private static func isSignInDestination(_ url: URL) -> Bool {
        let first = url.pathComponents.dropFirst().first?.lowercased()
        if isApp(url) {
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
        reader = nil
        readID = nil
        pendingDocument.discard()
        web?.navigationDelegate = nil
        web?.stopLoading()
        pending.resume(with: result)
    }

    /// Both polling and the wall-clock limit use the most recent verified reading for this navigation.
    private func finishWaiting(in web: WKWebView, message: String) {
        if let value = sourceBlock ?? pendingDocument.result(at: web.url, confirmedIdentity: confirmedIdentity) {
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
        pendingDocument.discard()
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
                guard let location = web.url else { pendingDocument.discard(); return }
                if !Self.isDashboard(location) { finishRedirect(location); return }
                pendingDocument.beginVerification()
                do {
                    let value = try await snapshot(web, scopeOnly: false)
                    guard !Task.isCancelled, reader === web else { return }
                    if let sourceBlock { finish(.success(sourceBlock)); return }
                    switch value.state {
                    case "ready":
                        guard let account = value.account, let org = value.organization else {
                            finish(.success(notice("scope", "The dashboard identity is unclear."))); return
                        }
                        if let confirmedIdentity, source != nil, confirmedIdentity != [account, org] {
                            blockVisible(notice("scope", "Confirm the account in Personal Usage."))
                            return
                        }
                        confirmedIdentity = [account, org]
                        needsInitialRead = false
                        if value.rate != nil && value.activity != nil || attempt >= 7 {
                            finish(.success(value)); return
                        }
                    case "signin":
                        needsInitialRead = true
                        finish(.success(value)); return
                    case "scope", "unavailable":
                        if attempt >= 7 { finish(.success(value)); return }
                    default: break
                    }
                    pendingDocument.observe(value, at: location)
                } catch {
                    guard !Task.isCancelled, reader === web else { return }
                    if !web.isLoading, attempt >= 7 {
                        finish(.failure(DashboardError.unavailable("The dashboard data could not be read. Open Personal Usage."))); return
                    }
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
            guard !Task.isCancelled, reader === web else { return }
            finishWaiting(in: web, message: "Personal Usage did not provide a verified reading.")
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

    private func visibleLocationChanged() {
        guard visibleLoad != .failed, let web = source, let url = web.url else { return }
        cancelVisibleProbe()
        sourceWindow?.title = "CodeRabbit · " + (url.host ?? "Personal Usage")
        if Self.isDashboard(url) {
            installVisibleObserver(web)
            scheduleVisibleProbe()
        } else if resumePersonalView, Self.isApp(url), url.path.hasPrefix("/dashboard") {
            // Some providers land on the dashboard home. Retry Personal Usage once per sign-in or explicit request.
            resumePersonalView = false
            visibleNavigation = web.load(URLRequest(url: Self.dashboard))
        } else {
            let login = Self.isLogin(url)
            if login { resumePersonalView = true }
            blockVisible(notice(login ? "signin" : "scope", login ? "Sign in to CodeRabbit." : "Return to your Personal Usage dashboard."))
        }
    }

    private func cancelVisibleProbe() {
        sourceRevision += 1
        sourceProbe?.cancel()
        sourceProbe = nil
        scopeChangedDuringProbe = false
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

    fileprivate func scheduleVisibleProbe() {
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
            pendingDocument.discard()
        } else if webView === source {
            cancelVisibleProbe()
            visibleNavigation = navigation
            if visibleLoad == .failed { visibleLoad = .recovering }
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // A newly committed recovery document can produce fresh scope observations again.
        if webView === source, navigation === visibleNavigation, visibleLoad == .recovering { visibleLoad = .ready }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === reader { beginExtraction(webView) }
        else if webView === source { visibleLocationChanged() }
        else { webView.window?.title = "CodeRabbit Sign In · " + (webView.url?.host ?? "") }
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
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
        guard webView === reader, isMainFrame else { decisionHandler(.allow); return }
        let http = response as? HTTPURLResponse
        var destination = Self.outsidePersonalView(response.url)
        // WebKit may expose Location before the redirect target has a committed document or a network connection.
        if destination == nil, let http, [301, 302, 303, 307, 308].contains(http.statusCode),
           let location = http.value(forHTTPHeaderField: "Location"), let url = http.url {
            destination = Self.outsidePersonalView(URL(string: location, relativeTo: url)?.absoluteURL)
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
            if http.statusCode >= 500, Self.isSignInDestination(url) { markVisibleLoadFailed() }
            return
        }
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
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return }
        if web === source {
            // WebKit may deliver the failure of an older load after its replacement has started.
            if navigation === visibleNavigation { markVisibleLoadFailed() }
            return
        }
        guard web === reader else { return }
        // A failed redirect can leave web.url pointing to the original dashboard. The URL error identifies its destination.
        let failedURL = (ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
            ?? (ns.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap(URL.init(string:))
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
