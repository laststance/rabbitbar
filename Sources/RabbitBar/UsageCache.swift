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

private extension UsageBrowser {
    var grantKey: String { cacheKey + "-offline-grant-v1" }
    var bootKey: String { cacheKey + "-boot-session-v1" }
}

/// Stores browser snapshots in preferences. Offline restoration also needs this boot's authorization
/// for those exact bytes, so a failed disk write cannot restore a signed-out account.
struct UsageCache {
    enum Failure: Error { case write, markerUnavailable }

    let defaults: UserDefaults
    let failureDirectory: URL
    private let bootSessionID: UUID?
    private static let logger = Logger(subsystem: "io.laststance.RabbitBar", category: "UsageCache")

    /// The kernel issues a fresh UUID at boot. A missing or malformed response cannot establish a restart.
    private static let systemBootSessionID: UUID? = {
        var bytes = [CChar](repeating: 0, count: 37)
        var length = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &length, nil, 0) == 0,
              length == bytes.count, bytes.last == 0 else { return nil }
        return UUID(uuidString: String(cString: bytes))
    }()

    init(defaults: UserDefaults, failureDirectory: URL, bootSessionID: UUID? = UsageCache.systemBootSessionID) {
        self.defaults = defaults
        self.failureDirectory = failureDirectory
        self.bootSessionID = bootSessionID
    }

    /// Darwin's named semaphore survives application relaunches independently of preferences or marker files.
    /// A reboot drops it. The next committed live reading then authorizes offline use again.
    private struct OfflineGrant {
        enum State { case missing, active, withheld }
        let name: String
        let receipt: URL

        init(directory: URL, domain: String, browser: UsageBrowser) {
            // Locate the grant even if neither the preference domain nor the marker directory can be read.
            let scope = "io.laststance.RabbitBar/\(getuid())/\(domain)/\(browser.rawValue)"
            let digest = SHA256.hash(data: Data(scope.utf8)).prefix(13).map { String(format: "%02x", $0) }.joined()
            name = "/rb." + digest // Darwin limits the name to 31 bytes including the terminator.
            receipt = directory.appendingPathComponent(browser.rawValue + "-offline-receipt")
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

        /// Publishing through this handle cannot recreate a name that sign-out already unlinked.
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

    private func offlineGrant(for browser: UsageBrowser) -> OfflineGrant {
        // Equivalent custom paths share a grant even before their directory exists.
        let domain = defaults === UserDefaults.standard ? "standard" : FilePath(failureDirectory.path).lexicallyNormalized().string
        return OfflineGrant(directory: failureDirectory, domain: domain, browser: browser)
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

    /// An intact receipt can retain the last visit across boots. Only this boot's active grant can restore offline panels.
    func snapshot(for browser: UsageBrowser) -> SavedUsage? {
        guard let data = defaults.data(forKey: browser.cacheKey),
              let saved = try? JSONDecoder().decode(SavedUsage.self, from: data) else { return nil }
        do {
            guard try !exists(marker(for: browser)), try !exists(fallbackMarker(for: browser)) else { return nil }
            try FileManager.default.createDirectory(at: failureDirectory, withIntermediateDirectories: true)
            // A readable directory or a missing marker alone does not prove that writing is possible.
            let probe = failureDirectory.appendingPathComponent(".probe-" + UUID().uuidString)
            try Data().write(to: probe, options: .withoutOverwriting)
            try removeIfPresent(probe)
            if defaults.object(forKey: browser.grantKey) == nil {
                return defaults.object(forKey: browser.bootKey) == nil ? saved.comparisonOnly : nil
            }
            let grant = offlineGrant(for: browser)
            let recordedBoot = defaults.string(forKey: browser.bootKey).flatMap(UUID.init(uuidString:))
            guard recordedBoot != nil || defaults.object(forKey: browser.bootKey) == nil,
                  let value = defaults.string(forKey: browser.grantKey), let nonce = UUID(uuidString: value)
            else { return nil }
            let receipt = try Data(contentsOf: grant.receipt)
            guard receipt == grant.fingerprint(data: data, nonce: nonce, boot: recordedBoot) else { return nil }
            let state = grant.state
            // Another process's save writes its own receipt before activating the grant. A changed receipt means
            // the observed grant belongs to that newer record, so the record decoded above is no longer current.
            guard try Data(contentsOf: grant.receipt) == receipt else { return nil }
            // An absent grant in the same boot can mean sign-out. Only two known, different boots explain a restart.
            if let recordedBoot, let bootSessionID, recordedBoot != bootSessionID {
                return state == .missing ? saved.comparisonOnly : nil
            }
            return state == .active ? saved : nil
        } catch {
            return nil
        }
    }

    /// Revokes the old snapshot before changing preferences, then allows only the verified new bytes to be reused.
    func save(_ record: SavedUsage, for browser: UsageBrowser) throws {
        let grant = offlineGrant(for: browser)
        withdraw(grant)
        do {
            try markFailed(browser)
            let data = try JSONEncoder().encode(record)
            let nonce = UUID()
            let handle = try grant.stage()
            defer { sem_close(handle) }
            defaults.set(data, forKey: browser.cacheKey)
            defaults.set(nonce.uuidString, forKey: browser.grantKey)
            defaults.set(bootSessionID?.uuidString, forKey: browser.bootKey)
            // set() also updates the in-process cache when the preference file cannot be written.
            guard defaults.synchronize() else { throw Failure.write }
            do {
                try grant.fingerprint(data: data, nonce: nonce, boot: bootSessionID).write(to: grant.receipt, options: .atomic)
                try removeIfPresent(fallbackMarker(for: browser))
                try removeIfPresent(marker(for: browser))
            } catch { throw Failure.markerUnavailable }
            guard sem_post(handle) == 0 else { throw Failure.write }
        } catch {
            defaults.removeObject(forKey: browser.cacheKey)
            defaults.removeObject(forKey: browser.grantKey)
            defaults.removeObject(forKey: browser.bootKey)
            _ = defaults.synchronize()
            throw error
        }
    }

    /// Session invalidation must revoke the old cache even when the preference domain refuses its removal.
    func discard(_ browser: UsageBrowser) {
        let grant = offlineGrant(for: browser)
        withdraw(grant)
        defaults.removeObject(forKey: browser.cacheKey)
        defaults.removeObject(forKey: browser.grantKey)
        defaults.removeObject(forKey: browser.bootKey)
        if !defaults.synchronize() { try? markFailed(browser) }
    }

    /// Falls back to an empty sibling in the app's support folder when the marker directory itself rejects writes.
    private func markFailed(_ browser: UsageBrowser) throws {
        do {
            try FileManager.default.createDirectory(at: failureDirectory, withIntermediateDirectories: true)
            try Data().write(to: marker(for: browser), options: .atomic)
        } catch {
            let fallbackWritten: Bool
            do {
                try Data().write(to: fallbackMarker(for: browser), options: .atomic)
                fallbackWritten = true
            } catch { fallbackWritten = false }
            Self.logger.error("source=\(browser.rawValue, privacy: .public) outcome=markerUnavailable fallback_written=\(fallbackWritten)")
            throw Failure.markerUnavailable
        }
    }

    private func marker(for browser: UsageBrowser) -> URL {
        failureDirectory.appendingPathComponent(browser.rawValue)
    }

    private func fallbackMarker(for browser: UsageBrowser) -> URL {
        failureDirectory.deletingLastPathComponent()
            .appendingPathComponent(".\(failureDirectory.lastPathComponent)-\(browser.rawValue)-invalid")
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
