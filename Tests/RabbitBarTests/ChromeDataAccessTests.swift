import XCTest
@testable import RabbitBar

/// Covers how ``ChromeCookieStore`` tells a Chrome data folder that macOS blocks from one that is missing.
///
/// macOS 27 refuses an app's read of another app's data folder without asking, and the cookie library takes the
/// refused listing for a Chrome without profiles. Every test passes its own listing closure, so none looks at the
/// real folder.
final class ChromeDataAccessTests: XCTestCase {
    func testAListingThatMacOSRefusesCountsAsABlockedChromeDataFolder() {
        // Arrange
        let refusals: [Error] = [
            CocoaError(.fileReadNoPermission),
            NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)),
            NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)),
            NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))])
        ]

        // Act
        let blocked = refusals.map { refusal in ChromeCookieStore.chromeDataIsBlocked(list: { _ in throw refusal }) }

        // Assert
        XCTAssertEqual(blocked, [true, true, true, true])
    }

    func testAMissingChromeDataFolderIsNotBlockedBecauseChromeNeverRanOnThisMac() {
        // Arrange
        let failures: [Error] = [
            CocoaError(.fileReadNoSuchFile),
            NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
        ]

        // Act
        let blocked = failures.map { failure in ChromeCookieStore.chromeDataIsBlocked(list: { _ in throw failure }) }

        // Assert
        XCTAssertEqual(blocked, [false, false])
    }

    func testAChromeDataFolderThatCanBeListedIsNotBlocked() {
        // Arrange
        var listed: [String] = []

        // Act
        let blocked = ChromeCookieStore.chromeDataIsBlocked(list: { listed.append($0.path) })

        // Assert
        XCTAssertFalse(blocked)
        XCTAssertEqual(listed.count, 1)
        XCTAssertTrue(listed[0].hasSuffix("/Library/Application Support/Google/Chrome"))
    }
}
