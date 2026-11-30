import XCTest
@testable import MyUsage

extension XCTestCase {
    /// Returns a marker directory for an isolated preferences suite and releases the cache's grants at teardown.
    ///
    /// Relaunch scenarios pass the same `directory` to a second model so both share one cache.
    func testCacheDirectory(for defaults: UserDefaults, at directory: URL? = nil) -> URL {
        precondition(defaults !== UserDefaults.standard, "Cache fixtures require an isolated preferences suite.")
        let markers = directory ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = UsageCache(defaults: defaults, failureDirectory: markers)
        addTeardownBlock {
            cache.discardAppWindowRecord()
            cache.discard()
            if directory == nil { try? FileManager.default.removeItem(at: markers) }
        }
        return markers
    }

    /// Creates an isolated preferences suite that is removed at teardown.
    func isolatedDefaults() -> UserDefaults { UserDefaults(suiteName: isolatedSuite())! }

    /// Names a preferences suite of its own for a test, and removes it with its file at teardown.
    ///
    /// The name is a path, so the suite's file is written to a temporary folder. A suite with a bare name keeps its
    /// file in `~/Library/Preferences`, and removing the domain only empties that file.
    func isolatedSuite() -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MyUsageTests-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = folder.appendingPathComponent("preferences").path
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            CFPreferencesAppSynchronize(suite as CFString)
            try? FileManager.default.removeItem(at: folder)
        }
        return suite
    }

    /// Loads one synthetic response body from `Fixtures/`.
    func fixtureData(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"),
                                "Missing fixture \(name).json")
        return try Data(contentsOf: url)
    }
}

/// A session whose reads the test completes by hand, so a test decides what each read returns and when.
///
/// `UsageModel` calls ``read(_:)``; the call waits until the test calls ``complete(_:status:)``. A read whose task
/// is cancelled ends at once as offline, which is what the real session does when its request is cancelled.
final class ControlledSession: UsageSession, @unchecked Sendable {
    let launchStatus: SessionStatus
    private let lock = NSLock()
    private var waiting: [(id: UUID, continuation: CheckedContinuation<SessionRead, Never>)] = []
    private var requested: [ReadTrigger] = []
    private var lastStatus: SessionStatus
    private var peak = 0

    /// - Parameter launchStatus: What the session reports at launch. The default is an enrolled owner.
    init(launchStatus: SessionStatus = SessionStatus(enrolled: true, owner: "github:1001", signedInUntil: nil)) {
        self.launchStatus = launchStatus
        lastStatus = launchStatus
    }

    /// Every trigger a read was requested with, oldest first.
    var triggers: [ReadTrigger] { lock.withLock { requested } }

    /// The number of reads that wait for ``complete(_:status:)``.
    var pendingCount: Int { lock.withLock { waiting.count } }

    /// The largest number of reads that ever waited at the same moment. The model must keep it at one.
    var mostPendingAtOnce: Int { lock.withLock { peak } }

    func read(_ trigger: ReadTrigger) async -> SessionRead {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let cancelled: Bool = lock.withLock {
                    requested.append(trigger)
                    // A read that starts already cancelled never waits.
                    if Task.isCancelled { return true }
                    waiting.append((id, continuation))
                    peak = max(peak, waiting.count)
                    return false
                }
                if cancelled { continuation.resume(returning: SessionRead(outcome: .offline, status: launchStatus)) }
            }
        } onCancel: {
            let entry = lock.withLock { () -> (continuation: CheckedContinuation<SessionRead, Never>, status: SessionStatus)? in
                guard let index = waiting.firstIndex(where: { $0.id == id }) else { return nil }
                return (waiting.remove(at: index).continuation, lastStatus)
            }
            entry?.continuation.resume(returning: SessionRead(outcome: .offline, status: entry?.status ?? launchStatus))
        }
    }

    /// Completes the oldest waiting read.
    ///
    /// - Parameters:
    ///   - outcome: What the read returns.
    ///   - status: The session status after the read. Without one, the status of the previous read is repeated.
    func complete(_ outcome: UsageOutcome, status: SessionStatus? = nil) {
        let entry: (continuation: CheckedContinuation<SessionRead, Never>, status: SessionStatus) = lock.withLock {
            if let status { lastStatus = status }
            return (waiting.removeFirst().continuation, lastStatus)
        }
        entry.continuation.resume(returning: SessionRead(outcome: outcome, status: entry.status))
    }
}
