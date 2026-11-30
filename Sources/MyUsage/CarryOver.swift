import AppKit
import CryptoKit
import Security

/// Everything MyUsage keeps under one bundle identifier, as ``CarryOver`` reads and writes it.
///
/// The installed app gets ``SystemCarryOverStores``. The tests use stores in memory that can fail at every call.
protocol CarryOverStores {
    /// The preferences domain, or an empty dictionary when there is none. A domain that could not be read throws, so
    /// it is never taken for an empty one.
    func domain(_ identifier: String) throws -> [String: Any]
    /// Replaces the preferences domain as a whole.
    func setDomain(_ values: [String: Any], _ identifier: String) throws
    /// Writes the one preference ``CarryOver/stateKey`` and leaves the others alone. The mark is written on its own
    /// because a domain that is replaced while the Mac stops can lose a part of its settings.
    func setMark(_ mark: Data, _ identifier: String) throws
    /// The saved reading, if its receipt and grant vouch for it.
    func reading(_ identifier: String) -> SavedUsage?
    func saveReading(_ record: SavedUsage, _ identifier: String) throws
    /// The stored sign-ins, by name, each with a stamp that changes whenever it is saved anew. Listing them never makes
    /// macOS ask.
    func signIns(_ identifier: String) throws -> [String: String]
    /// - Parameter asking: Whether macOS may ask the owner to release the sign-in.
    /// - Returns: `nil` when there is no such sign-in.
    func signIn(_ name: String, _ identifier: String, asking: Bool) throws -> Data?
    func saveSignIn(_ data: Data, _ name: String, _ identifier: String) throws
    func removeSignIn(_ name: String, _ identifier: String) throws
    /// Whether anything besides sign-ins is left: preferences, their file, the support folder, the reading's grant.
    func hasFiles(_ identifier: String) -> Bool
    /// Removes the saved reading with its grant, the preferences with their file, and what MyUsage keeps in the support
    /// folder. A folder that holds anything else stays.
    func removeFiles(_ identifier: String) throws
    /// Returns once the preferences are on the disk itself, where a power failure cannot take them back.
    func settle(_ identifier: String) throws
    /// Whether an app with this identifier runs now.
    func isRunning(_ identifier: String) -> Bool
}

/// Moves everything MyUsage keeps from an earlier bundle identifier to its current one, once.
///
/// macOS ties preferences, Keychain items and the support folder to the identifier, so a build with another
/// identifier starts empty. `Scripts/install.sh --carry-over-from <identifier>` therefore runs the new build twice,
/// as a command without a menu bar item: ``copy()`` before it replaces the installed app, and ``erase()`` after.
/// An ordinary launch does nothing here.
///
/// The earlier identifier's data stays the only truth until everything was copied and read back. Until then
/// nothing of it is changed, so a refused Keychain prompt, an error or a power failure loses nothing, and the same
/// command can run again. Only a copy that read back the same is marked complete, and the mark says what was copied.
/// Nothing else may be erased: data that appeared or changed under the earlier identifier since then stays.
///
/// This file, its tests and the installer's option leave with the release after the owner's Mac has moved.
struct CarryOver {
    /// Why a step stopped. Each has its own sentence in ``Command``.
    enum Failure: Error, Equatable {
        /// Nothing is stored under the earlier identifier.
        case nothingFound
        /// The current identifier already keeps data of its own, which a copy would replace.
        case alreadyInUse
        /// What was written does not read back the same.
        case notTheSame
        /// Erasing was asked for before a copy was complete.
        case notComplete
        /// What is stored under the earlier identifier is not what was copied.
        case changedSince
        /// The earlier app runs, so what it stores may change at any moment.
        case stillRunning
        /// MyUsage itself is open, so what it stores may change at any moment.
        case open
    }

    /// How far the move got, kept in the current identifier's preferences. Absent when none was ever started.
    struct Mark: Codable, Equatable {
        enum State: String, Codable {
            /// A copy was started. Until it is complete it can start over at any time.
            case copying
            /// Everything was copied and read back, and neither identifier was touched since. If the earlier app was
            /// used again in the meantime, the copy starts over.
            case complete
            /// Erasing has begun, so the current identifier may hold the only copy of something. No copy starts again.
            case erasing
            /// MyUsage was opened under its current identifier after a complete copy, so its data is the owner's. No
            /// copy starts again.
            case used
            /// MyUsage was opened while a copy was unfinished. What it holds may be the owner's, so nothing replaces it.
            case opened
        }
        var state: State
        /// What a complete copy read under the earlier identifier, as fingerprints: no name, no value. A sign-in's
        /// fingerprint changes when it is saved anew under the same name.
        var settings = ""
        var reading = ""
        var signIns: [String] = []
        /// The names alone, to compare them with what the current identifier holds.
        var names: [String] = []
    }

    /// What a copy moved. It counts and never names, so it can be printed.
    struct Summary: Equatable {
        var settings = 0
        var reading = false
        var signIns = 0
    }

    /// Preference key of the ``Mark``.
    static let stateKey = "carry-over-v1"
    /// The preference keys that show that an owner has used MyUsage under an identifier.
    static let useKeys = [CodeRabbitSession.ownerKey, CodeRabbitSession.enrollmentKey, ClaudeConsoleAccounts.listKey,
                          MuseSession.connectedKey]

    let previous: String
    let current: String
    let stores: CarryOverStores

    /// The mark of the last copy.
    func mark() throws -> Mark? {
        (try stores.domain(current)[Self.stateKey] as? Data).flatMap { try? JSONDecoder().decode(Mark.self, from: $0) }
    }

    /// Copies the settings, the saved reading and the sign-ins, and reads all of it back.
    ///
    /// It changes nothing under the earlier identifier. Once erasing has begun, or MyUsage was opened under its
    /// current identifier, nothing is copied any more, so running the command again never brings old data back.
    ///
    /// - Parameter willAsk: Called with the number of sign-ins before the first one is read, because macOS asks the
    ///   owner for each.
    func copy(willAsk: (Int) -> Void = { _ in }) throws -> Summary {
        guard !stores.isRunning(previous) else { throw Failure.stillRunning }
        guard !stores.isRunning(current) else { throw Failure.open }
        let mark = try mark()
        switch mark?.state {
        case .erasing, .used:
            // What appeared under the earlier identifier since then could not be brought together with what MyUsage
            // holds now. The earlier app must not be replaced over it.
            if let mark { try checkEarlier(mark) }
            return Summary()
        case .opened: throw Failure.alreadyInUse
        case .copying, .complete: break
        case nil:
            // Data that no copy wrote is the owner's: they used MyUsage under this identifier already.
            let used = !Set(try stores.domain(current).keys).isDisjoint(with: Self.useKeys)
            guard !used, try stores.signIns(current).isEmpty else { throw Failure.alreadyInUse }
        }
        let settings = Self.settings(in: try stores.domain(previous))
        // A reading that could not be read for a moment looks like none, so none has to be seen twice.
        let reading = stores.reading(previous) ?? stores.reading(previous)
        let signIns = try stores.signIns(previous)
        // An identifier MyUsage was never used under is not an earlier one of MyUsage. Sign-ins without the settings
        // that belong to them would be deleted by the app at its next launch.
        guard !Set(settings.keys).isDisjoint(with: Self.useKeys) else { throw Failure.nothingFound }
        // An earlier copy may hold a sign-in the earlier identifier no longer has. While the settings name it, it is the
        // only one there is, and it stays.
        let kept = try stores.signIns(current).keys.filter { signIns[$0] == nil && Self.isNamed($0, by: settings) }
        let copy = Copied(settings: settings, reading: reading, signIns: signIns, names: (Array(signIns.keys) + kept).sorted())
        // Both identifiers still hold what was copied, so there is nothing to do and nothing to ask for.
        if let mark, mark == copy.mark, try holds(copy) { return Summary() }

        do {
            try write(copy, willAsk: willAsk)
        } catch {
            takeBack()
            throw error
        }
        return Summary(settings: settings.count, reading: reading != nil, signIns: signIns.count)
    }

    /// What a copy takes from the earlier identifier, and what the current one holds once it is complete.
    private struct Copied {
        let settings: [String: Any]
        let reading: SavedUsage?
        /// The sign-ins under the earlier identifier, with their stamps.
        let signIns: [String: String]
        /// The names of all sign-ins the current identifier holds afterwards.
        let names: [String]

        var mark: Mark {
            Mark(state: .complete, settings: fingerprint(settings), reading: fingerprint(reading),
                 signIns: fingerprints(signIns), names: names.map { fingerprint($0) }.sorted())
        }
    }

    /// Writes everything under the current identifier, reads it back, and marks the copy complete.
    private func write(_ copy: Copied, willAsk: (Int) -> Void) throws {
        // The settings and the mark are written together; a copy that stops before its end starts over.
        let started = try Self.encoded(Mark(state: .copying))
        try stores.setDomain(copy.settings.merging([Self.stateKey: started]) { _, mark in mark }, current)
        // The mark is on the disk before the first sign-in is written. Otherwise a power failure could leave sign-ins
        // without it, and the next run would take them for the owner's own.
        try stores.settle(current)
        for name in try stores.signIns(current).keys.sorted() where !copy.names.contains(name) {
            try checkAlone()
            try stores.removeSignIn(name, current)
        }
        if let reading = copy.reading { try stores.saveReading(reading, current) }
        var written: [String: Data] = [:]
        if !copy.signIns.isEmpty { willAsk(copy.signIns.count) }
        for name in copy.signIns.keys.sorted() {
            // The one moment macOS may ask: the item still belongs to the earlier identifier.
            guard let data = try stores.signIn(name, previous, asking: true) else { throw Failure.notTheSame }
            // The prompt may have waited for a long time.
            try checkAlone()
            try stores.saveSignIn(data, name, current)
            written[name] = data
        }

        // Nothing written so far is trusted until it reads back the same, without macOS having to ask.
        guard try holds(copy) else { throw Failure.notTheSame }
        for (name, data) in written {
            guard try stores.signIn(name, current, asking: false) == data else { throw Failure.notTheSame }
        }
        try checkAlone()
        try put(copy.mark)
        guard try holds(copy) else { throw Failure.notTheSame }
    }

    /// Stops a copy once MyUsage was opened, or is open. ``MoveLock`` keeps that from happening, and this is for the day
    /// the lock's file is gone: what MyUsage stored meanwhile is the owner's.
    private func checkAlone() throws {
        guard !stores.isRunning(current) else { throw Failure.open }
        guard try mark()?.state == .copying else { throw Failure.alreadyInUse }
    }

    /// Leaves no copy of a sign-in behind a failed attempt. The earlier identifier still holds everything.
    private func takeBack() {
        // What was opened meanwhile holds the owner's data, and nobody takes that back.
        guard !stores.isRunning(current), let state = try? mark()?.state, [.copying, .complete].contains(state) else { return }
        // The mark goes back first, so that no power failure can bring a complete one back over what is removed here.
        guard (try? put(Mark(state: .copying))) != nil, let originals = try? stores.signIns(previous),
              let copies = try? stores.signIns(current) else { return }
        for name in copies.keys.sorted() where originals[name] != nil { try? stores.removeSignIn(name, current) }
        // While a copy is left, the mark stays with it: without one the next run would take it for the owner's own.
        if let left = try? stores.signIns(current), left.isEmpty { try? stores.removeFiles(current) }
    }

    /// Writes the mark and nothing else, reads it back, and waits until it is on the disk. What follows may remove
    /// something for good, and a power failure must not bring an earlier mark back.
    private func put(_ mark: Mark) throws {
        try stores.setMark(try Self.encoded(mark), current)
        guard try self.mark() == mark else { throw Failure.notTheSame }
        try stores.settle(current)
    }

    /// Whether the current identifier holds all of it, and the sign-ins are readable without macOS having to ask.
    private func holds(_ copy: Copied) throws -> Bool {
        let written = Self.settings(in: try stores.domain(current))
        guard NSDictionary(dictionary: written).isEqual(to: copy.settings),
              Self.fingerprint(stores.reading(current)) == Self.fingerprint(copy.reading),
              try stores.signIns(current).keys.sorted() == copy.names else { return false }
        return copy.names.allSatisfy(isReadable)
    }

    /// Whether the current identifier holds this sign-in and gets it without macOS having to ask. One that a build with
    /// another signature wrote is not readable.
    private func isReadable(_ name: String) -> Bool {
        ((try? stores.signIn(name, current, asking: false)) ?? Data()).isEmpty == false
    }

    /// Whether the owner removed this account in MyUsage: there is no such sign-in, and the settings no longer name it.
    /// One that merely cannot be read is not gone.
    private func wasRemoved(_ name: String, _ settings: [String: Any]) -> Bool {
        guard !Self.isNamed(name, by: settings), let copies = try? stores.signIns(current) else { return false }
        return copies[name] == nil
    }

    /// Removes what is stored under the earlier identifier, after a copy was complete.
    ///
    /// Only what that copy read is removed. A sign-in goes only while the current identifier can read one of the same
    /// name, and the settings go last, once no sign-in is left. Whatever cannot be removed stays, and the command can
    /// run again.
    ///
    /// - Returns: How many things are still stored under the earlier identifier.
    func erase() throws -> Int {
        guard !stores.isRunning(current) else { throw Failure.open }
        guard var mark = try mark(), ![.copying, .opened].contains(mark.state) else { throw Failure.notComplete }
        try checkEarlier(mark)
        let isFirst = mark.state == .complete
        if isFirst {
            // Nobody has opened MyUsage since the copy, so everything has to be there as it was written.
            let names = try stores.signIns(current).keys
            guard Self.fingerprint(Self.settings(in: try stores.domain(current))) == mark.settings,
                  Self.fingerprint(stores.reading(current)) == mark.reading,
                  names.map({ Self.fingerprint($0) }).sorted() == mark.names,
                  names.allSatisfy(isReadable) else { throw Failure.notTheSame }
            // From here on no copy may start again: it would replace what is no longer under the earlier identifier.
            mark.state = .erasing
            try put(mark)
        } else {
            // The run that wrote the mark may have stopped before it reached the disk. Nothing is removed until it has.
            try stores.settle(current)
        }
        var hasRemoved = false
        // Looked at again right before each removal: the earlier app may have saved something a moment ago.
        func checkAgain() throws {
            do {
                try checkEarlier(mark)
            } catch {
                // Nothing is gone yet, so the earlier app can still go back and the next run copies what it finds.
                if isFirst, !hasRemoved {
                    mark.state = .complete
                    try? put(mark)
                }
                throw error
            }
            hasRemoved = true
        }
        // Without its counterpart a sign-in is the only one there is, so it is not for this step to remove.
        let settings = Self.settings(in: try stores.domain(current))
        for name in try stores.signIns(previous).keys.sorted() where isReadable(name) || wasRemoved(name, settings) {
            try checkAgain()
            try? stores.removeSignIn(name, previous)
        }
        // The earlier app would delete a sign-in whose settings are gone.
        if try stores.signIns(previous).isEmpty, stores.hasFiles(previous) {
            try checkAgain()
            try? stores.removeFiles(previous)
        }
        return try stores.signIns(previous).count + (stores.hasFiles(previous) ? 1 : 0)
    }

    /// Stops unless the earlier app is closed and all that is still stored under its identifier is what was copied. An
    /// interrupted erasing may have removed some of it.
    private func checkEarlier(_ mark: Mark) throws {
        guard !stores.isRunning(previous) else { throw Failure.stillRunning }
        let settings = Self.settings(in: try stores.domain(previous))
        let reading = stores.reading(previous)
        guard settings.isEmpty || Self.fingerprint(settings) == mark.settings,
              reading == nil || Self.fingerprint(reading) == mark.reading,
              Set(Self.fingerprints(try stores.signIns(previous))).isSubset(of: mark.signIns) else { throw Failure.changedSince }
    }

    /// Notes that MyUsage was opened under its current identifier. `AppDelegate` calls it at every launch.
    ///
    /// - Parameter defaults: The app's own preferences.
    static func noteLaunch(in defaults: UserDefaults) {
        guard let data = defaults.data(forKey: stateKey), var mark = try? JSONDecoder().decode(Mark.self, from: data) else { return }
        switch mark.state {
        case .complete: mark.state = .used
        case .copying: mark.state = .opened
        case .erasing, .used, .opened: return
        }
        if let noted = try? encoded(mark) { defaults.set(noted, forKey: stateKey) }
    }

    /// The preferences a copy moves as they are: all but the saved reading, which has a grant of its own, and the mark.
    static func settings(in domain: [String: Any]) -> [String: Any] {
        domain.filter { key, _ in key != stateKey && !UsageCache.recordKeys.contains(key) }
    }

    /// Whether the settings name this sign-in: the bound CodeRabbit account, a listed Console account, a connected Muse.
    static func isNamed(_ name: String, by settings: [String: Any]) -> Bool {
        switch name {
        case CodeRabbitUsage.sessionCookieName: return !((settings[CodeRabbitSession.ownerKey] as? String) ?? "").isEmpty
        case MuseSession.secretName: return settings[MuseSession.connectedKey] as? Bool == true
        default:
            guard let list = settings[ClaudeConsoleAccounts.listKey] as? Data else { return false }
            // A list that cannot be read may name it.
            guard let accounts = try? JSONDecoder().decode([ClaudeConsoleAccounts.StoredAccount].self, from: list) else { return true }
            return accounts.contains { ClaudeConsoleAccounts.secretName($0.id) == name }
        }
    }

    private static func encoded(_ mark: Mark) throws -> Data { try JSONEncoder().encode(mark) }

    /// The same settings always give the same fingerprint, in whatever order the dictionary lists them.
    static func fingerprint(_ settings: [String: Any]) -> String {
        var hash = SHA256()
        for (key, value) in settings.sorted(by: { $0.key < $1.key }) {
            let bytes = try? PropertyListSerialization.data(fromPropertyList: [key, value], format: .xml, options: 0)
            hash.update(data: bytes ?? Data())
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func fingerprint(_ reading: SavedUsage?) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return reading.flatMap { try? encoder.encode($0) }.map { fingerprint(["reading": $0]) } ?? ""
    }

    static func fingerprint(_ name: String) -> String { fingerprint(["name": name]) }

    /// One fingerprint for each sign-in, of its name and its stamp.
    private static func fingerprints(_ signIns: [String: String]) -> [String] {
        signIns.map { fingerprint(["name": $0.key, "stamp": $0.value]) }.sorted()
    }
}

// MARK: - The installer's two calls

extension CarryOver {
    /// One call by `Scripts/install.sh`, parsed from the command line.
    struct Command: Equatable {
        enum Step: String { case copy = "--carry-over-from", erase = "--erase-previous" }

        let step: Step
        let previous: String

        /// - Returns: `nil` for an ordinary launch, whose arguments name neither step.
        init?(arguments: [String]) {
            guard arguments.count == 3, let step = Step(rawValue: arguments[1]) else { return nil }
            self.step = step
            previous = arguments[2]
        }

        /// Whether the text can be an earlier identifier of MyUsage: another name beside the current one, under the same
        /// owner. It becomes a part of paths that are removed, so nothing else passes, and two identifiers that differ
        /// only in their letters' case would be the same folder.
        static func isEarlierIdentifier(_ text: String, current: String = CodeRabbitSession.installedBundleIdentifier) -> Bool {
            let owner = current.split(separator: ".").dropLast().joined(separator: ".") + "."
            return text.hasPrefix(owner) && text.lowercased() != current.lowercased()
                && text.dropFirst(owner.count).range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) != nil
        }

        /// The step's exit statuses.
        enum Status {
            static let done: Int32 = 0
            /// Stopped, or something is left under the earlier identifier.
            static let stopped: Int32 = 1
            static let notAnIdentifier: Int32 = 2
            /// Nothing was erased and MyUsage was not opened yet, so the installer can put the earlier app back.
            static let changedSince: Int32 = 3
        }

        /// Keeps the step from being cut off in the middle, and lets one run at a time on this Mac, whichever folder the
        /// installer works in, and only while MyUsage is closed.
        static func begin() -> MoveLock.Outcome {
            for interruption in [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGPIPE] { signal(interruption, SIG_IGN) }
            return MoveLock().hold(LOCK_EX)
        }

        /// Whether the next build can read what this one writes to the Keychain. An ad hoc signature names one build
        /// only, so a move with it would leave sign-ins that no later build reads.
        static func isStablySigned() -> Bool {
            var code: SecCode?
            var still: SecStaticCode?
            var info: CFDictionary?
            guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
                  SecCodeCopyStaticCode(code, [], &still) == errSecSuccess, let still,
                  SecCodeCopySigningInformation(still, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
                  let details = info as? [String: Any], let flags = details[kSecCodeInfoFlags as String] as? UInt32
            else { return false }
            let chain = details[kSecCodeInfoCertificates as String] as? [Any] ?? []
            return flags & SecCodeSignatureFlags.adhoc.rawValue == 0 && !chain.isEmpty
        }

        /// Runs the step in the installed app and says how it ended, in counts and codes only.
        ///
        /// - Parameters:
        ///   - bundleIdentifier: The running process's. Only the installed app may read the Keychain.
        ///   - stores: The stores to use; the system's own by default.
        ///   - isStablySigned: Whether this build's signature outlasts it; see ``isStablySigned()``.
        ///   - begin: Called before anything is read; see ``begin()``.
        ///   - say: Prints one line. By default it goes to standard error, where a closed terminal changes nothing.
        /// - Returns: One of ``Status``.
        func run(bundleIdentifier: String? = Bundle.main.bundleIdentifier, stores: CarryOverStores? = nil,
                 isStablySigned: () -> Bool = Command.isStablySigned, begin: () -> MoveLock.Outcome = Command.begin,
                 say: (String) -> Void = { fputs("carry-over: " + $0 + "\n", stderr) }) -> Int32 {
            guard CodeRabbitSession.stores(forBundleIdentifier: bundleIdentifier) == .installed else {
                say("DEV_STORES: this is not the installed MyUsage.app, so nothing was read")
                return Status.stopped
            }
            guard Self.isEarlierIdentifier(previous) else {
                say("'\(previous)' is not an earlier bundle identifier of MyUsage; nothing was read")
                return Status.notAnIdentifier
            }
            guard isStablySigned() else {
                say("this build is signed ad hoc, so the next one could not read the sign-ins it copies; nothing was read")
                return Status.stopped
            }
            switch begin() {
            case .held: break
            case .taken:
                say("MyUsage is open, or another install is moving data right now; nothing was read. Quit MyUsage and run this again")
                return Status.stopped
            case .unavailable:
                say("the file \(MoveLock().path) cannot be opened; nothing was read. Remove it and run this again")
                return Status.stopped
            }
            let current = CodeRabbitSession.installedBundleIdentifier
            let move = CarryOver(previous: previous, current: current,
                                 stores: stores ?? SystemCarryOverStores(current: current))
            do {
                switch step {
                case .copy:
                    let summary = try move.copy { count in
                        say("macOS asks once for each stored sign-in (\(count)). Enter your login password and choose Allow")
                    }
                    say(summary == Summary() ? "everything was already copied"
                        : "copied and read back: \(summary.settings) settings, \(summary.reading ? 1 : 0) saved reading, "
                            + "\(summary.signIns) sign-ins")
                    return Status.done
                case .erase:
                    let left = try move.erase()
                    say(left == 0 ? "nothing is left under \(previous)"
                        : "still stored under \(previous): \(left). Run this again, and allow the change if macOS asks. What stays "
                            + "even then can be deleted in Keychain Access")
                    return left == 0 ? Status.done : Status.stopped
                }
            } catch {
                say(Self.sentence(for: error, previous: previous))
                // Nothing was erased yet, and MyUsage was not opened: the earlier app can go back as if nothing happened.
                let isEarly = step == .erase && (try? move.mark()?.state) == .complete
                return isEarly ? Status.changedSince : Status.stopped
            }
        }

        static func sentence(for error: Error, previous: String) -> String {
            switch error {
            case Failure.nothingFound: return "MyUsage was never used under \(previous). Run this with its earlier identifier"
            case Failure.alreadyInUse:
                return "MyUsage was already used under its current identifier, and its data was not replaced. "
                    + "To copy over it, remove its accounts in its … menu, quit it, run "
                    + "'defaults delete \(CodeRabbitSession.installedBundleIdentifier)' and then this again"
            case Failure.notTheSame: return "what was copied did not read back the same. Run this again"
            case Failure.notComplete: return "nothing was erased, because no copy is complete. Run this again"
            case Failure.changedSince:
                return "what is stored under \(previous) is not what was copied, and nothing of it was changed. Run this again. "
                    + "If it stays, both apps keep newer data that cannot be brought together: use one of them"
            case Failure.stillRunning: return "the app with the identifier \(previous) is running. Quit it and run this again"
            case Failure.open: return "MyUsage is open. Quit it and run this again"
            case VaultError.locked: return "macOS did not release a stored sign-in. Run this again and choose Allow"
            default: return "stopped with error=\(storeErrorCode(error))"
            }
        }
    }
}

/// The lock between a move and an open MyUsage: many may be open, or one step of a move runs.
///
/// A copy can wait at a Keychain prompt for as long as the owner likes. MyUsage opened meanwhile, from whichever
/// folder, would store data the copy then replaces.
struct MoveLock {
    enum Outcome { case held, taken, unavailable }

    var path = URL.cachesDirectory.appending(path: "io.laststance.MyUsage.carry-over.lock").path

    /// Takes the lock until the process ends.
    ///
    /// - Parameter kind: `LOCK_SH` for an open MyUsage, `LOCK_EX` for a step of a move.
    func hold(_ kind: Int32) -> Outcome {
        let file = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard file >= 0 else { return .unavailable }
        if flock(file, kind | LOCK_NB) == 0 { return .held }
        close(file)
        return .taken
    }
}

// MARK: - The system's stores

/// The real preferences, files and login keychain of both identifiers.
struct SystemCarryOverStores: CarryOverStores {
    let current: String
    var support = URL.applicationSupportDirectory
    var preferences = URL.libraryDirectory.appending(path: "Preferences")
    var secrets: CarryOverSecrets = KeychainCarryOverSecrets()
    /// The name of the preferences domain of an identifier. Tests map it to a file of their own.
    var domainName: @Sendable (String) -> String = { $0 }
    /// The preferences the app itself uses under its current identifier.
    var currentDefaults = UserDefaults.standard
    /// How often the file on disk is compared, and how often an app that just quit is looked for, 0.1 s apart.
    var settleTries = 150
    var runningTries = 20

    func domain(_ identifier: String) throws -> [String: Any] {
        let name = domainName(identifier)
        // The other app wrote the values, so what this process may have cached of them is dropped first.
        guard CFPreferencesAppSynchronize(name as CFString) else { throw VaultError.failed(code: "preferences:read") }
        let values = UserDefaults.standard.persistentDomain(forName: name) ?? [:]
        // The preferences system answers a failed read like an empty domain. The file on disk tells them apart. Only the
        // earlier app's file is compared: what this process just wrote may reach its own file a moment later.
        let file = preferencesFile(identifier)
        guard identifier != current, FileManager.default.fileExists(atPath: file.path) else { return values }
        // Another spelling of the identifier finds the same file on a disk that ignores case, and other Keychain items.
        guard try FileManager.default.contentsOfDirectory(atPath: preferences.path).contains(file.lastPathComponent) else {
            throw VaultError.failed(code: "preferences:spelling")
        }
        let onDisk = NSDictionary(contentsOf: file) as? [String: Any]
        // A file that cannot be read says nothing about a domain that was, and everything against an empty one.
        let isWhole = onDisk.map { Set($0.keys).isSubset(of: values.keys) } ?? !values.isEmpty
        guard isWhole else { throw VaultError.failed(code: "preferences:read") }
        return values
    }

    func setDomain(_ values: [String: Any], _ identifier: String) throws {
        let name = domainName(identifier)
        UserDefaults.standard.setPersistentDomain(values, forName: name)
        guard CFPreferencesAppSynchronize(name as CFString) else { throw VaultError.failed(code: "preferences:write") }
    }

    func setMark(_ mark: Data, _ identifier: String) throws {
        let name = domainName(identifier) as CFString
        CFPreferencesSetAppValue(CarryOver.stateKey as CFString, mark as CFData, name)
        guard CFPreferencesAppSynchronize(name) else { throw VaultError.failed(code: "preferences:write") }
    }

    func reading(_ identifier: String) -> SavedUsage? { cache(identifier).snapshot() }

    func saveReading(_ record: SavedUsage, _ identifier: String) throws { try cache(identifier).save(record) }

    func signIns(_ identifier: String) throws -> [String: String] { try secrets.stamps(service: identifier) }

    func signIn(_ name: String, _ identifier: String, asking: Bool) throws -> Data? {
        try secrets.load(name, service: identifier, asking: asking)
    }

    func saveSignIn(_ data: Data, _ name: String, _ identifier: String) throws {
        try secrets.save(data, name, service: identifier, label: Self.label(for: name))
    }

    func removeSignIn(_ name: String, _ identifier: String) throws { try secrets.delete(name, service: identifier) }

    func hasFiles(_ identifier: String) -> Bool {
        let files = [preferencesFile(identifier), supportFolder(identifier)]
        // A domain that cannot be read is not known to be gone.
        return (try? domain(identifier).isEmpty) != true || files.contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    func removeFiles(_ identifier: String) throws {
        // The grant goes first: it is what would vouch for the record.
        cache(identifier).discard()
        let name = domainName(identifier)
        UserDefaults.standard.removePersistentDomain(forName: name)
        CFPreferencesAppSynchronize(name as CFString)
        // Removing a domain only empties its file. In the support folder only what MyUsage put there goes.
        let folder = supportFolder(identifier)
        let own = ["FailedCacheWrites", ".FailedCacheWrites-chrome-invalid", ".FailedCacheWrites-app-invalid", ".DS_Store"]
        for url in own.map({ folder.appending(path: $0) }) + [preferencesFile(identifier)] {
            do { try FileManager.default.removeItem(at: url) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
        }
        // Unlike removeItem this refuses a folder that still holds something.
        guard rmdir(folder.path) == 0 || errno == ENOENT else { throw VaultError.failed(code: "support:rmdir:\(errno)") }
    }

    func settle(_ identifier: String) throws {
        let expected = try domain(identifier) as NSDictionary
        let file = preferencesFile(identifier)
        // The preferences system writes the file a moment after it took the values.
        for _ in 0..<settleTries {
            if let onDisk = NSDictionary(contentsOf: file), onDisk.isEqual(expected) {
                for path in [file.path, preferences.path] {
                    let opened = open(path, O_RDONLY)
                    defer { close(opened) }
                    // fsync alone leaves the data in the drive's cache.
                    guard opened >= 0, fcntl(opened, F_FULLFSYNC) == 0 || fsync(opened) == 0 else {
                        throw VaultError.failed(code: "preferences:sync:\(errno)")
                    }
                }
                return
            }
            usleep(100_000)
        }
        throw VaultError.failed(code: "preferences:flush")
    }

    func isRunning(_ identifier: String) -> Bool {
        // An app that has just quit can stay listed for a moment.
        for _ in 0..<runningTries {
            if NSRunningApplication.runningApplications(withBundleIdentifier: identifier).allSatisfy(\.isTerminated) { return false }
            usleep(100_000)
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return true
    }

    /// The name Keychain Access shows. It follows from the item, because the earlier label may carry an earlier name.
    static func label(for name: String) -> String {
        switch name {
        case CodeRabbitUsage.sessionCookieName: return "MyUsage CodeRabbit session"
        case MuseSession.secretName: return "MyUsage Muse session"
        case let account where account.hasPrefix(ClaudeConsoleAccounts.secretName("")): return "MyUsage Claude Console session"
        default: return "MyUsage session"
        }
    }

    private func supportFolder(_ identifier: String) -> URL { support.appending(path: identifier) }

    private func preferencesFile(_ identifier: String) -> URL { preferences.appending(path: "\(identifier).plist") }

    /// The cache over the saved reading of an identifier. The app's preferences were its standard domain when the
    /// record was written, whichever way they are opened now.
    private func cache(_ identifier: String) -> UsageCache {
        let folder = supportFolder(identifier).appending(path: "FailedCacheWrites")
        if identifier == current {
            return UsageCache(defaults: currentDefaults, failureDirectory: folder,
                              grantScope: UsageCache.GrantScope(identifier: identifier, domain: "standard"))
        }
        return UsageCache(defaults: UserDefaults(suiteName: domainName(identifier)) ?? UserDefaults(), failureDirectory: folder,
                          grantScope: UsageCache.GrantScope(identifier: identifier, prefix: "rb", domain: "standard"))
    }
}

/// Named items of any Keychain service. The tests keep them in memory.
protocol CarryOverSecrets {
    /// The items' names, each with a stamp of when it was saved.
    func stamps(service: String) throws -> [String: String]
    func load(_ name: String, service: String, asking: Bool) throws -> Data?
    func save(_ data: Data, _ name: String, service: String, label: String) throws
    func delete(_ name: String, service: String) throws
}

/// Generic-password items in the login keychain, the way ``KeychainSecretStore`` keeps them, for any service.
///
/// An item's access control list names the app that created it. The current identifier is another app to macOS, so
/// reading an item of the earlier one makes macOS ask, which only a load with `asking` allows.
struct KeychainCarryOverSecrets: CarryOverSecrets {
    private func item(_ name: String, _ service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: name]
    }

    func stamps(service: String) throws -> [String: String] {
        // Attributes are not protected by the access control list, so this never makes macOS ask.
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecMatchLimit as String: kSecMatchLimitAll, kSecReturnAttributes as String: true]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            throw VaultError.failed(code: "keychain:list:\(status)")
        }
        var stamps: [String: String] = [:]
        for item in items {
            // An item without a name could not be copied, and leaving it out would count as a complete copy. Two items
            // of one name in two keychains could not be told apart.
            guard let name = item[kSecAttrAccount as String] as? String, stamps[name] == nil else {
                throw VaultError.failed(code: "keychain:list:unnamed")
            }
            // The earlier builds saved by delete and add, so each of their saves gave the item a new date of creation. The
            // date of change would also move when the owner answers a prompt with Always Allow.
            guard let created = item[kSecAttrCreationDate as String] as? Date else {
                throw VaultError.failed(code: "keychain:list:undated")
            }
            stamps[name] = "\(created.timeIntervalSinceReferenceDate)"
        }
        return stamps
    }

    func load(_ name: String, service: String, asking: Bool) throws -> Data? {
        guard asking else { return try KeychainSecretStore(service: service).load(name) }
        var query = item(name, service)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess: return result as? Data
        case errSecItemNotFound: return nil
        case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled: throw VaultError.locked
        default: throw VaultError.failed(code: "keychain:read:\(status)")
        }
    }

    func save(_ data: Data, _ name: String, service: String, label: String) throws {
        try KeychainSecretStore(service: service).save(data, account: name, label: label)
    }

    func delete(_ name: String, service: String) throws { try KeychainSecretStore(service: service).delete(name) }
}
