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
}
