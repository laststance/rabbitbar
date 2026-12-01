import AppKit
import XCTest
@testable import MyUsage

/// What the global monitor decides when the owner clicks outside MyUsage while the popover is shown.
///
/// The monitor needs real clicks into other apps, which a unit test cannot make, so only its decision is tested
/// here. The decision matters because the monitor can also see a click on MyUsage's own menu bar item, and closing
/// the popover there would race the item's toggle, which would open it again.
final class PopoverDismissalTests: XCTestCase {
    /// A menu bar item of 24 points near the top right of a 1728 by 1117 point screen, in screen coordinates.
    private let item = NSRect(x: 1211, y: 1088, width: 24, height: 24)

    // Value: protects=a click into another app closes the popover, also once MyUsage is no longer active, the state
    //   in which the transient behavior left it on screen; fails_when=the decision keeps the popover for a click
    //   away from the item; why_new=the global monitor is new; seam=the decision only, not the monitor or AppKit's
    //   focus handling; no_claim=that macOS delivers the click to the monitor
    func testAClickInAnotherAppClosesThePopover() {
        // Arrange
        let anotherApp = NSPoint(x: 300, y: 500)

        // Act
        let closes = PopoverDismissal.closes(clickAt: anotherApp, itemFrame: item)

        // Assert
        XCTAssertTrue(closes)
    }

    // Value: protects=a click on another app's menu bar item next to MyUsage's closes the popover;
    //   fails_when=the margin kept for MyUsage's item grows over its neighbours; why_new=the global monitor is new;
    //   seam=the decision only; no_claim=the other app's reaction
    func testAClickOnTheNeighbouringMenuBarItemClosesThePopover() {
        // Arrange: the item 28 points to the left, as in the menu bar of the owner's Mac.
        let neighbour = NSPoint(x: 1195, y: 1100)

        // Act
        let closes = PopoverDismissal.closes(clickAt: neighbour, itemFrame: item)

        // Assert
        XCTAssertTrue(closes)
    }

    // Value: protects=clicking MyUsage's menu bar item closes the open popover and does not open it again;
    //   fails_when=the monitor closes the popover for a click on the item, after which the item's toggle opens it;
    //   why_new=the global monitor is new; seam=the decision only; no_claim=the item's toggle itself
    func testClickingTheMenuBarItemLeavesTheCloseToTheItem() {
        // Arrange
        let middleOfItem = NSPoint(x: 1223, y: 1100)

        // Act
        let closes = PopoverDismissal.closes(clickAt: middleOfItem, itemFrame: item)

        // Assert
        XCTAssertFalse(closes)
    }

    // Value: protects=a click that lands one point beside the item's frame still counts as a click on the item;
    //   fails_when=the two-point margin is dropped and the popover reopens after a click on the item's edge;
    //   why_new=the global monitor is new; seam=the decision only; no_claim=where macOS reports the click
    func testClickingTheEdgeOfTheMenuBarItemLeavesTheCloseToTheItem() {
        // Arrange
        let besideTheItem = NSPoint(x: 1210, y: 1100)

        // Act
        let closes = PopoverDismissal.closes(clickAt: besideTheItem, itemFrame: item)

        // Assert
        XCTAssertFalse(closes)
    }

    // Value: protects=the popover still closes on a click outside while the item's frame cannot be read;
    //   fails_when=an unknown frame keeps the popover on screen; why_new=the global monitor is new;
    //   seam=the decision only; no_claim=when AppKit has no window for the item
    func testAClickClosesThePopoverWhenTheItemsFrameIsUnknown() {
        // Arrange
        let whereTheItemUsuallyIs = NSPoint(x: 1223, y: 1100)

        // Act
        let closes = PopoverDismissal.closes(clickAt: whereTheItemUsuallyIs, itemFrame: nil)

        // Assert
        XCTAssertTrue(closes)
    }
}
