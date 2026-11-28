import XCTest
@testable import RabbitBar

@MainActor final class ChromeDashboardSourceTests: XCTestCase {
    func testChromeRelaunchAtFinalConfirmationWithholdsBothNewAndReopenedTabReadings() async throws {
        for reopenDuringPick in [false, true] {
            // Arrange
            let suite = "RabbitBarChromeRelaunch-" + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let markers = testCacheDirectory(for: defaults)
            var scriptReturned = false
            var postReadChecks = 0
            var reopen: (() -> Void)?
            let source = ChromeDashboardSource(locateBrowser: { _ in URL(fileURLWithPath: "/fixture/Chrome.app") },
                browserIsRunning: { _ in true }, browserInstance: { _ in
                    if scriptReturned { postReadChecks += 1 }
                    return postReadChecks < 2 ? "original launch" : "new launch"
                }, runScript: { _ in
                    reopen?()
                    scriptReturned = true
                    // Supply the document proof as well, so only the launch confirmation can reject this sample.
                    let sample = PageResult(state: "ready", account: "former-owner", organization: "laststance",
                        rate: RateReading(hourly: 7, used: 1, threshold: 4, percent: 25, observed: nil),
                        activity: nil, message: nil, tabID: 12, documentTimeOrigin: 1_700_000_000_000)
                    return try JSONEncoder().encode(sample)
                })
            let model = UsageModel(source: DashboardSession(), chromeSource: source, defaults: defaults,
                                   cacheFailureDirectory: markers)

            // Act
            if reopenDuringPick {
                reopen = { [weak model] in model?.willClose(); model?.didClose(); model?.willOpen() }
                model.chooseCurrentChromeTab()
            }
            await model.refresh().value

            // Assert
            XCTAssertTrue(model.needsChromeTab)
            XCTAssertNil(model.account)
            XCTAssertNil(model.rate)
            XCTAssertNil(defaults.string(forKey: UsageModel.chromeOwnerKey))
            XCTAssertNil(UsageCache(defaults: defaults, failureDirectory: markers).snapshot(for: .chrome))
            // The final launch confirmation ran and observed the new Chrome process.
            XCTAssertEqual(postReadChecks, 2)
        }
    }

    func testAStableChromeLaunchAcceptsTheSameSampleAtFinalConfirmation() async throws {
        // Arrange the same payload as the relaunch test, with one Chrome launch throughout.
        let suite = "RabbitBarChromeStable-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let markers = testCacheDirectory(for: defaults)
        let source = ChromeDashboardSource(locateBrowser: { _ in URL(fileURLWithPath: "/fixture/Chrome.app") },
            browserIsRunning: { _ in true }, browserInstance: { _ in "original launch" }, runScript: { _ in
                let sample = PageResult(state: "ready", account: "former-owner", organization: "laststance",
                    rate: RateReading(hourly: 7, used: 1, threshold: 4, percent: 25, observed: nil),
                    activity: nil, message: nil, tabID: 12, documentTimeOrigin: 1_700_000_000_000)
                return try JSONEncoder().encode(sample)
            })
        let model = UsageModel(source: DashboardSession(), chromeSource: source, defaults: defaults,
                               cacheFailureDirectory: markers)

        // Act
        await model.refresh().value

        // Assert
        XCTAssertFalse(model.needsChromeTab)
        XCTAssertEqual(model.account, "former-owner")
        XCTAssertEqual(model.rate?.hourly, 7)
        XCTAssertEqual(defaults.string(forKey: UsageModel.chromeOwnerKey), "former-owner")
    }

    func testMissingChromeIdentifiesTheAppWindowOptionBeforeAttemptingAutomation() async {
        // Arrange
        let source = ChromeDashboardSource(locateBrowser: { _ in nil }, browserInstance: { _ in nil })

        // Act
        do {
            _ = try await source.read(.check, tabID: nil)
            XCTFail("Expected guidance for a Mac without Chrome.")
        } catch {
            // Assert
            XCTAssertEqual(error.localizedDescription, "Google Chrome isn’t installed. Choose … → Read Usage From → App Window in RabbitBar, or install Google Chrome.")
        }
    }

    func testOpenAsksForAChromeTabWithoutLaunchingAnotherProfileAndAnExplicitPickCanRecover() async throws {
        // Arrange a fresh ambiguous visit and a previously verified tab that has since closed.
        for originallyBound in [false, true] {
            let suite = "RabbitBarOpen-" + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let cacheDirectory = testCacheDirectory(for: defaults)
            defer { defaults.removePersistentDomain(forName: suite) }
            var fallbackCount = 0
            var openPins: [String] = []
            let chrome = ChromeDashboardSource(locateBrowser: { _ in URL(fileURLWithPath: "/fixture/Chrome.app") },
                browserIsRunning: { _ in true }, browserInstance: { _ in "same fixture launch" }, runScript: { arguments in
                    if arguments[3] == "open" {
                        openPins.append(arguments[5])
                        return Data(#"{"state":"chooseTab","message":"Select the intended Personal Usage tab."}"#.utf8)
                    }
                    let tab = arguments[3] == "pick" ? 22 : 11
                    let reading = PageResult(state: "ready", account: "fixture", organization: "laststance",
                        rate: RateReading(hourly: 7, used: 1, threshold: 4, percent: 25, observed: nil),
                        activity: nil, message: nil, tabID: tab, documentTimeOrigin: 100)
                    return try JSONEncoder().encode(reading)
                }, openURL: { _, _ in fallbackCount += 1 })
            let model = UsageModel(source: DashboardSession(), chromeSource: chrome, defaults: defaults,
                                   cacheFailureDirectory: cacheDirectory)
            if originallyBound {
                await model.refresh().value
                XCTAssertEqual(model.rate?.hourly, 7)
            }

            // Act
            await model.openDashboard().value

            // Assert
            XCTAssertEqual(openPins, [originallyBound ? "11" : "0"])
            XCTAssertEqual(fallbackCount, 0)
            XCTAssertTrue(model.needsChromeTab)
            XCTAssertNil(model.rate)
            XCTAssertEqual(model.status, "Select the intended Personal Usage tab.")
            model.chooseCurrentChromeTab()
            await model.refresh().value
            XCTAssertFalse(model.needsChromeTab)
            XCTAssertEqual(model.rate?.hourly, 7)
            await model.openDashboard().value
            XCTAssertEqual(openPins.last, "22")
            XCTAssertEqual(fallbackCount, 0)
        }
    }

    func testOpenUsesTheOfficialURLWhenChromeIsMissingOrAutomationIsUnavailable() async {
        // Arrange
        let browser = URL(fileURLWithPath: "/fixture/Chrome.app")
        for installed in [false, true] {
            var destinations: [URL] = []
            var applications: [URL?] = []
            let chrome = ChromeDashboardSource(locateBrowser: { _ in installed ? browser : nil },
                browserIsRunning: { _ in true }, browserInstance: { _ in "fixture launch" }, runScript: { _ in
                    Data(#"{"state":"unavailable","message":"Allow Chrome access in System Settings."}"#.utf8)
                }, openURL: { url, application in
                    destinations.append(url)
                    applications.append(application)
                })

            // Act
            _ = await chrome.openDashboard(tabID: nil)

            // Assert
            XCTAssertEqual(destinations, [URL(string: "https://app.coderabbit.ai/dashboard/review-capacity?view=my")!])
            XCTAssertEqual(applications, [installed ? browser : nil])
        }
    }

    func testRemovingChromeOpensTheOfficialURLInTheDefaultBrowserForSavedAndLegacyAccounts() async throws {
        // Arrange
        for legacy in [false, true] {
            let suite = "RabbitBarMissingChrome-" + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let cacheDirectory = testCacheDirectory(for: defaults)
            defer { defaults.removePersistentDomain(forName: suite) }
            var installed = true
            var actions: [String] = []
            var destinations: [URL] = []
            let chrome = ChromeDashboardSource(
                locateBrowser: { _ in installed ? URL(filePath: "/fixture/Chrome.app") : nil },
                browserIsRunning: { _ in installed }, browserInstance: { _ in installed ? "known launch" : nil },
                runScript: { arguments in
                    actions.append(arguments[3])
                    return Data(#"{"state":"ready","account":"fixture","organization":"laststance","tabID":7}"#.utf8)
                }, openURL: { url, application in destinations.append(url); XCTAssertNil(application) })
            let model = UsageModel(source: DashboardSession(), chromeSource: chrome, defaults: defaults,
                                   cacheFailureDirectory: cacheDirectory)
            if legacy {
                defaults.set("fixture", forKey: UsageModel.chromeOwnerKey)
            } else {
                model.chooseCurrentChromeTab()
                await model.refresh().value
                XCTAssertEqual(model.account, "fixture")
            }

            // Act
            installed = false
            await model.openDashboard().value

            // Assert
            XCTAssertEqual(destinations, [URL(string: "https://app.coderabbit.ai/dashboard/review-capacity?view=my")!])
            XCTAssertEqual(actions, legacy ? [] : ["pick"])
            XCTAssertFalse(model.needsChromeTab)
            XCTAssertEqual(defaults.string(forKey: UsageModel.chromeOwnerKey), "fixture")
        }
    }

    func testAnUnidentifiedLaunchCannotRebindARecycledTabAndFreshlyPickedReadsRequireItsOwner() async throws {
        // Arrange an explicitly selected tab whose Chrome launch could not be identified.
        let suite = "RabbitBarUnidentifiedChrome-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let cacheDirectory = testCacheDirectory(for: defaults)
        defer { defaults.removePersistentDomain(forName: suite) }
        var instance: String?
        var account = "first-owner"
        var commands: [[String]] = []
        let chrome = ChromeDashboardSource(locateBrowser: { _ in URL(filePath: "/fixture/Chrome.app") },
            browserIsRunning: { _ in true }, browserInstance: { _ in instance }, runScript: { arguments in
                commands.append([arguments[3], arguments[5]] + Array(arguments.dropFirst(6)))
                if arguments[3] == "open" { return Data("opened".utf8) }
                // This fake can deliberately return the wrong owner despite the requested filter.
                return try JSONEncoder().encode(PageResult(state: "ready", account: account, organization: "laststance",
                    rate: RateReading(hourly: 7, used: 1, threshold: 4, percent: 25, observed: nil),
                    activity: nil, message: nil, tabID: 7))
            }, openURL: { _, _ in XCTFail("Unexpected URL fallback") })
        let model = UsageModel(source: DashboardSession(), chromeSource: chrome, defaults: defaults,
                               cacheFailureDirectory: cacheDirectory)
        model.chooseCurrentChromeTab()
        await model.refresh().value
        XCTAssertNil(model.account)
        XCTAssertTrue(model.needsChromeTab)

        XCTAssertTrue(model.status.contains("Quit and reopen Google Chrome"))
        await model.openDashboard().value
        XCTAssertTrue(model.status.contains("App Window"))

        // Act and assert the same number in a now-identifiable Chrome process is never reused.
        instance = "another launch"
        await model.refresh().value
        await model.openDashboard().value
        XCTAssertTrue(model.needsChromeTab)
        XCTAssertNil(model.account)
        XCTAssertEqual(commands, [])

        // A fresh pick binds this process. Its next read sends the owner and checks the returned identity again.
        model.chooseCurrentChromeTab()
        await model.refresh().value
        account = "different-owner"
        await model.refresh().value
        XCTAssertEqual(commands.suffix(2), [["pick", "0"], ["read", "7", "first-owner"]])
        XCTAssertTrue(model.needsChromeTab)
        XCTAssertNil(model.rate)
    }

    func testAnUndeliverableOfficialURLReportsMacOSLaunchFailure() async {
        // Arrange
        for browser in [nil, URL(filePath: "/fixture/Chrome.app")] as [URL?] {
            let source = ChromeDashboardSource(locateBrowser: { _ in browser }, browserIsRunning: { _ in false },
                browserInstance: { _ in nil }, runScript: { _ in XCTFail("Unexpected helper run"); return Data() },
                openURL: { url, application in
                    XCTAssertEqual(url.absoluteString, "https://app.coderabbit.ai/dashboard/review-capacity?view=my")
                    XCTAssertEqual(application, browser)
                    throw CocoaError(.fileReadNoSuchFile)
                })
            // Act
            let result = await source.openDashboard(tabID: nil)
            // Assert
            guard case .failed(let message) = result else { XCTFail("Expected launch failure"); continue }
            XCTAssertEqual(message, "Couldn’t open Personal Usage. Check your browser and try again.")
        }
    }

    func testOpenStartsStoppedChromeAndKeepsThePinnedBrowsersPermissionInstructions() async throws {
        // Arrange a valid binding in an installed Chrome.
        let suite = "RabbitBarStoppedChrome-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let cacheDirectory = testCacheDirectory(for: defaults)
        defer { defaults.removePersistentDomain(forName: suite) }
        let browser = URL(filePath: "/fixture/Chrome.app")
        var instance: String? = "first launch"
        var handoffs: [URL?] = []
        var actions: [String] = []
        let chrome = ChromeDashboardSource(locateBrowser: { _ in browser }, browserIsRunning: { _ in instance != nil },
            browserInstance: { _ in instance }, runScript: { arguments in
                actions.append(arguments[3])
                if arguments[3] == "open" {
                    return Data(#"{"state":"unavailable","message":"Allow Chrome in System Settings → Privacy & Security → Automation."}"#.utf8)
                }
                return Data(#"{"state":"ready","account":"fixture","organization":"laststance","tabID":7}"#.utf8)
            }, openURL: { url, application in
                XCTAssertEqual(url.absoluteString, "https://app.coderabbit.ai/dashboard/review-capacity?view=my")
                handoffs.append(application)
            })
        let model = UsageModel(source: DashboardSession(), chromeSource: chrome, defaults: defaults,
                               cacheFailureDirectory: cacheDirectory)
        model.chooseCurrentChromeTab()
        await model.refresh().value

        // Act and assert that an active bound tab retains its actionable permission failure.
        let denied = await chrome.openDashboard(tabID: 7)
        if case .failed(let message) = denied {
            XCTAssertEqual(message, "Allow Chrome in System Settings → Privacy & Security → Automation.")
        } else { XCTFail("Expected the helper's permission diagnosis") }
        XCTAssertEqual(handoffs.count, 0)
        XCTAssertEqual(model.account, "fixture")

        // Act and assert that explicit Open starts stopped Chrome, then requires a new selection in its next launch.
        instance = nil
        let launched = await chrome.openDashboard(tabID: 7)
        if case .opened = launched {} else { XCTFail("Expected the official Chrome launch") }
        XCTAssertEqual(handoffs, [browser])
        instance = "second launch"
        await model.refresh().value
        XCTAssertTrue(model.needsChromeTab)
        XCTAssertNil(model.account)
        XCTAssertEqual(actions, ["pick", "open"])
    }

    func testLegacyChromeCacheRequiresAnExplicitChoiceWhileAFreshInstallCanReadOneTab() async throws {
        // Arrange
        // A fresh install, a saved owner key, and saved Chrome cache bytes without an owner key.
        for (savedOwner, savedCache) in [(false, false), (true, false), (false, true)] {
            let legacy = savedOwner || savedCache
            let suite = "RabbitBarLegacyTab-" + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let cacheDirectory = testCacheDirectory(for: defaults)
            defer { defaults.removePersistentDomain(forName: suite) }
            if savedOwner { defaults.set("legacy-owner", forKey: UsageModel.chromeOwnerKey) }
            if savedCache { defaults.set(Data("legacy cache".utf8), forKey: UsageBrowser.chrome.cacheKey) }
            var calls = [String]()
            let chrome = ChromeDashboardSource(locateBrowser: { _ in URL(filePath: "/fixture/Chrome.app") },
                browserIsRunning: { _ in true }, browserInstance: { _ in "fixture process" },
                runScript: { arguments in
                    calls.append(arguments[3])
                    if arguments[3] == "open" { return Data("opened".utf8) }
                    return Data(#"{"state":"ready","account":"legacy-owner","organization":"laststance","tabID":7}"#.utf8)
                }, openURL: { _, _ in XCTFail("Unexpected fallback") })
            let model = UsageModel(source: DashboardSession(), chromeSource: chrome, defaults: defaults,
                                   cacheFailureDirectory: cacheDirectory)

            // Act
            await model.openDashboard().value
            await model.refresh().value

            // Assert
            XCTAssertEqual(calls, legacy ? [] : ["open", "read"], "owner \(savedOwner), cache \(savedCache)")
            XCTAssertEqual(model.needsChromeTab, legacy)
            XCTAssertEqual(model.account, legacy ? nil : "legacy-owner")
        }
    }

    func testRelaunchRestoresOnlyTheVerifiedTabInTheOriginalChromeProcess() async throws {
        // Arrange two eligible tabs and explicitly choose the first in the original RabbitBar instance.
        let suite = "RabbitBarConfirmedTab-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let cacheDirectory = testCacheDirectory(for: defaults)
        defer { defaults.removePersistentDomain(forName: suite) }
        var instance: String? = "original Chrome launch"
        var accounts = [7: "first-owner", 9: "second-owner"]
        var chosenTab = 7
        var reads: [Int] = []
        var focused: [Int] = []
        var fallbackCount = 0
        func relaunch() -> UsageModel {
            let chrome = ChromeDashboardSource(locateBrowser: { _ in URL(filePath: "/fixture/Chrome.app") },
                browserIsRunning: { _ in true }, browserInstance: { _ in instance }, runScript: { arguments in
                    let action = arguments[3]
                    let pin = try XCTUnwrap(Int(arguments[5]))
                    let id = action == "pick" ? chosenTab : (pin > 0 ? pin : (accounts.count == 1 ? accounts.keys.first : nil))
                    let choose = Data(#"{"state":"chooseTab","message":"Choose a tab."}"#.utf8)
                    if action != "open" { reads.append(pin) }
                    guard let id, let account = accounts[id] else { return choose }
                    if action == "open" {
                        if let owner = arguments.dropFirst(6).first, owner != account { return choose }
                        focused.append(id)
                        return Data("opened".utf8)
                    }
                    return try JSONEncoder().encode(PageResult(state: "ready", account: account, organization: "laststance",
                        rate: RateReading(hourly: 7, used: 1, threshold: 4, percent: 25, observed: nil),
                        activity: nil, message: nil, tabID: id, documentTimeOrigin: 100))
                }, openURL: { _, _ in fallbackCount += 1 })
            return UsageModel(source: DashboardSession(), chromeSource: chrome, defaults: defaults,
                                   cacheFailureDirectory: cacheDirectory)
        }
        let first = relaunch()
        first.chooseCurrentChromeTab()
        await first.refresh().value
        XCTAssertEqual(first.account, "first-owner")

        // Act and assert that cold Open and a fresh read keep the selected background tab.
        let restored = relaunch()
        await restored.openDashboard().value
        await restored.refresh().value
        XCTAssertEqual(focused, [7])
        XCTAssertEqual(reads.last, 7)
        XCTAssertEqual(restored.account, "first-owner")

        // A disappeared tab and a changed signed-in owner must never bring another profile forward.
        accounts.removeValue(forKey: 7)
        let missing = relaunch()
        await missing.openDashboard().value
        XCTAssertTrue(missing.needsChromeTab)
        accounts[7] = "replacement-owner"
        let changed = relaunch()
        await changed.openDashboard().value
        await changed.refresh().value
        XCTAssertTrue(changed.needsChromeTab)
        XCTAssertNil(changed.account)
        XCTAssertEqual(focused, [7])

        // Recycled IDs cannot be used across process launches, even when an account matches.
        accounts[7] = "first-owner"
        for otherInstance in [nil, "another Chrome launch"] as [String?] {
            instance = otherInstance
            let before = reads.count
            let stale = relaunch()
            await stale.openDashboard().value
            await stale.refresh().value
            XCTAssertTrue(stale.needsChromeTab)
            XCTAssertNil(stale.account)
            XCTAssertEqual(reads.count, before)
            XCTAssertEqual(focused, [7])
        }
        // An explicit selection in the new Chrome launch can establish a new binding.
        chosenTab = 9
        let freshPick = relaunch()
        freshPick.chooseCurrentChromeTab()
        await freshPick.refresh().value
        XCTAssertEqual(freshPick.account, "second-owner")
        await relaunch().openDashboard().value
        XCTAssertEqual(focused, [7, 9])
        XCTAssertEqual(fallbackCount, 0)
    }
}
