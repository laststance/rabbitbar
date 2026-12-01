import AppKit
import XCTest
@testable import MyUsage

/// When a launch with `--show` may show the popover: only once the menu bar has placed the item (issue #31).
///
/// The frames are the ones macOS 27 reported on the owner's 1728 by 1117 point screen, in screen coordinates
/// (origin at the bottom left): a menu bar of 33 points, then the item's placeholder below the screen right after
/// launch, the frame it slides through, and the frame it settles in.
final class StatusItemPlacementTests: XCTestCase {
    private let menuBar = StatusItemPlacement.menuBar(frame: NSRect(x: 0, y: 0, width: 1728, height: 1117),
                                                      visibleFrame: NSRect(x: 0, y: 0, width: 1728, height: 1084))

    // Value: protects=the popover of `./Scripts/install.sh --open` appears once the item is in the menu bar;
    //   fails_when=a settled item is not recognised and the popover only appears after the three-second fallback;
    //   why_new=issue #31; seam=the placement decision, not AppKit's timing; no_claim=how fast macOS places the item
    func testAnItemSettledInTheMenuBarIsPlaced() {
        // Arrange: 4.5 points below the top of the screen, as the owner's menu bar showed it.
        let settled = NSRect(x: 1183, y: 1088.5, width: 24, height: 24)

        // Act
        let placed = StatusItemPlacement.isInMenuBar(settled, menuBars: [menuBar])

        // Assert
        XCTAssertTrue(placed)
    }

    // Value: protects=no popover is shown while the item still sits below the screen right after launch;
    //   fails_when=the placeholder frame counts as placed, and the popover hangs off screen as in issue #31;
    //   why_new=issue #31; seam=the placement decision; no_claim=where macOS puts the placeholder on other screens
    func testThePlaceholderBelowTheScreenIsNotPlaced() {
        // Arrange
        let placeholder = NSRect(x: 2, y: -28.5, width: 24, height: 24)

        // Act
        let placed = StatusItemPlacement.isInMenuBar(placeholder, menuBars: [menuBar])

        // Assert
        XCTAssertFalse(placed)
    }

    // Value: protects=no popover is shown while the item is still sliding into the menu bar;
    //   fails_when=a frame below the menu bar band counts as placed; why_new=issue #31; seam=the placement decision;
    //   no_claim=the length of the slide
    func testAnItemStillSlidingIntoTheMenuBarIsNotPlaced() {
        // Arrange: 37.5 points below the top, 200 ms after launch on the owner's Mac.
        let sliding = NSRect(x: 1183, y: 1055.5, width: 24, height: 24)

        // Act
        let placed = StatusItemPlacement.isInMenuBar(sliding, menuBars: [menuBar])

        // Assert
        XCTAssertFalse(placed)
    }

    // Value: protects=with a hidden menu bar the launch falls back to the deadline instead of a wrong frame;
    //   fails_when=a band of zero height counts every frame at the top as placed; why_new=issue #31;
    //   seam=the placement decision; no_claim=how the fallback looks
    func testNothingIsPlacedWhileTheMenuBarIsHidden() {
        // Arrange: the visible frame reaches the top of the screen.
        let hidden = StatusItemPlacement.menuBar(frame: NSRect(x: 0, y: 0, width: 1728, height: 1117),
                                                 visibleFrame: NSRect(x: 0, y: 0, width: 1728, height: 1117))
        let settled = NSRect(x: 1183, y: 1088.5, width: 24, height: 24)

        // Act
        let placed = StatusItemPlacement.isInMenuBar(settled, menuBars: [hidden])

        // Assert
        XCTAssertFalse(placed)
    }
}
