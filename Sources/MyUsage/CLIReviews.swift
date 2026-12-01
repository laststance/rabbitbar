import AppKit
import Combine
import SwiftUI

/// The file agents read to wait for a CLI review without running the CLI themselves (issue #2).
///
/// ``CLIReviews`` writes it after each read that got the allowance and removes it when the owner stops showing the
/// row or chooses another folder, so that it never describes a repository MyUsage no longer reads. The installed app
/// keeps it at `~/Library/Application Support/MyUsage/coderabbit-cli-usage.json`.
enum CLIStatusFile {
    /// The file's content: the allowance and when it was read. A field the CLI did not give is `null`.
    struct Content: Encodable, Equatable {
        let repository: String?
        let limit: Int
        let remaining: Int
        let fullCapacityInMs: Int?
        let rollingWindowMs: Int?
        let retrieved: Date

        private enum CodingKeys: String, CodingKey {
            case repository, limit, remaining, fullCapacityInMs, rollingWindowMs, retrieved
        }

        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            // `encode` rather than `encodeIfPresent`: every key is always there, so a reader can rely on the shape.
            try fields.encode(repository, forKey: .repository)
            try fields.encode(limit, forKey: .limit)
            try fields.encode(remaining, forKey: .remaining)
            try fields.encode(fullCapacityInMs, forKey: .fullCapacityInMs)
            try fields.encode(rollingWindowMs, forKey: .rollingWindowMs)
            try fields.encode(retrieved, forKey: .retrieved)
        }
    }

    /// The file's bytes: pretty-printed JSON with sorted keys and an ISO 8601 date.
    static func data(of allowance: CLIAllowance, retrieved: Date) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(Content(repository: allowance.repository, limit: allowance.limit,
                                          remaining: allowance.remaining, fullCapacityInMs: allowance.fullCapacityInMs,
                                          rollingWindowMs: allowance.rollingWindowMs, retrieved: retrieved))
    }

    /// Writes the file in one step: a reader finds the earlier file or the new one, never a part of either.
    ///
    /// - Parameters:
    ///   - allowance: What the CLI said.
    ///   - retrieved: When it said it.
    ///   - url: The file; its folder is created when it is missing.
    static func write(_ allowance: CLIAllowance, retrieved: Date, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data(of: allowance, retrieved: retrieved).write(to: url, options: .atomic)
    }
}

/// The words of the CLI reviews row for one reading. ``CLIReviews/line`` builds them and ``CLIReviewsRow`` draws
/// them.
struct CLIReviewsLine: Equatable {
    /// `3 of 3 left`, or the one short line that says why there is no number.
    let text: String
    /// `full in 42m` while the window refills; `nil` when it is full or the CLI did not say.
    let refill: String?
    /// Whether ``text`` is a number of reviews, drawn like a value, rather than a sentence, drawn quietly.
    let isAllowance: Bool
    /// No review is left: the number is drawn in orange.
    let warns: Bool
}

/// Reads the CodeRabbit CLI's review allowance for the repository the owner chose, and publishes the row.
///
/// It exists because the CLI's allowance needs no web sign-in (issue #2): the row keeps a useful number while the
/// 72-hour sign-in has ended, and the status file lets agents wait for capacity. `AppDelegate` creates it and calls it
/// at the moments it calls the other models: once at launch, when the popover opens and on Refresh. It keeps its own
/// 30-minute schedule and its own wake rule. Nothing runs, and the row stays hidden, until the owner chooses a
/// repository in the … menu.
@MainActor final class CLIReviews: ObservableObject {
    /// The preference key of the chosen folder's path. A version suffix lets a later meaning take a new key.
    static let folderKey = "coderabbit-cli-folder-v1"
    /// How old the last read may be before opening the popover starts a new one.
    static let freshness: TimeInterval = 60
    /// How often the background schedule reads, and how old the last read may be before a wake triggers one.
    static let refreshInterval: TimeInterval = 30 * 60

    /// The repository the owner chose, or `nil` while the row is hidden.
    @Published private(set) var folder: URL?
    /// What the last read of ``folder`` came to; `nil` before it ended.
    @Published private(set) var reading: CLIReviewsReading?
    /// When the last read that got the allowance ended.
    @Published private(set) var retrieved: Date?
    @Published private(set) var busy = false
    /// The moment the countdown is computed against: set when the popover opens and after each read.
    @Published private(set) var clock: Date

    /// Set by `AppDelegate`: shows the popover again after the folder panel took its place.
    var onShowRequested: (() -> Void)?

    private let defaults: UserDefaults?
    private let statusFile: URL?
    private let read: @Sendable (URL) async -> CLIReviewsReading
    private let chooseFolder: @MainActor () async -> URL?
    private let now: () -> Date
    private var task: Task<Void, Never>?
    /// Counts the changes of folder; a read that started before the last one changes nothing.
    private var generation = 0
    private var lastReadEnded: Date?
    private var scheduler: NSBackgroundActivityScheduler?
    private var wakeObserver: NSObjectProtocol?

    /// Restores the chosen folder; reads nothing until ``activate()`` or a visit.
    ///
    /// - Parameters:
    ///   - defaults: Where the chosen folder is saved; `nil` keeps it in memory only, for a drawn preview.
    ///   - statusFile: Where the status file is written; `nil` writes none.
    ///   - read: Reads the allowance in a folder; tests pass their own, so that no test runs the real CLI.
    ///   - chooseFolder: Asks the owner for a folder; tests pass their own.
    ///   - now: The clock; tests pin it.
    init(defaults: UserDefaults?, statusFile: URL?,
         read: @escaping @Sendable (URL) async -> CLIReviewsReading = { await CodeRabbitCLI.read(in: $0) },
         chooseFolder: @escaping @MainActor () async -> URL? = CLIReviews.chooseFolderInPanel,
         now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.statusFile = statusFile
        self.read = read
        self.chooseFolder = chooseFolder
        self.now = now
        clock = now()
        folder = defaults?.string(forKey: Self.folderKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// The name the row shows for the chosen folder, such as `my-usage`.
    var folderName: String { folder?.lastPathComponent ?? "" }

    /// The row's words for the last reading, against ``clock``.
    var line: CLIReviewsLine { Self.line(for: reading, retrieved: retrieved, now: clock) }

    /// The row's words for a reading.
    ///
    /// - Parameters:
    ///   - reading: What the last read came to; `nil` while the first read of the folder runs.
    ///   - retrieved: When the allowance was read; the time until full capacity counts from it.
    ///   - now: The moment the countdown is read at.
    static func line(for reading: CLIReviewsReading?, retrieved: Date?, now: Date) -> CLIReviewsLine {
        switch reading {
        case nil:
            return quiet("Reading…")
        case .allowance(let allowance):
            var refill: String?
            // Only a window that is not full refills, and only an end that is still ahead is worth a countdown.
            if allowance.remaining < allowance.limit, let milliseconds = allowance.fullCapacityInMs, milliseconds > 0,
               let retrieved {
                let full = retrieved.addingTimeInterval(Double(milliseconds) / 1000)
                if full > now { refill = "full in \(Quota.countdown(to: full, now: now))" }
            }
            return CLIReviewsLine(text: "\(allowance.remaining) of \(allowance.limit) left", refill: refill,
                                  isAllowance: true, warns: allowance.remaining == 0)
        case .unavailable(let reason):
            switch reason {
            case "not_git_repository": return quiet("Not a git repository")
            case let reason?: return quiet("Unavailable (\(reason))")
            case nil: return quiet("Unavailable")
            }
        case .notInstalled:
            return quiet("CodeRabbit CLI not found")
        case .folderMissing:
            return quiet("Folder not found")
        case .timedOut:
            return quiet("No answer within \(Int(CodeRabbitCLI.timeout)) s")
        case .failed:
            return quiet("Couldn’t run the CLI")
        case .unreadable:
            return quiet("Couldn’t read the CLI’s answer")
        }
    }

    /// A line that is a sentence, not a number.
    private static func quiet(_ text: String) -> CLIReviewsLine {
        CLIReviewsLine(text: text, refill: nil, isAllowance: false, warns: false)
    }

    // MARK: Schedule and visits

    /// Starts the 30-minute schedule and the wake observer, and reads once. Called once at launch by `AppDelegate`.
    func activate() {
        let background = NSBackgroundActivityScheduler(identifier: "io.laststance.MyUsage.cli-reviews")
        background.repeats = true
        background.interval = Self.refreshInterval
        background.tolerance = 5 * 60
        background.qualityOfService = .utility
        background.schedule { [weak self] completion in
            // The completion handler runs on every path, or macOS stops scheduling the activity.
            Task { @MainActor in
                await self?.refresh()?.value
                completion(.finished)
            }
        }
        scheduler = background
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.didWake() }
        }
        refresh()
    }

    /// Starts a visit: the countdown counts from now, and a reading older than a minute is read again.
    func willOpen() {
        clock = now()
        if let lastReadEnded, now().timeIntervalSince(lastReadEnded) < Self.freshness { return }
        refresh()
    }

    /// One catch-up read after the Mac wakes, when the last read is older than the schedule's interval.
    @discardableResult func didWake() -> Task<Void, Never>? {
        if let lastReadEnded, now().timeIntervalSince(lastReadEnded) < Self.refreshInterval { return nil }
        return refresh()
    }

    /// Reads the chosen folder, or joins the read that is running. Called by Refresh, the schedule and a visit.
    ///
    /// - Returns: The read, or `nil` while no folder is chosen.
    @discardableResult func refresh() -> Task<Void, Never>? {
        guard let folder else { return nil }
        if let task { return task }
        busy = true
        let owner = generation
        let started = Task { [weak self, read] in
            let result = await read(folder)
            // The owner chose another folder, or stopped showing the row, while the CLI ran: the answer is not theirs.
            guard let self, owner == self.generation else { return }
            self.task = nil
            self.busy = false
            let ended = self.now()
            self.lastReadEnded = ended
            self.clock = ended
            self.reading = result
            if case .allowance(let allowance) = result {
                self.retrieved = ended
                self.writeStatus(allowance, retrieved: ended)
            }
        }
        task = started
        return started
    }

    // MARK: The chosen folder

    /// Choose Repository for CLI Reviews…: asks for a folder, shows the row for it and reads it at once.
    ///
    /// - Returns: The choice. Await it to observe the read it started.
    @discardableResult func chooseRepository() -> Task<Void, Never> {
        Task { [weak self] in
            guard let self, let chosen = await self.chooseFolder() else { return }
            let read = self.use(chosen)
            // The panel took the popover's place; it comes back with the row.
            self.onShowRequested?()
            await read?.value
        }
    }

    /// Shows the row for a folder and reads it. A folder other than the one shown starts afresh: its first read
    /// replaces a read of the earlier folder that is still running, and the status file of the earlier one goes.
    ///
    /// - Returns: The read.
    @discardableResult func use(_ chosen: URL) -> Task<Void, Never>? {
        if chosen.standardizedFileURL.path != folder?.standardizedFileURL.path {
            dropRead()
            reading = nil
            retrieved = nil
            removeStatus()
        }
        folder = chosen
        defaults?.set(chosen.path, forKey: Self.folderKey)
        return refresh()
    }

    /// Stop Showing CLI Reviews: hides the row, forgets the folder and removes the status file, which MyUsage no
    /// longer keeps up to date.
    func stopShowing() {
        dropRead()
        folder = nil
        reading = nil
        retrieved = nil
        defaults?.removeObject(forKey: Self.folderKey)
        removeStatus()
    }

    /// Lets the running read finish without changing anything.
    private func dropRead() {
        generation += 1
        task = nil
        busy = false
        lastReadEnded = nil
    }

    private func writeStatus(_ allowance: CLIAllowance, retrieved: Date) {
        guard let statusFile else { return }
        do {
            try CLIStatusFile.write(allowance, retrieved: retrieved, to: statusFile)
        } catch {
            // A file that could not be replaced would go on describing an older reading as the latest.
            removeStatus()
        }
    }

    private func removeStatus() {
        guard let statusFile else { return }
        try? FileManager.default.removeItem(at: statusFile)
    }

    /// Asks the owner for a folder in an open panel. The default of ``init(defaults:statusFile:read:chooseFolder:now:)``.
    ///
    /// MyUsage is a menu bar app, so it comes forward first: the panel would otherwise open behind the active app.
    static func chooseFolderInPanel() async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "Choose"
        panel.message = "Choose a git repository. MyUsage shows how many CodeRabbit CLI reviews are left in it."
        NSApp.activate(ignoringOtherApps: true)
        return await withCheckedContinuation { continuation in
            panel.begin { response in continuation.resume(returning: response == .OK ? panel.url : nil) }
        }
    }
}

/// The CLI reviews row of the CodeRabbit section: the folder's name, what is left of the CLI's allowance and the time
/// until it is full again, or one short line that says why there is no number.
///
/// ``PopoverView`` draws it under a divider once the owner chose a repository. It is never dimmed, because its number
/// does not depend on the web sign-in. In Liquid Glass the time until full capacity sits on a small capsule, as the
/// countdowns of the Console and Muse do; in Classic it follows the number as text.
struct CLIReviewsRow: View {
    @ObservedObject var model: CLIReviews
    let theme: PopoverAppearance.Theme

    var body: some View {
        let line = model.line
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("CLI reviews").font(.system(size: 12, weight: .semibold))
            // The folder's name gives way first when the line is long.
            Text(model.folderName).font(.caption).foregroundStyle(.secondary)
                .truncationMode(.middle).layoutPriority(-1)
            Spacer(minLength: 6)
            if line.isAllowance {
                Text(line.text).font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .foregroundStyle(line.warns ? Color.orange : Color.primary)
                if let refill = line.refill { refillLabel(refill) }
            } else {
                Text(line.text).font(.caption).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 17).padding(.vertical, 9)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(["CLI reviews", model.folderName, line.text, line.refill].compactMap { $0 }
            .filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityIdentifier("MyUsage.cliReviews")
    }

    @ViewBuilder private func refillLabel(_ text: String) -> some View {
        switch theme {
        case .classic:
            Text("· \(text)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
        case .liquidGlass:
            Text(text).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
        }
    }
}
