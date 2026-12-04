import Foundation

/// Builds the request MyUsage sends to Antigravity's own language server and turns its reply into cards.
///
/// Antigravity's Settings page shows two limits for each group of models. The page asks the language server of the
/// Antigravity app on this Mac, so MyUsage asks the same one: no website, no Chrome, no Keychain. The server's port
/// and token change at every start of Antigravity and sit in a `hub_*.json` file. This type holds that wire format
/// in one place and no state; ``AntigravityQuota`` sends the request.
///
/// The reply is protobuf JSON, in which a field that equals its default is left out. A missing `remainingFraction`
/// therefore means 0 (fully used), and a missing `resetTime` means no countdown.
enum AntigravityUsage {
    /// The only host this provider reaches.
    static let host = "127.0.0.1"
    /// The call Antigravity's Settings page makes for its limits.
    static let quotaPath = "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary"
    /// What Antigravity's transport may do: one `POST` to the loopback address, in plain `http`, which no other
    /// provider's transport may use.
    static let rules = [URLSessionTransport.Rule(host: host, methods: ["POST"], allowsLoopbackHTTP: true)]
    /// The status of a read that found no running Antigravity.
    static let notRunning = "not_running"
    /// The longest reply MyUsage accepts; the real one is under 2 KB.
    static let replyByteLimit = 1024 * 1024

    /// The words of the Antigravity section.
    static let text = ProviderText(
        name: "Antigravity", logName: "antigravity", subtitle: "Usage limits", button: "Connect Antigravity",
        invitation: "MyUsage can show your Antigravity limits. It asks the Antigravity app on this Mac when you press Connect Antigravity.",
        addHint: nil, signInTitle: "Open Antigravity", signInURL: URL(string: "https://antigravity.google")!,
        removeTitle: { _ in "Disconnect Antigravity" },
        removalFailed: "MyUsage couldn’t forget Antigravity. Choose Disconnect Antigravity again.",
        accent: .green, removesWholeProvider: true)

    /// The two limits a group of models has.
    enum Window: String, CaseIterable, Sendable {
        case weekly
        case fiveHour = "5h"

        /// The row's label.
        var label: String { self == .weekly ? "Weekly" : "5-hour" }
    }

    /// One limit of one group.
    struct Bucket: Equatable, Sendable {
        let window: Window
        /// The share that is left, 0 to 1.
        let remaining: Double
        /// When the limit resets; `nil` when Antigravity names no time.
        let resets: Date?
    }

    /// A group of models that share one weekly limit and one five-hour limit.
    struct Group: Equatable, Sendable {
        /// The card's id after `antigravity:`: the bucket ids' prefix, such as `gemini`, or a slug of the name.
        let id: String
        let name: String
        /// Weekly first, then five-hour.
        let buckets: [Bucket]
    }

    /// The local language server that answers: its process, its plain-`http` port and its token.
    ///
    /// The token never leaves memory except in the request's header, so the description leaves it out.
    struct Hub: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let pid: Int32
        let httpPort: Int
        let csrfToken: String
        var description: String { "Hub(pid: \(pid), httpPort: \(httpPort))" }
        var debugDescription: String { description }
    }

    // MARK: Hub file

    /// Reads the content of a `hub_<port>.json` file.
    ///
    /// - Returns: The hub, or `nil` when the pid, the port or the token is missing or not of the expected form. The
    ///   token is checked to hold only the characters of a header value, so it cannot add a header line.
    static func hub(from data: Data) -> Hub? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let pid = integer(object["pid"]), (2...Int(Int32.max)).contains(pid),
              let port = integer(object["httpPort"]), (1...65_535).contains(port),
              let token = object["csrfToken"] as? String,
              token.range(of: #"^[A-Za-z0-9._-]{8,128}$"#, options: .regularExpression) != nil else { return nil }
        return Hub(pid: Int32(pid), httpPort: port, csrfToken: token)
    }

    // MARK: Request

    /// The request Antigravity's Settings page sends: an empty JSON object, posted with the hub's token.
    static func request(hub: Hub) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://\(host):\(hub.httpPort)\(quotaPath)")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(hub.csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        return request
    }

    // MARK: Reply

    /// Reads the reply's groups.
    ///
    /// A window other than `weekly` and `5h` is skipped, and so is a group with no usable limit.
    ///
    /// - Returns: The groups, or `nil` when the reply has no usable group.
    static func groups(from body: Data) -> [Group]? {
        guard let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let response = root["response"] as? [String: Any],
              let list = response["groups"] as? [[String: Any]] else { return nil }
        var seen: [String: Int] = [:]
        let groups = list.compactMap(group(from:)).map { group -> Group in
            // Two groups with one id would draw one card twice, so the later one gets a number.
            seen[group.id, default: 0] += 1
            let count = seen[group.id] ?? 1
            return count == 1 ? group : Group(id: "\(group.id)-\(count)", name: group.name, buckets: group.buckets)
        }
        return groups.isEmpty ? nil : groups
    }

    private static func group(from object: [String: Any]) -> Group? {
        guard let name = (object["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty, let list = object["buckets"] as? [[String: Any]] else { return nil }
        var buckets: [Bucket] = []
        for item in list {
            guard let window = (item["window"] as? String).flatMap(Window.init(rawValue:)),
                  !buckets.contains(where: { $0.window == window }) else { continue }
            let remaining: Double
            if let raw = item["remainingFraction"] {
                // A share that is present and is not a number is not a reading.
                guard let value = number(raw) else { continue }
                remaining = min(1, max(0, value))
            } else {
                // The field equals its default, 0: this limit is used up.
                remaining = 0
            }
            buckets.append(Bucket(window: window, remaining: remaining,
                                  resets: (item["resetTime"] as? String).flatMap(Quota.timestamp)))
        }
        guard !buckets.isEmpty else { return nil }
        buckets.sort { Window.allCases.firstIndex(of: $0.window)! < Window.allCases.firstIndex(of: $1.window)! }
        let prefix = list.lazy.compactMap { ($0["bucketId"] as? String)?.split(separator: "-").first.map(String.init) }.first
        let id = prefix.flatMap { $0.range(of: #"^[a-z0-9]+$"#, options: .regularExpression) != nil ? $0 : nil } ?? slug(name)
        return Group(id: id, name: name, buckets: buckets)
    }

    /// Builds the card of one group: a row for each limit, with the share that is left and the time until it resets.
    ///
    /// - Parameters:
    ///   - group: One group of models.
    ///   - now: When this reading was taken.
    static func card(_ group: Group, now: Date) -> QuotaCard {
        let lines = group.buckets.map { bucket in
            QuotaLine.meter(label: bucket.window.label, usedPercent: (1 - bucket.remaining) * 100,
                            value: "\(Quota.percent(bucket.remaining * 100)) left", ends: bucket.resets, kind: .allowance)
        }
        return QuotaCard(id: "antigravity:\(group.id)", title: group.name, badge: nil, lines: lines, retrieved: now)
    }

    /// The sentence under a card, or beside the button after a press, for the problems whose generic words would be
    /// wrong for Antigravity: it has no Chrome sign-in and no network. Other problems use the generic sentence.
    ///
    /// - Parameter pressed: Whether the sentence follows a press of the button, which is then the way to try again.
    static func caption(for problem: QuotaProblem, button: String, pressed: Bool) -> String? {
        let retry = pressed ? "press \(button) again" : "press Refresh"
        switch problem {
        case .signInEnded:
            return "Sign in to Antigravity, then press \(button)."
        case .unavailable(let status) where status == notRunning:
            return "Antigravity isn’t open. Open Antigravity, then \(retry)."
        case .offline:
            return "Couldn’t reach Antigravity. Open Antigravity, then \(retry)."
        default:
            return nil
        }
    }

    private static func slug(_ name: String) -> String {
        let text = name.lowercased().replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "group" : trimmed
    }

    /// A JSON number, as a `Double`. Booleans and text are not.
    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    /// A JSON whole number.
    private static func integer(_ value: Any?) -> Int? {
        guard let double = number(value), double == double.rounded(), abs(double) < 1e12 else { return nil }
        return Int(double)
    }
}

// MARK: - Hub files

/// Where ``AntigravityQuota`` finds the running language servers.
protocol AntigravityHubSource: Sendable {
    /// The servers that run now, the newest first.
    func hubs() -> [AntigravityUsage.Hub]
}

/// The installed app's source: the `hub_*.json` files in `~/.gemini/antigravity/daemon`.
///
/// The files' names and ports change at every start of Antigravity, and a file stays behind when Antigravity quits
/// without cleaning up, so a file counts only while its process is alive.
struct AntigravityHubFolder: AntigravityHubSource {
    let folder: URL
    let isAlive: @Sendable (Int32) -> Bool

    /// - Parameters:
    ///   - folder: Antigravity's daemon folder.
    ///   - isAlive: Whether a process exists; tests pass their own.
    init(folder: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".gemini/antigravity/daemon"),
         isAlive: @escaping @Sendable (Int32) -> Bool = AntigravityHubFolder.processIsAlive) {
        self.folder = folder
        self.isAlive = isAlive
    }

    /// Whether a process with this id exists. A process of another user answers "not permitted", which is alive too.
    static func processIsAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    func hubs() -> [AntigravityUsage.Hub] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return [] }
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let candidates = files
            .filter { $0.lastPathComponent.hasPrefix("hub_") && $0.pathExtension == "json" }
            .map { file in (file: file, values: try? file.resourceValues(forKeys: keys)) }
            .sorted { ($0.values?.contentModificationDate ?? .distantPast) > ($1.values?.contentModificationDate ?? .distantPast) }
        var found: [AntigravityUsage.Hub] = []
        for candidate in candidates {
            // A hub file is a few hundred bytes; a longer file is not one.
            guard let size = candidate.values?.fileSize, size <= 4096,
                  let data = try? Data(contentsOf: candidate.file),
                  let hub = AntigravityUsage.hub(from: data), isAlive(hub.pid) else { continue }
            found.append(hub)
        }
        return found
    }
}

/// The source of a development run, which must not read the real hub file.
struct EmptyAntigravityHubSource: AntigravityHubSource {
    func hubs() -> [AntigravityUsage.Hub] { [] }
}

// MARK: - Source

/// Reads Antigravity's limits and keeps the last reading.
///
/// It exists so that ``ProviderModel`` treats Antigravity like the other providers. It has no sign-in to keep: each
/// read takes the token from the hub file again and sends it to the loopback address only. The press of
/// Connect Antigravity is the same read, and marks Antigravity as connected so that later reads may run by themselves.
actor AntigravityQuota: QuotaSource {
    /// Preference keys: whether Connect Antigravity worked once, and the last cards with their problem.
    static let connectedKey = "antigravity-connected-v1"
    static let readingKey = "antigravity-reading-v1"
    /// The longest one request may take; the server is on this Mac.
    static let requestLimit: TimeInterval = 10

    private struct StoredReading: Codable, Equatable {
        var cards: [QuotaCard] = []
        var problem: QuotaProblem?
    }

    private enum Read {
        case groups([AntigravityUsage.Group])
        case problem(QuotaProblem)
    }

    private let defaults: UserDefaults
    private let hubs: AntigravityHubSource
    private let transport: HTTPTransport
    /// Counts the Disconnects. A read that began before one drops its result.
    private var generation = 0

    /// - Parameters:
    ///   - defaults: Preferences holding the mark and the last cards.
    ///   - hubs: Where the running language servers are listed.
    ///   - transport: The connection to the loopback address.
    init(defaults: UserDefaults, hubs: AntigravityHubSource, transport: HTTPTransport) {
        self.defaults = defaults
        self.hubs = hubs
        self.transport = transport
    }

    func snapshot() async -> ProviderSnapshot { current() }

    func connect(now: Date) async -> ProviderOutcome {
        let started = generation
        let reading = await read()
        guard generation == started else { return ProviderOutcome(snapshot: current()) }
        switch reading {
        case .groups(let groups):
            defaults.set(true, forKey: Self.connectedKey)
            save(StoredReading(cards: groups.map { AntigravityUsage.card($0, now: now) }, problem: nil))
            return ProviderOutcome(snapshot: current(), events: [ProviderEvent(account: nil, code: .ready, detail: nil)],
                                   result: .connected)
        case .problem(let problem):
            let result = ConnectResult.problem(problem)
            return ProviderOutcome(snapshot: current(), events: [result.event], result: result)
        }
    }

    func refresh(_ trigger: ReadTrigger, now: Date) async -> ProviderOutcome {
        guard defaults.bool(forKey: Self.connectedKey) else { return ProviderOutcome(snapshot: current()) }
        let started = generation
        let reading = await read()
        guard generation == started else { return ProviderOutcome(snapshot: current()) }
        var stored = storedReading()
        let event: ProviderEvent
        switch reading {
        case .groups(let groups):
            stored = StoredReading(cards: groups.map { AntigravityUsage.card($0, now: now) }, problem: nil)
            event = ProviderEvent(account: nil, code: .ready, detail: nil)
        case .problem(let problem):
            // The cards keep their last reading and are drawn dimmed.
            stored.problem = problem
            event = ProviderEvent(account: nil, code: problem.logCode, detail: problem.logDetail)
        }
        save(stored)
        return ProviderOutcome(snapshot: current(), events: [event])
    }

    /// Forgets the saved numbers. Every id, the provider's own included, forgets all of them.
    func remove(_ id: String) async -> RemovalOutcome {
        // A read that is on its way drops its result.
        generation += 1
        defaults.removeObject(forKey: Self.connectedKey)
        defaults.removeObject(forKey: Self.readingKey)
        return RemovalOutcome(snapshot: current())
    }

    // MARK: Reading

    /// Asks each running server in turn, the newest first, and takes the first answer that holds groups.
    private func read() async -> Read {
        let candidates = hubs.hubs()
        guard !candidates.isEmpty else { return .problem(.unavailable(status: AntigravityUsage.notRunning)) }
        var firstProblem: QuotaProblem?
        for hub in candidates {
            switch await ask(hub) {
            case .groups(let groups): return .groups(groups)
            case .problem(let problem): firstProblem = firstProblem ?? problem
            }
        }
        return .problem(firstProblem ?? .offline)
    }

    private func ask(_ hub: AntigravityUsage.Hub) async -> Read {
        let changed = QuotaProblem.formatChanged(rule: ProviderRule.antigravityResponse.rawValue)
        let reply: HTTPReply
        do {
            reply = try await transport.send(AntigravityUsage.request(hub: hub), timeout: Self.requestLimit,
                                             maxBytes: AntigravityUsage.replyByteLimit)
        } catch TransportError.tooLarge {
            return .problem(changed)
        } catch {
            return .problem(.offline)
        }
        switch reply.status {
        case 200:
            return AntigravityUsage.groups(from: reply.body).map { .groups($0) } ?? .problem(changed)
        case 401, 403:
            return .problem(.signInEnded)
        default:
            return .problem(.unavailable(status: "\(reply.status)"))
        }
    }

    // MARK: Preferences

    private func storedReading() -> StoredReading {
        defaults.data(forKey: Self.readingKey).flatMap { try? JSONDecoder().decode(StoredReading.self, from: $0) } ?? StoredReading()
    }

    private func save(_ reading: StoredReading) {
        if let data = try? JSONEncoder().encode(reading) { defaults.set(data, forKey: Self.readingKey) }
    }

    private func current() -> ProviderSnapshot {
        guard defaults.bool(forKey: Self.connectedKey) else { return ProviderSnapshot() }
        let reading = storedReading()
        var problems: [String: QuotaProblem] = [:]
        if let problem = reading.problem { for card in reading.cards { problems[card.id] = problem } }
        return ProviderSnapshot(cards: reading.cards, problems: problems, connected: true)
    }
}
