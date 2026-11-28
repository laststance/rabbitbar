import XCTest
@testable import RabbitBar

/// Pins the codes a read can write to the log and keeps the README's table in step with them.
///
/// The codes exist in four places: the outcome cases, this list, the popover's states and the README. The enum is
/// the source; these tests fail when the list changes without the README following.
final class LogCodeTests: XCTestCase {
    func testTheLogCodesAreExactlyTheThirteenTheReadmeDocuments() {
        // Arrange
        let documented = ["ready", "no_sign_in", "sign_in_expired", "permission_needed", "different_account",
                          "format_changed", "unavailable", "offline", "unexpected", "superseded", "cancelled",
                          "cache_write_failed", "cache_marker_unavailable"]

        // Act
        let codes = ReadLogCode.allCases.map(\.rawValue)

        // Assert
        XCTAssertEqual(codes, documented)
    }

    func testEveryLogCodeHasARowInTheReadmeTable() throws {
        // Arrange
        let readme = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("README.md")
        let rows = try String(contentsOf: readme, encoding: .utf8)
            .split(separator: "\n").filter { $0.hasPrefix("| `") }

        // Act
        let missing = ReadLogCode.allCases.map(\.rawValue).filter { code in
            !rows.contains { $0.hasPrefix("| `\(code)` |") }
        }

        // Assert
        XCTAssertEqual(missing, [], "README.md has no table row for these log codes")
        XCTAssertEqual(rows.count, 13, "README.md documents a code the app never writes")
    }

    func testEachStateWritesItsOwnCodeAndFirstLaunchWritesNone() {
        // Arrange
        let states: [UsageState] = [.firstLaunch, .ready, .noSignIn, .signInExpired, .permissionNeeded,
                                    .differentAccount, .formatChanged(rule: "band_label"),
                                    .unavailable(status: "503"), .offline, .unexpected(code: "keychain:-1")]

        // Act
        let codes = states.map { $0.logCode?.rawValue }
        let details = states.map(\.logDetail)

        // Assert
        XCTAssertEqual(codes, [nil, "ready", "no_sign_in", "sign_in_expired", "permission_needed",
                               "different_account", "format_changed", "unavailable", "offline", "unexpected"])
        XCTAssertEqual(details, [nil, nil, nil, nil, nil, nil, "rule=band_label", "status=503", nil,
                                 "error=keychain:-1"])
    }
}
