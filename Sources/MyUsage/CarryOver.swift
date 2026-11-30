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
        let mark = try mark()
        switch mark?.state {
        case .erasing, .used: return Summary()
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
        // Both identifiers still hold what was copied, so there is nothing to do and nothing to ask for.
        if let mark, mark == Self.mark(.complete, settings, reading, signIns), try holds(settings, reading, signIns) {
            return Summary()
        }

        do {
            try write(settings, reading, signIns, willAsk: willAsk)
        } catch {
            // No copy of a sign-in stays behind a failed attempt. The earlier identifier still holds everything. The
            // mark goes back first, so that no power failure can bring a complete one back over what is removed here.
            try? put(Mark(state: .copying))
            for name in ((try? stores.signIns(current)) ?? [:]).keys.sorted() { try? stores.removeSignIn(name, current) }
            try? stores.removeFiles(current)
            throw error
        }
        return Summary(settings: settings.count, reading: reading != nil, signIns: signIns.count)
    }

    /// Writes everything under the current identifier, reads it back, and marks the copy complete.
    private func write(_ settings: [String: Any], _ reading: SavedUsage?, _ signIns: [String: String],
                       willAsk: (Int) -> Void) throws {
        // The settings and the mark are written together; a copy that stops before its end starts over.
        try stores.setDomain(settings.merging([Self.stateKey: try Self.encoded(Mark(state: .copying))]) { _, mark in mark },
                             current)
        // The mark is on the disk before the first sign-in is written. Otherwise a power failure could leave sign-ins
        // without it, and the next run would take them for the owner's own.
        try stores.settle(current)
        for name in try stores.signIns(current).keys.sorted() { try stores.removeSignIn(name, current) }
        if let reading { try stores.saveReading(reading, current) }
        var copied: [String: Data] = [:]
        if !signIns.isEmpty { willAsk(signIns.count) }
        for name in signIns.keys.sorted() {
            // The one moment macOS may ask: the item still belongs to the earlier identifier.
            guard let data = try stores.signIn(name, previous, asking: true) else { throw Failure.notTheSame }
            try stores.saveSignIn(data, name, current)
            copied[name] = data
        }

        // Nothing written so far is trusted until it reads back the same, without macOS having to ask.
        guard try holds(settings, reading, signIns) else { throw Failure.notTheSame }
        for (name, data) in copied {
            guard try stores.signIn(name, current, asking: false) == data else { throw Failure.notTheSame }
        }
        try put(Self.mark(.complete, settings, reading, signIns))
        guard try holds(settings, reading, signIns) else { throw Failure.notTheSame }
    }

    private static func mark(_ state: Mark.State, _ settings: [String: Any], _ reading: SavedUsage?,
                             _ signIns: [String: String]) -> Mark {
        Mark(state: state, settings: fingerprint(settings), reading: fingerprint(reading), signIns: fingerprints(signIns),
             names: signIns.keys.map(fingerprint).sorted())
    }

    /// Writes the mark and nothing else, reads it back, and waits until it is on the disk. What follows may remove
    /// something for good, and a power failure must not bring an earlier mark back.
    private func put(_ mark: Mark) throws {
        try stores.setMark(try Self.encoded(mark), current)
        guard try self.mark() == mark else { throw Failure.notTheSame }
        try stores.settle(current)
    }

    /// Whether the current identifier holds these settings, this reading and sign-ins of these names.
    private func holds(_ settings: [String: Any], _ reading: SavedUsage?, _ signIns: [String: String]) throws -> Bool {
        let written = Self.settings(in: try stores.domain(current))
        let stored = try stores.signIns(current)
        return NSDictionary(dictionary: written).isEqual(to: settings)
            && Self.fingerprint(stores.reading(current)) == Self.fingerprint(reading)
            && stored.keys.sorted() == signIns.keys.sorted()
    }

    /// Removes what is stored under the earlier identifier, after a copy was complete.
    ///
    /// Only what that copy read is removed. A sign-in goes only while the current identifier holds one of the same
    /// name. Whatever cannot be removed stays, and the command can run again.
    ///
    /// - Returns: How many things are still stored under the earlier identifier.
    func erase() throws -> Int {
        guard var mark = try mark(), ![.copying, .opened].contains(mark.state) else { throw Failure.notComplete }
        try checkEarlier(mark)
        if mark.state == .complete {
            // Nobody has opened MyUsage since the copy, so everything has to be there as it was written.
            guard Self.fingerprint(Self.settings(in: try stores.domain(current))) == mark.settings,
                  Self.fingerprint(stores.reading(current)) == mark.reading,
                  try stores.signIns(current).keys.map(Self.fingerprint).sorted() == mark.names else { throw Failure.notTheSame }
            // From here on no copy may start again: it would replace what is no longer under the earlier identifier.
            mark.state = .erasing
            try put(mark)
        } else {
            // The run that wrote the mark may have stopped before it reached the disk. Nothing is removed until it has.
            try stores.settle(current)
        }
        for name in try stores.signIns(previous).keys.sorted() {
            // Without its counterpart this is the only copy of a sign-in, so it is not for this step to remove.
            guard let kept = try? stores.signIn(name, current, asking: false), !kept.isEmpty else { continue }
            // Looked at again right before each removal: the earlier app may have saved it anew a moment ago.
            try checkEarlier(mark)
            try? stores.removeSignIn(name, previous)
        }
        if stores.hasFiles(previous) {
            try checkEarlier(mark)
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
        /// installer works in. Only the end of the process lets the lock go.
        static func begin() -> Bool {
            for interruption in [SIGINT, SIGTERM, SIGHUP] { signal(interruption, SIG_IGN) }
            let path = URL.cachesDirectory.appending(path: "io.laststance.MyUsage.carry-over.lock").path
            let file = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            return file >= 0 && flock(file, LOCK_EX | LOCK_NB) == 0
        }

        /// Runs the step in the installed app and says how it ended, in counts and codes only.
        ///
        /// - Parameters:
        ///   - bundleIdentifier: The running process's. Only the installed app may read the Keychain.
        ///   - stores: The stores to use; the system's own by default.
        ///   - begin: Called before anything is read; see ``begin()``.
        ///   - say: Prints one line. By default it goes to standard error.
        /// - Returns: One of ``Status``.
        func run(bundleIdentifier: String? = Bundle.main.bundleIdentifier, stores: CarryOverStores? = nil,
                 begin: () -> Bool = Command.begin,
                 say: (String) -> Void = { FileHandle.standardError.write(Data(("carry-over: " + $0 + "\n").utf8)) }) -> Int32 {
            guard CodeRabbitSession.stores(forBundleIdentifier: bundleIdentifier) == .installed else {
                say("DEV_STORES: this is not the installed MyUsage.app, so nothing was read")
                return Status.stopped
            }
            guard Self.isEarlierIdentifier(previous) else {
                say("'\(previous)' is not an earlier bundle identifier of MyUsage; nothing was read")
                return Status.notAnIdentifier
            }
            guard begin() else {
                say("another install is moving data right now; nothing was read")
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
                    say(left == 0 ? "nothing is left under \(previous)" : "still stored under \(previous): \(left)")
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
            case Failure.nothingFound: return "nothing is stored under \(previous)"
            case Failure.alreadyInUse:
                return "MyUsage was already used under its current identifier; its data was not replaced"
            case Failure.notTheSame: return "what was copied did not read back the same"
            case Failure.notComplete: return "nothing was erased, because no copy is complete"
            case Failure.changedSince:
                return "nothing was erased, because what is stored under \(previous) is not what was copied"
            case Failure.stillRunning: return "the app with the identifier \(previous) is running. Quit it"
            case VaultError.locked: return "macOS did not release a stored sign-in"
            default: return "stopped with error=\(storeErrorCode(error))"
            }
        }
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
            // A save deletes and adds, so it always gives an item new dates.
            let dates = [kSecAttrCreationDate, kSecAttrModificationDate].map { item[$0 as String] as? Date }
            stamps[name] = dates.map { $0.map { "\($0.timeIntervalSinceReferenceDate)" } ?? "-" }.joined(separator: "/")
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
