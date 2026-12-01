import AppKit
import SwiftUI
import XCTest
@testable import MyUsage

/// Stands in for the CodeRabbit CLI in the model's tests: answers each read with the next scripted reading, the last
/// one again once the script is used up, and records the folders it was asked about. No test runs the real CLI.
final class ScriptedCLIReads: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [CLIReviewsReading]
    private var asked: [URL] = []

    init(_ answers: [CLIReviewsReading]) { self.answers = answers }

    /// Every folder a read was asked about, oldest first.
    var folders: [URL] { lock.withLock { asked } }

    func read(_ folder: URL) async -> CLIReviewsReading {
        lock.withLock {
            asked.append(folder)
            return answers.count > 1 ? answers.removeFirst() : answers[0]
        }
    }
}

/// Stands in for a CLI whose answer the test hands over by hand, so that a test can act while a read runs.
final class HeldCLIReads: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<CLIReviewsReading, Never>] = []

    /// The number of reads that wait for ``answer(_:)``.
    var pendingCount: Int { lock.withLock { waiting.count } }

    func read(_ folder: URL) async -> CLIReviewsReading {
        await withCheckedContinuation { continuation in lock.withLock { waiting.append(continuation) } }
    }

    /// Answers the oldest waiting read.
    func answer(_ reading: CLIReviewsReading) {
        let continuation = lock.withLock { waiting.removeFirst() }
        continuation.resume(returning: reading)
    }
}

/// The CLI reviews row of the CodeRabbit section, the status file agents read, and the CLI's answers behind both
/// (issue #2). The answers are the lines CLI 0.9.7 printed on 2026-12-01, kept as fixtures.
@MainActor final class CLIReviewsTests: XCTestCase {
    /// The allowance of the fixture taken inside a repository.
    private let threeOfThree = CLIAllowance(repository: "ryota-murakami/my-usage", limit: 3, remaining: 3,
                                            fullCapacityInMs: 0, rollingWindowMs: 3_600_000)

    /// A folder of its own for one test, removed at teardown.
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MyUsageCLITests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// Writes a stand-in for the CLI: a shell script with this body, which the test runs in its place.
    private func fakeCLI(_ body: String, in folder: URL) throws -> URL {
        let script = folder.appendingPathComponent("coderabbit")
        try ("#!/bin/sh\n" + body + "\n").write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    /// The path of a folder with every symbolic link resolved, as a program started in it reports it.
    private func physicalPath(_ url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else { return url.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: The CLI's answer

    // Value: protects=the row shows the CLI's allowance from the answer it gives inside a repository;
    //   fails_when=a field is read under another name or the answer is judged unreadable; why_new=the CLI row is
    //   new; seam=the CLI's standard output; no_claim=what a later CLI version prints
    func testTheCLIsAnswerInsideARepositoryReadsAsThreeOfThreeReviewsLeft() throws {
        // Arrange
        let output = try fixtureData("cli_usage_in_repository")

        // Act
        let reading = CodeRabbitCLI.reading(from: output)

        // Assert
        XCTAssertEqual(reading, .allowance(CLIAllowance(repository: "ryota-murakami/my-usage", limit: 3, remaining: 3,
                                                        fullCapacityInMs: 0, rollingWindowMs: 3_600_000)))
    }

    // Value: protects=outside a repository the row says so instead of showing a number; fails_when=the unavailable
    //   state is read as an allowance or loses its reason; why_new=the CLI row is new; seam=the CLI's standard
    //   output; no_claim=other reasons the CLI may give
    func testOutsideAGitRepositoryTheCLIsAnswerReadsAsUnavailableWithItsReason() throws {
        // Arrange
        let output = try fixtureData("cli_usage_outside_repository")

        // Act
        let reading = CodeRabbitCLI.reading(from: output)

        // Assert
        XCTAssertEqual(reading, .unavailable(reason: "not_git_repository"))
    }

    // Value: protects=the row never shows a number the CLI did not give; fails_when=a missing, negative or textual
    //   count, or more left than the limit, is shown or read as zero; why_new=the CLI row is new; seam=the CLI's
    //   standard output; no_claim=fields the row does not show
    func testAnAvailableAnswerWithoutUsableNumbersIsUnreadable() {
        // Arrange
        let answers = [
            #"{"includedReviews":{"state":"available","limit":3}}"#,
            #"{"includedReviews":{"state":"available","limit":3,"remaining":"3"}}"#,
            #"{"includedReviews":{"state":"available","limit":3,"remaining":-1}}"#,
            #"{"includedReviews":{"state":"available","limit":3,"remaining":4}}"#,
            #"{"includedReviews":{"state":"available","limit":true,"remaining":1}}"#,
            #"{"includedReviews":{"state":"available","limit":3,"remaining":1.5}}"#
        ]

        // Act
        let readings = answers.map { CodeRabbitCLI.reading(from: Data($0.utf8)) }

        // Assert
        XCTAssertEqual(readings, [.unreadable, .unreadable, .unreadable, .unreadable, .unreadable, .unreadable])
    }

    // Value: protects=a CLI that answers in a shape this version does not know shows the unreadable line, not a
    //   guess; fails_when=an unknown state, an answer without includedReviews, or text that is not JSON is read as
    //   something else; why_new=the CLI row is new; seam=the CLI's standard output; no_claim=what a later state means
    func testAnAnswerOfAnUnknownShapeIsUnreadable() {
        // Arrange
        let answers = [
            #"{"includedReviews":{"state":"exhausted","limit":3,"remaining":0}}"#,
            #"{"type":"status","phase":"usage","status":"partial"}"#,
            #"{"includedReviews":null}"#,
            "Please sign in to CodeRabbit first.",
            ""
        ]

        // Act
        let readings = answers.map { CodeRabbitCLI.reading(from: Data($0.utf8)) }

        // Assert
        XCTAssertEqual(readings, [.unreadable, .unreadable, .unreadable, .unreadable, .unreadable])
    }

    // Value: protects=a notice the CLI prints before its answer does not hide the allowance; fails_when=only the
    //   first line is read; why_new=the CLI row is new; seam=the CLI's standard output; no_claim=notices after it
    func testANoticeBeforeTheAnswerIsPassedOver() throws {
        // Arrange
        let output = Data("A newer version of the CLI is available.\n".utf8) + (try fixtureData("cli_usage_in_repository"))

        // Act
        let reading = CodeRabbitCLI.reading(from: output)

        // Assert
        XCTAssertEqual(reading, .allowance(threeOfThree))
    }

    // Value: protects=a fact the row shows and prints is never text of the CLI's own choosing; fails_when=a reason
    //   that is not a code reaches the row; why_new=the CLI row is new; seam=the CLI's standard output;
    //   no_claim=which codes exist
    func testAnUnavailableReasonThatIsNotACodeIsLeftOut() {
        // Arrange
        let output = Data(#"{"includedReviews":{"state":"unavailable","reason":"Sign in at https://example.invalid now"}}"#.utf8)

        // Act
        let reading = CodeRabbitCLI.reading(from: output)

        // Assert
        XCTAssertEqual(reading, .unavailable(reason: nil))
    }

    // Value: protects=an answer the CLI printed counts even when it ended with an error status; fails_when=a
    //   non-zero status hides a usable answer; why_new=the CLI row is new; seam=Run; no_claim=which status the
    //   CLI uses for a partial answer
    func testAnAnswerCountsWhateverTheExitStatus() throws {
        // Arrange
        let run = CodeRabbitCLI.Run.finished(status: 1, output: try fixtureData("cli_usage_in_repository"))

        // Act
        let reading = CodeRabbitCLI.reading(of: run)

        // Assert
        XCTAssertEqual(reading, .allowance(threeOfThree))
    }

    // Value: protects=a CLI that fails says so in the row instead of claiming that its answer changed;
    //   fails_when=an error without an answer reads as unreadable, or a run that timed out or could not start as
    //   anything but its own line; why_new=the CLI row is new; seam=Run; no_claim=the CLI's own messages
    func testACLIThatEndsWithAnErrorAndNoAnswerFailed() {
        // Arrange
        let runs: [CodeRabbitCLI.Run] = [.finished(status: 1, output: Data("error: not signed in\n".utf8)),
                                         .couldNotStart, .timedOut, .finished(status: 0, output: Data())]

        // Act
        let readings = runs.map(CodeRabbitCLI.reading(of:))

        // Assert
        XCTAssertEqual(readings, [.failed, .failed, .timedOut, .unreadable])
    }

    // MARK: Finding and running the CLI

    // Value: protects=MyUsage finds the CLI where Homebrew and its installer put it, without a shell's PATH;
    //   fails_when=a folder is left out or the order changes; why_new=the CLI row is new; seam=isExecutable;
    //   no_claim=a CLI installed elsewhere
    func testTheCLIIsFoundInHomebrewFirstThenUsrLocalThenTheInstallersFolder() {
        // Arrange
        let home = URL(fileURLWithPath: "/Users/fake-owner")
        let everywhere: Set<String> = ["/opt/homebrew/bin/coderabbit", "/usr/local/bin/coderabbit",
                                       "/Users/fake-owner/.local/bin/coderabbit"]
        let notInHomebrew = everywhere.subtracting(["/opt/homebrew/bin/coderabbit"])
        let onlyTheInstaller: Set<String> = ["/Users/fake-owner/.local/bin/coderabbit"]

        // Act
        let found = [everywhere, notInHomebrew, onlyTheInstaller].map { installed in
            CodeRabbitCLI.locate(home: home, isExecutable: { installed.contains($0) })?.path
        }

        // Assert
        XCTAssertEqual(found, ["/opt/homebrew/bin/coderabbit", "/usr/local/bin/coderabbit",
                               "/Users/fake-owner/.local/bin/coderabbit"])
    }

    // Value: protects=a Mac without the CLI gets the not-found line, not an attempt to run something else;
    //   fails_when=a program of another name or folder is taken; why_new=the CLI row is new; seam=isExecutable;
    //   no_claim=a CLI installed elsewhere
    func testWithoutTheCLIInAnyOfTheFoldersNoneIsFound() {
        // Arrange
        let home = URL(fileURLWithPath: "/Users/fake-owner")
        let unrelated: Set<String> = ["/opt/homebrew/bin/coderabbit-other", "/usr/bin/coderabbit"]

        // Act
        let found = CodeRabbitCLI.locate(home: home, isExecutable: { unrelated.contains($0) })

        // Assert
        XCTAssertNil(found)
    }

    // Value: protects=the CLI finds git and its own folder from an app opened in the Finder, whose PATH is short;
    //   fails_when=the PATH misses a folder, or the rest of the environment is dropped; why_new=the CLI row is new;
    //   seam=the base environment; no_claim=other variables the CLI may read
    func testTheCLIGetsAPathThatReachesItsFoldersAndTheSystemsTools() {
        // Arrange
        let base = ["PATH": "/usr/bin:/bin", "HOME": "/Users/fake-owner", "LANG": "en_US.UTF-8"]

        // Act
        let environment = CodeRabbitCLI.environment(home: URL(fileURLWithPath: "/Users/fake-owner"), base: base)

        // Assert
        XCTAssertEqual(environment, [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/Users/fake-owner/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": "/Users/fake-owner", "LANG": "en_US.UTF-8"
        ])
    }

    // Value: protects=the CLI runs in the folder the owner chose, as `usage --agent` in two arguments, and its
    //   standard error stays out of the answer; fails_when=the working directory, the arguments or the streams
    //   change; why_new=the CLI row is new; seam=a stand-in script in place of the CLI; no_claim=the real CLI
    func testTheCLIRunsInTheChosenFolderWithUsageAgent() async throws {
        // Arrange
        let bin = try temporaryFolder()
        let repository = try temporaryFolder()
        let cli = try fakeCLI(#"echo "a warning on standard error" >&2; /bin/pwd -P; echo "$#"; printf '%s\n' "$@""#, in: bin)

        // Act
        let run = await CodeRabbitCLI.run(cli, in: repository, environment: ["PATH": "/usr/bin:/bin"], timeout: 10)

        // Assert
        XCTAssertEqual(run, .finished(status: 0,
                                      output: Data("\(physicalPath(repository))\n2\nusage\n--agent\n".utf8)))
    }

    // Value: protects=a CLI that hangs cannot keep the row reading forever; fails_when=the time limit is not
    //   applied or the run waits for the program anyway; why_new=the CLI row is new; seam=a stand-in script that
    //   sleeps; no_claim=a program that also ignores SIGKILL
    func testACLIThatDoesNotAnswerIsStoppedAtTheTimeLimit() async throws {
        // Arrange
        let cli = try fakeCLI("exec /bin/sleep 30", in: try temporaryFolder())
        let repository = try temporaryFolder()
        let started = Date()

        // Act
        let run = await CodeRabbitCLI.run(cli, in: repository, environment: [:], timeout: 0.5)

        // Assert
        XCTAssertEqual(run, .timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    // Value: protects=a CLI that cannot be started is reported, not waited for; fails_when=the start's error is
    //   lost and the run hangs or crashes; why_new=the CLI row is new; seam=a path that holds no program;
    //   no_claim=why it could not start
    func testACLIThatCannotStartIsReportedAsSuch() async throws {
        // Arrange
        let missing = try temporaryFolder().appendingPathComponent("coderabbit")
        let repository = try temporaryFolder()

        // Act
        let run = await CodeRabbitCLI.run(missing, in: repository, environment: [:], timeout: 5)

        // Assert
        XCTAssertEqual(run, .couldNotStart)
    }

    // MARK: The row's words

    // Value: protects=the row reads "3 of 3 left" for the CLI's answer inside a repository; fails_when=the wording
    //   or the numbers' order changes, or a full window gets a countdown; why_new=the CLI row is new; seam=none;
    //   no_claim=how the row is drawn
    func testTheRowReadsThreeOfThreeLeftForTheCLIsAnswerInsideARepository() throws {
        // Arrange
        let reading = CodeRabbitCLI.reading(from: try fixtureData("cli_usage_in_repository"))
        let moment = Date(timeIntervalSince1970: 1_796_000_000)

        // Act
        let line = CLIReviews.line(for: reading, retrieved: moment, now: moment)

        // Assert
        XCTAssertEqual(line, CLIReviewsLine(text: "3 of 3 left", refill: nil, isAllowance: true, warns: false))
    }

    // Value: protects=the row says how long until the CLI's window is full again, counted from the reading;
    //   fails_when=the countdown ignores the time that passed since the read, or shows one for a past end;
    //   why_new=the CLI row is new; seam=the clock; no_claim=when the CLI frees the next single review
    func testTheRowNamesTheTimeUntilFullCapacityWhileTheWindowRefills() {
        // Arrange
        let retrieved = Date(timeIntervalSince1970: 1_796_000_000)
        let reading = CLIReviewsReading.allowance(CLIAllowance(repository: "fake-owner/fake-repository", limit: 3,
                                                                remaining: 1, fullCapacityInMs: 2_520_000,
                                                                rollingWindowMs: 3_600_000))

        // Act
        let atTheRead = CLIReviews.line(for: reading, retrieved: retrieved, now: retrieved)
        let tenMinutesLater = CLIReviews.line(for: reading, retrieved: retrieved, now: retrieved.addingTimeInterval(600))
        let anHourLater = CLIReviews.line(for: reading, retrieved: retrieved, now: retrieved.addingTimeInterval(3_600))

        // Assert
        XCTAssertEqual(atTheRead.text, "1 of 3 left")
        XCTAssertEqual([atTheRead.refill, tenMinutesLater.refill, anHourLater.refill], ["full in 42m", "full in 32m", nil])
    }

    // Value: protects=an owner whose CLI has no review left sees it at a glance; fails_when=zero left is drawn like
    //   any other number; why_new=the CLI row is new; seam=none; no_claim=the colour itself
    func testTheRowWarnsWhenNoCLIReviewIsLeft() {
        // Arrange
        let retrieved = Date(timeIntervalSince1970: 1_796_000_000)
        let reading = CLIReviewsReading.allowance(CLIAllowance(repository: nil, limit: 3, remaining: 0,
                                                                fullCapacityInMs: 90_000, rollingWindowMs: nil))

        // Act
        let line = CLIReviews.line(for: reading, retrieved: retrieved, now: retrieved)

        // Assert
        XCTAssertEqual(line, CLIReviewsLine(text: "0 of 3 left", refill: "full in 2m", isAllowance: true, warns: true))
    }

    // Value: protects=a folder outside git shows one short line in the row, not an error for the section;
    //   fails_when=the line reads otherwise or is drawn as a number; why_new=the CLI row is new; seam=none;
    //   no_claim=how the row is drawn
    func testOutsideAGitRepositoryTheRowSaysSoInOneShortLine() throws {
        // Arrange
        let reading = CodeRabbitCLI.reading(from: try fixtureData("cli_usage_outside_repository"))

        // Act
        let line = CLIReviews.line(for: reading, retrieved: nil, now: Date(timeIntervalSince1970: 1_796_000_000))

        // Assert
        XCTAssertEqual(line, CLIReviewsLine(text: "Not a git repository", refill: nil, isAllowance: false, warns: false))
    }

    // Value: protects=each way a read can fail has its own short line, so the owner knows what to fix;
    //   fails_when=a line changes or two causes read alike; why_new=the CLI row is new; seam=none;
    //   no_claim=how the row is drawn
    func testEachReadThatGotNoNumberHasItsOwnShortLine() {
        // Arrange
        let readings: [CLIReviewsReading?] = [nil, .notInstalled, .folderMissing, .timedOut, .failed, .unreadable,
                                              .unavailable(reason: "lookup_failed"), .unavailable(reason: nil)]

        // Act
        let lines = readings.map { CLIReviews.line(for: $0, retrieved: nil, now: Date(timeIntervalSince1970: 0)).text }

        // Assert
        XCTAssertEqual(lines, ["Reading…", "CodeRabbit CLI not found", "Folder not found", "No answer within 20 s",
                               "Couldn’t run the CLI", "Couldn’t read the CLI’s answer", "Unavailable (lookup_failed)",
                               "Unavailable"])
    }

    // MARK: The model

    // Value: protects=the default popover stays as the owner kept it: no row and no CLI run until a repository is
    //   chosen; fails_when=the CLI runs or the row shows without a choice; why_new=the CLI row is new;
    //   seam=the read; no_claim=the drawn popover (testTheDefaultPopoverHasNoCLIRowAndAChosenRepositoryAddsOne)
    func testNothingRunsUntilTheOwnerChoosesARepository() async {
        // Arrange
        let cli = ScriptedCLIReads([.allowance(threeOfThree)])
        let model = CLIReviews(defaults: isolatedDefaults(), statusFile: nil, read: cli.read, chooseFolder: { nil })

        // Act
        model.willOpen()
        await model.refresh()?.value

        // Assert
        XCTAssertNil(model.folder)
        XCTAssertNil(model.reading)
        XCTAssertEqual(cli.folders, [])
    }

    // Value: protects=choosing a repository reads it at once and brings the popover back with the row;
    //   fails_when=the choice is not read, another folder is read, or the popover stays closed; why_new=the menu
    //   item is new; seam=chooseFolder and the read; no_claim=the open panel itself
    func testChoosingARepositoryReadsItAtOnceAndShowsThePopoverAgain() async throws {
        // Arrange
        let repository = try temporaryFolder()
        let cli = ScriptedCLIReads([.allowance(threeOfThree)])
        let model = CLIReviews(defaults: isolatedDefaults(), statusFile: nil, read: cli.read,
                               chooseFolder: { repository })
        var shown = 0
        model.onShowRequested = { shown += 1 }

        // Act
        await model.chooseRepository().value

        // Assert
        XCTAssertEqual(model.folder, repository)
        XCTAssertEqual(cli.folders, [repository])
        XCTAssertEqual(model.reading, .allowance(threeOfThree))
        XCTAssertEqual(shown, 1)
    }

    // Value: protects=a cancelled folder panel changes nothing; fails_when=a cancel clears or replaces the chosen
    //   repository; why_new=the menu item is new; seam=chooseFolder; no_claim=the open panel itself
    func testCancellingTheFolderPanelKeepsTheChosenRepository() async throws {
        // Arrange
        let repository = try temporaryFolder()
        let cli = ScriptedCLIReads([.allowance(threeOfThree)])
        var answer: URL? = repository
        let model = CLIReviews(defaults: isolatedDefaults(), statusFile: nil, read: cli.read, chooseFolder: { answer })
        await model.chooseRepository().value
        answer = nil

        // Act
        await model.chooseRepository().value

        // Assert
        XCTAssertEqual(model.folder, repository)
        XCTAssertEqual(cli.folders, [repository])
    }

    // Value: protects=the chosen repository is still shown after MyUsage relaunches; fails_when=the choice is not
    //   saved or is read back under another key; why_new=the menu item is new; seam=the preferences;
    //   no_claim=a folder that moved since
    func testTheChosenRepositoryIsStillShownAfterARelaunch() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let repository = try temporaryFolder()
        let cli = ScriptedCLIReads([.allowance(threeOfThree)])
        let chosen = CLIReviews(defaults: defaults, statusFile: nil, read: cli.read, chooseFolder: { repository })
        await chosen.chooseRepository().value

        // Act
        let relaunched = CLIReviews(defaults: defaults, statusFile: nil, read: cli.read, chooseFolder: { nil })

        // Assert
        XCTAssertEqual(relaunched.folder?.path, repository.path)
        XCTAssertEqual(defaults.string(forKey: CLIReviews.folderKey), repository.path)
    }

    // Value: protects=Stop Showing CLI Reviews hides the row for good and stops the reads; fails_when=the row or
    //   the folder comes back after a relaunch, or a refresh still runs the CLI; why_new=the menu item is new;
    //   seam=the preferences and the read; no_claim=the drawn menu
    func testStopShowingHidesTheRowAndForgetsTheRepository() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let repository = try temporaryFolder()
        let cli = ScriptedCLIReads([.allowance(threeOfThree)])
        let model = CLIReviews(defaults: defaults, statusFile: nil, read: cli.read, chooseFolder: { repository })
        await model.chooseRepository().value

        // Act
        model.stopShowing()
        let refreshed = model.refresh()
        let relaunched = CLIReviews(defaults: defaults, statusFile: nil, read: cli.read, chooseFolder: { nil })

        // Assert
        XCTAssertNil(model.folder)
        XCTAssertNil(model.reading)
        XCTAssertNil(refreshed)
        XCTAssertNil(relaunched.folder)
        XCTAssertEqual(cli.folders, [repository])
    }

    // Value: protects=opening the popover reads the CLI again only once the reading is a minute old, as the other
    //   sections do; fails_when=every visit runs the CLI, or a stale reading is never read again; why_new=the CLI
    //   row is new; seam=the clock and the read; no_claim=the 30-minute schedule (NSBackgroundActivityScheduler)
    func testOpeningThePopoverReadsAgainOnlyOnceTheReadingIsAMinuteOld() async throws {
        // Arrange
        let repository = try temporaryFolder()
        let clock = ManualClock()
        let cli = ScriptedCLIReads([.allowance(threeOfThree)])
        let model = CLIReviews(defaults: isolatedDefaults(), statusFile: nil, read: cli.read,
                               chooseFolder: { repository }, now: { clock.now })
        await model.chooseRepository().value

        // Act: a read starts at once and marks the row busy, so `busy` tells whether a visit started one.
        clock.advance(30)
        model.willOpen()
        let readAfterHalfAMinute = model.busy
        clock.advance(31)
        model.willOpen()
        let readAfterAMinute = model.busy
        await settle { cli.folders.count == 2 && !model.busy }

        // Assert
        XCTAssertFalse(readAfterHalfAMinute)
        XCTAssertTrue(readAfterAMinute)
        XCTAssertEqual(cli.folders, [repository, repository])
    }

    // Value: protects=a failed read says what happened and does not keep showing the earlier number as current;
    //   fails_when=the row keeps the old allowance after the CLI stopped answering; why_new=the CLI row is new;
    //   seam=the read; no_claim=the status file (testAReadThatGotNoNumberKeepsTheLastStatusFile)
    func testAReadThatGotNoNumberShowsItsLineInsteadOfTheEarlierNumber() async throws {
        // Arrange
        let repository = try temporaryFolder()
        let cli = ScriptedCLIReads([.allowance(threeOfThree), .timedOut])
        let model = CLIReviews(defaults: isolatedDefaults(), statusFile: nil, read: cli.read,
                               chooseFolder: { repository })
        await model.chooseRepository().value

        // Act
        await model.refresh()?.value

        // Assert
        XCTAssertEqual(model.line.text, "No answer within 20 s")
        XCTAssertFalse(model.line.isAllowance)
    }

    // Value: protects=Refresh can be pressed when the CLI row is the only thing the popover reads, and not twice
    //   while the CLI runs; fails_when=a CLI-only owner cannot refresh; why_new=the CLI row is new; seam=none;
    //   no_claim=the drawn button
    func testRefreshIsOfferedWhenOnlyTheCLIRowIsShown() {
        // Arrange
        let nothingElse: [(connected: Bool, busy: Bool)] = []

        // Act
        let enabled = [
            PopoverView.refreshEnabled(codeRabbit: (enrolled: false, busy: false), providers: nothingElse,
                                       cliReviews: (chosen: true, busy: false)),
            PopoverView.refreshEnabled(codeRabbit: (enrolled: false, busy: false), providers: nothingElse,
                                       cliReviews: (chosen: true, busy: true)),
            PopoverView.refreshEnabled(codeRabbit: (enrolled: false, busy: false), providers: nothingElse,
                                       cliReviews: (chosen: false, busy: false))
        ]

        // Assert
        XCTAssertEqual(enabled, [true, false, false])
    }

    // MARK: The status file

    // Value: protects=agents find the allowance in the documented file after each read that got it, with every
    //   documented field; fails_when=a field is renamed, missing or of another form, or the file is not written;
    //   why_new=the status file is new; seam=the status file's path; no_claim=the real Application Support folder
    func testAReadThatGotTheAllowanceWritesTheStatusFile() async throws {
        // Arrange
        let repository = try temporaryFolder()
        let file = try temporaryFolder().appendingPathComponent("MyUsage/coderabbit-cli-usage.json")
        let cli = ScriptedCLIReads([.allowance(threeOfThree)])
        let model = CLIReviews(defaults: isolatedDefaults(), statusFile: file, read: cli.read,
                               chooseFolder: { repository }, now: { Date(timeIntervalSince1970: 1_796_000_000) })

        // Act
        await model.chooseRepository().value

        // Assert
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), """
            {
              "fullCapacityInMs" : 0,
              "limit" : 3,
              "remaining" : 3,
              "repository" : "ryota-murakami/my-usage",
              "retrieved" : "2026-11-30T00:53:20Z",
              "rollingWindowMs" : 3600000
            }
            """)
    }

    // Value: protects=a field the CLI did not give is null in the status file, so its readers can rely on every key;
    //   fails_when=the key is left out; why_new=the status file is new; seam=none; no_claim=the CLI's fields
    func testAFieldTheCLIDidNotGiveIsNullInTheStatusFile() throws {
        // Arrange
        let allowance = CLIAllowance(repository: nil, limit: 3, remaining: 0, fullCapacityInMs: nil, rollingWindowMs: nil)

        // Act
        let data = try CLIStatusFile.data(of: allowance, retrieved: Date(timeIntervalSince1970: 1_796_000_000))

        // Assert
        XCTAssertEqual(String(decoding: data, as: UTF8.self), """
            {
              "fullCapacityInMs" : null,
              "limit" : 3,
              "remaining" : 0,
              "repository" : null,
              "retrieved" : "2026-11-30T00:53:20Z",
              "rollingWindowMs" : null
            }
            """)
    }

    // Value: protects=the status file keeps the last allowance while the CLI does not answer, with its own date;
    //   fails_when=a failed read empties, removes or rewrites the file; why_new=the status file is new; seam=the
    //   status file's path; no_claim=the real Application Support folder
    func testAReadThatGotNoNumberKeepsTheLastStatusFile() async throws {
        // Arrange
        let repository = try temporaryFolder()
        let file = try temporaryFolder().appendingPathComponent("coderabbit-cli-usage.json")
        let clock = ManualClock()
        let cli = ScriptedCLIReads([.allowance(threeOfThree), .notInstalled])
        let model = CLIReviews(defaults: isolatedDefaults(), statusFile: file, read: cli.read,
                               chooseFolder: { repository }, now: { clock.now })
        await model.chooseRepository().value
        let afterTheAllowance = try Data(contentsOf: file)

        // Act
        clock.advance(120)
        await model.refresh()?.value

        // Assert
        XCTAssertEqual(try Data(contentsOf: file), afterTheAllowance)
        XCTAssertEqual(model.reading, .notInstalled)
    }

    // Value: protects=no status file stays behind that MyUsage no longer keeps up to date; fails_when=Stop Showing
    //   leaves the file; why_new=the status file is new; seam=the status file's path; no_claim=the real folder
    func testStopShowingRemovesTheStatusFile() async throws {
        // Arrange
        let repository = try temporaryFolder()
        let file = try temporaryFolder().appendingPathComponent("coderabbit-cli-usage.json")
        let cli = ScriptedCLIReads([.allowance(threeOfThree)])
        let model = CLIReviews(defaults: isolatedDefaults(), statusFile: file, read: cli.read,
                               chooseFolder: { repository })
        await model.chooseRepository().value

        // Act
        model.stopShowing()

        // Assert
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    // Value: protects=after a switch to another repository neither the row nor the status file describes the
    //   earlier one, also when its read ends late; fails_when=the earlier folder's answer lands after the switch,
    //   or its file stays; why_new=the menu item is new; seam=a read the test answers by hand; no_claim=the real CLI
    func testChoosingAnotherRepositoryDropsTheEarlierOnesReadAndStatusFile() async throws {
        // Arrange
        let first = try temporaryFolder()
        let second = try temporaryFolder()
        let file = try temporaryFolder().appendingPathComponent("coderabbit-cli-usage.json")
        let cli = HeldCLIReads()
        let model = CLIReviews(defaults: isolatedDefaults(), statusFile: file, read: cli.read, chooseFolder: { nil })
        let firstRead = model.use(first)
        await settle { cli.pendingCount == 1 }
        cli.answer(.allowance(threeOfThree))
        await firstRead?.value
        let earlierRead = model.refresh()
        await settle { cli.pendingCount == 1 }

        // Act
        let secondRead = model.use(second)
        await settle { cli.pendingCount == 2 }
        cli.answer(.allowance(threeOfThree))
        await earlierRead?.value
        let fileAfterTheLateAnswer = FileManager.default.fileExists(atPath: file.path)
        cli.answer(.unavailable(reason: "not_git_repository"))
        await secondRead?.value

        // Assert
        XCTAssertFalse(fileAfterTheLateAnswer)
        XCTAssertEqual(model.folder, second)
        XCTAssertEqual(model.reading, .unavailable(reason: "not_git_repository"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: The drawn row

    // Value: protects=the default popover is as the owner kept it, and a chosen repository adds one row to the
    //   CodeRabbit section in both themes; fails_when=the row shows without a choice, or not at all with one;
    //   why_new=the CLI row is new; seam=none; no_claim=what the row looks like (MYUSAGE_SNAPSHOT_DIR images)
    func testTheDefaultPopoverHasNoCLIRowAndAChosenRepositoryAddsOne() async throws {
        // Arrange
        _ = NSApplication.shared
        let defaults = isolatedDefaults()
        let codeRabbit = UsageModel(session: ControlledSession(), defaults: defaults,
                                    now: { Date(timeIntervalSince1970: 1_796_000_000) },
                                    cacheFailureDirectory: testCacheDirectory(for: defaults),
                                    openInChrome: { _ in .opened }, version: "9.9.9", recordDiagnostic: { _ in })
        let repository = try temporaryFolder()
        let cli = ScriptedCLIReads([.allowance(threeOfThree)])
        let chosen = CLIReviews(defaults: isolatedDefaults(), statusFile: nil, read: cli.read,
                                chooseFolder: { repository })
        await chosen.chooseRepository().value
        let unchosen = CLIReviews(defaults: isolatedDefaults(), statusFile: nil, read: cli.read, chooseFolder: { nil })
        func height(_ cliReviews: CLIReviews?, _ theme: PopoverAppearance.Theme) -> CGFloat {
            let appearance = PopoverAppearance(defaults: nil)
            appearance.theme = theme
            let view = PopoverView(model: codeRabbit, hub: ProviderHub(), appearance: appearance, cliReviews: cliReviews)
            return NSHostingView(rootView: view).fittingSize.height
        }

        // Act
        let heights = [PopoverAppearance.Theme.liquidGlass, .classic].map { theme in
            (without: height(nil, theme), unchosen: height(unchosen, theme), chosen: height(chosen, theme))
        }

        // Assert: one row of 12 pt text with its padding and divider.
        for (theme, measured) in zip(["Liquid Glass", "Classic"], heights) {
            XCTAssertEqual(measured.unchosen, measured.without, "\(theme): the default popover changed")
            XCTAssertGreaterThanOrEqual(measured.chosen - measured.without, 25, "\(theme): no row was added")
            XCTAssertLessThanOrEqual(measured.chosen - measured.without, 40, "\(theme): more than one row was added")
        }
    }
}
