import Darwin
import Foundation
import OSLog

/// Stores both browser snapshots under their existing preference keys. A source-only marker revokes
/// old preference bytes across launches until the next complete snapshot is committed.
struct UsageCache {
    enum Failure: Error { case write, markerUnavailable }

    let defaults: UserDefaults
    let failureDirectory: URL
    private static let logger = Logger(subsystem: "io.laststance.RabbitBar", category: "UsageCache")

    /// An unmarked legacy cache is eligible only when this installation can actually record its next invalidation.
    func data(for browser: UsageBrowser) -> Data? {
        guard let data = defaults.data(forKey: browser.cacheKey) else { return nil }
        do {
            guard try !exists(marker(for: browser)), try !exists(fallbackMarker(for: browser)) else { return nil }
            try FileManager.default.createDirectory(at: failureDirectory, withIntermediateDirectories: true)
            // A readable directory or a missing marker alone does not prove that writing is possible.
            let probe = failureDirectory.appendingPathComponent(".probe-" + UUID().uuidString)
            try Data().write(to: probe, options: .withoutOverwriting)
            try removeIfPresent(probe)
            return data
        } catch {
            return nil
        }
    }

    /// Revokes the old snapshot before changing preferences, then allows only the verified new bytes to be reused.
    func save(_ record: SavedUsage, for browser: UsageBrowser) throws {
        do {
            try markFailed(browser)
            let data = try JSONEncoder().encode(record)
            defaults.set(data, forKey: browser.cacheKey)
            // set() also updates the in-process cache when the preference file cannot be written.
            guard defaults.synchronize() else { throw Failure.write }
            do {
                try removeIfPresent(fallbackMarker(for: browser))
                try removeIfPresent(marker(for: browser))
            } catch { throw Failure.markerUnavailable }
        } catch {
            defaults.removeObject(forKey: browser.cacheKey)
            _ = defaults.synchronize()
            throw error
        }
    }

    /// Session invalidation must revoke the old cache even when the preference domain refuses its removal.
    func discard(_ browser: UsageBrowser) {
        defaults.removeObject(forKey: browser.cacheKey)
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
