import XCTest
@testable import RabbitBar

@MainActor final class ChromeDashboardSourceTests: XCTestCase {
    func testMissingChromeIdentifiesTheAppWindowOptionBeforeAttemptingAutomation() async {
        // Arrange
        let source = ChromeDashboardSource(locateBrowser: { _ in nil })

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
            defer { defaults.removePersistentDomain(forName: suite) }
            var fallbackCount = 0
            var openPins: [String] = []
            let chrome = ChromeDashboardSource(locateBrowser: { _ in URL(fileURLWithPath: "/fixture/Chrome.app") },
                browserIsRunning: { _ in true }, runScript: { arguments in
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
            let model = UsageModel(source: DashboardSession(), chromeSource: chrome, defaults: defaults)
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
                browserIsRunning: { _ in true }, runScript: { _ in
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

    func testLegacyChromeCacheRequiresAnExplicitChoiceWhileAFreshInstallCanReadOneTab() async throws {
        // Arrange
        for legacy in [false, true] {
            let suite = "RabbitBarLegacyTab-" + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            if legacy { defaults.set("legacy-owner", forKey: UsageModel.chromeOwnerKey) }
            var calls = [String]()
            let chrome = ChromeDashboardSource(locateBrowser: { _ in URL(filePath: "/fixture/Chrome.app") },
                browserIsRunning: { _ in true }, browserInstance: { _ in "fixture process" },
                runScript: { arguments in
                    calls.append(arguments[3])
                    if arguments[3] == "open" { return Data("opened".utf8) }
                    return Data(#"{"state":"ready","account":"legacy-owner","organization":"laststance","tabID":7}"#.utf8)
                }, openURL: { _, _ in XCTFail("Unexpected fallback") })
            let model = UsageModel(source: DashboardSession(), chromeSource: chrome, defaults: defaults)

            // Act
            await model.openDashboard().value
            await model.refresh().value

            // Assert
            XCTAssertEqual(calls, legacy ? [] : ["open", "read"])
            XCTAssertEqual(model.needsChromeTab, legacy)
            XCTAssertEqual(model.account, legacy ? nil : "legacy-owner")
        }
    }

    func testRelaunchRestoresOnlyTheVerifiedTabInTheOriginalChromeProcess() async throws {
        // Arrange two eligible tabs and explicitly choose the first in the original RabbitBar instance.
        let suite = "RabbitBarConfirmedTab-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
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
            return UsageModel(source: DashboardSession(), chromeSource: chrome, defaults: defaults)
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
