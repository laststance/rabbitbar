import XCTest
@testable import MyUsage

/// Covers how the reader tells a Chrome without profiles from a data folder that could not be listed.
///
/// macOS 27 refuses an app's read of another app's data folder without asking, and the profile search takes the
/// refused listing for a Chrome without profiles, as SweetCookieKit's did. The listing tests pass their own folders
/// and listing; the read tests use a fake Chrome in a temporary folder, a scripted access check and a fake Keychain,
/// so none looks at the real folder, the real Chrome or the Keychain.
final class ChromeDataAccessTests: XCTestCase {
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
            ChromeCookieReader.dataAccess(folders: [home], list: { _ in throw refusal })
        }

        // Assert
        XCTAssertEqual(access, [.blocked, .blocked, .blocked, .blocked, .blocked])
    }

    // Value: protects=a folder that is not there counts as a Chrome that never ran, in its POSIX form and in both of
    //   Foundation's forms, with or without the POSIX code underneath; fails_when=one form reads as a failed listing
    //   and the owner sees chrome:folder_unreadable; why_new=issue #8; seam=the listing closure; no_claim=which form
    //   a given macOS returns
    func testAFolderThatIsNotThereMeansChromeNeverRanOnThisMac() {
        // Arrange
        let failures: [Error] = [
            NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)),
            CocoaError(.fileReadNoSuchFile),
            CocoaError(.fileNoSuchFile),
            NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))]),
            NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))])
        ]

        // Act
        let access = failures.map { failure in
            ChromeCookieReader.dataAccess(folders: [home], list: { _ in throw failure })
        }

        // Assert
        XCTAssertEqual(access, [.open, .open, .open, .open, .open])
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
            ChromeCookieReader.dataAccess(folders: [home], list: { _ in throw failure })
        }

        // Assert
        XCTAssertEqual(access, [.failed, .failed, .failed])
    }

    func testFoldersThatCanBeListedAreOpenAndEveryOneIsListed() {
        // Arrange
        var listed: [String] = []

        // Act
        let access = ChromeCookieReader.dataAccess(folders: [home, otherHome], list: { listed.append($0.path) })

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
        let access = ChromeCookieReader.dataAccess(folders: [home, otherHome], list: { folder in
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
        let access = ChromeCookieReader.dataAccess(folders: [home, otherHome], list: { folder in
            throw folder.path == "/Users/fake-owner/Library/Application Support/Google/Chrome" ? broken : refused
        })

        // Assert
        XCTAssertEqual(access, .blocked)
    }

    // Value: protects=the folder checked in each home is its complete Chrome data folder; fails_when=a path part
    //   is lost or another app's folder is checked; why_new=issue #8 (the test built its paths from the real homes);
    //   seam=the homes passed in; no_claim=which homes macOS gives an app
    func testTheFolderCheckedInEachHomeIsItsChromeDataFolder() {
        // Arrange
        let homes = [URL(fileURLWithPath: "/Users/fake-owner"), URL(fileURLWithPath: "/Volumes/fake-home")]

        // Act
        let folders = ChromeCookieReader.dataFolders(homes: homes)

        // Assert
        XCTAssertEqual(folders.map(\.path), ["/Users/fake-owner/Library/Application Support/Google/Chrome",
                                             "/Volumes/fake-home/Library/Application Support/Google/Chrome"])
    }

    // Value: protects=a home named twice, as the current user's home and HOME usually are, is searched once;
    //   fails_when=one Chrome's profiles are read twice; why_new=own profile search; seam=the homes passed in;
    //   no_claim=how macOS sets HOME
    func testAHomeNamedTwiceIsSearchedOnce() {
        // Arrange
        let homes = [URL(fileURLWithPath: "/Users/fake-owner"), URL(fileURLWithPath: "/Users/fake-owner")]

        // Act
        let folders = ChromeCookieReader.dataFolders(homes: homes)

        // Assert
        XCTAssertEqual(folders.map(\.path), ["/Users/fake-owner/Library/Application Support/Google/Chrome"])
    }

    // MARK: What a read of Chrome's store does with it

    // Value: protects=a first press while macOS blocks Chrome's data ends as blocked, and the owner is not asked
    //   for the login password for a read that cannot work; fails_when=the read stops asking about the access when
    //   no profile was found, or asks for the key first; why_new=the session tests replace the whole store;
    //   seam=ChromeCookieReader over an empty fake Chrome, its access check and the fake Keychain;
    //   no_claim=what macOS 27 really returns for the listing
    func testAFirstPressWhileMacOSBlocksChromesDataEndsAsBlockedBeforeTheKeychainIsAsked() async throws {
        // Arrange
        let chrome = try makeFakeChrome()
        let store = ChromeCookieStore(reader: chrome.reader(access: { .blocked }))
        var thrown: Error?

        // Act
        do { _ = try await store.sessions(interactive: true, now: pressTime) } catch { thrown = error }

        // Assert
        XCTAssertEqual(thrown as? ChromeStoreError, .dataBlocked)
        XCTAssertEqual(chrome.keychain.requests, [])
    }

    // Value: protects=a read that found Chrome's profiles never asks about the data folder; fails_when=a read that
    //   works is reported as blocked, or lists the folders for nothing; why_new=issue #8 (no test checked it);
    //   seam=ChromeCookieReader over a fake Chrome with a profile and a counting access check;
    //   no_claim=what macOS 27 returns for the listing
    func testAReadThatFoundChromesProfilesDoesNotAskAboutTheFolder() async throws {
        // Arrange
        let chrome = try makeFakeChrome()
        try chrome.database("Default")
        let accessChecks = CallCount()
        let store = ChromeCookieStore(reader: chrome.reader(access: {
            accessChecks.increment()
            return .blocked
        }))

        // Act
        let sessions = try await store.sessions(interactive: true, now: pressTime)

        // Assert
        XCTAssertEqual(sessions, [])
        XCTAssertEqual(accessChecks.count, 0)
    }

    // Value: protects=no profile in a folder that could not be listed is its own error, not a missing sign-in;
    //   fails_when=it ends as no_sign_in; why_new=the session tests replace the whole store; seam=the access check;
    //   no_claim=which disk errors happen
    func testNoChromeProfileInAFolderThatCouldNotBeListedIsAnErrorWithItsOwnLogNameAndNotAMissingSignIn() async throws {
        // Arrange
        let chrome = try makeFakeChrome()
        let store = ChromeCookieStore(reader: chrome.reader(access: { .failed }))
        var thrown: Error?

        // Act
        do { _ = try await store.sessions(interactive: false, now: pressTime) } catch { thrown = error }

        // Assert
        XCTAssertEqual(thrown as? ChromeStoreError, .unreadable(code: "chrome:folder_unreadable"))
    }

    // Value: protects=a press without any Chrome profile still asks for the key, so the prompt appears at this press
    //   (session rule 1); fails_when=the press skips the key and the next press prompts unexpectedly;
    //   why_new=the session tests replace the whole store; seam=the fake Keychain; no_claim=the real prompt
    func testNoChromeProfileInFoldersThatCanBeListedMeansNoSignInAndThePressStillAsksForTheKey() async throws {
        // Arrange
        let chrome = try makeFakeChrome()
        let store = ChromeCookieStore(reader: chrome.reader(access: { .open }))

        // Act
        let sessions = try await store.sessions(interactive: true, now: pressTime)

        // Assert
        XCTAssertEqual(sessions, [])
        XCTAssertEqual(chrome.keychain.requests, [true])
    }

    // Value: protects=a press on a Mac where Chrome never ran, which has no Safe Storage item, finds nothing and is
    //   no permission problem; fails_when=the missing item reads as permission_needed; why_new=own key request;
    //   seam=the fake Keychain without the item; no_claim=the real Keychain
    func testAPressOnAMacWhereChromeNeverRanFindsNothingAndNeedsNoPermission() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: nil)
        let store = ChromeCookieStore(reader: chrome.reader())

        // Act
        let sessions = try await store.sessions(interactive: true, now: pressTime)

        // Assert
        XCTAssertEqual(sessions, [])
        XCTAssertEqual(chrome.keychain.requests, [true])
    }

    // Value: protects=a read that is not a press never asks macOS for the key when there is nothing to decrypt;
    //   fails_when=a background read touches the Keychain for nothing; why_new=the session tests replace the whole
    //   store; seam=the fake Keychain; no_claim=the real Keychain
    func testAReadWithoutThePressNeverAsksMacOSForTheKey() async throws {
        // Arrange
        let chrome = try makeFakeChrome()
        let store = ChromeCookieStore(reader: chrome.reader(access: { .open }))

        // Act
        let sessions = try await store.sessions(interactive: false, now: pressTime)

        // Assert
        XCTAssertEqual(sessions, [])
        XCTAssertEqual(chrome.keychain.requests, [])
    }
}
