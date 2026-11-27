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
}
