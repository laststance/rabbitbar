import Darwin
import XCTest
@testable import RabbitBar

final class BrowserScriptProcessTests: XCTestCase {
    func testCompletedHelperDeliversAllOutputLargerThanAPipeBuffer() async throws {
        // Arrange
        let executable = URL(fileURLWithPath: "/usr/bin/head")

        // Act
        let data = try await BrowserScriptProcess.run(executable: executable, arguments: ["-c", "262144", "/dev/zero"])

        // Assert
        XCTAssertEqual(data, Data(repeating: 0, count: 262_144))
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
