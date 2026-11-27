import Darwin
import Foundation

/// Runs the browser automation helper away from the UI and bounds the whole invocation.
enum BrowserScriptProcess {
    typealias ScheduleWorker = (@escaping @Sendable () -> Void) -> Void

    enum Failure: Error {
        case timedOut
        case failed
    }

    // Deadline delivery must remain independent of the queue that runs blocking child processes.
    private static let deadlines = DispatchQueue(label: "io.laststance.RabbitBar.browser-deadlines", qos: .userInitiated)

    /// The worker, deadline and task cancellation share one result. Cancellation can arrive before the waiter.
    private final class Completion: @unchecked Sendable {
        let cancellation = Pipe()
        private let lock = NSLock()
        private var result: Result<Data, Error>?
        private var waiter: CheckedContinuation<Data, Error>?

        func install(_ continuation: CheckedContinuation<Data, Error>) -> Bool {
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
                return false
            }
            waiter = continuation
            lock.unlock()
            return true
        }

        func finish(_ value: Result<Data, Error>, interruptWorker: Bool = false) {
            lock.lock()
            guard result == nil else { lock.unlock(); return }
            // Wake poll or prevent a queued spawn before delivering the interrupt to the caller.
            if interruptWorker { try? cancellation.fileHandleForWriting.close() }
            result = value
            let continuation = waiter
            waiter = nil
            lock.unlock()
            continuation?.resume(with: value)
        }
    }

    /// Collects the helper's stdout. Cancelling the reading also stops its direct child.
    static func run(executable: URL, arguments: [String], timeout: TimeInterval = 30,
                    scheduleWorker: ScheduleWorker = { DispatchQueue.global(qos: .userInitiated).async(execute: $0) }) async throws -> Data {
        try Task.checkCancellation()
        guard timeout.isFinite, timeout > 0 else { throw Failure.timedOut }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        // A positive interval too large to express in dispatch nanoseconds is effectively unbounded.
        let expiresAt: DispatchTime = timeout < Double(Int64.max / 1_000_000_000) ? .now() + timeout : .distantFuture
        let completion = Completion()
        let expiry = DispatchWorkItem { [weak completion] in
            completion?.finish(.failure(Failure.timedOut), interruptWorker: true)
        }
        defer { expiry.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard completion.install(continuation) else { return }
                deadlines.asyncAfter(deadline: expiresAt, execute: expiry)
                // A GCD worker owns all child/PID operations, including the final reap.
                scheduleWorker { [weak completion] in
                    guard let completion else { return }
                    completion.finish(Result {
                        try collect(executable, arguments, deadline: deadline, cancellation: completion.cancellation)
                    })
                }
            }
        } onCancel: {
            completion.finish(.failure(CancellationError()), interruptWorker: true)
        }
    }

    /// Executes a queued read after its worker starts. Its original deadline and cancellation signal travel with it.
    static func collect(_ executable: URL, _ arguments: [String], deadline: TimeInterval,
                        cancellation: Pipe) throws -> Data {
        let output = Pipe()
        let pid = try launch(executable, arguments, stdout: output.fileHandleForWriting.fileDescriptor,
                             deadline: deadline, cancellationFD: cancellation.fileHandleForReading.fileDescriptor)
        try? output.fileHandleForWriting.close()
        var reaped = false
        defer {
            // Until we reap this direct child, its PID cannot be recycled for another process.
            if !reaped {
                kill(pid, SIGKILL)
                DispatchQueue.global(qos: .utility).async {
                    while waitpid(pid, nil, 0) < 0 && errno == EINTR { }
                }
            }
        }

        var pending = [
            pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0),
            pollfd(fd: cancellation.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        ]
        // poll borrows raw descriptors. Retain their owning handles throughout the read.
        defer { withExtendedLifetime((output, cancellation)) {} }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 32_768)

        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw Failure.timedOut }
            if !reaped {
                var status: Int32 = 0
                let child = waitpid(pid, &status, WNOHANG)
                if child == pid {
                    reaped = true
                    guard status == 0 else { throw Failure.failed }
                } else if child < 0 && errno != EINTR {
                    // If another system component already reaped it, we no longer own this PID.
                    reaped = errno == ECHILD
                    throw Failure.failed
                }
            }

            // Recheck child exit even if a descendant inherited stdout or the child closed it early.
            let wait = reaped ? 0 : Int32(min(100, ceil(remaining * 1_000)))
            let ready = poll(&pending, 2, wait)
            if ready < 0 && errno == EINTR { continue }
            guard ready >= 0 else { throw Failure.failed }
            if pending[1].revents != 0 { throw CancellationError() }

            if pending[0].revents != 0 {
                let count = chunk.withUnsafeMutableBytes { read(pending[0].fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    // Even the longest supported chart fits well below this limit. Reject runaway output.
                    guard data.count + count <= 4 * 1_024 * 1_024 else { throw Failure.failed }
                    data.append(contentsOf: chunk.prefix(count))
                    continue
                }
                if count < 0 && errno == EINTR { continue }
                guard count == 0 else { throw Failure.failed }
                pending[0].fd = -1
            }
            if reaped { return data }
        }
    }

    /// Starts the specified executable with a private output pipe, closed-over descriptors excluded.
    private static func launch(_ executable: URL, _ arguments: [String], stdout: Int32,
                               deadline: TimeInterval, cancellationFD: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw Failure.failed }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw Failure.failed }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO) == 0 else {
            throw Failure.failed
        }
        let values = [executable.path] + arguments
        var argv = values.map { strdup($0) }
        defer { argv.forEach { free($0) } }
        guard !argv.contains(where: { $0 == nil }) else { throw Failure.failed }
        argv.append(nil)
        var pid: pid_t = 0
        // A queued read can expire or be cancelled before its worker runs. Check at the spawn boundary.
        var signal = pollfd(fd: cancellationFD, events: Int16(POLLIN), revents: 0)
        while poll(&signal, 1, 0) < 0 {
            guard errno == EINTR else { throw Failure.failed }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.timedOut }
        }
        guard signal.revents == 0 else { throw CancellationError() }
        guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.timedOut }
        let result = posix_spawn(&pid, executable.path, &actions, &attributes, &argv, environ)
        guard result == 0 else { throw Failure.failed }
        return pid
    }
}
