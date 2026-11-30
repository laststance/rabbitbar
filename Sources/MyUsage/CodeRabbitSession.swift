import Foundation
import Security
import SweetCookieKit

// MARK: - What the model sees

/// Why a read was started.
///
/// `UsageModel` passes it to ``UsageSession/read(_:)``. It decides whether Chrome's store may show a Keychain
/// prompt (only ``signIn``), whether a 429 wait is honoured, and which shortcuts of the two-minute wait apply.
/// The raw value is the `trigger=` field of the read's log line.
enum ReadTrigger: String, Sendable {
    /// The 30-minute schedule, the read at launch, or the read after the Mac wakes.
    case scheduled
    /// The popover opened with a reading older than one minute.
    case popover
    /// The owner pressed Refresh.
    case refresh
    /// The owner pressed Use Chrome Sign-In. The only trigger that may show a Keychain prompt.
    case signIn = "sign_in"
    /// The owner pasted a session with Paste CodeRabbit Session…. Chrome is not read.
    case paste
    /// The owner chose Remove or Disconnect in the … menu. Only a removal whose sign-in the Keychain kept
    /// writes a line.
    case remove
    /// A check while MyUsage waits for a sign-in in Chrome (session rule 5).
    case waiting
    /// A check while Renew Sign-In… waits for the new sign-in. It takes only a session from Chrome whose value
    /// differs from the stored one, and does not ask CodeRabbit about the stored one.
    case renew
}

/// Why a valid session's reading is not shown: it is not the bound owner's, in laststance.
///
/// Each kind asks the owner to change something else, so the popover names the step that fits (#8).
enum AccountMismatch: Equatable, Sendable {
    /// The session belongs to another account than the bound owner.
    case anotherAccount
    /// The session has another organization than laststance selected: the owner's own session, or any session
    /// before an owner is bound.
    case anotherOrganization
    /// Before an owner is bound, Chrome holds sessions of two accounts in laststance, so none could be bound.
    case twoAccounts
}

/// How one read ended. `UsageModel` maps each case to a popover state and a log code.
///
/// No case carries text from a response, a cookie or an error description: only rule names, status codes and
/// error domains with their numeric codes (session rule 8).
enum UsageOutcome: Equatable, Sendable {
    /// A session passed the account rules and all three responses were valid.
    case ready(reading: CodeRabbitUsage.UsageReading, account: String, organization: String)
    /// Chrome holds nothing usable and no owner is bound.
    case noSignIn
    /// Chrome holds nothing usable and an owner is bound: the 72 hours ended.
    case signInExpired
    /// A Keychain prompt was denied, or a silent read would have needed one.
    case permissionNeeded
    /// macOS refused the read of Chrome's data folder, so MyUsage cannot tell whether Chrome holds a sign-in.
    case chromeDataBlocked
    /// A valid session belongs to another account, or has another organization selected. `chromeDataBlocked` says
    /// that macOS also kept MyUsage out of Chrome's data, so it could not look there for a session that passes.
    case differentAccount(AccountMismatch, chromeDataBlocked: Bool = false)
    /// A response broke the validation rule named here.
    case formatChanged(rule: String)
    /// The server refused or was busy. `retryAfter` is set for a 429 and holds back unrequested reads until then.
    case unavailable(status: String, retryAfter: Date?)
    /// A request did not reach the server, or the read took longer than its limits.
    case offline
    /// Chrome's store or MyUsage's Keychain item could not be read or written.
    case unexpected(code: String)
    /// The stored session changed while this read was running, so it wrote nothing (session rule 12).
    case superseded
    /// A check of Renew Sign-In… found no session in Chrome other than the stored one. Nothing was sent, and the
    /// stored session stays.
    case noNewSession
}

/// The facts about the session that the model shows or decides on, valid at the moment a read ends.
struct SessionStatus: Equatable, Sendable {
    /// The owner completed Use Chrome Sign-In in this version (session rule 11). Without it the popover is at first launch.
    var enrolled: Bool
    /// The bound owner, `provider:provider_user_id`. A saved reading is presented only for this account.
    var owner: String?
    /// When the stored session ends, shown as "Signed in until". `nil` when no session is stored or the cookie had no expiry.
    var signedInUntil: Date?
}

/// The result of ``UsageSession/read(_:)``: the outcome together with the session's status after it.
struct SessionRead: Equatable, Sendable {
    let outcome: UsageOutcome
    let status: SessionStatus
}

/// What became of a session the owner pasted with Paste CodeRabbit Session…. ``UsageSession/paste(_:)`` returns it.
enum PasteOutcome: Equatable, Sendable {
    /// The text holds no value a cookie can carry, so nothing was sent.
    case malformed
    /// The session passed the account rules and was stored; the read with it ended as this says.
    case stored(SessionRead)
    /// Nothing was stored, because the check ended in this outcome. The stored sign-in, the owner binding and the
    /// enrollment are as they were.
    case refused(UsageOutcome)
}

/// What `UsageModel` needs from the owner of the session.
///
/// ``CodeRabbitSession`` is the only conformer in the app. The protocol exists so that the model's tests can script
/// outcomes without a network, a cookie store or a Keychain.
protocol UsageSession: AnyObject, Sendable {
    /// The status right after the launch duties ran, available without waiting.
    nonisolated var launchStatus: SessionStatus { get }
    /// Performs one read. The model starts at most one at a time.
    func read(_ trigger: ReadTrigger) async -> SessionRead
    /// Forgets the stored session, the owner binding and the enrollment mark, for Disconnect CodeRabbit….
    ///
    /// - Throws: The Keychain's failure when it kept the stored session; then nothing was forgotten.
    func disconnect() async throws
    /// Checks a `cr-session` value the owner pasted and, when it passes the account rules, stores it and reads with
    /// it, for Paste CodeRabbit Session….
    func paste(_ text: String) async -> PasteOutcome
}

// MARK: - The three seams

/// A CodeRabbit web session: the value of the `cr-session` cookie and when it ends.
///
/// Its value is a credential. It lives in memory and in MyUsage's Keychain item, and never reaches a log.
struct SessionCredential: Equatable, Codable, Sendable {
    let value: String
    let expires: Date?
}

/// Why Chrome's cookie store could not be read.
enum ChromeStoreError: Error, Equatable {
    /// macOS denied the Chrome Safe Storage key, or would have had to ask during a silent read.
    case permissionNeeded
    /// macOS refused the read of Chrome's data folder. macOS 27 does that without asking, until the owner turns on
    /// MyUsage's Google Chrome switch under Files & Folders in System Settings.
    case dataBlocked
    /// The store could not be listed, copied or parsed. `code` names the failure without any path.
    case unreadable(code: String)
}

/// Chrome's cookie store, as far as MyUsage reads it. Tests replace it with a scripted store.
protocol ChromeSessionStore: Sendable {
    /// Returns every `cr-session` row for the CodeRabbit host that has not passed its expiry, newest first.
    ///
    /// - Parameters:
    ///   - interactive: Whether macOS may show its Keychain prompt. Only Use Chrome Sign-In passes `true`.
    ///   - now: The moment expiry is judged against.
    /// - Throws: ``ChromeStoreError``.
    func sessions(interactive: Bool, now: Date) throws -> [SessionCredential]
    /// A value that changes whenever Chrome writes its cookie files; `nil` when Chrome has no store.
    func stamp() -> String?
    /// Removes temporary copies of Chrome's store that an interrupted import left behind (session rule 10).
    func removeLeftoverCopies()
}

/// Why MyUsage's own stored session could not be used.
enum VaultError: Error, Equatable {
    /// macOS would have to ask before releasing the item, which a background read never allows.
    case locked
    /// Any other Keychain failure. `code` is `keychain:`, the operation (`read`, `add` or `delete`) and the
    /// macOS status number, which together say where it failed without any text from the system.
    case failed(code: String)
}

/// The place MyUsage keeps the imported session. The installed app uses the login keychain; every other run and
/// every test uses memory.
protocol SessionVault: Sendable {
    func load() throws -> SessionCredential?
    func save(_ credential: SessionCredential) throws
    func delete() throws
}

/// One `Set-Cookie` of a response, reduced to what session rule 3 needs.
struct ReplyCookie: Equatable, Sendable {
    let name: String
    let value: String
    let expires: Date?
}

/// A response as the session sees it. Redirects arrive here as 3xx replies because they are never followed.
struct HTTPReply: Sendable {
    let status: Int
    let headers: [String: String]
    let cookies: [ReplyCookie]
    let body: Data

    init(status: Int, headers: [String: String] = [:], cookies: [ReplyCookie] = [], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.cookies = cookies
        self.body = body
    }

    /// Reads a header without regard to the case of its name.
    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// Sends one request to a provider's host. Tests replace it with scripted replies.
protocol HTTPTransport: Sendable {
    /// - Parameters:
    ///   - request: A request built by the provider, such as one of the three of ``CodeRabbitUsage``.
    ///   - timeout: The longest this request may take in total.
    /// - Throws: Any error when no reply arrived in time; the provider reports it as offline.
    func send(_ request: URLRequest, timeout: TimeInterval) async throws -> HTTPReply
    /// Sends one request and stops reading its body once it is longer than `maxBytes`.
    ///
    /// Muse's discovery downloads script files of unknown size, several at a time; the limit keeps one large
    /// file from being held in memory whole.
    ///
    /// - Parameters:
    ///   - maxBytes: The longest body to accept, or `nil` for no limit.
    /// - Throws: ``TransportError/tooLarge`` when the body passes the limit; otherwise as ``send(_:timeout:)``.
    func send(_ request: URLRequest, timeout: TimeInterval, maxBytes: Int?) async throws -> HTTPReply
}

extension HTTPTransport {
    /// A transport that knows no limit sends the request as it is. The scripted transports of the tests use this.
    func send(_ request: URLRequest, timeout: TimeInterval, maxBytes: Int?) async throws -> HTTPReply {
        try await send(request, timeout: timeout)
    }
}

/// What a transport refuses on its own account, as opposed to a failure of the network.
enum TransportError: Error, Equatable {
    /// The body was longer than the caller's limit; the rest was not read.
    case tooLarge
}

// MARK: - The session

/// Owns MyUsage's CodeRabbit session: where it comes from, where it is kept, whose it may be and when it ends.
///
/// It exists so that every rule about the credential sits behind one call. `UsageModel` asks for a read and gets
/// an outcome; it never sees a cookie. The actor imports `cr-session` from Chrome, keeps it in MyUsage's Keychain
/// item, applies the account rules and writes the owner binding, replaces the cookie when the server sends a new
/// one, looks in Chrome again after a 401 and holds the wait after a 429.
///
/// The read sequence is `session.getSession`, `session.getUser`, the account rules, then
/// `rateLimit.reviewCapacityUserHistory`, and it stops at the first failure.
///
/// Renew Sign-In… sends no sign-out (issue #5): the owner signs out and in again in Chrome, and a read with the
/// trigger `renew` takes the new session. The actor sends no request other than the three reads.
actor CodeRabbitSession: UsageSession {
    /// Preference key of the bound owner. Version 1.1.1 wrote the same key, so an upgrade keeps its owner.
    static let ownerKey = "confirmed-chrome-personal-owner"
    /// Preference key of the enrollment mark (session rule 11).
    static let enrollmentKey = "chrome-sign-in-enrolled-v1"
    /// The only organization whose usage MyUsage shows, compared without case.
    static let organization = "laststance"
    /// The longest one request may take.
    static let requestLimit: TimeInterval = 20
    /// The longest a whole read may take; past it the read is offline.
    static let readLimit: TimeInterval = 30
    /// The longest a 429 holds back reads, and the wait when the server names none.
    static let longestRetryWait: TimeInterval = 60 * 60

    nonisolated let launchStatus: SessionStatus

    private let defaults: UserDefaults
    private let vault: SessionVault
    private let chrome: ChromeSessionStore
    private let transport: HTTPTransport
    private let now: @Sendable () -> Date
    private let timeZoneID: @Sendable () -> String
    private let userAgent: String
    private let locale: Locale

    private var owner: String?
    private var enrolled: Bool
    private var expiry: Date?
    /// Session rule 12: advanced by every change of the stored session.
    private var number = 0
    /// End of a 429 wait.
    private var retryAfter: Date?
    /// What the read that started the current 429 wait came to, when that was not the wait itself: another account
    /// or organization it had seen before the 429. Reads during the wait report it, so the popover keeps that
    /// state and its button instead of a bare 429 (#8).
    private var waitOutcome: UsageOutcome?
    /// Session ids the server rejected since the current wait began. They are not requested again during it.
    private var rejected: Set<String> = []
    /// ``ChromeSessionStore/stamp()`` at the last scan that found nothing usable.
    private var idleStamp: String?
    /// ``ChromeSessionStore/stamp()`` at the last check of Renew Sign-In… that found no new session.
    private var renewalStamp: String?

    /// Creates the session and performs the launch duties, which need no waiting.
    ///
    /// The duties are: remove temporary copies an interrupted import left behind, and apply the reset rule. Without
    /// a bound owner MyUsage keeps nothing, so the stored session and the enrollment mark are deleted and the app
    /// starts at first launch. The caller discards the saved reading when ``launchStatus`` has no owner.
    ///
    /// - Parameters:
    ///   - defaults: Preferences holding the owner binding and the enrollment mark.
    ///   - vault: Where the session is kept.
    ///   - chrome: Chrome's cookie store.
    ///   - transport: The connection to CodeRabbit.
    ///   - now: The clock; tests pin it.
    ///   - timeZoneID: The Mac's time zone identifier, sent with the usage query.
    ///   - userAgent: MyUsage's own `User-Agent`.
    ///   - locale: Locale for the texts ``CodeRabbitUsage`` formats.
    init(defaults: UserDefaults, vault: SessionVault, chrome: ChromeSessionStore, transport: HTTPTransport,
         now: @escaping @Sendable () -> Date = { Date() },
         timeZoneID: @escaping @Sendable () -> String = { TimeZone.autoupdatingCurrent.identifier },
         userAgent: String = CodeRabbitSession.defaultUserAgent, locale: Locale = .autoupdatingCurrent) {
        self.defaults = defaults
        self.vault = vault
        self.chrome = chrome
        self.transport = transport
        self.now = now
        self.timeZoneID = timeZoneID
        self.userAgent = userAgent
        self.locale = locale

        chrome.removeLeftoverCopies()
        let storedOwner = defaults.string(forKey: Self.ownerKey).flatMap { $0.isEmpty ? nil : $0 }
        var mark = defaults.bool(forKey: Self.enrollmentKey)
        var storedExpiry: Date?
        if storedOwner == nil {
            // The reset rule: nothing MyUsage kept can bind the previous account again.
            try? vault.delete()
            defaults.removeObject(forKey: Self.enrollmentKey)
            mark = false
        } else if mark {
            // Only the expiry is needed here, for "Signed in until". A locked or missing item leaves it unknown.
            storedExpiry = (try? vault.load())?.expires
        }
        owner = storedOwner
        enrolled = mark
        expiry = storedExpiry
        launchStatus = SessionStatus(enrolled: mark, owner: storedOwner, signedInUntil: storedExpiry)
    }

    /// Performs one read and reports the session's status after it. Called by `UsageModel`, one read at a time.
    ///
    /// - Parameter trigger: Why the read was started.
    /// - Returns: The outcome and the status the model shows with it.
    func read(_ trigger: ReadTrigger) async -> SessionRead {
        let outcome = await outcome(for: trigger)
        // A read that met a 429 after it had seen another account or organization ends as that account.
        if retryAfter != nil, case .differentAccount = outcome { waitOutcome = outcome }
        return SessionRead(outcome: outcome,
                           status: SessionStatus(enrolled: enrolled, owner: owner, signedInUntil: expiry))
    }

    // MARK: One read

    /// The moving parts of one read: the session number it may write under, and when it has to end.
    private struct Pass {
        var number: Int
        var deadline: Date
    }

    /// What a request sequence came to when it did not simply finish.
    private enum Attempt {
        case finished(UsageOutcome)
        /// The server rejected the session.
        case unauthorized
    }

    /// The identity behind a session, or why it could not be learned.
    private enum Identity {
        case user(CodeRabbitUsage.UserInfo, organizationMatches: Bool)
        case unauthorized
        case stopped(UsageOutcome)
    }

    /// One classified reply.
    private enum Reply {
        case body(Data)
        case unauthorized
        case stopped(UsageOutcome)
    }

    private func outcome(for trigger: ReadTrigger) async -> UsageOutcome {
        let interactive = trigger == .signIn
        // Session rule 1: until the owner presses Use Chrome Sign-In, nothing looks at Chrome or the Keychain.
        guard enrolled || interactive else { return .permissionNeeded }
        // A 429 wait holds back every read the owner did not ask for. Refresh and the button end it.
        if let until = retryAfter {
            if now() < until, trigger != .refresh, !interactive {
                return waitOutcome ?? .unavailable(status: "429", retryAfter: until)
            }
            endRetryWait()
        }
        // Outside the wait every read is a new scan, so earlier rejections no longer count.
        if trigger != .waiting, trigger != .renew { rejected.removeAll() }
        var pass = Pass(number: number, deadline: now().addingTimeInterval(Self.readLimit))

        // The stored copy is used first. Without a bound owner there must be none, so it is never tried.
        if !interactive, owner != nil {
            let stored: SessionCredential?
            do { stored = try vault.load() }
            catch VaultError.locked { return .permissionNeeded }
            catch { return .unexpected(code: Self.code(of: error)) }
            // Renew Sign-In… waits for another session while the stored one still reads: CodeRabbit is not asked
            // about the stored one, and Chrome is searched for a session with another value.
            if trigger == .renew, let stored {
                return await scan(interactive: false, waiting: false, pass: &pass, replacing: stored)
            }
            if let stored {
                switch await usage(with: stored, pass: &pass) {
                case .finished(.differentAccount(let mismatch, _)):
                    // The stored session is valid but has another organization selected. Chrome may hold a session
                    // that passes, so this read looks there too and keeps the stored copy unless one does.
                    return await scan(interactive: false, waiting: trigger == .waiting, pass: &pass,
                                      stored: (stored.value, mismatch))
                case .finished(let outcome): return outcome
                case .unauthorized:
                    // The server ended this session: delete it and look in Chrome once (session rules 2 and 4).
                    rejected.insert(stored.value)
                    if let failure = forget(&pass) { return failure }
                }
            }
        }
        return await scan(interactive: interactive, waiting: trigger == .waiting || trigger == .renew, pass: &pass)
    }

    /// Runs the three requests for the session MyUsage has stored, or has just stored.
    private func usage(with stored: SessionCredential, pass: inout Pass) async -> Attempt {
        var credential = stored
        let identity = await identify(&credential, deadline: pass.deadline)
        // A cookie the server replaced during these requests becomes the stored copy (session rule 3).
        if credential != stored, let failure = store(credential, pass: &pass) { return .finished(failure) }
        switch identity {
        case .unauthorized:
            // The value that got the 401 may be one the server sent during these requests; the caller rejects
            // the stored one.
            rejected.insert(credential.value)
            return .unauthorized
        case .stopped(let outcome): return .finished(outcome)
        case .user(let user, let organizationMatches):
            // Account rules: only the bound owner, with laststance selected.
            guard user.account == owner else { return .finished(.differentAccount(.anotherAccount)) }
            guard organizationMatches else { return .finished(.differentAccount(.anotherOrganization)) }
            return await history(with: credential, user: user, pass: &pass)
        }
    }

    /// Reads every Chrome profile for a session that passes the account rules, stores it and reads the usage.
    ///
    /// Every read of Chrome's store ends in one of three ways: a session passes, a valid session belongs to
    /// another account or organization, or nothing is usable.
    ///
    /// - Parameters:
    ///   - interactive: Whether macOS may show its Keychain prompt.
    ///   - waiting: Whether this is a check during the wait for a sign-in.
    ///   - pass: The read this scan belongs to.
    ///   - stored: The stored session's value and why it does not pass, when this read already found it valid with
    ///     another organization selected. It is not validated again, and it decides the outcome when nothing else
    ///     passes.
    ///   - replacing: The stored session, for a check of Renew Sign-In…. It is not validated. Only a session that ends
    ///     later counts as new, and when none passes, or Chrome cannot be read without asking the owner, the check
    ///     ends in ``UsageOutcome/noNewSession``.
    private func scan(interactive: Bool, waiting: Bool, pass: inout Pass,
                      stored: (value: String, mismatch: AccountMismatch)? = nil,
                      replacing: SessionCredential? = nil) async -> UsageOutcome {
        let stamp = chrome.stamp()
        // As rule 5 does for the wait: a store Chrome has not written since the last check is not copied again.
        if replacing != nil, let stamp, stamp == renewalStamp { return .noNewSession }
        // Session rule 5: while waiting, a store Chrome has not written since the last look is not copied again.
        if waiting, let stamp, stamp == idleStamp {
            return stored.map { .differentAccount($0.mismatch) } ?? nothingUsable
        }
        chrome.removeLeftoverCopies()
        let candidates: [SessionCredential]
        do { candidates = try chrome.sessions(interactive: interactive, now: now()) }
        catch {
            // A renewal's check that cannot read Chrome found nothing new: the stored sign-in still reads, and the
            // next check looks again. Only what the owner has to allow ends the renewal with its state.
            if replacing != nil, (error as? ChromeStoreError) != .permissionNeeded,
               (error as? ChromeStoreError) != .dataBlocked {
                return .noNewSession
            }
            // What the stored session already said stands when Chrome cannot be read. A blocked data folder is
            // named with it: MyUsage could not look there for a session that passes.
            if let stored {
                return .differentAccount(stored.mismatch,
                                         chromeDataBlocked: (error as? ChromeStoreError) == .dataBlocked)
            }
            if case ChromeStoreError.permissionNeeded = error { return .permissionNeeded }
            // A blocked data folder says nothing about the sign-in, so it must not end as a missing or ended one.
            if case ChromeStoreError.dataBlocked = error { return .chromeDataBlocked }
            return .unexpected(code: Self.code(of: error))
        }
        if interactive {
            // The owner got through Use Chrome Sign-In, so later reads may look in Chrome silently (session rule 11).
            enroll()
            // The time the owner spent at the macOS prompt is not network time: the requests get their full limit.
            pass.deadline = now().addingTimeInterval(Self.readLimit)
        }

        var passing: [(credential: SessionCredential, user: CodeRabbitUsage.UserInfo)] = []
        // Why the sessions seen so far do not pass, the stored one included.
        var mismatch = stored?.mismatch
        var tried: Set<String> = stored.map { [$0.value] } ?? []
        if let replacing { tried.insert(replacing.value) }
        for candidate in candidates {
            // Each session is validated at most once per scan, and a rejected one not again during a wait.
            guard !rejected.contains(candidate.value), tried.insert(candidate.value).inserted else { continue }
            // A renewal takes only a session that ends later than the stored one. A new sign-in lasts 72 hours from
            // now; an older session of the owner in another profile would end the renewal with an earlier end.
            if let ends = replacing?.expires, let candidateEnds = candidate.expires, candidateEnds <= ends { continue }
            var credential = candidate
            switch await identify(&credential, deadline: pass.deadline) {
            case .stopped(let outcome):
                // A validation that failed or timed out does not count as tried; the read ends here.
                // What this read already saw stands, as it does when Chrome cannot be read: a session of another
                // account or organization keeps the saved reading hidden.
                return mismatch.map { .differentAccount($0) } ?? outcome
            case .unauthorized:
                // The server may have replaced the cookie before it rejected the session, so both values are spent.
                rejected.insert(candidate.value)
                rejected.insert(credential.value)
            case .user(let user, let organizationMatches):
                let ownersAccount = owner == nil || user.account == owner
                if organizationMatches, ownersAccount {
                    passing.append((credential, user))
                } else if ownersAccount {
                    // Selecting laststance makes the owner's own session pass, so that step is named first.
                    mismatch = .anotherOrganization
                } else if mismatch == nil {
                    mismatch = .anotherAccount
                }
            }
            // A bound owner takes the first session that passes. Without one every session has to be seen.
            if owner != nil, !passing.isEmpty { break }
        }
        // Cookie age never decides whose numbers appear: sessions of two accounts bind none.
        if owner == nil, Set(passing.map(\.user.account)).count > 1 { return .differentAccount(.twoAccounts) }
        guard let chosen = passing.first else {
            if let mismatch { return .differentAccount(mismatch) }
            // The stored session still stands, so a renewal's check that found nothing new changes nothing.
            if let replacing {
                // As for the wait: only a Chrome that holds no session but the stored one lets the next checks skip
                // its files until Chrome writes them. A session the server rejected can sit beside a profile that
                // could not be read (#8).
                renewalStamp = candidates.allSatisfy { $0.value == replacing.value } ? stamp : nil
                return .noNewSession
            }
            // Only a Chrome without any session lets the wait skip its files until Chrome writes them. A session
            // the server rejected can sit beside a profile that could not be read, so the wait looks again (#8).
            idleStamp = candidates.isEmpty ? stamp : nil
            return nothingUsable
        }
        idleStamp = nil
        renewalStamp = nil
        if let failure = store(chosen.credential, pass: &pass) { return failure }
        if owner == nil { bind(chosen.user.account) }
        switch await history(with: chosen.credential, user: chosen.user, pass: &pass) {
        case .finished(let outcome): return outcome
        case .unauthorized:
            // The session ended between its validation and the usage query.
            rejected.insert(chosen.credential.value)
            if let failure = forget(&pass) { return failure }
            return nothingUsable
        }
    }

    /// The third way a read of Chrome's store ends, named by whether an owner is bound.
    private var nothingUsable: UsageOutcome { owner == nil ? .noSignIn : .signInExpired }

    /// Asks who a session belongs to: `session.getSession`, then `session.getUser`.
    ///
    /// - Parameters:
    ///   - credential: The session to try. Replaced in place when the server sends a new cookie.
    ///   - deadline: When the read has to end.
    private func identify(_ credential: inout SessionCredential, deadline: Date) async -> Identity {
        let agent = userAgent
        let session: CodeRabbitUsage.SessionInfo
        switch await call({ CodeRabbitUsage.sessionRequest(cookie: $0, userAgent: agent) },
                          credential: &credential, deadline: deadline) {
        case .unauthorized: return .unauthorized
        case .stopped(let outcome): return .stopped(outcome)
        case .body(let data):
            do { session = try CodeRabbitUsage.session(from: data) }
            catch { return .stopped(.formatChanged(rule: Self.rule(of: error))) }
        }
        switch await call({ CodeRabbitUsage.userRequest(cookie: $0, userAgent: agent, currentOrgID: session.currentOrgID) },
                          credential: &credential, deadline: deadline) {
        case .unauthorized: return .unauthorized
        case .stopped(let outcome): return .stopped(outcome)
        case .body(let data):
            do {
                let user = try CodeRabbitUsage.user(from: data)
                // The organization selected for this session must be laststance, and be the one the session names.
                let matches = user.organizationName.lowercased() == Self.organization
                    && user.organizationID == session.currentOrgID
                return .user(user, organizationMatches: matches)
            } catch { return .stopped(.formatChanged(rule: Self.rule(of: error))) }
        }
    }

    /// Asks for the usage history of the session's own user and maps it to a reading.
    private func history(with stored: SessionCredential, user: CodeRabbitUsage.UserInfo,
                         pass: inout Pass) async -> Attempt {
        var credential = stored
        let agent = userAgent
        let zone = timeZoneID()
        let reply = await call({
            CodeRabbitUsage.historyRequest(cookie: $0, userAgent: agent, userName: user.userName,
                                           organizationID: user.organizationID, timeZoneID: zone)
        }, credential: &credential, deadline: pass.deadline)
        if credential != stored, let failure = store(credential, pass: &pass) { return .finished(failure) }
        switch reply {
        case .unauthorized: return .unauthorized
        case .stopped(let outcome): return .finished(outcome)
        case .body(let data):
            do {
                let reading = try CodeRabbitUsage.reading(from: data, locale: locale)
                return .finished(.ready(reading: reading, account: user.account, organization: user.organizationName))
            } catch { return .finished(.formatChanged(rule: Self.rule(of: error))) }
        }
    }

    /// Sends one request and classifies the reply by the Responses table.
    ///
    /// - Parameters:
    ///   - request: Builds the request for a cookie value.
    ///   - credential: The session sent. Replaced in place by a `Set-Cookie` that carries a value and a future expiry.
    ///   - deadline: When the read has to end.
    private func call(_ request: (String) -> URLRequest, credential: inout SessionCredential,
                      deadline: Date) async -> Reply {
        // 20 seconds for a request and 30 for the read. Past either, the read is offline.
        let remaining = deadline.timeIntervalSince(now())
        guard remaining > 0 else { return .stopped(.offline) }
        let reply: HTTPReply
        do { reply = try await transport.send(request(credential.value), timeout: min(Self.requestLimit, remaining)) }
        catch { return .stopped(.offline) }
        if let cookie = reply.cookies.last(where: { $0.name == CodeRabbitUsage.sessionCookieName }) {
            // Session rule 3: a cookie that is cleared ends the session, like a 401.
            if cookie.value.isEmpty || cookie.expires.map({ $0 <= now() }) == true { return .unauthorized }
            // Only a value with an expiry in the future replaces the copy in hand.
            if let expires = cookie.expires { credential = SessionCredential(value: cookie.value, expires: expires) }
        }
        return classify(reply)
    }

    /// Maps a reply to the row of the Responses table it belongs to.
    private func classify(_ reply: HTTPReply) -> Reply {
        let code = CodeRabbitUsage.errorCode(from: reply.body)
        // The tRPC code is the more exact signal; the HTTP status decides when the body has none.
        if code == "UNAUTHORIZED" || reply.status == 401 { return .unauthorized }
        if (300..<400).contains(reply.status) {
            // Redirects are never followed. One that leads to a sign-in page means the session ended.
            if let location = reply.header("Location"), Self.isSignInPath(location) { return .unauthorized }
            return .stopped(.unavailable(status: String(reply.status), retryAfter: nil))
        }
        if code == "TOO_MANY_REQUESTS" || reply.status == 429 {
            let until = Self.retryDate(reply.header("Retry-After"), now: now())
            retryAfter = until
            return .stopped(.unavailable(status: "429", retryAfter: until))
        }
        if code == "BAD_REQUEST" || reply.status == 400 { return .stopped(.formatChanged(rule: "bad_request")) }
        if code == "NOT_FOUND" || reply.status == 404 { return .stopped(.formatChanged(rule: "not_found")) }
        if let code { return .stopped(.unavailable(status: code, retryAfter: nil)) }
        guard (200..<300).contains(reply.status) else {
            return .stopped(.unavailable(status: String(reply.status), retryAfter: nil))
        }
        return .body(reply.body)
    }

    // MARK: Writes

    /// Makes `credential` MyUsage's stored session, if this read is still the current one.
    ///
    /// - Returns: The outcome that ends the read when nothing was written, otherwise `nil`.
    private func store(_ credential: SessionCredential, pass: inout Pass) -> UsageOutcome? {
        // Session rule 12: a read writes only under the session number it started with.
        guard pass.number == number else { return .superseded }
        do { try vault.save(credential) }
        catch { return .unexpected(code: Self.code(of: error)) }
        expiry = credential.expires
        number += 1
        pass.number = number
        return nil
    }

    /// Deletes the stored session after the server rejected it, if this read is still the current one.
    ///
    /// - Returns: The outcome that ends the read when nothing was deleted, otherwise `nil`.
    private func forget(_ pass: inout Pass) -> UsageOutcome? {
        guard pass.number == number else { return .superseded }
        do { try vault.delete() }
        catch { return .unexpected(code: Self.code(of: error)) }
        expiry = nil
        number += 1
        pass.number = number
        return nil
    }

    /// Records that the owner completed Use Chrome Sign-In in this version.
    private func enroll() {
        enrolled = true
        defaults.set(true, forKey: Self.enrollmentKey)
    }

    /// Binds the owner. Only this actor writes the binding.
    private func bind(_ account: String) {
        owner = account
        defaults.set(account, forKey: Self.ownerKey)
    }

    /// Ends the 429 wait, and with it what the read that started the wait had seen. Called wherever a wait ends: a
    /// read the owner asked for, a paste and Disconnect, so that a later wait never repeats an account an earlier one
    /// saw.
    private func endRetryWait() {
        retryAfter = nil
        waitOutcome = nil
    }

    /// Disconnect CodeRabbit…: forgets the stored session, the owner binding and the enrollment mark, as the
    /// README's reset command and the next launch would. CodeRabbit itself is not signed out.
    ///
    /// Called by `UsageModel`, which lets a running read end first. The session number advances, so a read that is
    /// still on its way writes nothing more (session rule 12). The Keychain item goes first: when the Keychain keeps
    /// it, nothing else is forgotten and the owner can choose Disconnect again.
    ///
    /// - Throws: ``VaultError`` when the Keychain kept the stored session.
    func disconnect() throws {
        try vault.delete()
        defaults.removeObject(forKey: Self.ownerKey)
        defaults.removeObject(forKey: Self.enrollmentKey)
        owner = nil
        enrolled = false
        expiry = nil
        number += 1
        endRetryWait()
        rejected.removeAll()
        idleStamp = nil
        renewalStamp = nil
    }

    // MARK: A pasted session

    /// Paste CodeRabbit Session…: checks a session the owner copied from a browser's developer tools and, when it
    /// passes, stores it and reads with it, as a session taken from Chrome would be (issue #4).
    ///
    /// The value goes through the validation of an import: `session.getSession`, `session.getUser`, the account
    /// rules and the owner binding. Chrome is not read. A paste is the owner's own action, so a 429 wait does not hold
    /// it back, and a session that passes enrolls the owner as Use Chrome Sign-In does. The value lives in memory
    /// during the check and afterwards only in the vault. Called by `UsageModel`, which lets a running read end first.
    ///
    /// - Parameter text: What the owner pasted.
    /// - Returns: What became of it. A session pasted this way has no known expiry unless CodeRabbit sends one.
    func paste(_ text: String) async -> PasteOutcome {
        guard let value = Self.sessionValue(pasted: text) else { return .malformed }
        endRetryWait()
        var pass = Pass(number: number, deadline: now().addingTimeInterval(Self.readLimit))
        var credential = SessionCredential(value: value, expires: nil)
        switch await identify(&credential, deadline: pass.deadline) {
        case .stopped(let outcome):
            return .refused(outcome)
        case .unauthorized:
            // As in a scan: the server may have replaced the cookie before it rejected the session.
            rejected.insert(value)
            rejected.insert(credential.value)
            return .refused(nothingUsable)
        case .user(let user, let organizationMatches):
            // The account rules of an import: laststance selected, and the bound owner when there is one.
            guard owner == nil || user.account == owner else { return .refused(.differentAccount(.anotherAccount)) }
            guard organizationMatches else { return .refused(.differentAccount(.anotherOrganization)) }
            if let failure = store(credential, pass: &pass) { return .refused(failure) }
            enroll()
            if owner == nil { bind(user.account) }
            let outcome: UsageOutcome
            switch await history(with: credential, user: user, pass: &pass) {
            case .finished(let finished):
                outcome = finished
            case .unauthorized:
                // The session ended between its check and the usage query.
                rejected.insert(credential.value)
                outcome = forget(&pass) ?? nothingUsable
            }
            return .stored(SessionRead(outcome: outcome,
                                       status: SessionStatus(enrolled: enrolled, owner: owner, signedInUntil: expiry)))
        }
    }

    /// The `cr-session` value in what the owner pasted, or `nil` when it holds none.
    ///
    /// It takes the bare value, as the Application panel of Chrome's developer tools shows it, or
    /// `cr-session=<value>`, as a `Cookie` header shows it, without the spaces and line breaks around it. The value
    /// has to be one a cookie can carry: printable ASCII without spaces, quotes, commas, semicolons or backslashes,
    /// at most 4096 bytes. ``paste(_:)`` uses it, and `UsageModel` to recognise the value on the clipboard.
    static func sessionValue(pasted text: String) -> String? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = CodeRabbitUsage.sessionCookieName + "="
        if value.hasPrefix(name) { value = String(value.dropFirst(name.count)) }
        guard !value.isEmpty, value.utf8.count <= 4096, value.unicodeScalars.allSatisfy(isCookieOctet) else {
            return nil
        }
        return value
    }

    /// Whether a character may stand in a cookie's value: RFC 6265's `cookie-octet`.
    private static func isCookieOctet(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x21, 0x23...0x2B, 0x2D...0x3A, 0x3C...0x5B, 0x5D...0x7E: return true
        default: return false
        }
    }

    // MARK: Helpers

    /// MyUsage's own `User-Agent`: the app name and its version, nothing else.
    static var defaultUserAgent: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return "MyUsage/\(version ?? "dev")"
    }

    /// The name of the validation rule behind a decoding failure.
    private static func rule(of error: Error) -> String {
        (error as? CodeRabbitUsage.FormatError)?.rule ?? "envelope"
    }

    /// A log-safe name for an error: its seam's own code, or the error domain and number. Never its description.
    /// `UsageModel` uses it for a Disconnect CodeRabbit… that the Keychain refused.
    static func code(of error: Error) -> String {
        switch error {
        case VaultError.locked: return "keychain:locked"
        case VaultError.failed(let code): return code
        case ChromeStoreError.unreadable(let code): return code
        case ChromeStoreError.permissionNeeded: return "chrome:permission"
        default:
            let underlying = error as NSError
            return "\(underlying.domain):\(underlying.code)"
        }
    }

    /// Whether a redirect target is a sign-in page, judged by its path alone.
    static func isSignInPath(_ location: String) -> Bool {
        let path = (URLComponents(string: location)?.path ?? location).lowercased()
        return path.split(separator: "/").contains { ["login", "sign-in", "signin"].contains($0) }
    }

    /// When reads may resume after a 429: the server's `Retry-After`, at most 60 minutes away; 60 minutes without one.
    ///
    /// - Parameters:
    ///   - header: The `Retry-After` value, in seconds or as an HTTP date.
    ///   - now: The current time.
    static func retryDate(_ header: String?, now: Date) -> Date {
        let latest = now.addingTimeInterval(longestRetryWait)
        guard let header = header?.trimmingCharacters(in: .whitespaces), !header.isEmpty else { return latest }
        if let seconds = TimeInterval(header) {
            return now.addingTimeInterval(min(max(0, seconds), longestRetryWait))
        }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(identifier: "GMT")
        parser.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = parser.date(from: header) else { return latest }
        return min(max(date, now), latest)
    }
}

// MARK: - Choosing the stores at startup

extension CodeRabbitSession {
    /// Which stores a process gets. Decided once at startup from the main bundle (session rule 2).
    enum Stores: Equatable {
        /// The installed app: Chrome's cookie store, the login keychain and the network.
        case installed
        /// Any other run, such as `swift run`: nothing real is read and the session lives in memory.
        case development
    }

    /// The bundle identifier of the installed app, the only process that reads Chrome and the Keychain.
    ///
    /// Do not change it. macOS ties the Files & Folders switch, the Keychain permissions and the login item to the
    /// identifier and the signature, and the preferences domain, the Keychain service and the log subsystem are
    /// derived from it. Another identifier would make MyUsage a new app to macOS; ``CarryOver`` exists for the one
    /// time that happened.
    static let installedBundleIdentifier = "io.laststance.MyUsage"

    /// Decides which stores a process gets.
    ///
    /// `swift run` and the installed app share one entry point, so the bundle identifier is what tells them apart.
    /// - Parameter identifier: `Bundle.main.bundleIdentifier` of the running process.
    static func stores(forBundleIdentifier identifier: String?) -> Stores {
        identifier == installedBundleIdentifier ? .installed : .development
    }

    /// Builds the session for the chosen stores. Called once by `AppDelegate`.
    ///
    /// - Parameters:
    ///   - stores: The result of ``stores(forBundleIdentifier:)``.
    ///   - defaults: The preferences that go with those stores.
    static func make(_ stores: Stores, defaults: UserDefaults) -> CodeRabbitSession {
        switch stores {
        case .installed:
            return CodeRabbitSession(defaults: defaults, vault: KeychainSessionVault(), chrome: ChromeCookieStore(),
                                     transport: URLSessionTransport())
        case .development:
            return CodeRabbitSession(defaults: defaults, vault: MemorySessionVault(), chrome: EmptyChromeStore(),
                                     transport: URLSessionTransport())
        }
    }
}

// MARK: - Real stores

/// Keeps the session in memory. Used by runs outside the installed bundle and by tests.
final class MemorySessionVault: SessionVault, @unchecked Sendable {
    private let lock = NSLock()
    private var credential: SessionCredential?

    init(_ credential: SessionCredential? = nil) { self.credential = credential }

    func load() throws -> SessionCredential? { lock.withLock { credential } }
    func save(_ credential: SessionCredential) throws { lock.withLock { self.credential = credential } }
    func delete() throws { lock.withLock { credential = nil } }
}

/// Stands in for Chrome outside the installed bundle: it holds no session and reads nothing.
private struct EmptyChromeStore: ChromeSessionStore {
    func sessions(interactive: Bool, now: Date) throws -> [SessionCredential] { [] }
    func stamp() -> String? { nil }
    func removeLeftoverCopies() {}
}

/// MyUsage's own Keychain item for CodeRabbit: a generic password in the login keychain, service
/// `io.laststance.MyUsage`, account `cr-session`, labelled "MyUsage CodeRabbit session", holding the session id and
/// its expiry as JSON.
///
/// It stores through ``KeychainSecretStore``, the store of the Claude Console and Muse, so that one piece of code
/// reads and writes every sign-in. The item is the one earlier versions wrote, with the same service, account,
/// label and attributes, so a sign-in stored before an update is found after it. The store's errors are the ones
/// this vault always threw: ``VaultError/locked`` when macOS would have to ask, and `keychain:read:…`,
/// `keychain:add:…` or `keychain:delete:…` otherwise. ``CodeRabbitSession/make(_:defaults:)`` creates it for the
/// installed app.
///
/// Items in the login keychain are never synchronized, and `kSecAttrAccessible` has no effect there. What protects
/// the item is its access control list, which names the app that created it by code signature. A build with
/// another signature is a different app to macOS, so reading the item would raise a prompt; every read here
/// forbids that prompt and reports ``VaultError/locked`` instead.
struct KeychainSessionVault: SessionVault {
    /// The item's account: the cookie's own name.
    static let account = CodeRabbitUsage.sessionCookieName
    /// The name Keychain Access shows for the item.
    static let label = "MyUsage CodeRabbit session"
    /// The shared store. Tests pass one over a keychain in memory.
    var store = KeychainSecretStore()

    func load() throws -> SessionCredential? {
        guard let data = try store.load(Self.account) else { return nil }
        guard let credential = try? JSONDecoder().decode(SessionCredential.self, from: data),
              !credential.value.isEmpty else {
            // An item MyUsage cannot understand is of no use; the next import replaces it.
            try delete()
            return nil
        }
        return credential
    }

    func save(_ credential: SessionCredential) throws {
        let data: Data
        do { data = try JSONEncoder().encode(credential) }
        catch { throw VaultError.failed(code: "keychain:encode") }
        try store.save(data, account: Self.account, label: Self.label)
    }

    func delete() throws { try store.delete(Self.account) }
}

/// What listing Chrome's data folders says about MyUsage's access to them.
///
/// The cookie library reports no profile for a Chrome that never ran, for a folder macOS keeps from MyUsage and
/// for a folder it could not list at all. ``ChromeCookieStore/sessions(interactive:now:)`` asks for this when the
/// library found no profile, to tell the three apart.
enum ChromeDataAccess: Equatable, Sendable {
    /// Every folder could be listed or is not there: Chrome holds no profile.
    case open
    /// macOS refused the listing: on macOS 27 its rule that keeps apps out of other apps' data, or, rarely, the
    /// folder's own permissions.
    case blocked
    /// A listing failed for another reason, such as a disk error.
    case failed
}

/// Reads `cr-session` from Chrome's cookie store through SweetCookieKit, for CodeRabbit.
///
/// ``ChromeSiteCookieStore`` reads the other providers' cookies and reuses this type's profile discovery, its
/// blocked-folder check and its key request. The two readers are the only code that imports the library.
/// Two readers exist because this one is CodeRabbit's working path, checked against the live service: it was
/// left as it is when the other providers were added, which had no live check for it. Folding the two into
/// one is a follow-up.
///
/// The library's error text and its optional logger carry profile paths with the user name, so neither is used:
/// failures are reduced to ``ChromeStoreError`` (session rule 8).
struct ChromeCookieStore: ChromeSessionStore {
    /// Name prefix of the folder SweetCookieKit copies Chrome's cookie database into.
    static let copyPrefix = "sweet-cookie-kit-chrome-cookies-"
    /// A copy younger than this may belong to an import that is still running, here or in another app.
    static let leftoverAge: TimeInterval = 60
    /// The log name of a read that found no profile because a folder could not be listed, for a reason other than
    /// a refused read. The README's troubleshooting table explains it.
    static let folderUnreadableCode = "chrome:folder_unreadable"

    /// Finds Chrome's profiles that have a cookie database. The default asks the cookie library; tests pass their
    /// own.
    var discover: @Sendable () -> [BrowserCookieStore] = { BrowserCookieClient().stores(for: .chrome) }
    /// Says whether MyUsage can list Chrome's data folders. ``sessions(interactive:now:)`` asks only when
    /// ``discover`` found no profile. Tests pass their own.
    var access: @Sendable () -> ChromeDataAccess = { ChromeCookieStore.chromeDataAccess() }
    /// Asks macOS for the Chrome Safe Storage key with its prompt allowed. Tests pass their own, so that no test
    /// reaches the Keychain.
    var requestKey: @Sendable () throws -> Void = { try ChromeCookieStore.requestSafeStorageKey() }

    /// The folders the cookie library searches for Chrome's profiles: one per home directory it knows.
    static var chromeDataFolders: [URL] {
        ChromiumProfileLocator.roots(for: [.chrome]).map(\.url)
    }

    /// Tells a Chrome without profiles from a folder that could not be listed.
    ///
    /// The cookie library lists Chrome's data folders and takes a failed listing for a Chrome without profiles.
    /// macOS 27 refuses an app's read of another app's data folder without asking, so that case ended as a missing
    /// sign-in. ``sessions(interactive:now:)`` reaches this through ``access`` when the library found no profile.
    ///
    /// - Parameters:
    ///   - folders: The folders to list. The default is the library's own list.
    ///   - list: Lists one folder. Tests pass their own; the default asks the file system.
    /// - Returns: `.blocked` as soon as macOS refuses to list one folder, `.failed` when a listing failed for
    ///   another reason, and `.open` when every folder could be listed or is not there.
    static func chromeDataAccess(
        folders: [URL] = chromeDataFolders,
        list: (URL) throws -> Void = { _ = try FileManager.default.contentsOfDirectory(atPath: $0.path) }
    ) -> ChromeDataAccess {
        var failed = false
        for folder in folders {
            do {
                try list(folder)
            } catch {
                // Chrome never ran in this home.
                if isMissing(error) { continue }
                // One refused folder is enough: it may hold the sign-in that the library could not see.
                if isRefusal(error) { return .blocked }
                failed = true
            }
        }
        return failed ? .failed : .open
    }

    /// Whether a listing failed because the folder is not there.
    ///
    /// Called by ``chromeDataAccess(folders:list:)``.
    static func isMissing(_ error: Error) -> Bool {
        if let code = posixCode(of: error) { return code == ENOENT }
        let failure = error as NSError
        return failure.domain == NSCocoaErrorDomain
            && (failure.code == NSFileReadNoSuchFileError || failure.code == NSFileNoSuchFileError)
    }

    /// Whether a listing failed because macOS refused the read.
    ///
    /// Called by ``chromeDataAccess(folders:list:)``. Earlier versions of macOS answer a read their privacy rules
    /// forbid with `EPERM` ("Operation not permitted") and a read the folder's own permissions forbid with
    /// `EACCES`; Foundation wraps both in `fileReadNoPermission`. Which of them macOS 27 returns for Chrome's folder
    /// was not observed, so both count: missing the block would bring the missing sign-in back, and the README
    /// says what to check in the rare case that the folder's own permissions are the cause.
    static func isRefusal(_ error: Error) -> Bool {
        if let code = posixCode(of: error) { return code == EPERM || code == EACCES }
        let failure = error as NSError
        // Without a POSIX code underneath, Foundation's own word for a refused read is all there is.
        return failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoPermissionError
    }

    /// The POSIX code of a file error: its own, or the one Foundation keeps underneath.
    private static func posixCode(of error: Error) -> Int32? {
        let failure = error as NSError
        if failure.domain == NSPOSIXErrorDomain { return Int32(failure.code) }
        guard let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError,
              cause.domain == NSPOSIXErrorDomain else { return nil }
        return Int32(cause.code)
    }

    func sessions(interactive: Bool, now: Date) throws -> [SessionCredential] {
        // An empty result is checked before anything else: a folder that could not be listed must not end as a
        // missing sign-in, and the owner is not asked for the key when the read cannot work.
        let stores = discover()
        if stores.isEmpty {
            switch access() {
            case .open: break
            case .blocked: throw ChromeStoreError.dataBlocked
            case .failed: throw ChromeStoreError.unreadable(code: Self.folderUnreadableCode)
            }
        }
        // Session rule 1: ask for the key before looking for rows, so the prompt appears on this press even when
        // Chrome holds no CodeRabbit sign-in. The library asks only once a matching row needs decrypting.
        if interactive { try requestKey() }
        let client = BrowserCookieClient()
        let query = BrowserCookieQuery(domains: [CodeRabbitUsage.host], domainMatch: .exact,
                                       includeExpired: false, referenceDate: now)
        var found: [SessionCredential] = []
        var unreadable = false
        for store in stores {
            do {
                // The library never gets to prompt: the key was granted just above, or must already be readable.
                let records = try BrowserCookieKeychainAccessGate.withUserInteractionDisallowed {
                    try client.records(matching: query, in: store)
                }
                // Keep only the session cookie of the exact host, with a value.
                found += records
                    .filter { $0.name == CodeRabbitUsage.sessionCookieName && !$0.value.isEmpty }
                    .map { SessionCredential(value: $0.value, expires: $0.expires) }
            } catch BrowserCookieError.accessDenied {
                throw ChromeStoreError.permissionNeeded
            } catch BrowserCookieError.notFound {
                continue
            } catch {
                // One unreadable profile must not hide a usable session in another.
                unreadable = true
            }
        }
        if found.isEmpty, unreadable { throw ChromeStoreError.unreadable(code: "chrome:load_failed") }
        // The cookie lives exactly 72 hours, so the latest expiry is the newest session.
        return found.sorted { ($0.expires ?? .distantPast) > ($1.expires ?? .distantPast) }
    }

    func stamp() -> String? {
        var parts: [String] = []
        for (index, store) in discover().enumerated() {
            guard let database = store.databaseURL else { continue }
            // Chrome writes a change to the database or to one of its journals.
            for suffix in ["", "-wal", "-journal"] {
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: database.path + suffix),
                      let modified = attributes[.modificationDate] as? Date else { continue }
                let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                parts.append("\(index)\(suffix):\(modified.timeIntervalSince1970):\(size)")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "|")
    }

    func removeLeftoverCopies() {
        Self.removeLeftoverCopies(in: FileManager.default.temporaryDirectory, now: Date())
    }

    /// Removes copies of Chrome's cookie database that an interrupted import left in the temporary directory.
    ///
    /// Other apps use the same library and the same directory, so a copy is removed only once it is older than
    /// ``leftoverAge``: an import in progress finishes in well under a second.
    /// - Parameters:
    ///   - directory: The user's temporary directory.
    ///   - now: The current time.
    static func removeLeftoverCopies(in directory: URL, now: Date) {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for entry in entries where entry.lastPathComponent.hasPrefix(copyPrefix) {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            // A copy without a readable date is treated as old.
            guard now.timeIntervalSince(modified ?? .distantPast) >= leftoverAge else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }

    /// Asks macOS for the Chrome Safe Storage key with its prompt allowed, and discards the value at once.
    ///
    /// Requesting the key is what makes macOS record Always Allow for MyUsage. A missing item means Chrome never
    /// ran on this Mac, which the read of the store then reports as nothing found.
    private static func requestSafeStorageKey() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Chrome Safe Storage",
            kSecAttrAccount as String: "Chrome",
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        result = nil
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ChromeStoreError.permissionNeeded }
    }
}

/// The connection to one provider: one ephemeral `URLSession` that stores nothing and follows no redirect.
///
/// A default session would write response bodies to its disk cache and cookies to the shared cookie store, and
/// would follow redirects with the request's headers. This one has no cookie storage and no cache, so a session
/// id in the clear exists only in memory and in the Keychain (session rule 9).
///
/// Each provider owns one transport with its own allow-list, so a request to any other host, or with a method the
/// provider never uses, is refused before it leaves the app.
struct URLSessionTransport: HTTPTransport {
    /// One host a transport may reach, with the HTTP methods allowed there.
    struct Rule: Equatable, Sendable {
        let host: String
        let methods: Set<String>
    }

    /// What CodeRabbit's transport may do: read-only requests to its web app (session rule 7).
    static let codeRabbitRules = [Rule(host: CodeRabbitUsage.host, methods: ["GET"])]

    /// The longest body a request without its own limit may have: Muse's 8 MB, the largest limit the README names.
    ///
    /// A reply that grows without end, from a broken or hostile server, is never held in memory whole (#8).
    static let defaultMaxBytes = 8 * 1024 * 1024

    private let session: URLSession
    private let rules: [Rule]

    /// - Parameters:
    ///   - protocolClasses: URL protocols placed ahead of the system's. The app passes none; the tests pass one
    ///     that answers every request itself, so no test ever reaches the network.
    ///   - rules: The hosts and methods this transport may use. The default is CodeRabbit's.
    init(protocolClasses: [AnyClass]? = nil, allowing rules: [Rule] = URLSessionTransport.codeRabbitRules) {
        self.rules = rules
        let configuration = URLSessionConfiguration.ephemeral
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = CodeRabbitSession.requestLimit
        configuration.timeoutIntervalForResource = CodeRabbitSession.readLimit
        session = URLSession(configuration: configuration, delegate: RedirectRefuser(), delegateQueue: nil)
    }

    func send(_ request: URLRequest, timeout: TimeInterval) async throws -> HTTPReply {
        try await send(request, timeout: timeout, maxBytes: Self.defaultMaxBytes)
    }

    func send(_ request: URLRequest, timeout: TimeInterval, maxBytes: Int?) async throws -> HTTPReply {
        // Session rule 7: only HTTPS requests to a listed host, with a method listed for it, ever leave the app.
        let method = request.httpMethod ?? "GET"
        guard let url = request.url, url.scheme == "https", let host = url.host,
              rules.contains(where: { $0.host == host && $0.methods.contains(method) }) else {
            throw URLError(.badURL)
        }
        var request = request
        request.timeoutInterval = timeout
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let outgoing = request
        // URLSession's own timeout counts idle time only, so a second task ends a response that trickles in.
        return try await withThrowingTaskGroup(of: HTTPReply.self) { group in
            // A request without its own limit still has the default one.
            let maxBytes = maxBytes ?? Self.defaultMaxBytes
            group.addTask { [session] in
                // The body is read as it arrives, so an oversized one is never held whole.
                let (bytes, response) = try await session.bytes(for: outgoing)
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                var body = Data()
                for try await byte in bytes {
                    body.append(byte)
                    if body.count > maxBytes {
                        bytes.task.cancel()
                        throw TransportError.tooLarge
                    }
                }
                return Self.reply(from: http, body: body)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let reply = try await group.next() else { throw URLError(.unknown) }
            return reply
        }
    }

    /// Reduces a response to what the session needs. `Set-Cookie` is parsed here and nowhere else.
    ///
    /// - Parameters:
    ///   - response: The response as `URLSession` delivered it.
    ///   - body: Its body.
    static func reply(from response: HTTPURLResponse, body: Data) -> HTTPReply {
        var headers: [String: String] = [:]
        // Header names and values arrive as Any; only string pairs are kept.
        for (name, value) in response.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers[name] = value }
        }
        var cookies: [ReplyCookie] = []
        if let url = response.url {
            // Foundation splits the combined Set-Cookie value correctly, commas inside dates included.
            cookies = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url).map {
                ReplyCookie(name: $0.name, value: $0.value, expires: $0.expiresDate)
            }
        }
        return HTTPReply(status: response.statusCode, headers: headers, cookies: cookies, body: body)
    }
}

/// Refuses every redirect, so the request's headers, the session cookie among them, never travel to another URL.
/// The 3xx response itself is delivered to the caller.
private final class RedirectRefuser: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
