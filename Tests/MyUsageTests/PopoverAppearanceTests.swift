import XCTest
@testable import MyUsage

/// The look the owner chooses in the … menu: what a new installation shows and what survives a relaunch.
@MainActor final class PopoverAppearanceTests: XCTestCase {
    // Value: protects=a new installation opens on the design the owner chose on 2026-12-01; fails_when=a default
    //   changes, such as Classic, no blur or hidden links; why_new=the appearance is new; seam=the preferences;
    //   no_claim=how the defaults look on screen
    func testANewInstallationShowsLiquidGlassFrostedAtSeventyPercentWithLinks() {
        // Arrange
        let defaults = isolatedDefaults()

        // Act
        let appearance = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertEqual(appearance.theme, .liquidGlass)
        XCTAssertEqual(appearance.scheme, .system)
        XCTAssertTrue(appearance.frosted)
        XCTAssertEqual(appearance.opacity, 0.7)
        XCTAssertTrue(appearance.showsLinks)
    }

    // Value: protects=the owner's choices are still there after MyUsage relaunches; fails_when=a choice is not
    //   saved or is read back under another key; why_new=the appearance is new; seam=the preferences;
    //   no_claim=the menu that sets them
    func testTheChosenLookIsStillThereAfterARelaunch() {
        // Arrange
        let defaults = isolatedDefaults()
        let chosen = PopoverAppearance(defaults: defaults)

        // Act
        chosen.theme = .classic
        chosen.scheme = .dark
        chosen.frosted = false
        chosen.opacity = 0.4
        chosen.showsLinks = false
        let relaunched = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertEqual(relaunched.theme, .classic)
        XCTAssertEqual(relaunched.scheme, .dark)
        XCTAssertFalse(relaunched.frosted)
        XCTAssertEqual(relaunched.opacity, 0.4)
        XCTAssertFalse(relaunched.showsLinks)
    }

    // Value: protects=an opacity the menu does not offer cannot leave the background invisible or unselectable;
    //   fails_when=a hand-written 0.05 is used as is; why_new=the appearance is new; seam=the preferences;
    //   no_claim=a later version's own opacities
    func testAnOpacityTheMenuDoesNotOfferFallsBackToSeventyPercent() {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set(0.05, forKey: PopoverAppearance.Key.opacity)

        // Act
        let appearance = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertEqual(appearance.opacity, 0.7)
    }

    // Value: protects=a drawn preview, as the snapshot test makes, never writes the owner's preferences;
    //   fails_when=an appearance without preferences saves somewhere; why_new=the appearance is new;
    //   seam=the preferences; no_claim=other writers of the preferences
    func testAPreviewWithoutPreferencesSavesNothing() {
        // Arrange
        let defaults = isolatedDefaults()
        let preview = PopoverAppearance(defaults: nil)

        // Act
        preview.theme = .classic
        let reread = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertEqual(preview.theme, .classic)
        XCTAssertNil(defaults.object(forKey: PopoverAppearance.Key.theme))
        XCTAssertEqual(reread.theme, .liquidGlass)
    }

    // Value: protects=the Console's link opens its billing page in Chrome, where its sign-in lives;
    //   fails_when=the link opens another page or another browser; why_new=the link is new; seam=openInChrome;
    //   no_claim=what Chrome shows (no request is made)
    func testTheConsoleLinkOpensTheBillingPageInChrome() async {
        // Arrange
        var opened: [URL] = []
        let model = ProviderModel(source: ControlledSource(), text: ClaudeConsole.text,
                                  openInChrome: { opened.append($0); return .opened }, openSettings: { _ in true },
                                  version: "9.9.9", recordDiagnostic: { _ in })

        // Act
        await model.openDashboard()?.value

        // Assert
        XCTAssertEqual(opened, [URL(string: "https://platform.claude.com/settings/billing")!])
        XCTAssertEqual(model.notice, "")
    }

    // Value: protects=a link that cannot reach Chrome says so in the section; fails_when=the press of the link
    //   ends silently; why_new=the link is new; seam=openInChrome; no_claim=other browsers
    func testTheMuseLinkSaysSoWhenChromeIsMissing() async {
        // Arrange
        let model = ProviderModel(source: ControlledSource(), text: MuseUsage.text,
                                  openInChrome: { _ in .notInstalled }, openSettings: { _ in true },
                                  version: "9.9.9", recordDiagnostic: { _ in })

        // Act
        await model.openDashboard()?.value

        // Assert
        XCTAssertEqual(model.notice, "Google Chrome isn’t installed.")
    }
}
