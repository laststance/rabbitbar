import Foundation

/// Builds the muse.ai requests MyUsage sends and turns their responses into a card.
///
/// muse.ai has no usage API. Its settings dialog gets the numbers from a Next.js server action,
/// `fetchSubscriptionAction`, posted to the site's root with an id that changes with every deploy. This type
/// holds that wire format in one file: the request, the patterns that find the id in the site's script files,
/// and the reading of the answer. It holds no state; ``MuseSession`` sends the requests.
///
/// The patterns and the headers follow CodexBar's open-source provider (`museai.js`, MIT). They describe a
/// site that changes without notice, so every failure to find the action ends as the rule `muse_action`.
enum MuseUsage {
    /// Host of the Muse web app.
    static let host = "muse.ai"
    static let origin = "https://muse.ai"
    /// The host muse.ai redirects a signed-out visitor to.
    static let signInHostPrefix = "https://auth.muse.ai/"
    /// What Muse's transport may do: reads of the page and its script files, and the action's POST.
    static let rules = [URLSessionTransport.Rule(host: host, methods: ["GET", "POST"])]
    /// The `User-Agent` of a current desktop Chrome. muse.ai answers 403 to a server action that does not look
    /// like a same-origin browser request, so these requests do not carry MyUsage's own name.
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36"
    /// An action id that no build of muse.ai has.
    ///
    /// muse.ai checks the sign-in before it looks an action up: a visitor it does not know gets 401 for any id.
    /// A request with this id therefore shows whether a sign-in is accepted while the real id is not known yet.
    static let unknownAction = String(repeating: "0", count: 40)
    /// How many of the page's script files a discovery reads at most.
    static let pageChunkLimit = 96
    /// How many script files of the settings module a discovery reads at most.
    static let settingsChunkLimit = 32
    /// How many script files are fetched at a time.
    static let batchSize = 8
    /// The most script text one discovery collects before it gives up.
    static let discoveryByteLimit = 8 * 1024 * 1024
    /// The longest script file a discovery accepts; a longer one is skipped. One file may be as long as the
    /// whole search allows, so no file is refused that the search could still have used.
    static let chunkByteLimit = discoveryByteLimit

    /// The words of the Muse section.
    static let text = ProviderText(
        name: "Muse", logName: "muse", subtitle: "Weekly usage", button: "Connect Muse",
        invitation: "MyUsage can show your weekly Muse usage. It reads your muse.ai sign-in from Google Chrome when you press Connect Muse.",
        addHint: nil, signInTitle: "Sign In to Muse", signInURL: URL(string: "https://muse.ai")!,
        removeTitle: { _ in "Disconnect Muse" })

    // MARK: Results

    /// A validated reading of the subscription action's answer.
    struct Subscription: Equatable, Sendable {
        /// The used share of the weekly allowance, from 0 to 100.
        let percentUsed: Double
        /// When the allowance resets; `nil` when the answer names none or one that cannot be right.
        let resetsAt: Date?
        /// The plan's name without the product's, such as `Free`.
        let plan: String?
        /// The tokens left, as muse.ai words them for paid plans, such as `2.8B`.
        let tokensLeft: String?
        /// Tokens bought or earned on top of the plan; `nil` when there are none.
        var topUp: TopUp?
    }

    /// Tokens bought, or earned through referrals, on top of the plan. They do not reset with the week.
    struct TopUp: Equatable, Sendable {
        /// The row's name as muse.ai words it, such as `Additional tokens`.
        let label: String
        /// The used share of these tokens, from 0 to 100.
        let usedPercent: Double
        /// What is left of them, such as `600M left` or `$4.20 left`.
        let value: String
    }

    /// The single failure the decoder throws when the answer is not what MyUsage expects. It carries the rule
    /// only, never text from the answer.
    struct FormatError: Error, Equatable {
        let rule: ProviderRule
    }

    // MARK: Requests

    /// Builds the subscription request: the server action's POST, as the page itself sends it.
    ///
    /// - Parameters:
    ///   - action: The action id of the current deploy.
    ///   - cookie: The `Cookie` header value of the muse.ai sign-in.
    static func subscriptionRequest(action: String, cookie: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "\(origin)/")!)
        request.httpMethod = "POST"
        request.httpBody = Data(#"[{"includeAgreement":true}]"#.utf8)
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("text/x-component", forHTTPHeaderField: "Accept")
        request.setValue(action, forHTTPHeaderField: "Next-Action")
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
        request.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
        request.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
        request.setValue("text/plain;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// Builds the request for the signed-in page, whose HTML names the script files to search.
    static func pageRequest(cookie: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "\(origin)/")!)
        request.httpMethod = "GET"
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// Builds the request for one script file. Script files are public, so it carries no sign-in.
    ///
    /// - Parameter path: A path as ``chunkPaths(in:)`` returns it, such as `static/chunks/app.js`.
    static func chunkRequest(path: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "\(origin)/_next/\(path)")!)
        request.httpMethod = "GET"
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    // MARK: Replies

    /// Whether muse.ai treats the request as signed out: 401, 403, or a redirect to its sign-in host.
    ///
    /// A bot-challenge page is not a sign-out, although it is a 403 too.
    static func isSignedOut(_ reply: HTTPReply) -> Bool {
        guard !reply.isBotChallenge else { return false }
        return reply.status == 401 || reply.status == 403
            || (reply.header("Location") ?? "").hasPrefix(signInHostPrefix)
    }

    /// Whether the answer means that the action id belongs to an earlier deploy: 400, 404 or 409.
    static func isStale(_ reply: HTTPReply) -> Bool {
        !isSignedOut(reply) && !reply.isBotChallenge && [400, 404, 409].contains(reply.status)
    }

    // MARK: Finding the action

    /// The script files a text names, once each and in the order they appear.
    ///
    /// - Returns: Paths below `/_next/`, such as `static/immutable/chunks/0_r6bk9hmz9bl.js`.
    static func chunkPaths(in text: String) -> [String] {
        var seen: Set<String> = []
        return matches(of: #"static/(?:immutable/)?chunks/[\w~.-]+\.js"#, in: text, group: 0)
            .filter { seen.insert($0).inserted }
    }

    /// The number of the module whose import preloads the settings dialog's data.
    ///
    /// The page's scripts hold `….A(<module>).then(({preloadHatchSettingsData…`; the number is what the loader
    /// table is searched for.
    static func settingsModule(in text: String) -> String? {
        matches(of: #"\.A\((\d+)\)\.then\(\(\{[^}]*Settings"#, in: text, group: 1).first
    }

    /// The script files the loader table lists for one module.
    ///
    /// - Returns: The paths of that module's entry, or `nil` when the text holds no entry for the module.
    static func loaderPaths(for module: String, in text: String) -> [String]? {
        let entry = #"[,{\[]"# + NSRegularExpression.escapedPattern(for: module)
            + #",\w+=>\{\w+\.v\(\w+=>Promise\.all\(\[([^\]]*)"#
        return matches(of: entry, in: text, group: 1).first.map { chunkPaths(in: $0) }
    }

    /// The id of the subscription action, from the script file that creates its server reference.
    static func actionID(in text: String) -> String? {
        matches(of: #""([0-9a-f]{40,})",[^"]{0,200}"fetchSubscriptionAction""#, in: text, group: 1).first
    }

    private static func matches(of pattern: String, in text: String, group: Int) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return expression.matches(in: text, range: range).compactMap { match in
            Range(match.range(at: group), in: text).map { String(text[$0]) }
        }
    }

    // MARK: Reading the answer

    /// Reads the subscription from the action's answer.
    ///
    /// The answer is a list of rows of the form `<hex>:<json>`. The subscription is in the row whose JSON has
    /// `"success": true`.
    ///
    /// - Parameters:
    ///   - body: The body of the action's answer.
    ///   - now: The moment a reset time is judged against.
    /// - Throws: ``FormatError`` with `muse_response` when no such row carries a percentage.
    static func subscription(fromFlight body: Data, now: Date) throws -> Subscription {
        var found: [String: Any]?
        for line in String(decoding: body, as: UTF8.self).split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":"),
                  line[..<colon].allSatisfy({ $0.isHexDigit }), !line[..<colon].isEmpty,
                  let row = try? JSONSerialization.jsonObject(with: Data(line[line.index(after: colon)...].utf8)) as? [String: Any],
                  row["success"] as? Bool == true,
                  let subscription = row["subscription"] as? [String: Any] else { continue }
            found = subscription
        }
        guard let found, let usage = found["usage"] as? [String: Any],
              let percent = number(usage["percentUsed"]) else {
            throw FormatError(rule: .museResponse)
        }
        // A reset time outside this window cannot be a weekly reset, for example one given in milliseconds.
        var resetsAt: Date?
        if let seconds = number(usage["resetsAt"]) {
            let date = Date(timeIntervalSince1970: seconds)
            if date > now.addingTimeInterval(-86_400), date < now.addingTimeInterval(60 * 86_400) { resetsAt = date }
        }
        var plan = ClaudeConsole.text((found["tier"] as? [String: Any])?["name"])
        if let name = plan, name.hasPrefix("Muse ") { plan = String(name.dropFirst(5)) }
        if plan == nil, let label = ClaudeConsole.text(found["usageRowLabel"]) {
            plan = label.hasSuffix(" plan") ? String(label.dropLast(5)) : label
        }
        let tokensLeft = ClaudeConsole.text(found["usageRowValueLabel"]).flatMap(Self.tokensLeft)
        var topUp: TopUp?
        if let balance = number(found["topupBalance"]), let total = number(found["topupTotal"]), total > 0 {
            let words = ClaudeConsole.text(found["topupRowValueLabel"])
            // Without muse.ai's own words the balance is an amount in millionths of a dollar.
            let cents = Int(max(-9e15, min(9e15, (balance / 10_000).rounded())))
            let value = words.flatMap(Self.tokensLeft).map { "\($0) left" } ?? words
                ?? "\(Quota.money(minor: cents, exponent: 2, currency: "USD")) left"
            topUp = TopUp(label: ClaudeConsole.text(found["topupRowLabel"]) ?? "Additional tokens",
                          usedPercent: min(100, max(0, (total - balance) * 100 / total)), value: value)
        }
        return Subscription(percentUsed: min(100, max(0, percent)), resetsAt: resetsAt, plan: plan,
                            tokensLeft: tokensLeft, topUp: topUp)
    }

    /// The amount in a label such as `3% used (2.8B tokens left)`: `2.8B`.
    private static func tokensLeft(in label: String) -> String? {
        matches(of: #"\(([^()]+) tokens left\)"#, in: label, group: 1).first
    }

    /// Builds the Muse card: the weekly allowance, the tokens left when muse.ai names them, and the tokens
    /// bought on top of the plan when there are any.
    ///
    /// The section is already headed "Muse", so the card is titled with the plan, such as `Free plan`, and has
    /// no title while the plan is not known.
    static func card(_ subscription: Subscription, now: Date) -> QuotaCard {
        var lines: [QuotaLine] = [.meter(label: "Weekly", usedPercent: subscription.percentUsed,
                                         value: "\(Quota.percent(subscription.percentUsed)) used",
                                         ends: subscription.resetsAt, kind: .allowance)]
        if let tokensLeft = subscription.tokensLeft { lines.append(.amount(label: "Tokens left", value: tokensLeft)) }
        if let topUp = subscription.topUp {
            // These tokens are a credit, not an allowance: they have no reset and their bar does not warn.
            lines.append(.meter(label: topUp.label, usedPercent: topUp.usedPercent, value: topUp.value, ends: nil,
                                kind: .credit))
        }
        return QuotaCard(id: "muse", title: subscription.plan.map { "\($0) plan" } ?? "", badge: nil, lines: lines,
                         retrieved: now)
    }

    /// A JSON number, as a `Double`. Booleans and text are not.
    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }
}

// MARK: - Session

/// Owns the Muse sign-in: where it comes from, where it is kept, and the action id of muse.ai's current deploy.
///
/// It exists so that every rule about this sign-in sits behind ``QuotaSource``. A press of Connect Muse is the
/// only moment it looks in Chrome; it then keeps the sign-in in the Keychain and reads with it. When muse.ai
/// has deployed, the stored action id is refused, and the session finds the new one in the site's script files:
/// once per read, and after a failed search not again for six hours unless the owner asks.
actor MuseSession: QuotaSource {
    /// Name of the Keychain item that holds the sign-in.
    static let secretName = "muse"
    /// Preference keys: the last card with its problem, whether a sign-in is stored, the action id that last
    /// worked, and when a search for the action last failed.
    static let readingKey = "muse-reading-v1"
    static let connectedKey = "muse-connected-v1"
    static let actionKey = "muse-action-id-v1"
    static let discoveryFailedKey = "muse-discovery-failed-v1"
    /// The longest one request may take.
    static let requestLimit: TimeInterval = 20
    /// The longest a whole search for the action may take.
    static let discoveryLimit: TimeInterval = 60
    /// How long reads the owner did not ask for leave a failed search alone.
    static let discoveryWait: TimeInterval = 6 * 3600

    /// The last card and what kept it from being refreshed, as preferences hold them. No sign-in is in it.
    private struct StoredReading: Codable {
        var card: QuotaCard?
        var problem: QuotaProblem?
    }

    private let defaults: UserDefaults
    private let secrets: SecretStore
    private let cookies: SiteCookieStore
    private let transport: HTTPTransport
    private let clock: @Sendable () -> Date
    /// End of a 429 wait. Reads the owner did not ask for wait until then.
    private var retryAfter: Date?

    /// - Parameters:
    ///   - defaults: Preferences holding the last card, the action id and the marks.
    ///   - secrets: Where the sign-in is kept.
    ///   - cookies: Chrome's cookie store, read only inside a press.
    ///   - transport: The connection to muse.ai.
    ///   - clock: The current time, for limits and waits; tests pin it.
    init(defaults: UserDefaults, secrets: SecretStore, cookies: SiteCookieStore, transport: HTTPTransport,
         clock: @escaping @Sendable () -> Date = { Date() }) {
        self.defaults = defaults
        self.secrets = secrets
        self.cookies = cookies
        self.transport = transport
        self.clock = clock
    }

    // MARK: QuotaSource

    func snapshot() async -> ProviderSnapshot { current() }

    func connect(now: Date) async -> ProviderOutcome {
        let sessions: [SiteCookieSession]
        do {
            sessions = try cookies.sessions(host: MuseUsage.host, required: nil, only: nil, interactive: true, now: now)
        } catch ChromeStoreError.permissionNeeded {
            return ended(.permissionNeeded)
        } catch ChromeStoreError.dataBlocked {
            return ended(.chromeDataBlocked)
        } catch {
            return ended(.unexpected(code: storeErrorCode(error)))
        }
        // Each profile's sign-in is tried in turn; a signed-out one does not hide a working one.
        for session in sessions {
            guard let cookie = session.header(now: clock()) else { continue }
            switch await read(cookie: cookie, mayDiscover: true) {
            case .signedOut:
                continue
            case .problem(let problem):
                return ended(.problem(problem))
            case .subscription(let subscription):
                // The record is written first and the sign-in second, so no sign-in is kept that nothing shows.
                store(StoredReading(card: MuseUsage.card(subscription, now: clock()), problem: nil))
                defaults.set(true, forKey: Self.connectedKey)
                do {
                    try secrets.save(try JSONEncoder().encode(session), account: Self.secretName,
                                     label: "MyUsage Muse session")
                } catch {
                    forget()
                    return ended(.unexpected(code: storeErrorCode(error)))
                }
                retryAfter = nil
                return ended(.connected)
            }
        }
        return ended(.noSignIn)
    }

    func refresh(_ trigger: ReadTrigger, now: Date) async -> ProviderOutcome {
        guard defaults.bool(forKey: Self.connectedKey) else { return ProviderOutcome(snapshot: current()) }
        // A 429 holds back every read the owner did not ask for.
        if let retryAfter, clock() < retryAfter, trigger != .refresh {
            return finished(.unavailable(status: "429"))
        }
        let stored: Data?
        do { stored = try secrets.load(Self.secretName) }
        catch { return finished(.unexpected(code: storeErrorCode(error))) }
        // An item that is gone, cannot be understood or holds only expired cookies is a sign-in that ended.
        guard let stored, let session = try? JSONDecoder().decode(SiteCookieSession.self, from: stored),
              let cookie = session.header(now: clock()) else { return finished(.signInEnded) }
        // After a failed search the schedule and the popover wait; Refresh always may search.
        var mayDiscover = trigger == .refresh
        if !mayDiscover {
            let failed = defaults.object(forKey: Self.discoveryFailedKey) as? Date
            mayDiscover = failed.map { clock().timeIntervalSince($0) >= Self.discoveryWait } ?? true
        }
        let outcome = await read(cookie: cookie, mayDiscover: mayDiscover)
        // Disconnect may have run while the request was on the way; then its result is dropped.
        guard defaults.bool(forKey: Self.connectedKey) else { return ProviderOutcome(snapshot: current()) }
        switch outcome {
        case .subscription(let subscription):
            store(StoredReading(card: MuseUsage.card(subscription, now: clock()), problem: nil))
            return ProviderOutcome(snapshot: current(), events: [ProviderEvent(account: nil, code: .ready, detail: nil)])
        case .signedOut:
            return finished(.signInEnded)
        case .problem(let problem):
            return finished(problem)
        }
    }

    func remove(_ id: String) async -> ProviderSnapshot {
        forget()
        return current()
    }

    // MARK: One read

    private enum Reading {
        case subscription(MuseUsage.Subscription)
        case signedOut
        case problem(QuotaProblem)
    }

    /// Asks for the subscription with the stored action id, and finds the action again when that id is stale.
    ///
    /// - Parameters:
    ///   - cookie: The `Cookie` header of the sign-in.
    ///   - mayDiscover: Whether a search for the action may run when the stored id is refused or missing.
    private func read(cookie: String, mayDiscover: Bool) async -> Reading {
        let cannotSearch = Reading.problem(.formatChanged(rule: ProviderRule.museAction.rawValue))
        if let action = defaults.string(forKey: Self.actionKey) {
            switch await ask(action: action, cookie: cookie) {
            case .stale: break
            case .settled(let reading): return reading
            }
            guard mayDiscover else { return cannotSearch }
        } else {
            guard mayDiscover else { return cannotSearch }
            // No id is known yet. A visitor muse.ai does not know gets its public page with status 200, in which
            // a search finds nothing and would end as "changed its data". So the sign-in is checked first, with
            // an id no build has: only a sign-in muse.ai accepts gets past the 401.
            switch await ask(action: MuseUsage.unknownAction, cookie: cookie) {
            case .settled(.signedOut):
                return .signedOut
            case .settled(.problem(.offline)):
                return .problem(.offline)
            case .settled(.problem(.unavailable(let status))) where status == "challenge" || status == "429":
                return .problem(.unavailable(status: status))
            default:
                // Refused as unknown, as expected, or answered in any other way: the search decides.
                break
            }
        }
        defaults.removeObject(forKey: Self.actionKey)
        let action: String
        switch await discover(cookie: cookie) {
        case .signedOut: return .signedOut
        case .problem(let problem):
            if case .formatChanged = problem { defaults.set(clock(), forKey: Self.discoveryFailedKey) }
            return .problem(problem)
        case .action(let found): action = found
        }
        switch await ask(action: action, cookie: cookie) {
        case .stale:
            // The action that was just found is refused as well: the site changed more than its id.
            defaults.set(clock(), forKey: Self.discoveryFailedKey)
            return .problem(.formatChanged(rule: ProviderRule.museAction.rawValue))
        case .settled(let reading):
            // The id is kept only once a subscription came back with it.
            if case .subscription = reading {
                defaults.set(action, forKey: Self.actionKey)
                defaults.removeObject(forKey: Self.discoveryFailedKey)
            }
            return reading
        }
    }

    private enum Asked {
        /// The action id belongs to an earlier deploy.
        case stale
        case settled(Reading)
    }

    /// Sends the subscription request with one action id and sorts its reply.
    private func ask(action: String, cookie: String) async -> Asked {
        let reply: HTTPReply
        do { reply = try await transport.send(MuseUsage.subscriptionRequest(action: action, cookie: cookie),
                                              timeout: Self.requestLimit) }
        catch { return .settled(.problem(.offline)) }
        if reply.isBotChallenge { return .settled(.problem(.unavailable(status: "challenge"))) }
        if MuseUsage.isSignedOut(reply) { return .settled(.signedOut) }
        if MuseUsage.isStale(reply) { return .stale }
        switch reply.status {
        case 200:
            do { return .settled(.subscription(try MuseUsage.subscription(fromFlight: reply.body, now: clock()))) }
            catch { return .settled(.problem(.formatChanged(rule: ProviderRule.museResponse.rawValue))) }
        case 429:
            retryAfter = CodeRabbitSession.retryDate(reply.header("Retry-After"), now: clock())
            return .settled(.problem(.unavailable(status: "429")))
        default:
            return .settled(.problem(.unavailable(status: "\(reply.status)")))
        }
    }

    // MARK: Finding the action

    private enum Discovery {
        case action(String)
        case signedOut
        case problem(QuotaProblem)
    }

    /// Finds the action id of muse.ai's current deploy in the site's script files.
    ///
    /// ```
    /// GET / (signed in) ──▶ the page's script files, 8 at a time
    ///        ──▶ the settings module's number ──▶ its entry in the loader table
    ///        ──▶ that entry's script files ──▶ the id beside "fetchSubscriptionAction"
    /// ```
    private func discover(cookie: String) async -> Discovery {
        let failed = Discovery.problem(.formatChanged(rule: ProviderRule.museAction.rawValue))
        let deadline = clock().addingTimeInterval(Self.discoveryLimit)
        let page: HTTPReply
        do { page = try await transport.send(MuseUsage.pageRequest(cookie: cookie), timeout: Self.requestLimit) }
        catch { return .problem(.offline) }
        if page.isBotChallenge { return .problem(.unavailable(status: "challenge")) }
        if MuseUsage.isSignedOut(page) { return .signedOut }
        guard page.status == 200 else { return .problem(.unavailable(status: "\(page.status)")) }

        let paths = Array(MuseUsage.chunkPaths(in: String(decoding: page.body, as: UTF8.self)).prefix(MuseUsage.pageChunkLimit))
        var text = ""
        for start in stride(from: 0, to: paths.count, by: MuseUsage.batchSize) {
            guard clock() < deadline else { return .problem(.offline) }
            text += "\n" + (await chunks(Array(paths[start..<min(start + MuseUsage.batchSize, paths.count)]))).joined(separator: "\n")
            // The loader entry may arrive in a later batch than the module's number.
            guard let module = MuseUsage.settingsModule(in: text),
                  let loader = MuseUsage.loaderPaths(for: module, in: text) else {
                // More text than any build's page scripts hold means the search has gone wrong.
                guard text.utf8.count <= MuseUsage.discoveryByteLimit else { return failed }
                continue
            }
            let settings = Array(loader.prefix(MuseUsage.settingsChunkLimit))
            for begin in stride(from: 0, to: settings.count, by: MuseUsage.batchSize) {
                guard clock() < deadline else { return .problem(.offline) }
                for body in await chunks(Array(settings[begin..<min(begin + MuseUsage.batchSize, settings.count)])) {
                    if let action = MuseUsage.actionID(in: body) { return .action(action) }
                }
            }
            break
        }
        return failed
    }

    /// Fetches script files together, without the sign-in. A file that fails or is too long counts as empty.
    private func chunks(_ paths: [String]) async -> [String] {
        await withTaskGroup(of: (Int, String).self) { group in
            for (index, path) in paths.enumerated() {
                group.addTask { [transport] in
                    let reply = try? await transport.send(MuseUsage.chunkRequest(path: path), timeout: Self.requestLimit,
                                                          maxBytes: MuseUsage.chunkByteLimit)
                    guard let reply, reply.status == 200 else { return (index, "") }
                    return (index, String(decoding: reply.body, as: UTF8.self))
                }
            }
            var bodies = Array(repeating: "", count: paths.count)
            for await (index, body) in group { bodies[index] = body }
            return bodies
        }
    }

    // MARK: What is kept

    private func store(_ reading: StoredReading) {
        if let data = try? JSONEncoder().encode(reading) { defaults.set(data, forKey: Self.readingKey) }
    }

    private func reading() -> StoredReading {
        guard let data = defaults.data(forKey: Self.readingKey),
              let reading = try? JSONDecoder().decode(StoredReading.self, from: data) else { return StoredReading() }
        return reading
    }

    /// Forgets the sign-in and the reading. The action id stays: it is a fact about muse.ai, not about the owner.
    private func forget() {
        try? secrets.delete(Self.secretName)
        defaults.removeObject(forKey: Self.readingKey)
        defaults.removeObject(forKey: Self.connectedKey)
        retryAfter = nil
    }

    private func current() -> ProviderSnapshot {
        guard defaults.bool(forKey: Self.connectedKey) else { return ProviderSnapshot() }
        let reading = reading()
        var problems: [String: QuotaProblem] = [:]
        if let card = reading.card, let problem = reading.problem { problems[card.id] = problem }
        return ProviderSnapshot(cards: reading.card.map { [$0] } ?? [], problems: problems, connected: true)
    }

    /// A press that ended: its result, the state to show and its log event.
    private func ended(_ result: ConnectResult) -> ProviderOutcome {
        ProviderOutcome(snapshot: current(), events: [result.event], result: result)
    }

    /// A refresh that could not read: the card keeps its last reading and gets this problem.
    private func finished(_ problem: QuotaProblem) -> ProviderOutcome {
        var reading = reading()
        reading.problem = problem
        store(reading)
        return ProviderOutcome(snapshot: current(),
                               events: [ProviderEvent(account: nil, code: problem.logCode, detail: problem.logDetail)])
    }
}
