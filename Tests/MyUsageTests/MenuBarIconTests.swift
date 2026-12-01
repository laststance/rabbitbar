import XCTest
@testable import MyUsage

/// The gauge in the menu bar while a sign-in has ended (issue #3): when it is dimmed, what its tooltip names, and the
/// … menu's choice that turns the dimming off.
@MainActor final class MenuBarIconTests: XCTestCase {
    /// A card of an obviously fake account, with no rows.
    private func card(_ id: String, title: String) -> QuotaCard {
        QuotaCard(id: id, title: title, badge: nil, lines: [], retrieved: Date(timeIntervalSince1970: 1_796_000_000))
    }

    // Value: protects=the owner sees in the menu bar that the CodeRabbit sign-in has ended; fails_when=the gauge is
    //   not dimmed, or the tooltip does not name CodeRabbit, while its sign-in has ended; why_new=the dimmed gauge is
    //   new (#3); seam=MenuBarIcon.look; no_claim=how AppKit draws a dimmed status item
    func testTheGaugeIsDimmedAndNamesCodeRabbitWhileItsSignInHasEnded() {
        // Arrange
        let state = UsageState.signInExpired

        // Act
        let look = MenuBarIcon.look(codeRabbit: state, providers: [], dimsWhenASignInEnds: true)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(dimmed: true, toolTip: "MyUsage\nSign-in ended: CodeRabbit"))
    }

    // Value: protects=the gauge looks as always while every sign-in reads; fails_when=a working sign-in dims the
    //   gauge or changes its tooltip; why_new=the dimmed gauge is new (#3); seam=MenuBarIcon.look; no_claim=AppKit
    func testTheGaugeStaysPlainWhileEverySignInReads() {
        // Arrange
        let console = ProviderSnapshot(cards: [card("fake-org-1", title: "fake-owner@example.invalid"),
                                               card("fake-org-2", title: "fake-second@example.invalid")],
                                       problems: [:], connected: true)
        let muse = ProviderSnapshot(cards: [card("muse", title: "Free plan")], problems: [:], connected: true)

        // Act
        let look = MenuBarIcon.look(codeRabbit: .ready, providers: [("Claude Console", console), ("Muse", muse)],
                                    dimsWhenASignInEnds: true)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(dimmed: false, toolTip: "MyUsage"))
    }

    // Value: protects=only an ended sign-in dims the gauge, so it keeps its meaning; fails_when=a network failure,
    //   a changed format or a Keychain that kept a sign-in back dims it; why_new=the dimmed gauge is new (#3);
    //   seam=MenuBarIcon.look; no_claim=what the cards say about those problems
    func testACardThatCouldNotBeRefreshedForAnotherReasonLeavesTheGaugePlain() {
        // Arrange
        let console = ProviderSnapshot(cards: [card("fake-org-1", title: "fake-owner@example.invalid"),
                                               card("fake-org-2", title: "fake-second@example.invalid")],
                                       problems: ["fake-org-1": .offline, "fake-org-2": .keychainLocked],
                                       connected: true)
        let muse = ProviderSnapshot(cards: [card("muse", title: "Free plan")],
                                    problems: ["muse": .formatChanged(rule: "muse_action")], connected: true)

        // Act
        let look = MenuBarIcon.look(codeRabbit: .offline, providers: [("Claude Console", console), ("Muse", muse)],
                                    dimsWhenASignInEnds: true)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(dimmed: false, toolTip: "MyUsage"))
    }

    // Value: protects=a CodeRabbit sign-in that was never found does not read as one that ended; fails_when=the
    //   state after a first press that found nothing dims the gauge; why_new=the dimmed gauge is new (#3);
    //   seam=MenuBarIcon.look; no_claim=the popover's own sentence for that state
    func testACodeRabbitSignInThatWasNeverFoundLeavesTheGaugePlain() {
        // Arrange
        let state = UsageState.noSignIn

        // Act
        let look = MenuBarIcon.look(codeRabbit: state, providers: [], dimsWhenASignInEnds: true)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(dimmed: false, toolTip: "MyUsage"))
    }

    // Value: protects=with several Console accounts the tooltip says which one to sign in to again;
    //   fails_when=the tooltip names only the service, or the account that still reads; why_new=the tooltip is new
    //   (#3); seam=MenuBarIcon.look; no_claim=how macOS shows a two-line tooltip
    func testTheTooltipNamesTheConsoleAccountWhoseSignInEndedWhenThereAreSeveral() {
        // Arrange
        let console = ProviderSnapshot(cards: [card("fake-org-1", title: "fake-owner@example.invalid"),
                                               card("fake-org-2", title: "fake-second@example.invalid")],
                                       problems: ["fake-org-2": .signInEnded], connected: true)

        // Act
        let look = MenuBarIcon.look(codeRabbit: .ready, providers: [("Claude Console", console)],
                                    dimsWhenASignInEnds: true)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(dimmed: true,
                                              toolTip: "MyUsage\nSign-in ended: Claude Console (fake-second@example.invalid)"))
    }

    // Value: protects=a service with one account is named plainly, not by its plan; fails_when=Muse's ended sign-in
    //   reads "Muse (Free plan)" or is missing; why_new=the tooltip is new (#3); seam=MenuBarIcon.look;
    //   no_claim=Muse's own card
    func testAProviderWithOneAccountIsNamedByItsServiceAlone() {
        // Arrange
        let muse = ProviderSnapshot(cards: [card("muse", title: "Free plan")], problems: ["muse": .signInEnded],
                                    connected: true)

        // Act
        let look = MenuBarIcon.look(codeRabbit: .ready, providers: [("Muse", muse)], dimsWhenASignInEnds: true)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(dimmed: true, toolTip: "MyUsage\nSign-in ended: Muse"))
    }

    // Value: protects=every ended sign-in is named, in the order of the popover's sections; fails_when=one is left
    //   out or the list reads wrongly; why_new=the tooltip is new (#3); seam=MenuBarIcon.look; no_claim=other
    //   languages (the app is in English)
    func testSeveralEndedSignInsAreListedInThePopoversOrder() {
        // Arrange
        let console = ProviderSnapshot(cards: [card("fake-org-1", title: "fake-owner@example.invalid")],
                                       problems: ["fake-org-1": .signInEnded], connected: true)
        let muse = ProviderSnapshot(cards: [card("muse", title: "Free plan")], problems: ["muse": .signInEnded],
                                    connected: true)

        // Act
        let look = MenuBarIcon.look(codeRabbit: .signInExpired,
                                    providers: [("Claude Console", console), ("Muse", muse)],
                                    dimsWhenASignInEnds: true)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(dimmed: true,
                                              toolTip: "MyUsage\nSign-in ended: CodeRabbit, Claude Console and Muse"))
    }

    // Value: protects=an owner who turned the dimming off keeps the gauge that always looks the same, the rule of
    //   2026-11-27; fails_when=the gauge dims or the tooltip changes with the choice off; why_new=the choice is new
    //   (#3); seam=MenuBarIcon.look; no_claim=the menu item that sets it
    func testTurningTheChoiceOffKeepsThePlainGaugeWhileASignInHasEnded() {
        // Arrange
        let state = UsageState.signInExpired

        // Act
        let look = MenuBarIcon.look(codeRabbit: state, providers: [], dimsWhenASignInEnds: false)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(dimmed: false, toolTip: "MyUsage"))
    }

    // Value: protects=a new installation dims the gauge when a sign-in ends without the owner looking for the
    //   choice; fails_when=the choice starts off; why_new=the choice is new (#3); seam=the preferences;
    //   no_claim=the menu item
    func testANewInstallationDimsTheGaugeWhenASignInEnds() {
        // Arrange
        let defaults = isolatedDefaults()

        // Act
        let appearance = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertTrue(appearance.dimsIcon)
    }

    // Value: protects=the owner's choice to keep the gauge plain survives a relaunch; fails_when=the choice is not
    //   saved, or is read back under another key; why_new=the choice is new (#3); seam=the preferences;
    //   no_claim=the menu item
    func testTurningTheDimmingOffLastsAcrossARelaunch() {
        // Arrange
        let defaults = isolatedDefaults()
        let chosen = PopoverAppearance(defaults: defaults)

        // Act
        chosen.dimsIcon = false
        let relaunched = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertFalse(relaunched.dimsIcon)
        XCTAssertEqual(defaults.object(forKey: "popover-dims-icon-v1") as? Bool, false)
    }
}
