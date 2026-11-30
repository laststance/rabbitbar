import Foundation
import LocalAuthentication
import Security
import SweetCookieKit

// MARK: - A stored sign-in

/// One cookie of a stored sign-in. Its value is a credential.
///
/// It describes itself as `<redacted>`, so a value that slips into a log call or a string never shows.
struct SiteCookie: Equatable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let name: String
    let value: String
    /// When the browser would drop the cookie; `nil` for a cookie without an expiry.
    let expires: Date?

    var description: String { "SiteCookie(<redacted>)" }
    var debugDescription: String { description }
}

/// The cookies one Chrome profile would send to one host: the sign-in of a provider other than CodeRabbit.
///
/// ``SiteCookieStore`` produces it inside a press of the provider's button. The provider keeps it in the
/// Keychain through ``SecretStore`` and nowhere else: it never enters preferences, a log or an error.
struct SiteCookieSession: Equatable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let cookies: [SiteCookie]

    var description: String { "SiteCookieSession(<redacted>)" }
    var debugDescription: String { description }

    /// The `Cookie` header for a request sent at `now`, built from the cookies that have not expired.
    ///
    /// - Parameters:
    ///   - now: The moment the request is sent.
    ///   - required: A cookie the request is useless without. When it has expired the result is `nil`.
    /// - Returns: `name=value; name2=value2`, or `nil` when nothing usable is left, which callers treat as
    ///   signed out.
    func header(now: Date, requiring required: String? = nil) -> String? {
        let live = cookies.filter { cookie in cookie.expires.map { $0 > now } ?? true }
        if let required, !live.contains(where: { $0.name == required }) { return nil }
        guard !live.isEmpty else { return nil }
        return live.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    /// The sign-in after a reply: each of its cookies that the reply sets anew takes the new value and expiry.
    ///
    /// The Claude Console and muse.ai may renew a session cookie in any reply. MyUsage used to send the value it
    /// took from Chrome until the service stopped accepting it, so a stored sign-in could end before the one in
    /// Chrome. ``ClaudeConsoleAccounts`` and ``MuseSession`` call this after every request that carried the
    /// sign-in, keep the result, and send it from then on, as CodeRabbit's session does with its cookie.
    ///
    /// Only cookies the sign-in holds are taken over: a reply's other cookies are not part of it. A cookie the
    /// reply deletes, with an empty value or an expiry that has passed, is ignored; the next request shows whether
    /// the service still accepts the sign-in. A cookie whose value stays is taken over only when its expiry moves
    /// a day or more later, so that a service that renews the expiry in every reply does not cause a Keychain
    /// write every time.
    ///
    /// - Parameters:
    ///   - cookies: The reply's `Set-Cookie`s, as ``URLSessionTransport`` reduced them.
    ///   - now: The moment an expiry is judged against.
    /// - Returns: The renewed sign-in, or this one when the reply renews nothing.
    func renewed(by cookies: [ReplyCookie], now: Date) -> SiteCookieSession {
        var kept = self.cookies
        for cookie in cookies {
            guard !cookie.value.isEmpty, cookie.expires.map({ $0 > now }) ?? true,
                  let index = kept.firstIndex(where: { $0.name == cookie.name }) else { continue }
            // A cookie without an expiry counts as the latest one.
            let later = (cookie.expires ?? .distantFuture).timeIntervalSince(kept[index].expires ?? .distantFuture)
            guard cookie.value != kept[index].value || later >= 86_400 else { continue }
            kept[index] = SiteCookie(name: cookie.name, value: cookie.value, expires: cookie.expires)
        }
        return SiteCookieSession(cookies: kept)
    }
}

// MARK: - Chrome's cookies for a site

/// Chrome's cookie store for a site other than CodeRabbit. Tests replace it with a scripted store.
///
/// CodeRabbit keeps its own reader, ``ChromeSessionStore``, which predates this one and is the provider that was
/// verified live. Both exist until the new providers have been checked with a real sign-in; then CodeRabbit moves
/// here.
protocol SiteCookieStore: Sendable {
    /// Returns one session per Chrome profile that holds cookies for `host`.
    ///
    /// - Parameters:
    ///   - host: The host the requests go to, such as `platform.claude.com`.
    ///   - required: A cookie a profile must hold to count; `nil` takes any profile with a cookie for the host.
    ///   - only: The cookies to keep; `nil` keeps every cookie a request to `host` would carry.
    ///   - interactive: Whether macOS may show its Keychain prompt. Only a press of the provider's button
    ///     passes `true`.
    ///   - now: The moment expiry is judged against.
    /// - Throws: ``ChromeStoreError``.
    func sessions(host: String, required: String?, only: Set<String>?,
                  interactive: Bool, now: Date) throws -> [SiteCookieSession]
}

/// Stands in for Chrome outside the installed bundle: it holds no sign-in and reads nothing.
struct EmptySiteCookieStore: SiteCookieStore {
    func sessions(host: String, required: String?, only: Set<String>?,
                  interactive: Bool, now: Date) throws -> [SiteCookieSession] { [] }
}

/// Reads a site's cookies from every Chrome profile through SweetCookieKit.
///
/// It reuses what ``ChromeCookieStore`` already settled for CodeRabbit: how profiles are found, how a data folder
/// that macOS keeps from the app is told apart from a Chrome without profiles, how the Chrome Safe Storage key
/// is asked for, and the cleanup of copies an interrupted read left behind. Failures are reduced to
/// ``ChromeStoreError`` for the same reason as there: the library's own messages carry profile paths.
struct ChromeSiteCookieStore: SiteCookieStore {
    /// Profile discovery, the blocked-folder check and the key request, shared with the CodeRabbit reader.
    var chrome = ChromeCookieStore()
    /// Removes copies of Chrome's cookie database that an interrupted read left behind. Tests pass their own,
    /// so that no test touches the temporary directory.
    var removeLeftoverCopies: @Sendable () -> Void = { ChromeCookieStore().removeLeftoverCopies() }
    /// Reads one profile's records for the given domains, never prompting. Tests pass their own, so that no
    /// test reaches Chrome.
    var records: @Sendable (BrowserCookieStore, [String], Date) throws -> [BrowserCookieRecord] = { store, domains, now in
        let query = BrowserCookieQuery(domains: domains, domainMatch: .exact, includeExpired: false, referenceDate: now)
        // The key was granted just before, or must already be readable: the library never gets to prompt.
        return try BrowserCookieKeychainAccessGate.withUserInteractionDisallowed {
            try BrowserCookieClient().records(matching: query, in: store)
        }
    }

    func sessions(host: String, required: String?, only: Set<String>?,
                  interactive: Bool, now: Date) throws -> [SiteCookieSession] {
        let stores = chrome.discover()
        // An empty result is checked first: a folder macOS keeps from the app must not read as "no sign-in".
        if stores.isEmpty {
            switch chrome.access() {
            case .open: return []
            case .blocked: throw ChromeStoreError.dataBlocked
            case .failed: throw ChromeStoreError.unreadable(code: ChromeCookieStore.folderUnreadableCode)
            }
        }
        removeLeftoverCopies()
        // Ask for the key before looking for rows, so the prompt appears on this press.
        if interactive { try chrome.requestKey() }
        let domains = Self.domains(for: host)
        var order: [String] = []
        var byProfile: [String: [BrowserCookieRecord]] = [:]
        var unreadable = false
        for store in stores {
            do {
                let found = try records(store, domains, now)
                // One profile can have more than one cookie database; its records are judged together.
                let profile = "\(store.browser.rawValue)|\(store.profile.id)"
                if byProfile[profile] == nil { order.append(profile) }
                byProfile[profile, default: []] += found
            } catch BrowserCookieError.accessDenied {
                throw ChromeStoreError.permissionNeeded
            } catch BrowserCookieError.notFound {
                continue
            } catch {
                // One unreadable profile must not hide a usable sign-in in another.
                unreadable = true
            }
        }
        var sessions: [SiteCookieSession] = []
        for profile in order {
            guard let session = Self.session(for: host, required: required, only: only,
                                             records: byProfile[profile] ?? [], now: now),
                  !sessions.contains(session) else { continue }
            sessions.append(session)
        }
        if sessions.isEmpty, unreadable { throw ChromeStoreError.unreadable(code: "chrome:load_failed") }
        return sessions
    }

    /// The host and its parent domains, the names a cookie for that host can be stored under.
    ///
    /// `platform.claude.com` gives `platform.claude.com` and `claude.com`; a name with two labels gives itself.
    static func domains(for host: String) -> [String] {
        let labels = host.lowercased().split(separator: ".").map(String.init)
        guard labels.count > 2 else { return [host.lowercased()] }
        // Stop before the last label alone: a cookie is never set for a bare top-level domain.
        return (0...(labels.count - 2)).map { labels[$0...].joined(separator: ".") }
    }

    /// Picks, from one profile's records, the cookies a request to `https://<host>/` would carry.
    ///
    /// A record counts when it is set for exactly this host, or for this host or a parent of it as a domain
    /// cookie; when its path is `/`; and when it has a value and has not expired. Of two records with one name
    /// the one set for the host itself wins, then the one that lasts longer.
    ///
    /// - Parameters:
    ///   - host: The host the requests go to.
    ///   - required: A cookie the profile must hold; without it the profile gives no session.
    ///   - only: The cookies to keep, or `nil` for all of them.
    ///   - records: The records of one Chrome profile.
    ///   - now: The moment expiry is judged against.
    /// - Returns: The session, with its cookies in name order, or `nil` when the profile holds nothing usable.
    static func session(for host: String, required: String?, only: Set<String>?,
                        records: [BrowserCookieRecord], now: Date) -> SiteCookieSession? {
        let host = host.lowercased()
        var chosen: [String: BrowserCookieRecord] = [:]
        for record in records {
            guard !record.value.isEmpty, record.path.isEmpty || record.path == "/" else { continue }
            if let expires = record.expires, expires <= now { continue }
            let domain = record.domain.lowercased()
            let applies = record.scope == .hostOnly
                ? domain == host
                : domain == host || host.hasSuffix("." + domain)
            guard applies else { continue }
            if let only, !only.contains(record.name) { continue }
            if let existing = chosen[record.name] {
                let existingIsHost = existing.domain.lowercased() == host
                let recordIsHost = domain == host
                // The cookie of the host itself is the more specific one.
                if existingIsHost, !recordIsHost { continue }
                if existingIsHost == recordIsHost,
                   (existing.expires ?? .distantFuture) >= (record.expires ?? .distantFuture) { continue }
            }
            chosen[record.name] = record
        }
        if let required, chosen[required] == nil { return nil }
        guard !chosen.isEmpty else { return nil }
        let cookies = chosen.keys.sorted().compactMap { name in
            chosen[name].map { SiteCookie(name: name, value: $0.value, expires: $0.expires) }
        }
        return SiteCookieSession(cookies: cookies)
    }
}

// MARK: - Where sign-ins are kept

/// The place the providers keep their sign-ins: named items that hold opaque data.
///
/// The installed app uses the login keychain through ``KeychainSecretStore``; every other run and every test
/// uses ``MemorySecretStore``. CodeRabbit keeps its ``SessionVault``, whose Keychain item ``KeychainSessionVault``
/// stores through the same ``KeychainSecretStore``.
protocol SecretStore: Sendable {
    /// - Returns: The item's data, or `nil` when there is no such item.
    /// - Throws: ``VaultError/locked`` when macOS would have to ask, ``VaultError/failed(code:)`` otherwise.
    func load(_ account: String) throws -> Data?
    /// Stores the data under `account`, replacing an item of that name.
    func save(_ data: Data, account: String, label: String) throws
    func delete(_ account: String) throws
}

/// Keeps items in memory. Used by runs outside the installed bundle and by tests.
final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    func load(_ account: String) throws -> Data? { lock.withLock { items[account] } }
    func save(_ data: Data, account: String, label: String) throws { lock.withLock { items[account] = data } }
    func delete(_ account: String) throws { lock.withLock { items[account] = nil } }
}

/// The four calls into the login keychain that ``KeychainSecretStore`` makes.
///
/// It exists so that the store's tests can stand a keychain in memory in for the real one: each test sees every
/// query, including whether it let macOS ask, and scripts every status, and no test reads or writes the login
/// keychain. The installed app uses ``SystemKeychain``.
protocol KeychainCalls: Sendable {
    /// `SecItemCopyMatching` for one item's data.
    func copyData(_ query: [String: Any]) -> (status: OSStatus, data: Data?)
    /// `SecItemAdd`.
    func add(_ attributes: [String: Any]) -> OSStatus
    /// `SecItemUpdate`: changes the item the query finds.
    func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus
    /// `SecItemDelete`.
    func delete(_ query: [String: Any]) -> OSStatus
}

/// The login keychain itself, through the Security framework.
struct SystemKeychain: KeychainCalls {
    func copyData(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }

    func add(_ attributes: [String: Any]) -> OSStatus { SecItemAdd(attributes as CFDictionary, nil) }

    func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, changes as CFDictionary)
    }

    func delete(_ query: [String: Any]) -> OSStatus { SecItemDelete(query as CFDictionary) }
}

/// Generic-password items in the login keychain, service `io.laststance.MyUsage`, one per stored sign-in.
///
/// All three providers keep their sign-ins here: the Claude Console and Muse directly, CodeRabbit through
/// ``KeychainSessionVault``. Reads never prompt and report ``VaultError/locked`` instead. A save replaces an item
/// that this build can already read in place, without a prompt and without a moment in which no item exists. An
/// item this build cannot read, such as one an earlier build signed ad hoc wrote, is deleted and added anew, so
/// that it belongs to the build that wrote it and the next read gets it; every save worked that way before.
/// Whether the real login keychain lets a build change its own item without asking was not checked on a real
/// Keychain (#7, #14); an update it refuses falls back to the delete and add.
struct KeychainSecretStore: SecretStore {
    /// The app's own service. Only ``CarryOver`` names another one.
    var service = CodeRabbitSession.installedBundleIdentifier
    /// The calls into the login keychain. Tests pass a keychain in memory.
    var keychain: KeychainCalls = SystemKeychain()

    private func item(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    /// The item's query with macOS's prompt forbidden: a call that would need it fails instead of asking.
    private func silent(_ account: String) -> [String: Any] {
        var query = item(account)
        // The two string keys are `kSecUseAuthenticationUI` and `kSecUseAuthenticationUIFail`; their symbols are
        // deprecated, while the file-based keychain needs them.
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        query["u_AuthUI"] = "u_AuthUIF"
        return query
    }

    func load(_ account: String) throws -> Data? {
        // A background read must fail instead of asking.
        var query = silent(account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        let (status, data) = keychain.copyData(query)
        switch status {
        case errSecSuccess:
            return data
        case errSecItemNotFound:
            return nil
        case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled:
            throw VaultError.locked
        default:
            throw VaultError.failed(code: "keychain:read:\(status)")
        }
    }

    /// Stores the data under `account`: in place when this build can read the item, otherwise by delete and add.
    ///
    /// Called by the presses of Add Account and Connect Muse, by CodeRabbit's session whenever its cookie changes,
    /// and when a service renews a cookie of a stored sign-in. It lets macOS ask nowhere a save did not ask
    /// before: the read and the update forbid the prompt, and the delete and add are what every save did.
    func save(_ data: Data, account: String, label: String) throws {
        let readable: Bool
        do {
            readable = try load(account) != nil
        } catch {
            // This build may not read the item: an earlier signature wrote it, or the keychain is locked. Only a
            // delete and add makes it this build's.
            try delete(account)
            try add(data, account: account, label: label)
            return
        }
        if readable {
            let status = keychain.update(silent(account), [kSecValueData as String: data, kSecAttrLabel as String: label])
            if status == errSecSuccess { return }
            // An update the keychain refuses falls back to the delete and add; an item gone since the read is added.
            if status != errSecItemNotFound { try delete(account) }
        }
        try add(data, account: account, label: label)
    }

    private func add(_ data: Data, account: String, label: String) throws {
        var attributes = item(account)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrLabel as String] = label
        let status = keychain.add(attributes)
        guard status == errSecSuccess else { throw VaultError.failed(code: "keychain:add:\(status)") }
    }

    func delete(_ account: String) throws {
        let status = keychain.delete(item(account))
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw VaultError.failed(code: "keychain:delete:\(status)")
        }
    }
}

extension HTTPReply {
    /// Whether the reply is a bot-challenge page of the host's edge network and not an answer of the service.
    ///
    /// Cloudflare marks such a reply with `cf-mitigated` and Vercel with `x-vercel-mitigated`, whatever the
    /// status. The new providers report it as unavailable: it says nothing about the sign-in.
    var isBotChallenge: Bool {
        header("cf-mitigated") != nil || header("x-vercel-mitigated") != nil
    }
}

/// A log-safe name for a failure of Chrome's store or of the Keychain: a seam's own code, never a description.
///
/// The new providers call it to fill ``QuotaProblem/unexpected(code:)``.
func storeErrorCode(_ error: Error) -> String {
    switch error {
    case VaultError.locked: return "keychain:locked"
    case VaultError.failed(let code): return code
    case ChromeStoreError.unreadable(let code): return code
    case ChromeStoreError.permissionNeeded: return "chrome:permission"
    case ChromeStoreError.dataBlocked: return "chrome:data_blocked"
    default:
        let underlying = error as NSError
        return "\(underlying.domain):\(underlying.code)"
    }
}
