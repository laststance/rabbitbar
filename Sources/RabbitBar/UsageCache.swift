import CryptoKit
import Darwin
import Foundation
import OSLog
import System

/// Stores browser snapshots in preferences. Offline restoration also needs this boot's authorization
/// for those exact bytes, so a failed disk write cannot restore a signed-out account.
struct UsageCache {
    enum Failure: Error { case write, markerUnavailable }

    let defaults: UserDefaults
    let failureDirectory: URL
    private static let logger = Logger(subsystem: "io.laststance.RabbitBar", category: "UsageCache")

    /// Darwin's named semaphore survives application relaunches independently of preferences or marker files.
    /// A reboot drops it. The next committed live reading then authorizes offline use again.
    private struct OfflineGrant {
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
        func fingerprint(data: Data, nonce: UUID) -> Data {
            var hash = SHA256()
            hash.update(data: Data((name + nonce.uuidString).utf8))
            hash.update(data: data)
            return Data(hash.finalize())
        }

        var permitsOffline: Bool {
            guard let handle = sem_open(name, 0), handle != SEM_FAILED else { return false }
            defer { sem_close(handle) }
            // Zero means a save is still in progress or the named authorization was exhausted.
            while sem_trywait(handle) != 0 {
                if errno != EINTR { return false }
            }
            return sem_post(handle) == 0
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

    /// Legacy visit comparisons can be matched against a fresh account. Their panel values cannot be shown offline.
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
            if defaults.object(forKey: browser.cacheKey + "-offline-grant-v1") == nil {
                return SavedUsage(account: saved.account, organization: saved.organization, rate: nil, rateRetrieved: nil,
                                  activity: nil, activityRetrieved: nil, previousVisitRate: saved.previousVisitRate)
            }
            let grant = offlineGrant(for: browser)
            guard grant.permitsOffline, let value = defaults.string(forKey: browser.cacheKey + "-offline-grant-v1"),
                  let nonce = UUID(uuidString: value), try Data(contentsOf: grant.receipt) == grant.fingerprint(data: data, nonce: nonce)
            else { return nil }
            return saved
        } catch {
            return nil
        }
    }

    /// Revokes the old snapshot before changing preferences, then allows only the verified new bytes to be reused.
    func save(_ record: SavedUsage, for browser: UsageBrowser) throws {
        let grant = offlineGrant(for: browser)
        grant.revoke()
        try? removeIfPresent(grant.receipt)
        do {
            try markFailed(browser)
            let data = try JSONEncoder().encode(record)
            let nonce = UUID()
            let handle = try grant.stage()
            defer { sem_close(handle) }
            defaults.set(data, forKey: browser.cacheKey)
            defaults.set(nonce.uuidString, forKey: browser.cacheKey + "-offline-grant-v1")
            // set() also updates the in-process cache when the preference file cannot be written.
            guard defaults.synchronize() else { throw Failure.write }
            do {
                try grant.fingerprint(data: data, nonce: nonce).write(to: grant.receipt, options: .atomic)
                try removeIfPresent(fallbackMarker(for: browser))
                try removeIfPresent(marker(for: browser))
            } catch { throw Failure.markerUnavailable }
            guard sem_post(handle) == 0 else { throw Failure.write }
        } catch {
            defaults.removeObject(forKey: browser.cacheKey)
            defaults.removeObject(forKey: browser.cacheKey + "-offline-grant-v1")
            _ = defaults.synchronize()
            throw error
        }
    }

    /// Session invalidation must revoke the old cache even when the preference domain refuses its removal.
    func discard(_ browser: UsageBrowser) {
        let grant = offlineGrant(for: browser)
        grant.revoke()
        try? removeIfPresent(grant.receipt)
        defaults.removeObject(forKey: browser.cacheKey)
        defaults.removeObject(forKey: browser.cacheKey + "-offline-grant-v1")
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
