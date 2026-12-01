import CryptoKit
import Darwin
import Foundation
import OSLog
import System

private extension SavedUsage {
    /// Only a later live reading from the same owner may use this comparison; it carries no offline panels.
    var comparisonOnly: SavedUsage {
        let previous = previousVisitRate.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        return SavedUsage(account: account, organization: organization, rate: nil, rateRetrieved: nil,
                          activity: nil, activityRetrieved: nil, previousVisitRate: previous)
    }
}

/// Stores the last verified reading in preferences, together with a receipt for those exact bytes, so a
/// failed disk write can never bring an older record back.
///
/// `UsageModel` is the only caller. It presents a record only when the record's account is the bound owner, and
/// it discards the record only together with that binding, so what the owner sees never depends on a discard
/// having reached the disk.
struct UsageCache {
    enum Failure: Error { case write, markerUnavailable }

    /// The names one record lives under: preference keys, marker and receipt files, and the semaphore scope.
    ///
    /// Version 1.1.1 derived them from its browser choice. They are fixed here so that a record, its receipt and
    /// its grant written by 1.1.1 stay valid after the upgrade.
    private struct Names {
        /// The file-name stem and semaphore scope 1.1.1 used: `chrome` or `app`.
        let stem: String
        let cacheKey: String
        var grantKey: String { cacheKey + "-offline-grant-v1" }
        var bootKey: String { cacheKey + "-boot-session-v1" }

        /// The record MyUsage reads and writes. 1.1.1 wrote it for its Google Chrome source.
        static let current = Names(stem: "chrome", cacheKey: "verified-chrome-personal-usage-v1")
        /// The record of 1.1.1's App Window source, which this version only removes.
        static let appWindow = Names(stem: "app", cacheKey: "verified-personal-usage-v1")
    }

    let defaults: UserDefaults
    let failureDirectory: URL
    private let bootSessionID: UUID?
    private let grantScope: GrantScope
    private static let logger = Logger(subsystem: "io.laststance.MyUsage", category: "UsageCache")

    /// The kernel issues a fresh UUID at boot. A missing or malformed response cannot establish a restart.
    private static let systemBootSessionID: UUID? = {
        var bytes = [CChar](repeating: 0, count: 37)
        var length = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &length, nil, 0) == 0,
              length == bytes.count, bytes.last == 0 else { return nil }
        return UUID(uuidString: String(cString: bytes))
    }()

    /// What names the semaphore behind a record's grant. An ordinary cache uses MyUsage's own; ``CarryOver`` also
    /// opens the record the app saved under its earlier identifier.
    struct GrantScope {
        var identifier = CodeRabbitSession.installedBundleIdentifier
        /// The first letters of the semaphore's name.
        var prefix = "mu"
        /// The preferences domain in the name. Without one, the cache's own preferences give it.
        var domain: String?
    }

    init(defaults: UserDefaults, failureDirectory: URL, bootSessionID: UUID? = UsageCache.systemBootSessionID,
         grantScope: GrantScope = GrantScope()) {
        self.defaults = defaults
        self.failureDirectory = failureDirectory
        self.bootSessionID = bootSessionID
        self.grantScope = grantScope
    }

    /// Darwin's named semaphore survives application relaunches independently of preferences or marker files.
    /// A reboot drops it; an intact receipt then vouches for the record on its own.
    private struct OfflineGrant {
        enum State { case missing, active, withheld }
        let name: String
        let receipt: URL

        init(directory: URL, scope: GrantScope, domain: String, stem: String) {
            // Locate the grant even if neither the preference domain nor the marker directory can be read.
            let place = "\(scope.identifier)/\(getuid())/\(domain)/\(stem)"
            let digest = SHA256.hash(data: Data(place.utf8)).prefix(13).map { String(format: "%02x", $0) }.joined()
            name = "/\(scope.prefix)." + digest // Darwin limits the name to 31 bytes including the terminator.
            receipt = directory.appendingPathComponent(stem + "-offline-receipt")
        }

        /// A new commit has its own receipt even if its readings happen to encode to the same bytes.
        func fingerprint(data: Data, nonce: UUID, boot: UUID?) -> Data {
            var hash = SHA256()
            hash.update(data: Data((name + nonce.uuidString).utf8))
            // Bootless receipts from an earlier version retain their original byte format.
            if let boot { hash.update(data: Data(boot.uuidString.utf8)) }
            hash.update(data: data)
            return Data(hash.finalize())
        }

        var state: State {
            guard let handle = sem_open(name, 0), handle != SEM_FAILED else { return errno == ENOENT ? .missing : .withheld }
            defer { sem_close(handle) }
            // Zero means a save is still in progress or the named authorization was exhausted.
            while sem_trywait(handle) != 0 {
                if errno != EINTR { return .withheld }
            }
            return sem_post(handle) == 0 ? .active : .withheld
        }

        /// Publishing through this handle cannot recreate a name that a discard already unlinked.
        func stage() throws -> UnsafeMutablePointer<sem_t> {
            guard let handle = sem_open(name, O_CREAT | O_EXCL, mode_t(0o600), CUnsignedInt(0)),
                  handle != SEM_FAILED else { throw Failure.write }
            return handle
        }

        func revoke() {
            if sem_unlink(name) == 0 || errno == ENOENT { return }
            // If unlink fails, consume the outstanding permission in place without writing to disk.
            guard let handle = sem_open(name, 0), handle != SEM_FAILED else { return }
            defer { sem_close(handle) }
            while sem_trywait(handle) != 0 && errno == EINTR { }
        }
    }

    private func offlineGrant(for names: Names) -> OfflineGrant {
        // Equivalent custom paths share a grant even before their directory exists.
        let domain = grantScope.domain
            ?? (defaults === UserDefaults.standard ? "standard" : FilePath(failureDirectory.path).lexicallyNormalized().string)
        return OfflineGrant(directory: failureDirectory, scope: grantScope, domain: domain, stem: names.stem)
    }

    /// An older receipt that storage cannot erase must stay revoked for the rest of this boot.
    private func withdraw(_ grant: OfflineGrant) {
        grant.revoke()
        do { try removeIfPresent(grant.receipt) }
        catch {
            // The zero-valued grant records a failed invalidation independently of both marker directories.
            if let withheld = try? grant.stage() { sem_close(withheld) }
        }
    }

    /// Returns the saved record when its receipt still matches the stored bytes.
    ///
    /// The record comes back with its panels in the boot that saved it and after a restart alike, so the dated
    /// last reading is available offline (decision D2 of the engineering review). 1.1.1 returned only the
    /// previous-rate comparison after a restart. A record without a grant, saved before grants existed, still
    /// yields the comparison alone.
    ///
    /// - Returns: The record, the comparison alone, or `nil` when nothing can be vouched for.
    func snapshot() -> SavedUsage? {
        let names = Names.current
        guard let data = defaults.data(forKey: names.cacheKey),
              let saved = try? JSONDecoder().decode(SavedUsage.self, from: data) else { return nil }
        do {
            guard try !exists(marker(for: names)), try !exists(fallbackMarker(for: names)) else { return nil }
            try FileManager.default.createDirectory(at: failureDirectory, withIntermediateDirectories: true)
            // A readable directory or a missing marker alone does not prove that writing is possible.
            let probe = failureDirectory.appendingPathComponent(".probe-" + UUID().uuidString)
            try Data().write(to: probe, options: .withoutOverwriting)
            try removeIfPresent(probe)
            if defaults.object(forKey: names.grantKey) == nil {
                return defaults.object(forKey: names.bootKey) == nil ? saved.comparisonOnly : nil
            }
            let grant = offlineGrant(for: names)
            let recordedBoot = defaults.string(forKey: names.bootKey).flatMap(UUID.init(uuidString:))
            guard recordedBoot != nil || defaults.object(forKey: names.bootKey) == nil,
                  let value = defaults.string(forKey: names.grantKey), let nonce = UUID(uuidString: value)
            else { return nil }
            let receipt = try Data(contentsOf: grant.receipt)
            guard receipt == grant.fingerprint(data: data, nonce: nonce, boot: recordedBoot) else { return nil }
            let state = grant.state
            // Another process's save writes its own receipt before activating the grant. A changed receipt means
            // the observed grant belongs to that newer record, so the record decoded above is no longer current.
            guard try Data(contentsOf: grant.receipt) == receipt else { return nil }
            // A restart drops the grant. Two known, different boots explain its absence, and the receipt still
            // matches the bytes, so the record is returned whole.
            if let recordedBoot, let bootSessionID, recordedBoot != bootSessionID {
                return state == .missing ? saved : nil
            }
            return state == .active ? saved : nil
        } catch {
            return nil
        }
    }

    /// Revokes the old snapshot before changing preferences, then allows only the verified new bytes to be reused.
    ///
    /// - Parameter record: The reading `UsageModel` just verified, or its updated previous-visit rate.
    /// - Throws: ``Failure`` when the record or its marker could not be written; nothing older is restorable then.
    func save(_ record: SavedUsage) throws {
        let names = Names.current
        let grant = offlineGrant(for: names)
        withdraw(grant)
        do {
            try markFailed(names)
            let data = try JSONEncoder().encode(record)
            let nonce = UUID()
            let handle = try grant.stage()
            defer { sem_close(handle) }
            defaults.set(data, forKey: names.cacheKey)
            defaults.set(nonce.uuidString, forKey: names.grantKey)
            defaults.set(bootSessionID?.uuidString, forKey: names.bootKey)
            // set() also updates the in-process cache when the preference file cannot be written.
            guard defaults.synchronize() else { throw Failure.write }
            do {
                try grant.fingerprint(data: data, nonce: nonce, boot: bootSessionID).write(to: grant.receipt, options: .atomic)
                try removeIfPresent(fallbackMarker(for: names))
                try removeIfPresent(marker(for: names))
            } catch { throw Failure.markerUnavailable }
            guard sem_post(handle) == 0 else { throw Failure.write }
        } catch {
            defaults.removeObject(forKey: names.cacheKey)
            defaults.removeObject(forKey: names.grantKey)
            defaults.removeObject(forKey: names.bootKey)
            _ = defaults.synchronize()
            throw error
        }
    }

    /// The preference keys a saved reading occupies.
    static var recordKeys: [String] { [Names.current.cacheKey, Names.current.grantKey, Names.current.bootKey] }

    /// Removes the saved reading. `UsageModel` calls it only when no owner is bound: at launch, and after Disconnect
    /// CodeRabbit….
    func discard() { discard(.current) }

    /// Removes what 1.1.1's App Window source saved: its record, grant and boot keys, receipt, markers and
    /// semaphore. `UsageModel` calls it once, on the first launch after the upgrade.
    func discardAppWindowRecord() {
        let names = Names.appWindow
        withdraw(offlineGrant(for: names))
        defaults.removeObject(forKey: names.cacheKey)
        defaults.removeObject(forKey: names.grantKey)
        defaults.removeObject(forKey: names.bootKey)
        _ = defaults.synchronize()
        // Nothing reads these names any more, so their markers go too, and a failed write leaves none behind.
        try? removeIfPresent(marker(for: names))
        try? removeIfPresent(fallbackMarker(for: names))
    }

    /// A discard must revoke the old record even when the preference domain refuses its removal.
    private func discard(_ names: Names) {
        let grant = offlineGrant(for: names)
        withdraw(grant)
        defaults.removeObject(forKey: names.cacheKey)
        defaults.removeObject(forKey: names.grantKey)
        defaults.removeObject(forKey: names.bootKey)
        if !defaults.synchronize() { try? markFailed(names) }
    }

    /// Falls back to an empty sibling in the app's support folder when the marker directory itself rejects writes.
    private func markFailed(_ names: Names) throws {
        do {
            try FileManager.default.createDirectory(at: failureDirectory, withIntermediateDirectories: true)
            try Data().write(to: marker(for: names), options: .atomic)
        } catch {
            let fallbackWritten: Bool
            do {
                try Data().write(to: fallbackMarker(for: names), options: .atomic)
                fallbackWritten = true
            } catch { fallbackWritten = false }
            Self.logger.error("record=\(names.stem, privacy: .public) outcome=markerUnavailable fallback_written=\(fallbackWritten)")
            throw Failure.markerUnavailable
        }
    }

    private func marker(for names: Names) -> URL {
        failureDirectory.appendingPathComponent(names.stem)
    }

    private func fallbackMarker(for names: Names) -> URL {
        failureDirectory.deletingLastPathComponent()
            .appendingPathComponent(".\(failureDirectory.lastPathComponent)-\(names.stem)-invalid")
    }

    /// Only a confirmed missing marker permits further checks. Other filesystem errors withhold the cache.
    private func exists(_ url: URL) throws -> Bool {
        do {
            _ = try url.resourceValues(forKeys: [.isRegularFileKey])
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return false
        }
    }

    /// Removes only a file, leaving unexpected directories untouched.
    private func removeIfPresent(_ url: URL) throws {
        guard unlink(url.path) != 0, errno != ENOENT else { return }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
