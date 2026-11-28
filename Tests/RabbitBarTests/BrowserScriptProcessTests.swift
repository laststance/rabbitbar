import Darwin
import XCTest
@testable import RabbitBar

final class BrowserScriptProcessTests: XCTestCase {
    func testDeadlineReturnsToRabbitBarWhileItsWorkerIsStillQueued() async {
        // Arrange
        let queue = DispatchQueue(label: "RabbitBarTests.paused-deadline")
        let queued = expectation(description: "Worker submitted")
        let returned = expectation(description: "Caller returned before the worker could start")
        queue.suspend()
        let read = Task {
            defer { returned.fulfill() }
            return try await BrowserScriptProcess.run(executable: URL(fileURLWithPath: "/bin/sleep"),
                                                      arguments: ["30"], timeout: 0.1) { work in
                queue.async(execute: work)
                queued.fulfill()
            }
        }

        // Act
        await fulfillment(of: [queued, returned], timeout: 1, enforceOrder: true)
        queue.resume()
        let result = await read.result

        // Assert
        XCTAssertThrowsError(try result.get()) { error in
            guard case BrowserScriptProcess.Failure.timedOut = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testCancellationReturnsToRabbitBarWhileItsWorkerIsStillQueued() async {
        // Arrange
        let queue = DispatchQueue(label: "RabbitBarTests.paused-cancellation")
        let queued = expectation(description: "Worker submitted")
        let returned = expectation(description: "Caller returned before the worker could start")
        queue.suspend()
        let read = Task {
            defer { returned.fulfill() }
            return try await BrowserScriptProcess.run(executable: URL(fileURLWithPath: "/bin/sleep"),
                                                      arguments: ["30"]) { work in
                queue.async(execute: work)
                queued.fulfill()
            }
        }
        await fulfillment(of: [queued], timeout: 1)

        // Act
        read.cancel()
        await fulfillment(of: [returned], timeout: 1)
        queue.resume()
        let result = await read.result

        // Assert
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
    }

    func testAReadCancelledWhileQueuedNeverAttemptsToLaunchChromeAutomation() throws {
        // Arrange
        let cancelled = Pipe()
        try cancelled.fileHandleForWriting.close()
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        // Any attempted spawn of this missing executable would report Failure.failed.
        let executable = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        // Act
        let result = Result { try BrowserScriptProcess.collect(executable, [], deadline: deadline, cancellation: cancelled) }

        // Assert
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "Unexpected error: \($0)") }
    }

    func testAReadThatExpiresInTheQueueNeverAttemptsToLaunchChromeAutomation() {
        // Arrange
        let deadline = ProcessInfo.processInfo.systemUptime - 1
        let executable = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        // Act
        let result = Result { try BrowserScriptProcess.collect(executable, [], deadline: deadline, cancellation: Pipe()) }

        // Assert
        XCTAssertThrowsError(try result.get()) { error in
            guard case BrowserScriptProcess.Failure.timedOut = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    // /gstack-ship coverage audit
    // Value: protects=large supported browser readings are delivered intact and runaway output is rejected;
    // fails_when=the helper silently truncates a reading or accepts a multi-megabyte runaway response;
    // why_new=the existing tests cover larger-than-pipe output and child exit errors but never exceed the output limit;
    // seam=none; no_claim=the child generates bytes locally instead of automating a browser.
    func testBrowserHelperDeliversLargeReadingsIntactAndRejectsRunawayOutput() async throws {
        // Arrange
        let executable = URL(fileURLWithPath: "/usr/bin/head")

        // Act
        let data = try await BrowserScriptProcess.run(executable: executable, arguments: ["-c", "262144", "/dev/zero"])
        let runaway = Task {
            try await BrowserScriptProcess.run(executable: executable, arguments: ["-c", "8388608", "/dev/zero"])
        }
        let oversized = await runaway.result

        // Assert
        XCTAssertEqual(data, Data(repeating: 0, count: 262_144))
        XCTAssertThrowsError(try oversized.get()) { error in
            guard case BrowserScriptProcess.Failure.failed = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testTimeoutEndsAnUnresponsiveHelperBeforeItsNaturalExit() async throws {
        // Arrange
        let start = ContinuousClock.now

        // Act
        do {
            _ = try await BrowserScriptProcess.run(executable: URL(fileURLWithPath: "/bin/sleep"),
                                                    arguments: ["30"], timeout: 0.15)
            XCTFail("An unresponsive helper must stop the pending refresh")
        } catch BrowserScriptProcess.Failure.timedOut {
            // Assert
            XCTAssertLessThan(start.duration(to: .now), .seconds(5))
        }
    }

    func testTimeoutKillsAndReapsTheStartedHelper() async throws {
        // Arrange a helper that records its PID, then outlives a deadline long enough for any queued launch to start.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pidFile = folder.appendingPathComponent("pid")

        // Act
        do {
            // exec keeps sleep in the same process as the shell that wrote its PID.
            _ = try await BrowserScriptProcess.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                                    arguments: ["-c", #"printf %s "$$" > "$1"; exec /bin/sleep 30"#,
                                                                "fixture", pidFile.path], timeout: 3)
            XCTFail("An unresponsive helper must stop the pending refresh")
        } catch BrowserScriptProcess.Failure.timedOut { }

        // Assert
        let pid = try XCTUnwrap((try? String(contentsOf: pidFile, encoding: .utf8)).flatMap(pid_t.init))
        let reapDeadline = ContinuousClock.now + .seconds(5)
        while kill(pid, 0) == 0 && ContinuousClock.now < reapDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let presence = kill(pid, 0)
        let lastError = errno
        XCTAssertEqual(presence, -1)
        XCTAssertEqual(lastError, ESRCH)
    }

    func testCancellingAnActiveReadKillsAndReapsTheStartedHelper() async throws {
        // Arrange
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pidFile = folder.appendingPathComponent("pid")
        let task = Task {
            // exec keeps sleep in the same process as the shell that wrote its PID.
            try await BrowserScriptProcess.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                                arguments: ["-c", #"printf %s "$$" > "$1"; exec /bin/sleep 30"#,
                                                            "fixture", pidFile.path])
        }
        defer { task.cancel() }
        let startupDeadline = ContinuousClock.now + .seconds(5)
        var observedPID: pid_t?
        while observedPID == nil && ContinuousClock.now < startupDeadline {
            observedPID = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap(pid_t.init)
            if observedPID == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let pid = try XCTUnwrap(observedPID)

        // Act
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelling a refresh must cancel the running browser helper")
        } catch is CancellationError { }

        // Assert
        let reapDeadline = ContinuousClock.now + .seconds(5)
        while kill(pid, 0) == 0 && ContinuousClock.now < reapDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let presence = kill(pid, 0)
        let lastError = errno
        XCTAssertEqual(presence, -1)
        XCTAssertEqual(lastError, ESRCH)
    }

    func testFailedHelperCannotPublishPartialOutputAsAReading() async throws {
        // Arrange
        let shell = URL(fileURLWithPath: "/bin/sh")

        // Act
        do {
            _ = try await BrowserScriptProcess.run(executable: shell, arguments: ["-c", "printf partial; exit 4"])
            XCTFail("A failed helper must discard incomplete output")
        } catch BrowserScriptProcess.Failure.failed {
            // Assert
            // Catching this specific error proves partial stdout did not escape as a successful reading.
        }
    }
}
