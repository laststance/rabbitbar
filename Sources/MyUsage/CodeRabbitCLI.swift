import Foundation

/// The CodeRabbit CLI's review allowance in one repository: `includedReviews` of `coderabbit usage --agent`.
///
/// It exists for the CLI reviews row of the CodeRabbit section and for the status file agents read (issue #2). The
/// CLI has an hourly allowance of its own, apart from the pull request reviews the Refill rate shows, and reading it
/// needs no web sign-in. ``CodeRabbitCLI/reading(from:)`` builds it from the CLI's answer; ``CLIReviews`` keeps the
/// last one.
struct CLIAllowance: Equatable, Sendable {
    /// The repository the CLI judged, as `owner/name`, when it names one.
    let repository: String?
    /// The reviews the rolling window allows.
    let limit: Int
    /// The reviews left in the window, from 0 to ``limit``.
    let remaining: Int
    /// How long until the window is back to ``limit``, in milliseconds; `nil` when the CLI did not say.
    let fullCapacityInMs: Int?
    /// The length of the rolling window, in milliseconds; `nil` when the CLI did not say.
    let rollingWindowMs: Int?
}

/// How one read of the CLI ended. ``CLIReviews`` publishes it and the row says it in one line.
enum CLIReviewsReading: Equatable, Sendable {
    /// The CLI named the allowance.
    case allowance(CLIAllowance)
    /// The CLI answered that the allowance is not available here, with its reason, such as `not_git_repository`;
    /// `nil` when it gave no reason in the form of a code.
    case unavailable(reason: String?)
    /// No CodeRabbit CLI is in any of the folders MyUsage looks in.
    case notInstalled
    /// The chosen folder is no longer there.
    case folderMissing
    /// The CLI did not answer within ``CodeRabbitCLI/timeout`` and was stopped.
    case timedOut
    /// The CLI could not be started, or it ended with an error and no answer.
    case failed
    /// The CLI answered with something this version cannot read.
    case unreadable
}

/// Finds, runs and reads the CodeRabbit CLI for the CLI reviews row.
///
/// It holds no state. ``CLIReviews`` calls ``read(in:)`` with the folder the owner chose; the tests call the parts
/// one by one with fakes, and never the real CLI. MyUsage starts the CLI itself, with no shell in between, from a
/// fixed list of folders, because an app opened from the Finder has no `PATH` of the owner's shell.
enum CodeRabbitCLI {
    /// The arguments that make the CLI print its allowance as one JSON line.
    static let arguments = ["usage", "--agent"]
    /// How long one run may take before it is stopped.
    static let timeout: TimeInterval = 20
    /// The most of the CLI's standard output that is kept. Its answer is a few hundred bytes.
    static let maxOutput = 1 << 20

    /// The folders the CLI is looked for in, in order: Homebrew on Apple silicon, Homebrew on Intel, and the
    /// folder of the CLI's own installer.
    ///
    /// - Parameter home: The owner's home folder.
    static func searchFolders(home: URL) -> [URL] {
        [URL(fileURLWithPath: "/opt/homebrew/bin"), URL(fileURLWithPath: "/usr/local/bin"),
         home.appending(path: ".local/bin")]
    }

    /// The first `coderabbit` program in ``searchFolders(home:)``.
    ///
    /// - Parameters:
    ///   - home: The owner's home folder.
    ///   - isExecutable: Whether a path names a program that may be run; tests pass their own.
    /// - Returns: The program, or `nil` when no folder holds one.
    static func locate(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                       isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) -> URL? {
        searchFolders(home: home).map { $0.appending(path: "coderabbit") }.first { isExecutable($0.path) }
    }

    /// Reads the allowance in a folder: finds the CLI, runs it there and reads its answer. Called by ``CLIReviews``
    /// with each refresh.
    ///
    /// - Parameter folder: The repository the owner chose, the CLI's working directory.
    static func read(in folder: URL) async -> CLIReviewsReading {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else {
            return .folderMissing
        }
        guard let cli = locate() else { return .notInstalled }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return reading(of: await run(cli, in: folder, environment: environment(home: home), timeout: timeout))
    }

    /// The environment the CLI runs in: MyUsage's own, with a `PATH` that reaches the CLI's folders and the
    /// system's tools, such as `git`, which the CLI asks about the repository.
    ///
    /// - Parameters:
    ///   - home: The owner's home folder.
    ///   - base: The environment to start from: MyUsage's own; tests pass their own.
    static func environment(home: URL,
                            base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = base
        environment["PATH"] = (searchFolders(home: home).map(\.path) + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"])
            .joined(separator: ":")
        return environment
    }

    /// How one run of a program ended. ``run(_:in:environment:timeout:)`` returns it.
    enum Run: Equatable, Sendable {
        /// The program ended with this status and printed this, cut at ``CodeRabbitCLI/maxOutput``.
        case finished(status: Int32, output: Data)
        /// The program did not end within the time limit and was stopped.
        case timedOut
        /// The program could not be started.
        case couldNotStart
    }

    /// Runs the CLI with ``arguments`` in a folder, with nothing on its standard input and its standard error
    /// dropped, and stops it after `timeout`.
    ///
    /// - Parameters:
    ///   - executable: The program to run.
    ///   - folder: Its working directory.
    ///   - environment: Its environment.
    ///   - timeout: How long it may take before it is stopped, first with SIGTERM and two seconds later with SIGKILL.
    static func run(_ executable: URL, in folder: URL, environment: [String: String],
                    timeout: TimeInterval) async -> Run {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        let collector = RunCollector(limit: maxOutput)
        return await withCheckedContinuation { continuation in
            collector.onEnd = { run in
                pipe.fileHandleForReading.readabilityHandler = nil
                continuation.resume(returning: run)
            }
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                guard chunk.isEmpty else { return collector.append(chunk) }
                // An empty read is the end of the output. The handler would be called again and again after it.
                handle.readabilityHandler = nil
                collector.closeOutput()
            }
            process.terminationHandler = { collector.exit(status: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                collector.failToStart()
                return
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                guard collector.timeOut() else { return }
                process.terminate()
                // A program that ignores SIGTERM is ended for good.
                let pid = process.processIdentifier
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                    if process.isRunning { kill(pid, SIGKILL) }
                }
            }
        }
    }

    /// What a run of the CLI means for the row.
    ///
    /// An answer that names the allowance counts whatever the exit status; without one, a CLI that ended with an
    /// error failed.
    static func reading(of run: Run) -> CLIReviewsReading {
        switch run {
        case .couldNotStart:
            return .failed
        case .timedOut:
            return .timedOut
        case .finished(let status, let output):
            let answer = reading(from: output)
            if answer == .unreadable, status != 0 { return .failed }
            return answer
        }
    }

    /// Reads the CLI's answer: the last line of its output that is a JSON object with `includedReviews`.
    ///
    /// Lines before it, such as a notice, are passed over. A field of an unexpected type counts as missing. The
    /// allowance needs `state` `available` and whole numbers `limit` and `remaining` with `remaining` from 0 to
    /// `limit`; without them the answer is unreadable, so that the row never shows a number it guessed.
    ///
    /// - Parameter output: The CLI's standard output.
    static func reading(from output: Data) -> CLIReviewsReading {
        for line in output.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let answer = try? JSONDecoder().decode(Answer.self, from: Data(line)) else { continue }
            return judge(answer.includedReviews)
        }
        return .unreadable
    }

    /// Judges `includedReviews` of one answer.
    private static func judge(_ included: Answer.IncludedReviews) -> CLIReviewsReading {
        switch included.state {
        case "available":
            guard let limit = included.limit, let remaining = included.remaining,
                  limit >= 0, (0...limit).contains(remaining) else { return .unreadable }
            let repository = included.repository.flatMap { (1...200).contains($0.count) ? $0 : nil }
            return .allowance(CLIAllowance(repository: repository, limit: limit, remaining: remaining,
                                           fullCapacityInMs: included.fullCapacityInMs.flatMap { $0 >= 0 ? $0 : nil },
                                           rollingWindowMs: included.rollingWindowMs.flatMap { $0 > 0 ? $0 : nil }))
        case "unavailable":
            // The reason is shown and printed, so only a code of the CLI's own form passes.
            let reason = included.reason.flatMap { $0.range(of: #"^[a-z0-9_]{1,64}$"#, options: .regularExpression) != nil ? $0 : nil }
            return .unavailable(reason: reason)
        default:
            // A state this version does not know says nothing the row could show.
            return .unreadable
        }
    }

    /// The part of the CLI's answer MyUsage reads.
    private struct Answer: Decodable {
        let includedReviews: IncludedReviews

        struct IncludedReviews: Decodable {
            var state: String?
            var reason: String?
            var repository: String?
            var limit: Int?
            var remaining: Int?
            var fullCapacityInMs: Int?
            var rollingWindowMs: Int?

            private enum CodingKeys: String, CodingKey {
                case state, reason, repository, limit, remaining, fullCapacityInMs, rollingWindowMs
            }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                // Each field on its own: one of another type is missing, and the others are still read.
                state = try? fields.decodeIfPresent(String.self, forKey: .state)
                reason = try? fields.decodeIfPresent(String.self, forKey: .reason)
                repository = try? fields.decodeIfPresent(String.self, forKey: .repository)
                limit = try? fields.decodeIfPresent(Int.self, forKey: .limit)
                remaining = try? fields.decodeIfPresent(Int.self, forKey: .remaining)
                fullCapacityInMs = try? fields.decodeIfPresent(Int.self, forKey: .fullCapacityInMs)
                rollingWindowMs = try? fields.decodeIfPresent(Int.self, forKey: .rollingWindowMs)
            }
        }
    }
}

/// Gathers one run of the CLI from the threads `Process` and `FileHandle` call back on, and hands it over once.
///
/// The run is over when the program has ended and its output is closed, or at the time limit, whichever comes
/// first. A program that ended while something it started still holds its output open ends at the time limit with
/// what it printed.
private final class RunCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var output = Data()
    private var status: Int32?
    private var outputClosed = false
    private var ended = false
    /// Set before the program starts. Called once, with the run.
    var onEnd: ((CodeRabbitCLI.Run) -> Void)?

    init(limit: Int) { self.limit = limit }

    func append(_ chunk: Data) {
        lock.withLock {
            // What lies past the limit is dropped; the program may still write it.
            if output.count < limit { output.append(chunk.prefix(limit - output.count)) }
        }
    }

    func closeOutput() { end { outputClosed = true; return status.map { .finished(status: $0, output: output) } } }

    func exit(status: Int32) {
        end {
            self.status = status
            return outputClosed ? .finished(status: status, output: output) : nil
        }
    }

    func failToStart() { end { .couldNotStart } }

    /// Ends the run at the time limit.
    ///
    /// - Returns: Whether the program may still run and has to be stopped.
    func timeOut() -> Bool {
        var running = false
        end {
            running = status == nil
            return status.map { .finished(status: $0, output: output) } ?? .timedOut
        }
        return running
    }

    /// Applies one event and ends the run when the event completes it.
    private func end(_ event: () -> CodeRabbitCLI.Run?) {
        let finished: (CodeRabbitCLI.Run, (CodeRabbitCLI.Run) -> Void)? = lock.withLock {
            guard !ended, let run = event(), let onEnd else { return nil }
            ended = true
            return (run, onEnd)
        }
        if let finished { finished.1(finished.0) }
    }
}
