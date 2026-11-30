import Foundation
import XCTest
@testable import MyUsage

/// Both identifiers' stores in memory. Every call is counted, and chosen calls go wrong in a chosen way.
///
/// It stands in for preferences, files and the Keychain, so that a fault can be put at every single point of a
/// carry-over and what is left afterwards can be compared with what there was.
private final class FaultyStores: CarryOverStores {
    /// What happens at a chosen call.
    enum Fault: CaseIterable {
        /// The call fails and changes nothing, as a full disk or a refused Keychain prompt does.
        case refusing
        /// The process ends before, in the middle of, or after the change. Nothing that follows runs.
        case endingBefore, endingHalfway, endingAfter
        /// The Mac loses power before or after the change. Preferences that were not settled are lost with it, and
        /// Keychain items are not.
        case losingPowerBefore, losingPowerAfter
        /// The call reports success and changed nothing, or only half, or wrote something else.
        case forgetting, halving, corrupting
    }

    struct Refused: Error {}
    struct Ended: Error {}

    /// What one identifier holds.
    struct Holdings: Equatable {
        var settings: [String: AnyHashable] = [:]
        var mark: Data?
        var reading: String?
        var signIns: [String: Data] = [:]
        var folder = false
    }

    private(set) var calls = 0
    private(set) var hasEnded = false
    var faults: [Int: Fault] = [:]
    var holdings: [String: Holdings] = [:]
    /// The identifiers whose app runs.
    var running: Set<String> = []
    /// Every change from this call on fails, as on a disk that is full.
    var failsFrom: Int?
    /// The sign-ins macOS would have to ask for, as `identifier + name`: another signature wrote them.
    var locked: Set<String> = []
    /// No sign-in can be removed, while everything else can be changed.
    var refusesRemovals = false
    /// The changes in their order: what was settled and what was removed.
    private(set) var log: [String] = []
    /// Called before each sign-in is removed, with the number of removals so far, and while macOS asks for one.
    var beforeRemoval: ((Int) -> Void)?
    var whileAsking: ((String) -> Void)?
    /// Called while a sign-in is read without macOS having to ask.
    var onSilentRead: (() -> Void)?
    /// Called while the preferences are being written to the disk.
    var onSettle: (() -> Void)?
    private var removals = 0
    private var readings: [String: SavedUsage] = [:]
    private var stamps: [String: Int] = [:]
    /// The preferences as they are on the disk.
    private var onDisk: [String: Holdings] = [:]

    /// Writes the preferences of every identifier to the disk, as they are after a while without changes.
    func settleAll() { onDisk = holdings }

    /// Saves a sign-in anew under its name, the way the app does when a service renews it.
    func renew(_ name: String, _ data: Data, under identifier: String) {
        holdings[identifier, default: Holdings()].signIns[name] = data
        stamps[identifier + name, default: 0] += 1
        // The build that saves an item may read it.
        locked.remove(identifier + name)
    }

    private func losePower() {
        hasEnded = true
        for identifier in holdings.keys {
            let kept = onDisk[identifier] ?? Holdings()
            holdings[identifier]?.settings = kept.settings
            holdings[identifier]?.mark = kept.mark
            holdings[identifier]?.reading = kept.reading
        }
    }

    /// A new process: it starts counting its calls at 0, and nothing has ended.
    func restart(faults: [Int: Fault] = [:]) {
        calls = 0
        log = []
        hasEnded = false
        failsFrom = nil
        self.faults = faults
    }

    /// Counts one call and lets its fault, if it has one, decide how much of the change happens.
    private func change(_ whole: () -> Void, half: () -> Void = {}, wrong: () -> Void = {}) throws {
        guard !hasEnded else { throw Ended() }
        defer { calls += 1 }
        if let failsFrom, calls >= failsFrom { throw Refused() }
        switch faults[calls] {
        case nil: whole()
        case .refusing: throw Refused()
        case .endingBefore: hasEnded = true; throw Ended()
        case .endingHalfway: half(); hasEnded = true; throw Ended()
        case .endingAfter: whole(); hasEnded = true; throw Ended()
        case .losingPowerBefore: losePower(); throw Ended()
        case .losingPowerAfter: whole(); losePower(); throw Ended()
        case .forgetting: break
        case .halving: half()
        case .corrupting: wrong()
        }
    }

    /// Counts one call that only reads. A fault makes it fail, or ends the process.
    private func look() throws {
        guard !hasEnded else { throw Ended() }
        defer { calls += 1 }
        switch faults[calls] {
        case nil, .forgetting, .halving, .corrupting: return
        case .refusing: throw Refused()
        case .endingBefore, .endingHalfway, .endingAfter: hasEnded = true; throw Ended()
        case .losingPowerBefore, .losingPowerAfter: losePower(); throw Ended()
        }
    }

    func settle(_ identifier: String) throws {
        log.append("settle")
        onSettle?()
        try change { onDisk[identifier] = holdings[identifier] }
    }

    func isRunning(_ identifier: String) -> Bool { running.contains(identifier) }

    func domain(_ identifier: String) throws -> [String: Any] {
        try look()
        let held = holdings[identifier] ?? Holdings()
        var values: [String: Any] = held.settings
        values[CarryOver.stateKey] = held.mark
        return values
    }

    func setDomain(_ values: [String: Any], _ identifier: String) throws {
        let settings = CarryOver.settings(in: values).compactMapValues { $0 as? AnyHashable }
        try change {
            holdings[identifier, default: Holdings()].settings = settings
            holdings[identifier]?.mark = values[CarryOver.stateKey] as? Data
        } half: {
            let some = settings.sorted { $0.key < $1.key }.prefix(settings.count / 2)
            holdings[identifier, default: Holdings()].settings = Dictionary(uniqueKeysWithValues: some.map { ($0.key, $0.value) })
            holdings[identifier]?.mark = values[CarryOver.stateKey] as? Data
        } wrong: {
            holdings[identifier, default: Holdings()].settings = settings.mapValues { "\($0)?" }
            holdings[identifier]?.mark = values[CarryOver.stateKey] as? Data
        }
    }

    /// Every mark that was asked for, whether it was written or not.
    private(set) var marks: [CarryOver.Mark.State] = []

    func setMark(_ mark: Data, _ identifier: String) throws {
        if let state = (try? JSONDecoder().decode(CarryOver.Mark.self, from: mark))?.state { marks.append(state) }
        try change { holdings[identifier, default: Holdings()].mark = mark }
    }

    func reading(_ identifier: String) -> SavedUsage? {
        // A reading that cannot be read looks like none, as it does in the app.
        guard (try? look()) != nil, holdings[identifier]?.reading != nil else { return nil }
        return readings[identifier]
    }

    func hold(_ record: SavedUsage, under identifier: String) {
        readings[identifier] = record
        holdings[identifier, default: Holdings()].reading = CarryOver.fingerprint(record)
    }

    func saveReading(_ record: SavedUsage, _ identifier: String) throws {
        try change { hold(record, under: identifier) } half: {
            holdings[identifier, default: Holdings()].reading = nil
        } wrong: {
            hold(SavedUsage(account: record.account, organization: record.organization), under: identifier)
        }
    }

    func signIns(_ identifier: String) throws -> [String: String] {
        try look()
        let names = (holdings[identifier] ?? Holdings()).signIns.keys
        return Dictionary(uniqueKeysWithValues: names.map { ($0, "\(stamps[identifier + $0] ?? 0)") })
    }

    func signIn(_ name: String, _ identifier: String, asking: Bool) throws -> Data? {
        try look()
        if asking { whileAsking?(name) } else { onSilentRead?() }
        guard asking || !locked.contains(identifier + name) else { throw VaultError.locked }
        return holdings[identifier]?.signIns[name]
    }

    func saveSignIn(_ data: Data, _ name: String, _ identifier: String) throws {
        // Saving deletes and then adds, so half of it leaves no item.
        try change { renew(name, data, under: identifier) }
            half: { holdings[identifier, default: Holdings()].signIns[name] = nil }
            wrong: { holdings[identifier, default: Holdings()].signIns[name] = data + Data("?".utf8) }
    }

    func removeSignIn(_ name: String, _ identifier: String) throws {
        beforeRemoval?(removals)
        removals += 1
        log.append("remove")
        if refusesRemovals { throw Refused() }
        try change { holdings[identifier]?.signIns[name] = nil }
    }

    func hasFiles(_ identifier: String) -> Bool {
        // What cannot be looked at is not known to be gone.
        guard (try? look()) != nil else { return true }
        let held = holdings[identifier] ?? Holdings()
        return !held.settings.isEmpty || held.mark != nil || held.reading != nil || held.folder
    }

    func removeFiles(_ identifier: String) throws {
        try change {
            holdings[identifier, default: Holdings()].settings = [:]
            holdings[identifier]?.mark = nil
            holdings[identifier]?.reading = nil
            holdings[identifier]?.folder = false
        } half: {
            // The reading goes first, then the preferences, then the folder.
            holdings[identifier]?.reading = nil
            holdings[identifier]?.settings = [:]
        }
    }
}

final class CarryOverTests: XCTestCase {
    private let previous = "io.laststance.Before"
    private let current = CodeRabbitSession.installedBundleIdentifier

    /// A saved reading with obviously fake values.
    private func record(hourly: Double = 4) -> SavedUsage {
        SavedUsage(account: "github:1001", organization: "laststance",
                   rate: RateReading(hourly: hourly, used: 4, threshold: 25, percent: 16, observed: "Nov 27, 2026 at 10:00"),
                   rateRetrieved: Date(timeIntervalSince1970: 100),
                   activity: ActivityReading(period: "Nov 27", timezone: "Asia/Tokyo",
                                             days: [UsageDay(date: "2026-11-27", within: 2, limited: 0, credits: 0)]),
                   activityRetrieved: Date(timeIntervalSince1970: 100), previousVisitRate: 6)
    }

    /// What an owner with all three services has stored: settings, a reading and three sign-ins.
    private func ownersStores() -> FaultyStores {
        let stores = FaultyStores()
        stores.holdings[previous] = FaultyStores.Holdings(
            settings: [CodeRabbitSession.ownerKey: "github:1001", MuseSession.connectedKey: true, "menu": "a",
                       ClaudeConsoleAccounts.listKey: Data(#"[{"id":"org-fake"}]"#.utf8)],
            signIns: ["cr-session": Data("sess-fake".utf8), "claude-console:org-fake": Data("key-fake".utf8),
                      "muse": Data("muse-fake".utf8)],
            folder: true)
        stores.hold(record(), under: previous)
        stores.settleAll()
        return stores
    }

    private func move(_ stores: CarryOverStores) -> CarryOver { CarryOver(previous: previous, current: current, stores: stores) }

    /// Whether an identifier holds every setting, the reading and every sign-in of `original`.
    private func holds(_ original: FaultyStores.Holdings, _ identifier: String, _ stores: FaultyStores) -> Bool {
        let held = stores.holdings[identifier] ?? FaultyStores.Holdings()
        return held.settings == original.settings && held.reading == original.reading && held.signIns == original.signIns
    }

    private func state(_ stores: FaultyStores) -> CarryOver.Mark.State? {
        stores.holdings[current]?.mark.flatMap { try? JSONDecoder().decode(CarryOver.Mark.self, from: $0) }?.state
    }

    /// Whether the copy under the current identifier was complete once.
    private func isComplete(_ stores: FaultyStores) -> Bool { ![nil, .copying].contains(state(stores)) }

    /// Runs one step of the command with nothing of the system behind it.
    private func run(_ step: String, _ stores: FaultyStores, as bundle: String? = CodeRabbitSession.installedBundleIdentifier,
                     stablySigned: Bool = true, begins: MoveLock.Outcome = .held,
                     say: (String) -> Void = { _ in }) throws -> Int32 {
        try XCTUnwrap(CarryOver.Command(arguments: ["MyUsage", step, previous]))
            .run(bundleIdentifier: bundle, stores: stores, isStablySigned: { stablySigned }, begin: { begins }, say: say)
    }

    /// The installer's whole run: copy, and erase only after a copy that reported success.
    private func install(_ stores: FaultyStores) {
        guard (try? move(stores).copy()) != nil, !stores.hasEnded else { return }
        _ = try? move(stores).erase()
    }

    // MARK: The whole move

    func testAMoveBringsEverySettingTheReadingAndEverySignInAndLeavesNothingBehind() throws {
        // Arrange
        let stores = ownersStores()
        let original = try XCTUnwrap(stores.holdings[previous])
        var asked: [Int] = []

        // Act
        let summary = try move(stores).copy { asked.append($0) }
        let untouched = stores.holdings[previous] == original
        let left = try move(stores).erase()

        // Assert
        XCTAssertEqual(summary, CarryOver.Summary(settings: 4, reading: true, signIns: 3))
        XCTAssertEqual(asked, [3])
        XCTAssertTrue(untouched, "The copy changed something under the earlier identifier.")
        XCTAssertTrue(holds(original, current, stores))
        XCTAssertEqual(left, 0)
        XCTAssertEqual(stores.holdings[previous], FaultyStores.Holdings())
    }

    func testAMoveWithoutSignInsNeverAnnouncesAPrompt() throws {
        // Arrange
        let stores = FaultyStores()
        stores.holdings[previous] = FaultyStores.Holdings(settings: [CodeRabbitSession.ownerKey: "github:1001"])
        var asked: [Int] = []

        // Act
        let summary = try move(stores).copy { asked.append($0) }

        // Assert
        XCTAssertEqual(summary, CarryOver.Summary(settings: 1, reading: false, signIns: 0))
        XCTAssertEqual(asked, [])
    }

    // MARK: Faults at every point

    // Value: protects=every sign-in, setting and reading survives a fault at any one or two points of the move, and
    //   running the command again finishes it; fails_when=something is erased before its copy was read back, or an
    //   interrupted move cannot be finished; why_new=the move deletes the only copy of real sign-ins; seam=the
    //   stores; no_claim=the real Keychain and cfprefsd, and two faults of which one reports a success it did not have
    func testAFaultAtAnyTwoPointsOfTheMoveLosesNothingAndTheNextRunFinishesIt() throws {
        // Arrange: how many calls a move without a fault makes.
        let clean = ownersStores()
        let original = try XCTUnwrap(clean.holdings[previous])
        install(clean)
        let length = clean.calls
        XCTAssertGreaterThan(length, 25)
        let honest: [FaultyStores.Fault] = [.refusing, .endingBefore, .endingHalfway, .endingAfter, .losingPowerBefore,
                                            .losingPowerAfter]
        // Every pair takes a minute, so an ordinary run tries every single fault and every seventh pair.
        let step = ProcessInfo.processInfo.environment["MYUSAGE_ALL_FAULTS"] == nil ? 7 : 1
        let lock = NSLock()
        var runs = 0
        var counterexamples: [String] = []

        // Every first fault runs on a core of its own, because there are tens of thousands of combinations.
        DispatchQueue.concurrentPerform(iterations: honest.count * length) { index in
            let (first, at) = (honest[index / length], index % length)
            var found: [String] = []
            var done = 0
            for second in [nil] + honest.map(Optional.some) {
                for then in stride(from: second == nil ? 0 : (index + (second == .refusing ? 0 : 3)) % step,
                                   to: second == nil ? 1 : length, by: step) {
                    // Act: a run with a fault, a second one with another, then runs without any.
                    let stores = ownersStores()
                    // A mark that says complete is only ever on a copy that holds everything.
                    let isSafe = {
                        let whole = self.holds(original, self.current, stores)
                        return self.isComplete(stores) ? whole : self.holds(original, self.previous, stores)
                    }
                    stores.restart(faults: [at: first])
                    install(stores)
                    let afterOne = isSafe()
                    stores.restart(faults: second.map { [then: $0] } ?? [:])
                    install(stores)
                    let afterTwo = isSafe()
                    stores.restart()
                    install(stores)
                    stores.restart()
                    install(stores)
                    done += 1
                    if !afterOne || !afterTwo || !holds(original, current, stores)
                        || stores.holdings[previous] != FaultyStores.Holdings() {
                        found.append("\(first) at call \(at), then \(second.map { "\($0) at call \(then)" } ?? "nothing")")
                    }
                }
            }
            lock.withLock { runs += done; counterexamples += found }
        }

        // Assert
        XCTAssertEqual(counterexamples, [])
        XCTAssertGreaterThan(runs, 10_000)
        print("carry-over: \(runs) combinations of one and two faults, \(length) calls in a move without a fault")
    }

    // Value: protects=a write that reports success and wrote nothing, or half, is noticed before anything is erased;
    //   fails_when=the copy is marked complete without being read back; why_new=the preferences system reports
    //   success for writes that never reach the disk; seam=the stores; no_claim=a write that is lost after it read back
    func testAWriteThatOnlyClaimsToHaveHappenedNeverCostsTheEarlierData() throws {
        // Arrange
        let clean = ownersStores()
        let original = try XCTUnwrap(clean.holdings[previous])
        _ = try move(clean).copy()
        let length = clean.calls

        for fault in [FaultyStores.Fault.forgetting, .halving, .corrupting] {
            for at in 0..<length {
                // Act
                let stores = ownersStores()
                stores.restart(faults: [at: fault])
                let reported = (try? move(stores).copy()) != nil
                let markedTooEarly = !reported && stores.marks.contains(.complete) && !holds(original, current, stores)
                    && state(stores) != nil
                _ = reported ? try? move(stores).erase() : nil
                let safe = holds(original, previous, stores) || (isComplete(stores) && holds(original, current, stores))
                stores.restart()
                install(stores)

                // Assert
                XCTAssertTrue(safe, "\(fault) at call \(at) of the copy lost something")
                XCTAssertFalse(markedTooEarly, "\(fault) at call \(at) left a mark on a copy that is not whole")
                XCTAssertTrue(holds(original, current, stores), "\(fault) at call \(at) could not be repaired by a second run")
                XCTAssertEqual(stores.holdings[previous], FaultyStores.Holdings(), "\(fault) at call \(at) left something behind")
            }
        }
    }

    func testAnEraseThatOnlyClaimsToHaveHappenedIsReportedAsSomethingLeft() throws {
        // Arrange
        let clean = ownersStores()
        _ = try move(clean).copy()
        clean.restart()
        XCTAssertEqual(try move(clean).erase(), 0)
        let length = clean.calls
        var reported = 0

        for at in 0..<length {
            let stores = ownersStores()
            _ = try move(stores).copy()
            stores.restart(faults: [at: .forgetting])

            // Act
            let left = try? move(stores).erase()

            // Assert: the report and what is really there agree.
            let gone = stores.holdings[previous] == FaultyStores.Holdings()
            XCTAssertEqual(left == 0, gone, "The removal at call \(at) was forgotten and reported as done")
            reported += gone ? 0 : 1
        }
        XCTAssertEqual(reported, 5, "The mark, three sign-ins and the files can each be left out.")
    }

    // MARK: A refused or failed copy

    func testARefusedKeychainPromptLeavesTheEarlierAppAsItWasAndNoCopyOfASignIn() throws {
        // Arrange: the second of the three prompts is refused.
        let stores = ownersStores()
        let original = try XCTUnwrap(stores.holdings[previous])
        let probe = ownersStores()
        _ = try move(probe).copy()
        var refusedAt: Int?
        for at in 0..<probe.calls {
            let trial = ownersStores()
            trial.restart(faults: [at: .refusing])
            guard (try? move(trial).copy()) == nil else { continue }
            if trial.holdings[current]?.signIns.isEmpty == false { XCTFail("A failed copy at call \(at) kept a sign-in.") }
            refusedAt = refusedAt ?? (at > probe.calls / 2 ? at : nil)
        }
        stores.restart(faults: [try XCTUnwrap(refusedAt): .refusing])

        // Act
        XCTAssertThrowsError(try move(stores).copy())

        // Assert
        XCTAssertEqual(stores.holdings[previous], original)
        XCTAssertEqual(stores.holdings[current], FaultyStores.Holdings())
        XCTAssertThrowsError(try move(stores).erase()) { XCTAssertEqual($0 as? CarryOver.Failure, .notComplete) }
        XCTAssertEqual(stores.holdings[previous], original)
    }

    // Value: protects=the complete mark is the only permission to erase, so it must not exist before everything is in
    //   place; fails_when=the mark is written first, or before what was written is read back; why_new=two later checks
    //   would hide it; seam=the stores; no_claim=a mark that the preferences system reorders
    func testTheCompleteMarkIsWrittenOnlyAfterEverythingWasReadBack() throws {
        // Arrange
        let clean = ownersStores()
        _ = try move(clean).copy()
        let length = clean.calls
        XCTAssertEqual(clean.marks, [.complete])
        var markCall: Int?

        for fault in [FaultyStores.Fault.forgetting, .halving, .corrupting] {
            for at in 0..<length {
                // Act
                let stores = ownersStores()
                stores.restart(faults: [at: fault])
                let summary = try? move(stores).copy()

                // Assert: a write that went wrong ends the copy before the mark is even asked for. Only a fault of the
                // mark itself comes after it.
                guard summary == nil else { continue }
                guard stores.marks.contains(.complete) else { continue }
                XCTAssertEqual(markCall ?? at, at, "\(fault) at call \(at): the mark was written over a copy that is not whole")
                markCall = at
            }
        }
        XCTAssertNotNil(markCall)
    }

    func testAnInterruptedCopyIsNeverMarkedCompleteAndNothingMayBeErasedAfterIt() throws {
        // Arrange
        let clean = ownersStores()
        _ = try move(clean).copy()
        let last = clean.calls
        var interrupted = 0

        for at in 0..<last {
            let stores = ownersStores()
            let original = try XCTUnwrap(stores.holdings[previous])
            stores.restart(faults: [at: .endingAfter])

            // Act
            _ = try? move(stores).copy()
            stores.restart()

            // Assert
            guard state(stores) != .complete else {
                XCTAssertTrue(holds(original, current, stores), "call \(at)")
                continue
            }
            XCTAssertThrowsError(try move(stores).erase(), "call \(at)") { XCTAssertEqual($0 as? CarryOver.Failure, .notComplete) }
            XCTAssertEqual(stores.holdings[previous], original, "call \(at)")
            interrupted += state(stores) == .copying ? 1 : 0
        }
        XCTAssertGreaterThan(interrupted, 10)
    }

    func testAMoveFromAnIdentifierThatHoldsNothingStopsBeforeItWritesAnything() {
        // Arrange
        let stores = FaultyStores()

        // Act and assert
        XCTAssertThrowsError(try move(stores).copy()) { XCTAssertEqual($0 as? CarryOver.Failure, .nothingFound) }
        XCTAssertEqual(stores.holdings, [:])
    }

    func testAMoveNeverReplacesWhatTheOwnerAlreadyStoredUnderTheCurrentIdentifier() throws {
        for used in [FaultyStores.Holdings(settings: [CodeRabbitSession.ownerKey: "github:2002"]),
                     FaultyStores.Holdings(settings: [CodeRabbitSession.enrollmentKey: "1"]),
                     FaultyStores.Holdings(settings: [ClaudeConsoleAccounts.listKey: "[]"]),
                     FaultyStores.Holdings(settings: [MuseSession.connectedKey: "1"]),
                     FaultyStores.Holdings(signIns: ["muse": Data("newer-fake".utf8)])] {
            // Arrange
            let stores = ownersStores()
            let original = try XCTUnwrap(stores.holdings[previous])
            stores.holdings[current] = used

            // Act and assert
            XCTAssertThrowsError(try move(stores).copy()) { XCTAssertEqual($0 as? CarryOver.Failure, .alreadyInUse) }
            XCTAssertThrowsError(try move(stores).erase()) { XCTAssertEqual($0 as? CarryOver.Failure, .notComplete) }
            XCTAssertEqual(stores.holdings[current], used)
            XCTAssertEqual(stores.holdings[previous], original)
        }
    }

    func testAMoveGoesAheadWhenTheCurrentIdentifierOnlyHoldsWhatAnUnusedAppWrites() throws {
        // Arrange: an app that was opened once and never pressed.
        let stores = ownersStores()
        let original = try XCTUnwrap(stores.holdings[previous])
        stores.holdings[current] = FaultyStores.Holdings(settings: ["legacy-sources-removed-v1": "1"])

        // Act
        _ = try move(stores).copy()

        // Assert
        XCTAssertTrue(holds(original, current, stores))
    }

    // MARK: Running it again

    func testRunningTheMoveAgainNeverBringsOldDataBack() throws {
        // Arrange: after the move the owner removed an account and changed a setting.
        let stores = ownersStores()
        _ = try move(stores).copy()
        _ = try move(stores).erase()
        stores.holdings[current]?.signIns["muse"] = nil
        stores.holdings[current]?.settings["menu"] = "b"
        let changed = stores.holdings[current]

        // Act
        let summary = try move(stores).copy()
        let left = try move(stores).erase()

        // Assert
        XCTAssertEqual(summary, CarryOver.Summary())
        XCTAssertEqual(left, 0)
        XCTAssertEqual(stores.holdings[current], changed)
    }

    func testAnUnfinishedCopyStartsOverWithWhatTheEarlierAppHoldsNow() throws {
        // Arrange: a copy ended in the middle, and in the earlier app the owner then removed one account and renewed
        // another.
        let stores = ownersStores()
        stores.restart(faults: [15: .endingAfter])
        XCTAssertThrowsError(try move(stores).copy())
        XCTAssertEqual(state(stores), .copying)
        stores.restart()
        stores.holdings[previous]?.signIns["muse"] = nil
        stores.holdings[previous]?.settings[MuseSession.connectedKey] = nil
        stores.renew("cr-session", Data("renewed-fake".utf8), under: previous)

        // Act
        let summary = try move(stores).copy()

        // Assert
        XCTAssertEqual(summary.signIns, 2)
        XCTAssertEqual(stores.holdings[current]?.signIns,
                       ["cr-session": Data("renewed-fake".utf8), "claude-console:org-fake": Data("key-fake".utf8)])
    }

    /// What the owner could change by opening the earlier app again after the copy.
    private var laterChanges: [(String, (FaultyStores, String) -> Void)] {
        [("a new sign-in", { $0.renew("claude-console:org-new", Data("new-fake".utf8), under: $1) }),
         ("a sign-in saved anew under its name", { $0.renew("cr-session", Data("renewed-fake".utf8), under: $1) }),
         ("a changed setting", { $0.holdings[$1]?.settings["menu"] = "b" }),
         ("a new setting", { $0.holdings[$1]?.settings["added"] = "1" }),
         ("a new reading", { $0.hold(self.record(hourly: 9), under: $1) })]
    }

    func testDataThatAppearedUnderTheEarlierIdentifierAfterTheCopyIsNeverErased() throws {
        for (what, change) in laterChanges {
            // Arrange
            let stores = ownersStores()
            _ = try move(stores).copy()
            change(stores, previous)
            let changed = stores.holdings[previous]

            // Act and assert
            XCTAssertThrowsError(try move(stores).erase(), what) { XCTAssertEqual($0 as? CarryOver.Failure, .changedSince) }
            XCTAssertEqual(stores.holdings[previous], changed, what)
            XCTAssertFalse(stores.marks.contains(.erasing), "\(what): erasing was noted although nothing may be erased")
        }
    }

    func testSettingsThatChangeWhileTheMarkIsWrittenLetTheEarlierAppGoBackToo() throws {
        // Arrange: an owner without any sign-in, so only the settings are left to erase.
        let stores = FaultyStores()
        stores.holdings[previous] = FaultyStores.Holdings(settings: [CodeRabbitSession.ownerKey: "github:1001"])
        _ = try move(stores).copy()
        stores.onSettle = {
            stores.onSettle = nil
            stores.holdings[self.previous]?.settings["menu"] = "b"
        }

        // Act
        let status = try run("--erase-previous", stores)

        // Assert
        XCTAssertEqual(status, 3)
        XCTAssertEqual(stores.holdings[previous]?.settings["menu"], "b")
        XCTAssertEqual(try move(stores).copy().settings, 2)
    }

    func testTheEarlierAppUsedAgainBetweenTheCopyAndTheSwapIsCopiedAnewByTheNextRun() throws {
        for (what, change) in laterChanges {
            // Arrange: the copy was complete, the swap failed, and the earlier app went on.
            let stores = ownersStores()
            _ = try move(stores).copy()
            change(stores, previous)
            let newest = try XCTUnwrap(stores.holdings[previous])

            // Act
            _ = try move(stores).copy()
            let left = try move(stores).erase()

            // Assert
            XCTAssertTrue(holds(newest, current, stores), what)
            XCTAssertEqual(left, 0, what)
        }
    }

    func testAnInterruptedEraseNeverLetsACopyReplaceWhatOnlyTheCurrentIdentifierStillHolds() throws {
        // Arrange: one sign-in was already erased when the Mac stopped, and the earlier app was then used again.
        let stores = ownersStores()
        let original = try XCTUnwrap(stores.holdings[previous])
        _ = try move(stores).copy()
        stores.holdings[previous]?.signIns["muse"] = nil
        var mark = try XCTUnwrap(try move(stores).mark())
        mark.state = .erasing
        stores.holdings[current]?.mark = try JSONEncoder().encode(mark)
        let summary = try move(stores).copy()
        stores.holdings[previous]?.settings["menu"] = "b"

        // Act and assert: the installer must not go on over what cannot be brought together any more.
        XCTAssertEqual(summary, CarryOver.Summary())
        XCTAssertThrowsError(try move(stores).copy()) { XCTAssertEqual($0 as? CarryOver.Failure, .changedSince) }
        XCTAssertThrowsError(try move(stores).erase()) { XCTAssertEqual($0 as? CarryOver.Failure, .changedSince) }
        XCTAssertTrue(holds(original, current, stores))
    }

    func testAnAccountRemovedInTheEarlierAppBetweenTwoRunsDoesNotComeAlong() throws {
        // Arrange: the copy was complete, the swap failed, and the owner disconnected Muse in the earlier app.
        let stores = ownersStores()
        _ = try move(stores).copy()
        stores.holdings[previous]?.signIns["muse"] = nil
        stores.holdings[previous]?.settings[MuseSession.connectedKey] = nil

        // Act
        let summary = try move(stores).copy()

        // Assert
        XCTAssertEqual(summary.signIns, 2)
        XCTAssertEqual(stores.holdings[current]?.signIns.keys.sorted(), ["claude-console:org-fake", "cr-session"])
        XCTAssertEqual(try move(stores).erase(), 0)
    }

    func testDeletingTheEarlierItemsByHandNeverCostsTheOnlyCopies() throws {
        // Arrange: the copy was complete, the owner saw two sets of items in Keychain Access and deleted the earlier
        // ones, and the earlier app then changed a setting.
        let stores = ownersStores()
        let original = try XCTUnwrap(stores.holdings[previous])
        _ = try move(stores).copy()
        stores.holdings[previous]?.signIns = [:]
        stores.holdings[previous]?.settings["menu"] = "b"

        // Act
        _ = try move(stores).copy()
        let left = try move(stores).erase()

        // Assert
        XCTAssertEqual(stores.holdings[current]?.signIns, original.signIns)
        XCTAssertEqual(left, 0)
    }

    func testAFailedCopyNeverTakesBackTheOnlyCopies() throws {
        // Arrange: as above, and the copy that starts over fails at every single call.
        for at in 0..<60 {
            let stores = ownersStores()
            let original = try XCTUnwrap(stores.holdings[previous])
            _ = try move(stores).copy()
            stores.holdings[previous]?.signIns["muse"] = nil
            stores.holdings[previous]?.settings["menu"] = "b"
            stores.restart(faults: [at: .refusing])

            // Act
            _ = try? move(stores).copy()

            // Assert
            XCTAssertEqual(stores.holdings[current]?.signIns["muse"], original.signIns["muse"], "call \(at)")
        }
    }

    func testCopiesAnotherSignatureWroteAreNeitherTrustedNorAReasonToErase() throws {
        // Arrange: the first run was signed differently, so this build cannot read what it wrote.
        let stores = ownersStores()
        let original = try XCTUnwrap(stores.holdings[previous])
        _ = try move(stores).copy()
        for name in original.signIns.keys { stores.locked.insert(current + name) }

        // Act and assert: nothing is erased, not even the settings, and the next run copies with this signature.
        XCTAssertThrowsError(try move(stores).erase()) { XCTAssertEqual($0 as? CarryOver.Failure, .notTheSame) }
        XCTAssertEqual(stores.holdings[previous], original)
        XCTAssertEqual(try move(stores).copy().signIns, 3)
        XCTAssertEqual(stores.locked, [])
        XCTAssertEqual(try move(stores).erase(), 0)
        XCTAssertTrue(holds(original, current, stores))
    }

    func testAnEraseThatCannotReadTheCopiesKeepsTheSettingsOfWhatItKeeps() throws {
        // Arrange: erasing had begun, and the login keychain is locked now.
        let stores = ownersStores()
        let original = try XCTUnwrap(stores.holdings[previous])
        _ = try move(stores).copy()
        var mark = try XCTUnwrap(try move(stores).mark())
        mark.state = .erasing
        stores.holdings[current]?.mark = try JSONEncoder().encode(mark)
        for name in original.signIns.keys { stores.locked.insert(current + name) }

        // Act
        let left = try move(stores).erase()

        // Assert
        XCTAssertEqual(left, 4)
        XCTAssertEqual(stores.holdings[previous], original)
    }

    func testMyUsageOpenedWhileMacOSAsksStopsTheCopyAndKeepsTheOwnersData() throws {
        for (round, name) in ["claude-console:org-fake", "cr-session", "muse"].enumerated() {
            // Arrange: at one of the three prompts a build with the current identifier is opened and a sign-in renewed.
            let stores = ownersStores()
            let original = try XCTUnwrap(stores.holdings[previous])
            stores.whileAsking = { asked in
                guard asked == name else { return }
                stores.holdings[self.current]?.mark = try? JSONEncoder().encode(CarryOver.Mark(state: .opened))
                stores.renew("muse", Data("renewed-fake".utf8), under: self.current)
            }

            // Act and assert
            XCTAssertThrowsError(try move(stores).copy()) { XCTAssertEqual($0 as? CarryOver.Failure, .alreadyInUse) }
            XCTAssertEqual(stores.holdings[current]?.signIns["muse"], Data("renewed-fake".utf8), "prompt \(round)")
            XCTAssertEqual(state(stores), .opened)
            XCTAssertEqual(stores.holdings[previous], original)
        }
    }

    func testADiskThatFillsUpAtAnyPointLosesNothingAndTheNextRunFinishes() throws {
        // Arrange
        let clean = ownersStores()
        let original = try XCTUnwrap(clean.holdings[previous])
        install(clean)

        for at in 0..<clean.calls {
            // Act: from one call on nothing can be written or removed, then there is room again.
            let stores = ownersStores()
            stores.restart()
            stores.failsFrom = at
            install(stores)
            let safe = isComplete(stores) ? holds(original, current, stores) : holds(original, previous, stores)
            stores.restart()
            install(stores)
            stores.restart()
            install(stores)

            // Assert
            XCTAssertTrue(safe, "call \(at)")
            XCTAssertTrue(holds(original, current, stores), "call \(at)")
            XCTAssertEqual(stores.holdings[previous], FaultyStores.Holdings(), "call \(at)")
        }
    }

    func testEveryRunOfTheEraseWaitsForTheDiskBeforeItRemovesAnything() throws {
        for state in [CarryOver.Mark.State.complete, .erasing, .used] {
            // Arrange
            let stores = ownersStores()
            _ = try move(stores).copy()
            var mark = try XCTUnwrap(try move(stores).mark())
            mark.state = state
            stores.holdings[current]?.mark = try JSONEncoder().encode(mark)
            stores.restart()

            // Act
            _ = try move(stores).erase()

            // Assert
            XCTAssertEqual(stores.log, ["settle", "remove", "remove", "remove"], "\(state)")
        }
    }

    func testCopiesThatCannotBeTakenBackKeepTheMarkThatLetsTheNextRunFinish() throws {
        // Arrange: the third sign-in cannot be saved, and the two copies cannot be removed either.
        let stores = ownersStores()
        let original = try XCTUnwrap(stores.holdings[previous])
        stores.refusesRemovals = true
        stores.whileAsking = { if $0 == "muse" { stores.failsFrom = stores.calls; stores.faults = [:] } }
        XCTAssertThrowsError(try move(stores).copy())
        let copies = stores.holdings[current]?.signIns.count
        let leftState = state(stores)

        // Act: there is room again.
        stores.whileAsking = nil
        stores.refusesRemovals = false
        stores.restart()
        let summary = try move(stores).copy()

        // Assert
        XCTAssertEqual(copies, 2)
        XCTAssertEqual(leftState, .copying)
        XCTAssertEqual(summary.signIns, 3)
        XCTAssertEqual(try move(stores).erase(), 0)
        XCTAssertTrue(holds(original, current, stores))
    }

    func testAFailedCopyWhoseCopiesStayKeepsItsMarkEvenWhenThePreferencesCouldGo() throws {
        // Arrange: only the sign-ins cannot be removed, as when the Keychain refuses and the disk does not.
        let stores = ownersStores()
        stores.refusesRemovals = true
        stores.whileAsking = { name in
            guard name == "muse" else { return }
            stores.holdings[self.previous]?.signIns["muse"] = nil
        }

        // Act
        XCTAssertThrowsError(try move(stores).copy())

        // Assert
        XCTAssertEqual(stores.holdings[current]?.signIns.count, 2)
        XCTAssertEqual(state(stores), .copying)
    }

    func testTheSettingsNameTheSignInsTheyBelongTo() {
        // Arrange
        let listed: [String: Any] = [CodeRabbitSession.ownerKey: "github:1001", MuseSession.connectedKey: true,
                                     ClaudeConsoleAccounts.listKey: Data(#"[{"id":"org-fake"}]"#.utf8)]
        let names = ["cr-session", "muse", "claude-console:org-fake", "claude-console:org-other", "unknown"]

        // Act
        let named = names.map { CarryOver.isNamed($0, by: listed) }
        let none = names.map { CarryOver.isNamed($0, by: ["menu": "a", CodeRabbitSession.ownerKey: ""]) }
        let unreadable = CarryOver.isNamed("claude-console:org-fake", by: [ClaudeConsoleAccounts.listKey: Data("?".utf8)])

        // Assert
        XCTAssertEqual(named, [true, true, true, false, false])
        XCTAssertEqual(none, [false, false, false, false, false])
        XCTAssertTrue(unreadable, "A list that cannot be read may name the account.")
    }

    func testAfterMyUsageWasOpenedACopyNeverReplacesItsData() throws {
        // Arrange: the copy was complete, MyUsage was opened before anything was erased, and the earlier app too.
        let stores = ownersStores()
        _ = try move(stores).copy()
        let defaults = isolatedDefaults()
        defaults.set(stores.holdings[current]?.mark, forKey: CarryOver.stateKey)
        CarryOver.noteLaunch(in: defaults)
        stores.holdings[current]?.mark = defaults.data(forKey: CarryOver.stateKey)
        stores.holdings[current]?.signIns["muse"] = Data("renewed-fake".utf8)
        stores.holdings[previous]?.settings["menu"] = "b"
        let opened = stores.holdings[current]

        // Act and assert: the earlier app holds something newer, so the installer must not replace it either.
        XCTAssertEqual(state(stores), .used)
        XCTAssertThrowsError(try move(stores).copy()) { XCTAssertEqual($0 as? CarryOver.Failure, .changedSince) }
        XCTAssertEqual(stores.holdings[current], opened)
    }

    func testOpeningMyUsageChangesNoOtherMark() throws {
        for state in [CarryOver.Mark.State.erasing, .used, .opened] {
            // Arrange
            let defaults = isolatedDefaults()
            let before = try JSONEncoder().encode(CarryOver.Mark(state: state))
            defaults.set(before, forKey: CarryOver.stateKey)

            // Act
            CarryOver.noteLaunch(in: defaults)

            // Assert
            XCTAssertEqual(defaults.data(forKey: CarryOver.stateKey), before)
        }
        let untouched = isolatedDefaults()
        CarryOver.noteLaunch(in: untouched)
        XCTAssertNil(untouched.object(forKey: CarryOver.stateKey))
    }

    func testNothingIsErasedWhenAPartOfTheCopyIsGone() throws {
        let losses: [(String, (FaultyStores) -> Void)] = [
            ("a sign-in", { $0.holdings[self.current]?.signIns["muse"] = nil }),
            ("a setting", { $0.holdings[self.current]?.settings["menu"] = nil }),
            ("the reading", { $0.holdings[self.current]?.reading = nil })
        ]
        for (what, lose) in losses {
            // Arrange
            let stores = ownersStores()
            let original = try XCTUnwrap(stores.holdings[previous])
            _ = try move(stores).copy()
            lose(stores)

            // Act and assert: nothing goes, and the next run copies everything once more.
            XCTAssertThrowsError(try move(stores).erase(), what) { XCTAssertEqual($0 as? CarryOver.Failure, .notTheSame) }
            XCTAssertEqual(stores.holdings[previous], original, what)
            _ = try move(stores).copy()
            XCTAssertTrue(holds(original, current, stores), what)
            XCTAssertEqual(try move(stores).erase(), 0, what)
        }
    }

    func testASignInTheOwnerRemovedInMyUsageGoesUnderTheEarlierIdentifierToo() throws {
        // Arrange: MyUsage was opened before anything was erased, and the owner disconnected Muse in it.
        let stores = ownersStores()
        _ = try move(stores).copy()
        var mark = try XCTUnwrap(try move(stores).mark())
        mark.state = .used
        stores.holdings[current]?.mark = try JSONEncoder().encode(mark)
        stores.holdings[current]?.signIns["muse"] = nil
        stores.holdings[current]?.settings[MuseSession.connectedKey] = nil

        // Act
        let left = try move(stores).erase()

        // Assert
        XCTAssertEqual(left, 0)
        XCTAssertEqual(stores.holdings[previous], FaultyStores.Holdings())
    }

    func testASignInTheOwnerRemovedIsNotTakenForOneThatCannotBeRead() throws {
        // Arrange: the settings no longer name it, and an item is there that macOS would have to ask for.
        let stores = ownersStores()
        _ = try move(stores).copy()
        var mark = try XCTUnwrap(try move(stores).mark())
        mark.state = .used
        stores.holdings[current]?.mark = try JSONEncoder().encode(mark)
        stores.holdings[current]?.settings[MuseSession.connectedKey] = nil
        stores.locked = [current + "muse"]

        // Act
        _ = try move(stores).erase()

        // Assert
        XCTAssertEqual(stores.holdings[previous]?.signIns, ["muse": Data("muse-fake".utf8)])
    }

    func testASignInWhoseCopyIsGoneWhileTheSettingsNameItStaysUnderTheEarlierIdentifier() throws {
        // Arrange: MyUsage was opened before anything was erased, and the copy of a connected account is gone.
        let stores = ownersStores()
        _ = try move(stores).copy()
        var mark = try XCTUnwrap(try move(stores).mark())
        mark.state = .used
        stores.holdings[current]?.mark = try JSONEncoder().encode(mark)
        stores.holdings[current]?.signIns["muse"] = nil

        // Act
        let left = try move(stores).erase()

        // Assert: the sign-in stays, and so do the settings without which the earlier app would delete it.
        XCTAssertEqual(left, 2)
        XCTAssertEqual(stores.holdings[previous]?.signIns, ["muse": Data("muse-fake".utf8)])
        XCTAssertEqual(stores.holdings[previous]?.settings.count, 4)
    }

    func testMyUsageOpenedDuringAnUnfinishedCopyKeepsWhatTheOwnerStoredInIt() throws {
        // Arrange: a copy ended in the middle, a build with the current identifier was opened, and a sign-in added.
        let stores = ownersStores()
        let original = try XCTUnwrap(stores.holdings[previous])
        stores.restart(faults: [15: .endingAfter])
        XCTAssertThrowsError(try move(stores).copy())
        stores.restart()
        let defaults = isolatedDefaults()
        defaults.set(stores.holdings[current]?.mark, forKey: CarryOver.stateKey)
        CarryOver.noteLaunch(in: defaults)
        stores.holdings[current]?.mark = defaults.data(forKey: CarryOver.stateKey)
        stores.renew("claude-console:org-new", Data("new-fake".utf8), under: current)
        let opened = stores.holdings[current]

        // Act and assert
        XCTAssertEqual(state(stores), .opened)
        XCTAssertThrowsError(try move(stores).copy()) { XCTAssertEqual($0 as? CarryOver.Failure, .alreadyInUse) }
        XCTAssertThrowsError(try move(stores).erase()) { XCTAssertEqual($0 as? CarryOver.Failure, .notComplete) }
        XCTAssertEqual(stores.holdings[current], opened)
        XCTAssertEqual(stores.holdings[previous], original)
    }

    func testNothingIsCopiedOrErasedWhileTheEarlierAppRuns() throws {
        // Arrange
        let stores = ownersStores()
        let original = try XCTUnwrap(stores.holdings[previous])
        stores.running = [previous]

        // Act and assert: before the copy, and again before the erasing.
        XCTAssertThrowsError(try move(stores).copy()) { XCTAssertEqual($0 as? CarryOver.Failure, .stillRunning) }
        XCTAssertNil(stores.holdings[current])
        stores.running = []
        _ = try move(stores).copy()
        stores.running = [previous]
        XCTAssertThrowsError(try move(stores).erase()) { XCTAssertEqual($0 as? CarryOver.Failure, .stillRunning) }
        XCTAssertEqual(stores.holdings[previous], original)
    }

    func testNothingIsCopiedTakenBackOrErasedWhileMyUsageIsOpen() throws {
        // Arrange: the lock's file is gone, so nothing but this keeps an open MyUsage and the move apart.
        let stores = ownersStores()
        let original = try XCTUnwrap(stores.holdings[previous])
        stores.running = [current]

        // Act and assert: before the copy, while macOS asks, and before the erasing.
        XCTAssertThrowsError(try move(stores).copy()) { XCTAssertEqual($0 as? CarryOver.Failure, .open) }
        XCTAssertNil(stores.holdings[current])
        stores.running = []
        stores.whileAsking = { _ in
            stores.running = [self.current]
            stores.renew("muse", Data("newer-fake".utf8), under: self.current)
        }
        XCTAssertThrowsError(try move(stores).copy()) { XCTAssertEqual($0 as? CarryOver.Failure, .open) }
        XCTAssertEqual(stores.holdings[current]?.signIns, ["muse": Data("newer-fake".utf8)])
        XCTAssertEqual(stores.holdings[previous], original)
        stores.whileAsking = nil
        stores.running = []
        stores.holdings[current] = nil
        _ = try move(stores).copy()
        stores.running = [current]
        XCTAssertThrowsError(try move(stores).erase()) { XCTAssertEqual($0 as? CarryOver.Failure, .open) }
        XCTAssertEqual(stores.holdings[previous], original)
    }

    func testMyUsageOpenedWhileTheCopiesAreReadBackKeepsItsMark() throws {
        // Arrange
        let stores = ownersStores()
        let original = try XCTUnwrap(stores.holdings[previous])
        let opened = try JSONEncoder().encode(CarryOver.Mark(state: .opened))
        stores.onSilentRead = { stores.holdings[self.current]?.mark = opened }

        // Act and assert
        XCTAssertThrowsError(try move(stores).copy()) { XCTAssertEqual($0 as? CarryOver.Failure, .alreadyInUse) }
        XCTAssertEqual(state(stores), .opened)
        XCTAssertEqual(stores.holdings[previous], original)
        XCTAssertEqual(stores.holdings[current]?.signIns.count, 3)
    }

    func testMyUsageOpenedBeforeTheFirstPromptLosesNoSignInToTheStaleOnes() throws {
        // Arrange: an unfinished copy left a sign-in the earlier app no longer has, and MyUsage opens while the mark is
        // being written to the disk.
        let stores = ownersStores()
        stores.restart(faults: [17: .endingAfter])
        XCTAssertThrowsError(try move(stores).copy())
        XCTAssertFalse(try XCTUnwrap(stores.holdings[current]).signIns.isEmpty)
        let name = try XCTUnwrap(stores.holdings[current]?.signIns.keys.first)
        stores.restart()
        stores.holdings[previous]?.signIns[name] = nil
        stores.holdings[previous]?.settings[ClaudeConsoleAccounts.listKey] = nil
        stores.holdings[previous]?.settings[CodeRabbitSession.ownerKey] = nil
        stores.onSettle = { stores.running = [self.current] }

        // Act and assert
        XCTAssertThrowsError(try move(stores).copy()) { XCTAssertEqual($0 as? CarryOver.Failure, .open) }
        XCTAssertNotNil(stores.holdings[current]?.signIns[name])
    }

    func testAnEraseThatRemovedNothingYetLetsTheEarlierAppGoBack() throws {
        // Arrange: the earlier app starts while the mark is being written to the disk, and saves a sign-in.
        let stores = ownersStores()
        _ = try move(stores).copy()
        stores.onSettle = {
            stores.onSettle = nil
            stores.renew("muse", Data("renewed-fake".utf8), under: self.previous)
        }

        // Act
        let status = try run("--erase-previous", stores)
        let summary = try move(stores).copy()

        // Assert: the installer puts the earlier app back, and the next run copies what it holds now.
        XCTAssertEqual(status, 3)
        XCTAssertEqual(summary.signIns, 3)
        XCTAssertEqual(stores.holdings[current]?.signIns["muse"], Data("renewed-fake".utf8))
        XCTAssertEqual(try move(stores).erase(), 0)
    }

    func testAnEraseStopsAtTheMomentTheEarlierAppSavesASignInAnew() throws {
        // Arrange: the second removal is about to happen when the earlier app stores a new session under its name.
        let stores = ownersStores()
        _ = try move(stores).copy()
        stores.beforeRemoval = { count in
            if count == 0 { stores.renew("muse", Data("renewed-fake".utf8), under: self.previous) }
        }

        // Act and assert
        XCTAssertThrowsError(try move(stores).erase()) { XCTAssertEqual($0 as? CarryOver.Failure, .changedSince) }
        XCTAssertEqual(stores.holdings[previous]?.signIns["muse"], Data("renewed-fake".utf8))
        XCTAssertFalse(stores.holdings[previous]?.settings.isEmpty ?? true)
    }

    func testAnIdentifierMyUsageWasNeverUsedUnderIsNotTakenForAnEarlierOne() throws {
        // Arrange: another app's preferences, and sign-ins whose settings are gone.
        for holdings in [FaultyStores.Holdings(settings: ["menu": "a"], folder: true),
                         FaultyStores.Holdings(signIns: ["cr-session": Data("sess-fake".utf8)])] {
            let stores = FaultyStores()
            stores.holdings[previous] = holdings

            // Act and assert
            XCTAssertThrowsError(try move(stores).copy()) { XCTAssertEqual($0 as? CarryOver.Failure, .nothingFound) }
            XCTAssertEqual(stores.holdings, [previous: holdings])
        }
    }

    // MARK: Fingerprints

    func testAFingerprintDoesNotDependOnTheOrderAndChangesWithEveryValue() {
        // Arrange
        let one: [String: Any] = ["a": "1", "b": Data([1, 2]), "c": true, "d": Date(timeIntervalSince1970: 5), "e": ["x": 1, "y": 2]]
        var other: [String: Any] = ["e": ["y": 2, "x": 1], "d": Date(timeIntervalSince1970: 5), "c": true]
        other["b"] = Data([1, 2])
        other["a"] = "1"
        let variants: [[String: Any]] = [["a": "2"], ["b": Data([1, 3])], ["c": false], ["d": Date(timeIntervalSince1970: 6)],
                                         ["e": ["x": 1, "y": 3]], ["f": "new"]]

        // Act
        let prints = variants.map { CarryOver.fingerprint(one.merging($0) { _, new in new }) }

        // Assert
        XCTAssertEqual(CarryOver.fingerprint(one), CarryOver.fingerprint(other))
        XCTAssertEqual(Set(prints + [CarryOver.fingerprint(one)]).count, 7)
        XCTAssertNotEqual(CarryOver.fingerprint(record(hourly: 4)), CarryOver.fingerprint(record(hourly: 5)))
        XCTAssertEqual(CarryOver.fingerprint(nil as SavedUsage?), "")
    }

    // MARK: The command

    func testOnlyTheInstallersTwoCallsAreTakenForACommand() {
        // Act and assert
        XCTAssertEqual(CarryOver.Command(arguments: ["MyUsage", "--carry-over-from", previous])?.step, .copy)
        XCTAssertEqual(CarryOver.Command(arguments: ["MyUsage", "--erase-previous", previous])?.step, .erase)
        for ordinary in [["MyUsage"], ["MyUsage", "--show"], ["MyUsage", "--carry-over-from"],
                         ["MyUsage", "--carry-over-from", "a.b", "--show"], ["MyUsage", "--show", "a.b"]] {
            XCTAssertNil(CarryOver.Command(arguments: ordinary), "\(ordinary)")
        }
    }

    func testTheCommandReadsNothingOutsideTheInstalledApp() throws {
        for identifier in [nil, "com.apple.dt.xctest.tool", previous] {
            // Arrange
            let stores = ownersStores()
            let command = try XCTUnwrap(CarryOver.Command(arguments: ["MyUsage", "--carry-over-from", previous]))
            var lines: [String] = []

            // Act
            let status = command.run(bundleIdentifier: identifier, stores: stores, isStablySigned: { true },
                                     begin: { .held }) { lines.append($0) }

            // Assert
            XCTAssertEqual(status, 1)
            XCTAssertEqual(stores.calls, 0)
            XCTAssertTrue(lines.joined().hasPrefix("DEV_STORES"))
        }
    }

    func testTheCommandRefusesWhatIsNotAnEarlierIdentifier() throws {
        for text in ["", "before", "../../Documents", "io.laststance", "io.laststance.", "io.laststance./..",
                     "io.laststance.a/b", "io.laststance.a.b", "com.example.before", "io.laststance.before\n", current,
                     "io.laststance.myusage", "io.laststance.MYUSAGE", "IO.laststance.Before"] {
            // Arrange
            let stores = ownersStores()
            let command = try XCTUnwrap(CarryOver.Command(arguments: ["MyUsage", "--erase-previous", text]))

            // Act
            let status = command.run(bundleIdentifier: current, stores: stores, isStablySigned: { true }, begin: { .held }) { _ in }

            // Assert
            XCTAssertEqual(status, 2, text)
            XCTAssertEqual(stores.calls, 0, text)
        }
    }

    func testASecondInstallAtTheSameTimeReadsNothing() throws {
        // Arrange: another step holds the lock, or the lock's file cannot be opened.
        for (outcome, sentence) in [
            (MoveLock.Outcome.taken, "MyUsage is open, or another install is moving data right now; nothing was read. Quit MyUsage and run this again"),
            (.unavailable, "the file \(MoveLock().path) cannot be opened; nothing was read. Remove it and run this again")
        ] {
            let stores = ownersStores()
            var lines: [String] = []

            // Act
            let status = try run("--carry-over-from", stores, begins: outcome) { lines.append($0) }

            // Assert
            XCTAssertEqual(status, 1)
            XCTAssertEqual(stores.calls, 0)
            XCTAssertEqual(lines, [sentence])
        }
    }

    func testABuildTheNextOneCannotFollowMovesNothing() throws {
        for step in ["--carry-over-from", "--erase-previous"] {
            // Arrange: signed ad hoc, so no later build could read what it copies.
            let stores = ownersStores()
            var lines: [String] = []

            // Act
            let status = try run(step, stores, stablySigned: false) { lines.append($0) }

            // Assert
            XCTAssertEqual(status, 1)
            XCTAssertEqual(stores.calls, 0)
            XCTAssertEqual(lines, ["this build is signed ad hoc, so the next one could not read the sign-ins it copies; nothing was read"])
        }
    }

    func testAnOpenMyUsageAndAMoveKeepEachOtherOut() throws {
        // Arrange
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("MyUsageTests-" + UUID().uuidString).path
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        let other = path + "-2"
        addTeardownBlock { try? FileManager.default.removeItem(atPath: other) }

        // Act: two open copies of MyUsage, then a move. On another lock a move, then MyUsage and a second move.
        let opened = [MoveLock(path: path).hold(LOCK_SH), MoveLock(path: path).hold(LOCK_SH), MoveLock(path: path).hold(LOCK_EX)]
        let moved = [MoveLock(path: other).hold(LOCK_EX), MoveLock(path: other).hold(LOCK_SH), MoveLock(path: other).hold(LOCK_EX)]
        let nowhere = MoveLock(path: "/nowhere/lock").hold(LOCK_EX)

        // Assert
        XCTAssertEqual(opened, [.held, .held, .taken])
        XCTAssertEqual(moved, [.held, .taken, .taken])
        XCTAssertEqual(nowhere, .unavailable)
    }

    func testAnEraseThatFindsTheEarlierAppUsedAgainTellsTheInstallerToPutItBack() throws {
        // Arrange
        let stores = ownersStores()
        _ = try move(stores).copy()
        stores.renew("muse", Data("renewed-fake".utf8), under: previous)

        // Act: before MyUsage was opened, and after.
        let early = try run("--erase-previous", stores)
        var mark = try XCTUnwrap(try move(stores).mark())
        mark.state = .used
        stores.holdings[current]?.mark = try JSONEncoder().encode(mark)
        let late = try run("--erase-previous", stores)

        // Assert
        XCTAssertEqual(early, 3)
        XCTAssertEqual(late, 1)
    }

    func testTheCommandSaysInCountsHowEachStepEndedAndNamesNoSignIn() throws {
        // Arrange
        let stores = ownersStores()
        var lines: [String] = []

        // Act
        let statuses = try ["--erase-previous", "--carry-over-from", "--carry-over-from", "--erase-previous"].map { step in
            stores.restart()
            return try run(step, stores) { lines.append($0) }
        }

        // Assert
        XCTAssertEqual(statuses, [1, 0, 0, 0])
        XCTAssertEqual(lines, [
            "nothing was erased, because no copy is complete. Run this again",
            "macOS asks once for each stored sign-in (3). Enter your login password and choose Allow",
            "copied and read back: 4 settings, 1 saved reading, 3 sign-ins",
            "everything was already copied",
            "nothing is left under io.laststance.Before"
        ])
        for secret in ["fake", "cr-session", "claude-console", "github:1001"] {
            XCTAssertFalse(lines.joined().contains(secret), secret)
        }
    }

    func testAnEraseThatLeavesSomethingEndsWithAStatusTheInstallerCanWarnAbout() throws {
        // Arrange: MyUsage was opened before anything was erased, and the copy of a connected account is gone.
        let stores = ownersStores()
        _ = try move(stores).copy()
        var mark = try XCTUnwrap(try move(stores).mark())
        mark.state = .used
        stores.holdings[current]?.mark = try JSONEncoder().encode(mark)
        stores.holdings[current]?.signIns["muse"] = nil
        var lines: [String] = []

        // Act
        let status = try run("--erase-previous", stores) { lines.append($0) }

        // Assert: the sign-in, and the settings without which the earlier app would delete it.
        XCTAssertEqual(status, 1)
        XCTAssertEqual(lines, ["still stored under io.laststance.Before: 2. Run this again, and allow the change if macOS asks. "
                               + "What stays even then can be deleted in Keychain Access"])
    }

    func testEveryFailureOfTheCommandHasItsOwnSentence() {
        // Arrange
        let errors: [Error] = [CarryOver.Failure.nothingFound, CarryOver.Failure.alreadyInUse, CarryOver.Failure.notTheSame,
                               CarryOver.Failure.notComplete, CarryOver.Failure.changedSince,
                               CarryOver.Failure.stillRunning, CarryOver.Failure.open, VaultError.locked,
                               VaultError.failed(code: "keychain:add:-25299")]

        // Act
        let sentences = errors.map { CarryOver.Command.sentence(for: $0, previous: previous) }

        // Assert
        XCTAssertEqual(Set(sentences).count, 9)
        XCTAssertEqual(sentences.last, "stopped with error=keychain:add:-25299")
        XCTAssertFalse(sentences.contains(""))
    }

    // MARK: The system's preferences, files and saved reading

    /// Both identifiers' real preferences and files in a temporary folder, with the Keychain in memory.
    ///
    /// Each test has two identifiers of its own. A saved reading's grant is a semaphore named after the identifier, so
    /// the installed app's identifier would reach the installed app's grant.
    private struct Places {
        let previous: String
        let current: String
        let folder: URL
        let secrets: ServiceSecrets
        let stores: SystemCarryOverStores
        let previousDefaults: UserDefaults
        let currentDefaults: UserDefaults
        let previousCache: UsageCache
        let currentCache: UsageCache
    }

    /// Keychain services in memory. An item belongs to the identifier that saved it, and reading one of another
    /// identifier needs the owner's permission.
    private final class ServiceSecrets: CarryOverSecrets {
        struct Item: Equatable { var data: Data; var label: String; var foreign: Bool }
        var services: [String: [String: Item]] = [:]
        private(set) var asked = 0
        private var saves = 0
        private var stamps: [String: Int] = [:]

        func stamps(service: String) throws -> [String: String] {
            (services[service] ?? [:]).keys.reduce(into: [:]) { $0[$1] = "\(stamps[service + $1] ?? 0)" }
        }

        func names(service: String) throws -> [String] { try stamps(service: service).keys.sorted() }

        func load(_ name: String, service: String, asking: Bool) throws -> Data? {
            guard let item = services[service]?[name] else { return nil }
            guard asking || !item.foreign else { throw VaultError.locked }
            if item.foreign { asked += 1 }
            return item.data
        }

        func save(_ data: Data, _ name: String, service: String, label: String) throws {
            services[service, default: [:]][name] = Item(data: data, label: label, foreign: false)
            saves += 1
            stamps[service + name] = saves
        }

        func delete(_ name: String, service: String) throws { services[service]?[name] = nil }
    }

    private func makePlaces() throws -> Places {
        let (previous, current) = ("com.example.before-" + UUID().uuidString, "com.example.now-" + UUID().uuidString)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MyUsageTests-" + UUID().uuidString)
        let preferences = folder.appendingPathComponent("Preferences")
        let support = folder.appendingPathComponent("Support")
        for url in [preferences, support] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        // A domain named by a path keeps its file at that path, so both files lie where the stores look for them.
        let suite = { @Sendable (identifier: String) in preferences.appendingPathComponent(identifier).path }
        let previousDefaults = try XCTUnwrap(UserDefaults(suiteName: suite(previous)))
        let currentDefaults = try XCTUnwrap(UserDefaults(suiteName: suite(current)))
        let previousCache = UsageCache(defaults: previousDefaults,
                                       failureDirectory: support.appendingPathComponent("\(previous)/FailedCacheWrites"),
                                       grantScope: UsageCache.GrantScope(identifier: previous, prefix: "rb", domain: "standard"))
        let currentCache = UsageCache(defaults: currentDefaults,
                                      failureDirectory: support.appendingPathComponent("\(current)/FailedCacheWrites"),
                                      grantScope: UsageCache.GrantScope(identifier: current, domain: "standard"))
        let secrets = ServiceSecrets()
        let stores = SystemCarryOverStores(current: current, support: support, preferences: preferences, secrets: secrets,
                                           domainName: suite, currentDefaults: currentDefaults)
        addTeardownBlock {
            previousCache.discard()
            currentCache.discard()
            for identifier in [previous, current] {
                UserDefaults.standard.removePersistentDomain(forName: suite(identifier))
                CFPreferencesAppSynchronize(suite(identifier) as CFString)
            }
            try? FileManager.default.removeItem(at: folder)
        }
        return Places(previous: previous, current: current, folder: folder, secrets: secrets, stores: stores, previousDefaults: previousDefaults,
                      currentDefaults: currentDefaults, previousCache: previousCache, currentCache: currentCache)
    }

    private func move(_ places: Places) -> CarryOver {
        CarryOver(previous: places.previous, current: places.current, stores: places.stores)
    }

    /// Writes what the earlier app would have stored, under the earlier identifier.
    private func fill(_ places: Places) throws {
        places.previousDefaults.set("github:1001", forKey: CodeRabbitSession.ownerKey)
        places.previousDefaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        places.previousDefaults.set(Data("[]".utf8), forKey: ClaudeConsoleAccounts.listKey)
        places.previousDefaults.set(Date(timeIntervalSince1970: 1_796_000_000), forKey: MuseSession.searchHeldUntilKey)
        places.previousDefaults.set(["x": 1, "y": 2], forKey: "nested")
        try places.previousCache.save(record())
        places.secrets.services[places.previous] = [
            "cr-session": .init(data: Data("sess-fake".utf8), label: "An earlier label", foreign: true),
            "claude-console:org-fake": .init(data: Data("key-fake".utf8), label: "An earlier label", foreign: true),
            "muse": .init(data: Data("muse-fake".utf8), label: "An earlier label", foreign: true),
            "unknown": .init(data: Data("other-fake".utf8), label: "An earlier label", foreign: true)
        ]
    }

    func testTheRealStoresCarryEveryTypeOfSettingAndTheReadingTheAppWillShow() throws {
        // Arrange
        let places = try makePlaces()
        try fill(places)

        // Act
        let summary = try move(places).copy()

        // Assert: what the app reads at its next launch.
        XCTAssertEqual(summary, CarryOver.Summary(settings: 5, reading: true, signIns: 4))
        XCTAssertEqual(places.currentDefaults.string(forKey: CodeRabbitSession.ownerKey), "github:1001")
        XCTAssertEqual(places.currentDefaults.object(forKey: CodeRabbitSession.enrollmentKey) as? Bool, true)
        XCTAssertEqual(places.currentDefaults.data(forKey: ClaudeConsoleAccounts.listKey), Data("[]".utf8))
        XCTAssertEqual(places.currentDefaults.object(forKey: MuseSession.searchHeldUntilKey) as? Date,
                       Date(timeIntervalSince1970: 1_796_000_000))
        XCTAssertEqual(places.currentDefaults.dictionary(forKey: "nested") as? [String: Int], ["x": 1, "y": 2])
        XCTAssertEqual(CarryOver.fingerprint(places.currentCache.snapshot()), CarryOver.fingerprint(record()))
        XCTAssertEqual(CarryOver.fingerprint(places.previousCache.snapshot()), CarryOver.fingerprint(record()))
    }

    func testMacOSAsksOncePerSignInAndEachCopyCarriesMyUsagesOwnLabel() throws {
        // Arrange
        let places = try makePlaces()
        try fill(places)

        // Act
        _ = try move(places).copy()

        // Assert
        XCTAssertEqual(places.secrets.asked, 4)
        XCTAssertEqual(places.secrets.services[places.current], [
            "cr-session": .init(data: Data("sess-fake".utf8), label: "MyUsage CodeRabbit session", foreign: false),
            "claude-console:org-fake": .init(data: Data("key-fake".utf8), label: "MyUsage Claude Console session", foreign: false),
            "muse": .init(data: Data("muse-fake".utf8), label: "MyUsage Muse session", foreign: false),
            "unknown": .init(data: Data("other-fake".utf8), label: "MyUsage session", foreign: false)
        ])
    }

    func testErasingLeavesNoPreferencesFileNoFolderAndNoSignInOfTheEarlierIdentifier() throws {
        // Arrange
        let places = try makePlaces()
        try fill(places)
        _ = try move(places).copy()

        // Act
        let left = try move(places).erase()

        // Assert
        XCTAssertEqual(left, 0)
        XCTAssertEqual(try places.secrets.names(service: places.previous), [])
        XCTAssertEqual(try places.stores.domain(places.previous).count, 0)
        XCTAssertNil(places.previousCache.snapshot())
        let names = try FileManager.default.subpathsOfDirectory(atPath: places.folder.path)
        XCTAssertFalse(names.contains { $0.contains(places.previous) }, "\(names)")
        XCTAssertEqual(CarryOver.fingerprint(places.currentCache.snapshot()), CarryOver.fingerprint(record()))
        XCTAssertEqual(try places.secrets.names(service: places.current).count, 4)
    }

    func testAReadingTheEarlierAppWouldNotShowIsNotCarriedAndDoesNotStopTheMove() throws {
        // Arrange: a failed save left its marker, so the earlier app shows no reading.
        let places = try makePlaces()
        try fill(places)
        let marker = places.folder.appendingPathComponent("Support/\(places.previous)/FailedCacheWrites/chrome")
        try Data().write(to: marker)

        // Act
        let summary = try move(places).copy()
        let left = try move(places).erase()

        // Assert
        XCTAssertEqual(summary, CarryOver.Summary(settings: 5, reading: false, signIns: 4))
        XCTAssertNil(places.currentCache.snapshot())
        XCTAssertEqual(left, 0)
    }

    func testSettingsThatCannotBeReadAreNeverTakenForNoSettings() throws {
        // Arrange: the file is there, and the preferences system answers as if there were no domain.
        let places = try makePlaces()
        try fill(places)
        let file = places.folder.appendingPathComponent("Preferences/\(places.previous).plist")
        let kept = NSDictionary(dictionary: [CodeRabbitSession.ownerKey: "github:1001"])
        var blind = places.stores
        blind.domainName = { _ in places.folder.appendingPathComponent("nowhere").path }
        // The file says otherwise, or it cannot be read at all.
        let contents: [() throws -> Void] = [{ XCTAssertTrue(kept.write(to: file, atomically: true)) },
                                             { try Data("not a property list".utf8).write(to: file) }]
        for write in contents {
            try write()

            // Act and assert
            XCTAssertThrowsError(try blind.domain(places.previous)) {
                XCTAssertEqual($0 as? VaultError, .failed(code: "preferences:read"))
            }
            XCTAssertTrue(blind.hasFiles(places.previous))
        }
    }

    func testAFileThatCannotBeReadDoesNotStopAMoveWhoseSettingsWereRead() throws {
        // Arrange
        let places = try makePlaces()
        try fill(places)
        XCTAssertEqual(CFPreferencesAppSynchronize(places.stores.domainName(places.previous) as CFString), true)
        var elsewhere = places.stores
        let folder = places.folder.appendingPathComponent("Unreadable")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not a property list".utf8).write(to: folder.appendingPathComponent("\(places.previous).plist"))
        elsewhere.preferences = folder

        // Act
        let values = try elsewhere.domain(places.previous)

        // Assert
        XCTAssertEqual(values[CodeRabbitSession.ownerKey] as? String, "github:1001")
    }

    func testASupportFolderThatHoldsSomethingElseStaysWithWhatItHolds() throws {
        // Arrange
        let places = try makePlaces()
        try fill(places)
        let foreign = places.folder.appendingPathComponent("Support/\(places.previous)/Documents/novel.txt")
        try FileManager.default.createDirectory(at: foreign.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not MyUsage's".utf8).write(to: foreign)
        _ = try move(places).copy()

        // Act
        let left = try move(places).erase()

        // Assert
        XCTAssertEqual(left, 1)
        XCTAssertEqual(try String(contentsOf: foreign, encoding: .utf8), "not MyUsage's")
        XCTAssertEqual(try places.secrets.names(service: places.previous), [])
    }

    func testACopyIsReportedOnlyOnceItsSettingsAreOnTheDisk() throws {
        // Arrange
        let places = try makePlaces()
        try fill(places)

        // Act
        _ = try move(places).copy()

        // Assert: what another process, or this Mac after a power failure, would find.
        let file = places.folder.appendingPathComponent("Preferences/\(places.current).plist")
        let onDisk = try XCTUnwrap(NSDictionary(contentsOf: file))
        XCTAssertEqual(onDisk[CodeRabbitSession.ownerKey] as? String, "github:1001")
        let mark = try JSONDecoder().decode(CarryOver.Mark.self, from: XCTUnwrap(onDisk[CarryOver.stateKey] as? Data))
        XCTAssertEqual(mark.state, .complete)
    }

    func testSettingsThatNeverReachTheDiskStopTheMove() throws {
        // Arrange: the file is looked for in a folder the preferences system does not write to.
        let places = try makePlaces()
        try fill(places)
        var stores = places.stores
        stores.preferences = places.folder.appendingPathComponent("Elsewhere")
        stores.settleTries = 2

        // Act and assert
        XCTAssertThrowsError(try CarryOver(previous: places.previous, current: places.current, stores: stores).copy()) {
            XCTAssertEqual($0 as? VaultError, .failed(code: "preferences:flush"))
        }
        XCTAssertEqual(try places.secrets.names(service: places.current), [])
        XCTAssertEqual(try places.secrets.names(service: places.previous).count, 4)
    }

    func testAnotherSpellingOfTheIdentifierIsNotTakenForTheEarlierApp() throws {
        // Arrange: on a disk that ignores case the other spelling finds the same file.
        let places = try makePlaces()
        try fill(places)
        XCTAssertTrue(CFPreferencesAppSynchronize(places.stores.domainName(places.previous) as CFString))
        let other = places.previous.uppercased()
        let file = places.folder.appendingPathComponent("Preferences/\(other).plist")
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw XCTSkip("This disk tells the letters' case apart.")
        }

        // Act and assert
        XCTAssertThrowsError(try places.stores.domain(other)) {
            XCTAssertEqual($0 as? VaultError, .failed(code: "preferences:spelling"))
        }
    }

    func testTheSystemKnowsThatNoAppWithAMadeUpIdentifierRuns() {
        // Arrange
        let stores = SystemCarryOverStores(current: "com.example.now-" + UUID().uuidString)

        // Act and assert
        XCTAssertFalse(stores.isRunning("com.example.before-" + UUID().uuidString))
    }
}
