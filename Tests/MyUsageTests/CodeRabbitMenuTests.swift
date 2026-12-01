import ServiceManagement
import XCTest
@testable import MyUsage

// MARK: - Fakes

/// ``ControlledSession`` scripts reads only. The tests of Disconnect CodeRabbit… use the real session with fakes, so
/// this one forgets nothing.
extension ControlledSession {
    func disconnect() async throws {}
}

/// Stands in for Chrome's cookie store: a list of sessions, a stamp the test changes, and a count of reads.
private final class MenuChrome: ChromeSessionStore, @unchecked Sendable {
    private let lock = NSLock()
    private let held: [SessionCredential]
    private var currentStamp: String?
    private var reads = 0

    init(_ sessions: [SessionCredential] = [], stamp: String? = nil) {
        held = sessions
        currentStamp = stamp
    }

    /// How many times the store was read.
    var readCount: Int { lock.withLock { reads } }

    /// Models Chrome writing its cookie files.
    func setStamp(_ stamp: String) { lock.withLock { currentStamp = stamp } }

    func sessions(interactive: Bool, now: Date) async throws -> [SessionCredential] {
        lock.withLock {
            reads += 1
            return held
        }
    }

    func stamp() -> String? { lock.withLock { currentStamp } }
    func removeLeftoverCopies() {}
}

/// A vault whose delete fails and keeps the item, as macOS does when the owner refuses the change.
private final class KeepingVault: SessionVault, @unchecked Sendable {
    private let lock = NSLock()
    private var credential: SessionCredential?

    init(_ credential: SessionCredential?) { self.credential = credential }

    func load() throws -> SessionCredential? { lock.withLock { credential } }
    func save(_ credential: SessionCredential) throws { lock.withLock { self.credential = credential } }
    func delete() throws { throw VaultError.failed(code: "keychain:delete:-25244") }
}

/// A Launch at Login registration that is never registered, so no test reaches the real login items.
private struct NoLoginItem: LoginItemService {
    var status: SMAppService.Status { .notRegistered }
    func register() throws {}
    func unregister() throws {}
}

/// The pause of the sign-in wait, stepped by hand: each ``step()`` ends one pending pause.
private final class SteppedPause: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []

    var pendingCount: Int { lock.withLock { waiting.count } }

    /// Waits for ``step()``. A cancelled pause ends at once, as the real sleep does.
    func pause(_ seconds: TimeInterval) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let cancelled: Bool = lock.withLock {
                    if Task.isCancelled { return true }
                    waiting.append((id, continuation))
                    return false
                }
                if cancelled { continuation.resume() }
            }
        } onCancel: {
            let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                guard let index = waiting.firstIndex(where: { $0.id == id }) else { return nil }
                return waiting.remove(at: index).continuation
            }
            continuation?.resume()
        }
    }

    func step() {
        let continuation = lock.withLock { waiting.removeFirst().continuation }
        continuation.resume()
    }
}

/// Records every page MyUsage asks Chrome to open.
private final class RecordingOpener: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    var opened: [URL] { lock.withLock { urls } }

    func open(_ url: URL) async -> ChromeOpening {
        lock.withLock { urls.append(url) }
        return .opened
    }
}

/// Collects the diagnostics a model records, in place of the unified log.
private final class DiagnosticRecorder {
    var entries: [UsageReadDiagnostic] = []
}

/// A transport that answers CodeRabbit's three requests with the fixtures of the owner `github:1000001` in laststance.
private func fixtureTransport(_ test: XCTestCase) throws -> ScriptedSiteTransport {
    let session = try test.fixtureData("session")
    let user = try test.fixtureData("user")
    let history = try test.fixtureData("history_bounded")
    return ScriptedSiteTransport { request in
        switch request.url?.lastPathComponent {
        case "session.getSession": return HTTPReply(status: 200, body: session)
        case "session.getUser": return HTTPReply(status: 200, body: user)
        case "rateLimit.reviewCapacityUserHistory": return HTTPReply(status: 200, body: history)
        default: return HTTPReply(status: 404)
        }
    }
}

/// Builds the real session on fakes, with a fixed clock, time zone, user agent and locale.
private func makeSession(defaults: UserDefaults, vault: SessionVault, chrome: ChromeSessionStore,
                         transport: HTTPTransport) -> CodeRabbitSession {
    CodeRabbitSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport,
                      now: { Date(timeIntervalSince1970: 1_795_860_000) }, timeZoneID: { "Asia/Tokyo" },
                      userAgent: "MyUsage/test", locale: Locale(identifier: "en_US"))
}

// MARK: - The session

/// What Renew Sign-In… and Disconnect CodeRabbit… do inside the session (issue #5).
final class CodeRabbitMenuSessionTests: XCTestCase {
    private let oldEnd = Date(timeIntervalSince1970: 1_795_900_000)
    private let newEnd = Date(timeIntervalSince1970: 1_796_100_000)

    /// Preferences of an owner who completed Use Chrome Sign-In.
    private func enrolledDefaults() -> UserDefaults {
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        return defaults
    }

    // Value: protects=Renew Sign-In… picks up the session of the owner's new sign-in in Chrome; fails_when=the check
    //   validates or keeps the stored session instead; why_new=Renew Sign-In… is new (#5); seam=the session's read
    //   with trigger renew; no_claim=how CodeRabbit ends the old session at a sign-out
    func testARenewalCheckTakesTheNewSessionFromChromeAndStoresIt() async throws {
        // Arrange
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_old", expires: oldEnd))
        let chrome = MenuChrome([SessionCredential(value: "sess_fake_new", expires: newEnd),
                                 SessionCredential(value: "sess_fake_old", expires: oldEnd)])
        let transport = try fixtureTransport(self)
        let session = makeSession(defaults: enrolledDefaults(), vault: vault, chrome: chrome, transport: transport)

        // Act
        let result = await session.read(.renew)

        // Assert
        guard case .ready(_, let account, _) = result.outcome else {
            return XCTFail("Expected a reading, got \(result.outcome)")
        }
        XCTAssertEqual(account, "github:1000001")
        XCTAssertEqual(try vault.load(), SessionCredential(value: "sess_fake_new", expires: newEnd))
        XCTAssertEqual(result.status.signedInUntil, newEnd)
        XCTAssertEqual(transport.requests.map { $0.value(forHTTPHeaderField: "Cookie") },
                       ["cr-session=sess_fake_new", "cr-session=sess_fake_new", "cr-session=sess_fake_new"])
    }

    // Value: protects=while the owner has not signed in again, a renewal's check sends nothing and keeps the stored
    //   sign-in; fails_when=the check asks CodeRabbit about the stored session every 3 seconds or ends it as expired;
    //   why_new=Renew Sign-In… is new (#5); seam=the session's read with trigger renew; no_claim=the model's wait
    func testARenewalCheckThatFindsOnlyTheStoredSessionSendsNothingAndKeepsIt() async throws {
        // Arrange
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_old", expires: oldEnd))
        let chrome = MenuChrome([SessionCredential(value: "sess_fake_old", expires: oldEnd)])
        let transport = try fixtureTransport(self)
        let session = makeSession(defaults: enrolledDefaults(), vault: vault, chrome: chrome, transport: transport)

        // Act
        let result = await session.read(.renew)

        // Assert
        XCTAssertEqual(result.outcome, .noNewSession)
        XCTAssertEqual(result.status.signedInUntil, oldEnd)
        XCTAssertEqual(transport.requests.count, 0)
        XCTAssertEqual(try vault.load(), SessionCredential(value: "sess_fake_old", expires: oldEnd))
    }

    // Value: protects=a renewal's checks copy Chrome's cookie store only after Chrome wrote it, as the sign-in wait
    //   does; fails_when=every check copies the store again; why_new=Renew Sign-In… is new (#5); seam=the Chrome
    //   store's stamp; no_claim=when Chrome writes its files
    func testARenewalCheckDoesNotCopyChromesStoreAgainUntilChromeWritesIt() async throws {
        // Arrange
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_old", expires: oldEnd))
        let chrome = MenuChrome([SessionCredential(value: "sess_fake_old", expires: oldEnd)], stamp: "stamp-1")
        let session = makeSession(defaults: enrolledDefaults(), vault: vault, chrome: chrome,
                                  transport: try fixtureTransport(self))

        // Act
        let first = await session.read(.renew)
        let unchanged = await session.read(.renew)
        let readsWhileUnchanged = chrome.readCount
        chrome.setStamp("stamp-2")
        let afterWrite = await session.read(.renew)

        // Assert
        XCTAssertEqual([first.outcome, unchanged.outcome, afterWrite.outcome],
                       [.noNewSession, .noNewSession, .noNewSession])
        XCTAssertEqual(readsWhileUnchanged, 1)
        XCTAssertEqual(chrome.readCount, 2)
    }

    // Value: protects=Disconnect CodeRabbit… removes what the README's reset command removes, without a request and
    //   without looking in Chrome afterwards; fails_when=the Keychain item, the owner or the enrollment stays, or a
    //   later background read looks in Chrome; why_new=Disconnect is new (#5); seam=the vault and the preferences;
    //   no_claim=the real Keychain
    func testDisconnectForgetsTheStoredSessionTheOwnerAndTheEnrollment() async throws {
        // Arrange
        let defaults = enrolledDefaults()
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_old", expires: oldEnd))
        let chrome = MenuChrome([SessionCredential(value: "sess_fake_old", expires: oldEnd)])
        let transport = try fixtureTransport(self)
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport)

        // Act
        try await session.disconnect()
        let later = await session.read(.scheduled)

        // Assert
        XCTAssertNil(try vault.load())
        XCTAssertNil(defaults.string(forKey: CodeRabbitSession.ownerKey))
        XCTAssertFalse(defaults.bool(forKey: CodeRabbitSession.enrollmentKey))
        XCTAssertEqual(later.outcome, .permissionNeeded)
        XCTAssertEqual(later.status, SessionStatus(enrolled: false, owner: nil, signedInUntil: nil))
        XCTAssertEqual(chrome.readCount, 0)
        XCTAssertEqual(transport.requests.count, 0)
    }

    // Value: protects=a Disconnect that the Keychain refuses leaves MyUsage connected, so it can be chosen again;
    //   fails_when=the owner or the enrollment is forgotten while the stored sign-in stays; why_new=Disconnect is new
    //   (#5); seam=a vault whose delete fails; no_claim=the real Keychain's statuses
    func testADisconnectTheKeychainRefusesForgetsNothing() async throws {
        // Arrange
        let defaults = enrolledDefaults()
        let vault = KeepingVault(SessionCredential(value: "sess_fake_old", expires: oldEnd))
        let session = makeSession(defaults: defaults, vault: vault, chrome: MenuChrome(),
                                  transport: try fixtureTransport(self))

        // Act
        var refusal: Error?
        do { try await session.disconnect() } catch { refusal = error }

        // Assert
        XCTAssertEqual(refusal as? VaultError, .failed(code: "keychain:delete:-25244"))
        XCTAssertEqual(try vault.load(), SessionCredential(value: "sess_fake_old", expires: oldEnd))
        XCTAssertEqual(defaults.string(forKey: CodeRabbitSession.ownerKey), "github:1000001")
        XCTAssertTrue(defaults.bool(forKey: CodeRabbitSession.enrollmentKey))
    }

    // Value: protects=a read on its way when Disconnect runs cannot store a sign-in or bind an account again;
    //   fails_when=the read stores the session it was checking, or binds its account; why_new=Disconnect is new (#5);
    //   seam=a transport that disconnects while a request is answered; no_claim=the order of real network replies
    func testAReadOnItsWayWhenDisconnectRunsStoresAndBindsNothing() async throws {
        // Arrange
        let defaults = enrolledDefaults()
        let vault = MemorySessionVault()
        let transport = HookedSiteTransport(try fixtureTransport(self))
        let session = makeSession(defaults: defaults, vault: vault,
                                  chrome: MenuChrome([SessionCredential(value: "sess_fake_chrome", expires: newEnd)]),
                                  transport: transport)
        transport.beforeAnswering { request in
            if request.url?.lastPathComponent == "session.getUser" { try? await session.disconnect() }
        }

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .superseded)
        XCTAssertNil(try vault.load())
        XCTAssertNil(defaults.string(forKey: CodeRabbitSession.ownerKey))
        XCTAssertFalse(defaults.bool(forKey: CodeRabbitSession.enrollmentKey))
    }
}

// MARK: - The model

/// What the owner sees of Renew Sign-In… and Disconnect CodeRabbit… (issue #5).
@MainActor final class CodeRabbitMenuModelTests: XCTestCase {
    private let oldEnd = Date(timeIntervalSince1970: 1_795_900_000)
    private let newEnd = Date(timeIntervalSince1970: 1_796_100_000)

    /// A verified reading at the given hourly rate.
    private func ready(_ hourly: Double) -> UsageOutcome {
        .ready(reading: CodeRabbitUsage.UsageReading(
            refill: .bounded(hourly: hourly, used: 45, threshold: 50, percent: 90,
                             observed: Date(timeIntervalSince1970: 0), observedText: "Nov 28, 2026 at 18:51"),
            activity: ActivityReading(period: "Nov 21 – Nov 28 (Asia/Tokyo)", timezone: "Asia/Tokyo",
                                      days: [UsageDay(date: "2026-11-27", within: 2, limited: 0, credits: 0)])),
               account: "github:1001", organization: "laststance")
    }

    /// The status of ``ControlledSession``'s owner with a sign-in that ends at `end`.
    private func signedIn(until end: Date) -> SessionStatus {
        SessionStatus(enrolled: true, owner: "github:1001", signedInUntil: end)
    }

    /// A model on a session the test controls, with stand-ins for Chrome, the pause and the log.
    private func makeModel(_ session: UsageSession, defaults: UserDefaults? = nil, opener: RecordingOpener = RecordingOpener(),
                           pause: SteppedPause = SteppedPause(),
                           log: DiagnosticRecorder = DiagnosticRecorder()) -> UsageModel {
        let defaults = defaults ?? isolatedDefaults()
        return UsageModel(session: session, defaults: defaults, now: { Date(timeIntervalSince1970: 1_795_860_000) },
                          loginItem: NoLoginItem(), cacheFailureDirectory: testCacheDirectory(for: defaults),
                          openInChrome: { await opener.open($0) }, openSettings: { _ in true },
                          pause: { await pause.pause($0) }, version: "9.9.9",
                          recordDiagnostic: { log.entries.append($0) })
    }

    /// A model whose first read showed a reading of a sign-in that ends at ``oldEnd``.
    private func makeReadingModel(_ session: ControlledSession, opener: RecordingOpener = RecordingOpener(),
                                  pause: SteppedPause = SteppedPause(),
                                  log: DiagnosticRecorder = DiagnosticRecorder()) async -> UsageModel {
        let model = makeModel(session, opener: opener, pause: pause, log: log)
        let first = model.refresh()
        await settle { session.pendingCount == 1 }
        session.complete(ready(10), status: signedIn(until: oldEnd))
        await first.value
        return model
    }

    // Value: protects=Renew Sign-In… opens CodeRabbit, says what to do in Chrome and ends once the new sign-in is
    //   stored; fails_when=Chrome opens another page, the checks are plain waiting reads, or the wait ends before
    //   the new sign-in; why_new=Renew Sign-In… is new (#5); seam=a controlled session; no_claim=Chrome's pages
    func testRenewSignInOpensCodeRabbitAndChecksUntilTheNewSignInIsStored() async {
        // Arrange
        let session = ControlledSession()
        let opener = RecordingOpener()
        let pause = SteppedPause()
        let model = await makeReadingModel(session, opener: opener, pause: pause)

        // Act
        await model.renewSignIn().value
        let messageWhileWaiting = model.message
        await settle { pause.pendingCount == 1 }
        pause.step()
        await settle { session.pendingCount == 1 }
        session.complete(.noNewSession)
        await settle { pause.pendingCount == 1 }
        let waitingAfterNothingNew = model.waitingForSignIn
        pause.step()
        await settle { session.pendingCount == 1 }
        session.complete(ready(12), status: signedIn(until: newEnd))
        await settle { !model.waitingForSignIn }

        // Assert
        XCTAssertEqual(opener.opened, [URL(string: "https://app.coderabbit.ai/dashboard/review-capacity?view=my")!])
        XCTAssertEqual(messageWhileWaiting,
                       "Sign out of CodeRabbit in Chrome and sign in again. Waiting for the new sign-in…")
        XCTAssertTrue(waitingAfterNothingNew)
        XCTAssertEqual(session.triggers, [.refresh, .renew, .renew])
        XCTAssertFalse(model.renewing)
        XCTAssertEqual(model.signedInUntil, newEnd)
        XCTAssertEqual(model.rate?.hourly, 12)
        XCTAssertEqual(model.message, "")
    }

    // Value: protects=the stored sign-in, which still reads during a renewal, does not end the wait for the new
    //   one; fails_when=a Refresh or a popover read with the old sign-in ends the renewal; why_new=Renew Sign-In… is
    //   new (#5); seam=a controlled session; no_claim=the session's own checks
    func testAReadingFromTheStoredSignInDoesNotEndTheRenewal() async {
        // Arrange
        let session = ControlledSession()
        let model = await makeReadingModel(session)
        await model.renewSignIn().value

        // Act
        let refresh = model.refresh()
        await settle { session.pendingCount == 1 }
        session.complete(ready(11), status: signedIn(until: oldEnd))
        await refresh.value

        // Assert
        XCTAssertTrue(model.waitingForSignIn)
        XCTAssertTrue(model.renewing)
        XCTAssertEqual(model.rate?.hourly, 11)
        XCTAssertEqual(model.message, "Sign out of CodeRabbit in Chrome and sign in again. Waiting for the new sign-in…")
    }

    // Value: protects=a Refresh pressed while a check of Renew Sign-In… runs still brings CodeRabbit's numbers once
    //   that check found nothing new; fails_when=the Refresh shares the check, which asks nothing about the stored
    //   sign-in, and the numbers stay as they were; why_new=found by the review of #38 (#5); seam=a controlled
    //   session and a stepped pause; no_claim=the session's own checks
    func testARefreshDuringARenewalCheckReadsTheNumbersAfterTheCheck() async {
        // Arrange
        let session = ControlledSession()
        let pause = SteppedPause()
        let model = await makeReadingModel(session, pause: pause)
        await model.renewSignIn().value
        await settle { pause.pendingCount == 1 }
        pause.step()
        await settle { session.pendingCount == 1 }

        // Act
        let refresh = model.refresh()
        session.complete(.noNewSession)
        await refresh.value
        await settle { session.pendingCount == 1 }
        guard session.pendingCount == 1 else { return XCTFail("No read followed the renewal's check") }
        session.complete(ready(11), status: signedIn(until: oldEnd))
        await settle { !model.busy }

        // Assert
        XCTAssertEqual(session.triggers, [.refresh, .renew, .refresh])
        XCTAssertEqual(model.rate?.hourly, 11)
        XCTAssertTrue(model.renewing)
    }

    // Value: protects=a renewal the owner does not finish ends after its forty checks and leaves the stored sign-in
    //   reading; fails_when=the wait runs on, or leaves its sentence on screen; why_new=Renew Sign-In… is new (#5);
    //   seam=a stepped pause; no_claim=the real two minutes
    func testARenewalTheOwnerDoesNotFinishEndsAtItsDeadline() async {
        // Arrange
        let session = ControlledSession()
        let pause = SteppedPause()
        let model = await makeReadingModel(session, pause: pause)
        await model.renewSignIn().value

        // Act
        for _ in 1...40 {
            await settle { pause.pendingCount == 1 }
            pause.step()
            await settle { session.pendingCount == 1 }
            session.complete(.noNewSession)
        }
        await settle { !model.waitingForSignIn }

        // Assert
        XCTAssertEqual(session.triggers.filter { $0 == .renew }.count, 40)
        XCTAssertFalse(model.renewing)
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(model.signedInUntil, oldEnd)
        XCTAssertEqual(model.message, "")
    }

    // Value: protects=the log is not flooded by checks that sent nothing; fails_when=a renewal's check that found
    //   nothing new writes a line; why_new=Renew Sign-In… is new (#5); seam=the diagnostic recorder; no_claim=the
    //   unified log itself
    func testARenewalCheckThatFindsNothingNewWritesNoLogLine() async {
        // Arrange
        let session = ControlledSession()
        let pause = SteppedPause()
        let log = DiagnosticRecorder()
        let model = await makeReadingModel(session, pause: pause, log: log)
        await model.renewSignIn().value

        // Act
        await settle { pause.pendingCount == 1 }
        pause.step()
        await settle { session.pendingCount == 1 }
        session.complete(.noNewSession)
        await settle { pause.pendingCount == 1 }

        // Assert
        XCTAssertEqual(log.entries.map(\.trigger), [.refresh])
        XCTAssertEqual(model.state, .ready)
    }

    // Value: protects=Disconnect CodeRabbit… shows the first launch and leaves no reading or binding behind, also
    //   after a relaunch; fails_when=the saved reading, the owner or the stored sign-in survives; why_new=Disconnect
    //   is new (#5); seam=the real session on fakes; no_claim=the real Keychain
    func testDisconnectShowsTheFirstLaunchAndForgetsTheSavedReadingAcrossARelaunch() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        let vault = MemorySessionVault()
        let chrome = MenuChrome([SessionCredential(value: "sess_fake_chrome", expires: newEnd)])
        let transport = try fixtureTransport(self)
        let model = UsageModel(session: makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport),
                               defaults: defaults, now: { Date(timeIntervalSince1970: 1_795_860_000) },
                               loginItem: NoLoginItem(), cacheFailureDirectory: markers,
                               openInChrome: { _ in .opened }, openSettings: { _ in true }, version: "9.9.9",
                               recordDiagnostic: { _ in })
        await model.useChromeSignIn().value
        XCTAssertEqual(model.state, .ready, "premise: the press showed a reading")

        // Act
        await model.disconnect().value
        let savedAfterDisconnect = UsageCache(defaults: defaults, failureDirectory: markers).snapshot()
        let relaunched = UsageModel(session: makeSession(defaults: defaults, vault: vault, chrome: chrome,
                                                         transport: transport),
                                    defaults: defaults, loginItem: NoLoginItem(), cacheFailureDirectory: markers,
                                    openInChrome: { _ in .opened }, openSettings: { _ in true }, version: "9.9.9",
                                    recordDiagnostic: { _ in })

        // Assert
        XCTAssertEqual(model.state, .firstLaunch)
        XCTAssertNil(model.rate)
        XCTAssertFalse(model.offersDisconnect)
        XCTAssertNil(try vault.load())
        XCTAssertNil(defaults.string(forKey: CodeRabbitSession.ownerKey))
        XCTAssertNil(savedAfterDisconnect)
        XCTAssertEqual(relaunched.state, .firstLaunch)
        XCTAssertNil(relaunched.rate)
        XCTAssertEqual(transport.requests.count, 3, "only the press sent requests")
    }

    // Value: protects=a Disconnect the Keychain refuses keeps the reading, says so and is logged; fails_when=the
    //   popover shows the first launch although the sign-in stayed, or the refusal is silent; why_new=Disconnect is
    //   new (#5); seam=the real session on a vault whose delete fails; no_claim=the real Keychain's prompt
    func testADisconnectTheKeychainRefusesKeepsTheReadingAndSaysSo() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = KeepingVault(SessionCredential(value: "sess_fake_old", expires: oldEnd))
        let log = DiagnosticRecorder()
        let session = makeSession(defaults: defaults, vault: vault, chrome: MenuChrome(),
                                  transport: try fixtureTransport(self))
        let model = makeModel(session, defaults: defaults, log: log)
        await model.refresh().value
        XCTAssertEqual(model.state, .ready, "premise: the stored sign-in read")

        // Act
        await model.disconnect().value

        // Assert
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertEqual(model.notice, "The Keychain kept the CodeRabbit sign-in, so nothing was disconnected. Choose Disconnect CodeRabbit… again, and allow the change if macOS asks.")
        XCTAssertEqual(log.entries.last?.line.split(separator: " ").prefix(4).joined(separator: " "),
                       "provider=coderabbit trigger=remove outcome=unexpected error=keychain:delete:-25244")
        XCTAssertTrue(model.offersDisconnect)
    }
}

// MARK: - Paste CodeRabbit Session…

/// ``ControlledSession`` scripts reads only. The tests of Paste CodeRabbit Session… use the real session with fakes.
extension ControlledSession {
    func paste(_ text: String) async -> PasteOutcome { .malformed }
}

/// A clipboard in memory in place of the general pasteboard, counting how often it was emptied.
private final class FakeClipboard: SessionClipboard {
    var text: String?
    private(set) var clears = 0

    init(_ text: String?) { self.text = text }

    func clear() {
        clears += 1
        text = nil
    }
}

/// A transport that answers the owner's fixtures for the session `accepted` and 401 for every other session.
private func transport(accepting accepted: String, _ test: XCTestCase) throws -> ScriptedSiteTransport {
    let session = try test.fixtureData("session")
    let user = try test.fixtureData("user")
    let history = try test.fixtureData("history_bounded")
    let unauthorized = try test.fixtureData("error_unauthorized")
    return ScriptedSiteTransport { request in
        guard request.value(forHTTPHeaderField: "Cookie") == "cr-session=\(accepted)" else {
            return HTTPReply(status: 401, body: unauthorized)
        }
        switch request.url?.lastPathComponent {
        case "session.getSession": return HTTPReply(status: 200, body: session)
        case "session.getUser": return HTTPReply(status: 200, body: user)
        case "rateLimit.reviewCapacityUserHistory": return HTTPReply(status: 200, body: history)
        default: return HTTPReply(status: 404)
        }
    }
}

/// What Paste CodeRabbit Session… does inside the session (issue #4).
final class CodeRabbitPasteSessionTests: XCTestCase {
    private let oldEnd = Date(timeIntervalSince1970: 1_795_900_000)

    // Value: protects=a pasted session of the owner gives numbers without reading Chrome, stored as an import would
    //   be; fails_when=the paste reads Chrome, skips the session requests or is not stored; why_new=the paste is new
    //   (#4); seam=the real session on fakes; no_claim=CodeRabbit's real answers
    func testAPastedSessionOfTheOwnerIsCheckedStoredAndReadWithoutChrome() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_old", expires: oldEnd))
        let chrome = MenuChrome()
        let transport = try fixtureTransport(self)
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport)

        // Act
        let pasted = await session.paste("sess_fake_pasted")

        // Assert
        guard case .stored(let result) = pasted, case .ready(_, let account, _) = result.outcome else {
            return XCTFail("Expected a stored session and a reading, got \(pasted)")
        }
        XCTAssertEqual(account, "github:1000001")
        XCTAssertEqual(try vault.load(), SessionCredential(value: "sess_fake_pasted", expires: nil))
        XCTAssertEqual(transport.paths, ["/trpc/session.getSession", "/trpc/session.getUser",
                                         "/trpc/rateLimit.reviewCapacityUserHistory"])
        XCTAssertEqual(chrome.readCount, 0)
    }

    // Value: protects=a paste works on a new installation: it binds the account and enrolls, so later reads use it;
    //   fails_when=the owner stays unbound or not enrolled; why_new=the paste is new (#4); seam=the preferences;
    //   no_claim=a second account
    func testAPastedSessionAtTheFirstLaunchBindsItsAccountAndEnrolls() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: MenuChrome(),
                                  transport: try fixtureTransport(self))

        // Act
        let pasted = await session.paste("sess_fake_pasted")

        // Assert
        guard case .stored(let result) = pasted else { return XCTFail("Expected a stored session, got \(pasted)") }
        XCTAssertEqual(result.status, SessionStatus(enrolled: true, owner: "github:1000001", signedInUntil: nil))
        XCTAssertEqual(defaults.string(forKey: CodeRabbitSession.ownerKey), "github:1000001")
        XCTAssertTrue(defaults.bool(forKey: CodeRabbitSession.enrollmentKey))
    }

    // Value: protects=a session CodeRabbit refuses never replaces the stored sign-in; fails_when=the refused value
    //   is stored or the history is asked for; why_new=the paste is new (#4); seam=a transport answering 401;
    //   no_claim=how CodeRabbit words its refusal
    func testAPastedSessionThatCodeRabbitRefusesIsNotStored() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_old", expires: oldEnd))
        let transport = try transport(accepting: "sess_fake_old", self)
        let session = makeSession(defaults: defaults, vault: vault, chrome: MenuChrome(), transport: transport)

        // Act
        let pasted = await session.paste("sess_fake_refused")

        // Assert
        XCTAssertEqual(pasted, .refused(.signInExpired))
        XCTAssertEqual(try vault.load(), SessionCredential(value: "sess_fake_old", expires: oldEnd))
        XCTAssertEqual(transport.paths, ["/trpc/session.getSession"])
    }

    // Value: protects=a pasted session of another account neither binds it nor replaces the owner's sign-in;
    //   fails_when=the account rules are skipped for a paste; why_new=the paste is new (#4); seam=a transport that
    //   names another account; no_claim=other organizations' data
    func testAPastedSessionOfAnotherAccountIsNotStoredAndBindsNothing() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_old", expires: oldEnd))
        let sessionBody = try fixtureData("session")
        let otherUser = Data("""
        {"result":{"data":{"data":{"user":{"id":"user_inline","user_name":"other-fake-user","provider":"github",\
        "provider_user_id":"2000002"},"currentOrganization":{"id":"org_test_1","organization_name":"laststance",\
        "provider":"github"}},"isSuccess":true}}}
        """.utf8)
        let transport = ScriptedSiteTransport { request in
            request.url?.lastPathComponent == "session.getUser" ? HTTPReply(status: 200, body: otherUser)
                : HTTPReply(status: 200, body: sessionBody)
        }
        let session = makeSession(defaults: defaults, vault: vault, chrome: MenuChrome(), transport: transport)

        // Act
        let pasted = await session.paste("sess_fake_other_account")

        // Assert
        XCTAssertEqual(pasted, .refused(.differentAccount(.anotherAccount)))
        XCTAssertEqual(try vault.load(), SessionCredential(value: "sess_fake_old", expires: oldEnd))
        XCTAssertEqual(defaults.string(forKey: CodeRabbitSession.ownerKey), "github:1000001")
    }

    // Value: protects=text that holds no cookie value is never sent; fails_when=a value with spaces or a line break
    //   inside reaches the Cookie header; why_new=the paste is new (#4); seam=the transport's record; no_claim=other
    //   kinds of wrong values
    func testAPastedTextWithoutASessionValueSendsNothing() async throws {
        // Arrange
        let transport = try fixtureTransport(self)
        let session = makeSession(defaults: isolatedDefaults(), vault: MemorySessionVault(), chrome: MenuChrome(),
                                  transport: transport)

        // Act
        let pasted = await session.paste("not a\nsession")

        // Assert
        XCTAssertEqual(pasted, .malformed)
        XCTAssertEqual(transport.requests.count, 0)
    }

    // Value: protects=the value is found whether the owner copied it alone or with its name and spaces around it;
    //   fails_when=`cr-session=…` or a trailing line break is refused or sent as part of the value; why_new=the paste
    //   is new (#4); seam=none; no_claim=whole Cookie headers
    func testThePastedValueMayCarryItsCookieNameAndSurroundingSpace() {
        // Arrange
        let text = "  cr-session=sess_fake_pasted\n"

        // Act
        let value = CodeRabbitSession.sessionValue(pasted: text)

        // Assert
        XCTAssertEqual(value, "sess_fake_pasted")
    }
}

/// What the owner sees of Paste CodeRabbit Session… (issue #4).
@MainActor final class CodeRabbitPasteModelTests: XCTestCase {
    private let oldEnd = Date(timeIntervalSince1970: 1_795_900_000)

    /// A model on the real session with fakes, its clipboard and its log.
    private func makeModel(_ session: UsageSession, defaults: UserDefaults, clipboard: FakeClipboard,
                           log: DiagnosticRecorder = DiagnosticRecorder()) -> UsageModel {
        UsageModel(session: session, defaults: defaults, now: { Date(timeIntervalSince1970: 1_795_860_000) },
                   loginItem: NoLoginItem(), cacheFailureDirectory: testCacheDirectory(for: defaults),
                   openInChrome: { _ in .opened }, openSettings: { _ in true }, clipboard: clipboard,
                   version: "9.9.9", recordDiagnostic: { log.entries.append($0) })
    }

    // Value: protects=a paste on a new installation shows the numbers and makes Refresh work; fails_when=the
    //   popover stays at the first launch after a session that passed; why_new=the paste is new (#4); seam=the real
    //   session on fakes; no_claim=the alert that takes the value
    func testPastingASessionThatPassesShowsTheReadingAtTheFirstLaunch() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: MenuChrome(),
                                  transport: try fixtureTransport(self))
        let model = makeModel(session, defaults: defaults, clipboard: FakeClipboard(nil))

        // Act
        await model.pasteSession("sess_fake_pasted").value

        // Assert
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertTrue(model.enrolled)
        XCTAssertEqual(model.notice, "")
    }

    // Value: protects=a refused paste leaves the reading and its state alone, says why and is logged as a paste;
    //   fails_when=the popover turns to an ended sign-in, or the refusal is silent; why_new=the paste is new (#4);
    //   seam=the real session on a transport answering 401; no_claim=the log's unified store
    func testAPasteThatCodeRabbitRefusesKeepsTheStateAndSaysWhy() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_old", expires: oldEnd))
        let log = DiagnosticRecorder()
        let session = makeSession(defaults: defaults, vault: vault, chrome: MenuChrome(),
                                  transport: try transport(accepting: "sess_fake_old", self))
        let model = makeModel(session, defaults: defaults, clipboard: FakeClipboard(nil), log: log)
        await model.refresh().value
        XCTAssertEqual(model.state, .ready, "premise: the stored sign-in read")

        // Act
        await model.pasteSession("sess_fake_refused").value

        // Assert
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertEqual(model.notice, "CodeRabbit didn’t accept this session. Copy the value of cr-session again, then paste it.")
        XCTAssertEqual(log.entries.last?.line.split(separator: " ").prefix(3).joined(separator: " "),
                       "provider=coderabbit trigger=paste outcome=sign_in_expired")
    }

    // Value: protects=the session does not stay on the clipboard after it was pasted; fails_when=the clipboard still
    //   holds the value afterwards; why_new=the paste is new (#4); seam=a fake clipboard; no_claim=other apps'
    //   clipboard history
    func testThePasteEmptiesTheClipboardThatStillHoldsTheValue() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let clipboard = FakeClipboard("sess_fake_pasted\n")
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: MenuChrome(),
                                  transport: try fixtureTransport(self))
        let model = makeModel(session, defaults: defaults, clipboard: clipboard)

        // Act
        await model.pasteSession("sess_fake_pasted").value

        // Assert
        XCTAssertEqual(clipboard.clears, 1)
        XCTAssertNil(clipboard.text)
    }

    // Value: protects=something the owner copied after the session is left alone; fails_when=the paste empties a
    //   clipboard that holds other text; why_new=the paste is new (#4); seam=a fake clipboard; no_claim=none
    func testThePasteLeavesAClipboardThatHoldsSomethingElse() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let clipboard = FakeClipboard("a note copied afterwards")
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: MenuChrome(),
                                  transport: try fixtureTransport(self))
        let model = makeModel(session, defaults: defaults, clipboard: clipboard)

        // Act
        await model.pasteSession("sess_fake_pasted").value

        // Assert
        XCTAssertEqual(clipboard.clears, 0)
        XCTAssertEqual(clipboard.text, "a note copied afterwards")
    }
}
