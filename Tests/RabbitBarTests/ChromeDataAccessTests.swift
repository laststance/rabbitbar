import XCTest
@testable import RabbitBar

/// Covers how ``ChromeCookieStore`` tells a Chrome without profiles from a data folder that could not be listed.
///
/// macOS 27 refuses an app's read of another app's data folder without asking, and the cookie library takes the
/// refused listing for a Chrome without profiles. Every test passes its own folders, listing, discovery, access
/// check and key request, so none looks at the real folder, the real Chrome or the Keychain.
final class ChromeDataAccessTests: XCTestCase {
    /// Counts the calls a stand-in closure receives.
    private final class Calls: @unchecked Sendable {
        var count = 0
    }

    private let home = URL(fileURLWithPath: "/Users/fake-owner/Library/Application Support/Google/Chrome")
    private let otherHome = URL(fileURLWithPath: "/Volumes/fake-home/Library/Application Support/Google/Chrome")
    private let pressTime = Date(timeIntervalSince1970: 1_764_300_000)

    // MARK: What a listing says

    func testAFolderThatMacOSRefusesToListCountsAsBlocked() {
        // Arrange
        let refusals: [Error] = [
            NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)),
            NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)),
            NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))]),
            NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))]),
            CocoaError(.fileReadNoPermission)
        ]

        // Act
        let access = refusals.map { refusal in
            ChromeCookieStore.chromeDataAccess(folders: [home], list: { _ in throw refusal })
        }

        // Assert
        XCTAssertEqual(access, [.blocked, .blocked, .blocked, .blocked, .blocked])
    }

    func testAFolderThatIsNotThereMeansChromeNeverRanOnThisMac() {
        // Arrange
        let failures: [Error] = [
            CocoaError(.fileReadNoSuchFile),
            NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
        ]

        // Act
        let access = failures.map { failure in
            ChromeCookieStore.chromeDataAccess(folders: [home], list: { _ in throw failure })
        }

        // Assert
        XCTAssertEqual(access, [.open, .open])
    }

    func testAFolderThatCannotBeListedForAReasonOtherThanARefusalIsAFailedListingAndNotTheBlock() {
        // Arrange
        let failures: [Error] = [
            NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)),
            NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))]),
            CocoaError(.fileReadCorruptFile)
        ]

        // Act
        let access = failures.map { failure in
            ChromeCookieStore.chromeDataAccess(folders: [home], list: { _ in throw failure })
        }

        // Assert
        XCTAssertEqual(access, [.failed, .failed, .failed])
    }

    func testFoldersThatCanBeListedAreOpenAndEveryOneIsListed() {
        // Arrange
        var listed: [String] = []

        // Act
        let access = ChromeCookieStore.chromeDataAccess(folders: [home, otherHome], list: { listed.append($0.path) })

        // Assert
        XCTAssertEqual(access, .open)
        XCTAssertEqual(listed, ["/Users/fake-owner/Library/Application Support/Google/Chrome",
                                "/Volumes/fake-home/Library/Application Support/Google/Chrome"])
    }

    func testABlockedFolderInASecondHomeIsFoundWhenTheFirstHomeHasNoChrome() {
        // Arrange
        let missing = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
        let refused = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))

        // Act
        let access = ChromeCookieStore.chromeDataAccess(folders: [home, otherHome], list: { folder in
            throw folder.path == "/Users/fake-owner/Library/Application Support/Google/Chrome" ? missing : refused
        })

        // Assert
        XCTAssertEqual(access, .blocked)
    }

    func testOneBlockedFolderCountsEvenWhenAnotherFolderFailedForAnotherReason() {
        // Arrange
        let broken = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        let refused = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))

        // Act
        let access = ChromeCookieStore.chromeDataAccess(folders: [home, otherHome], list: { folder in
            throw folder.path == "/Users/fake-owner/Library/Application Support/Google/Chrome" ? broken : refused
        })

        // Assert
        XCTAssertEqual(access, .blocked)
    }

    func testTheFoldersCheckedAreChromesDataFoldersInTheHomesTheCookieLibrarySearches() {
        // Act: this builds paths only and reads nothing.
        let folders = ChromeCookieStore.chromeDataFolders

        // Assert
        XCTAssertFalse(folders.isEmpty)
        XCTAssertTrue(folders.allSatisfy { $0.path.hasSuffix("/Library/Application Support/Google/Chrome") })
    }

    // MARK: What a read of Chrome's store does with it

    // Value: protects=a first press while macOS blocks Chrome's data ends as blocked, and the owner is not asked
    //   for the login password for a read that cannot work; fails_when=sessions stops asking about the access when
    //   no profile was found, or asks for the key first; why_new=the session tests replace the whole store, so no
    //   test ran the real sessions; seam=ChromeCookieStore.discover, access and requestKey (their defaults are what
    //   the installed app uses); no_claim=what macOS 27 really returns for the listing
    func testAFirstPressWhileMacOSBlocksChromesDataEndsAsBlockedBeforeTheKeychainIsAsked() {
        // Arrange
        let keyRequests = Calls()
        let store = ChromeCookieStore(discover: { [] }, access: { .blocked }, requestKey: { keyRequests.count += 1 })
        var thrown: Error?

        // Act
        do { _ = try store.sessions(interactive: true, now: pressTime) } catch { thrown = error }

        // Assert
        XCTAssertEqual(thrown as? ChromeStoreError, .dataBlocked)
        XCTAssertEqual(keyRequests.count, 0)
    }

    func testNoChromeProfileInAFolderThatCouldNotBeListedIsAnErrorWithItsOwnLogNameAndNotAMissingSignIn() {
        // Arrange
        let store = ChromeCookieStore(discover: { [] }, access: { .failed }, requestKey: {})
        var thrown: Error?

        // Act
        do { _ = try store.sessions(interactive: false, now: pressTime) } catch { thrown = error }

        // Assert
        XCTAssertEqual(thrown as? ChromeStoreError, .unreadable(code: "chrome:folder_unreadable"))
    }

    func testNoChromeProfileInFoldersThatCanBeListedMeansNoSignInAndThePressStillAsksForTheKey() throws {
        // Arrange
        let keyRequests = Calls()
        let store = ChromeCookieStore(discover: { [] }, access: { .open }, requestKey: { keyRequests.count += 1 })

        // Act
        let sessions = try store.sessions(interactive: true, now: pressTime)

        // Assert
        XCTAssertEqual(sessions, [])
        XCTAssertEqual(keyRequests.count, 1)
    }

    func testAReadWithoutThePressNeverAsksMacOSForTheKey() throws {
        // Arrange
        let keyRequests = Calls()
        let store = ChromeCookieStore(discover: { [] }, access: { .open }, requestKey: { keyRequests.count += 1 })

        // Act
        let sessions = try store.sessions(interactive: false, now: pressTime)

        // Assert
        XCTAssertEqual(sessions, [])
        XCTAssertEqual(keyRequests.count, 0)
    }
}
