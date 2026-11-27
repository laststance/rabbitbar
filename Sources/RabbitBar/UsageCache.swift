import Foundation

/// Stores both browser snapshots under their existing preference keys. A failed write can leave older
/// bytes on disk, so a separate, source-only marker prevents a relaunch from trusting that snapshot.
struct UsageCache {
    let defaults: UserDefaults
    let failureDirectory: URL

    /// A marked or inaccessible cache cannot supply an offline reading or a previous-visit baseline.
    func data(for browser: UsageBrowser) -> Data? {
        do {
            _ = try marker(for: browser).resourceValues(forKeys: [.isRegularFileKey])
            return nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return defaults.data(forKey: browser.cacheKey)
        } catch {
            return nil
        }
    }

    /// Commits the verified snapshot, including any newly viewed baseline, before reporting it saved.
    func save(_ record: SavedUsage, for browser: UsageBrowser) throws {
        do {
            let data = try JSONEncoder().encode(record)
            defaults.set(data, forKey: browser.cacheKey)
            // set() also updates the in-process cache when the preference file cannot be written.
            guard defaults.synchronize() else { throw CocoaError(.fileWriteUnknown) }
            try clearMarker(for: browser)
        } catch {
            // Keep the marker until a new complete snapshot commits, even if cleanup later succeeds.
            markFailed(browser)
            defaults.removeObject(forKey: browser.cacheKey)
            _ = defaults.synchronize()
            throw error
        }
    }

    /// Session invalidation and failed commits both revoke the old cache even if its removal fails.
    func discard(_ browser: UsageBrowser) {
        defaults.removeObject(forKey: browser.cacheKey)
        if !defaults.synchronize() { markFailed(browser) }
    }

    /// Writes only the source name to the filesystem when the preference domain rejects a change.
    private func markFailed(_ browser: UsageBrowser) {
        try? FileManager.default.createDirectory(at: failureDirectory, withIntermediateDirectories: true)
        try? Data().write(to: marker(for: browser), options: .atomic)
    }

    private func marker(for browser: UsageBrowser) -> URL {
        failureDirectory.appendingPathComponent(browser.rawValue)
    }

    private func clearMarker(for browser: UsageBrowser) throws {
        do { try FileManager.default.removeItem(at: marker(for: browser)) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
    }
}
