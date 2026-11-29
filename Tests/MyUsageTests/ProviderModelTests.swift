import AppKit
import SwiftUI
import XCTest
@testable import MyUsage

/// Collects the diagnostics a model records, in place of the unified log.
private final class DiagnosticSink {
    var entries: [UsageReadDiagnostic] = []
}

/// When a further provider reads, what it shows after a press, and what it writes to the log.
@MainActor final class ProviderModelTests: XCTestCase {
    private let text = ProviderText(
        name: "Fake Provider", logName: "fake_provider", subtitle: "Credit", button: "Add Account",
        invitation: "Fake Provider can be shown here.", addHint: "To add another account, sign in to it in Chrome.",
        signInTitle: "Sign In to Fake Provider", signInURL: URL(string: "https://example.invalid/sign-in")!,
        removeTitle: { "Remove \($0.title)" })

    /// A card of an obviously fake account.
    private func card(_ id: String, title: String = "fake-account@example.invalid") -> QuotaCard {
        QuotaCard(id: id, title: title, badge: "Fake",
                  lines: [.meter(label: "Fake credit", usedPercent: 25, value: "$75.00 left", ends: nil, kind: .credit)],
                  retrieved: Date(timeIntervalSince1970: 1_796_000_000))
    }

    private func connected(_ ids: [String] = ["a"]) -> ProviderSnapshot {
        ProviderSnapshot(cards: ids.map { card($0) }, problems: [:], connected: true)
    }

    private func makeModel(_ source: ControlledSource, clock: ManualClock = ManualClock(),
                           log: DiagnosticSink = DiagnosticSink()) -> ProviderModel {
        ProviderModel(source: source, text: text, now: { clock.now }, openInChrome: { _ in .opened },
                      openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { log.entries.append($0) })
    }

    // Value: protects=without a stored sign-in nothing is read before a press; fails_when=opening, Refresh or
    //   the schedule start a read; why_new=new model; seam=none; no_claim=the real stores (scripted source)
    func testAProviderWithoutAStoredSignInReadsNothingByItself() async {
        // Arrange
        let source = ControlledSource()
        let model = makeModel(source)
        await model.restore().value

        // Act
        model.willOpen()
        let refresh = model.refresh()
        let scheduled = model.scheduledRead()

        // Assert
        XCTAssertNil(refresh)
        XCTAssertNil(scheduled)
        XCTAssertEqual(source.calls, ["snapshot"])
        XCTAssertFalse(model.connected)
    }

    // Value: protects=after a relaunch the stored cards are on screen before any request; fails_when=the
    //   section starts empty until the first read ends; why_new=new model; seam=none; no_claim=preferences on disk
    func testTheStoredCardsAreShownAtLaunchWithoutARequest() async {
        // Arrange
        let source = ControlledSource(connected(["a", "b"]))
        let model = makeModel(source)

        // Act
        await model.restore().value

        // Assert
        XCTAssertEqual(model.cards.map(\.id), ["a", "b"])
        XCTAssertTrue(model.connected)
        XCTAssertEqual(source.calls, ["snapshot"])
    }

    // Value: protects=two refreshes at once share one read; fails_when=a second request is sent while one runs;
    //   why_new=new model; seam=none; no_claim=the network (scripted source)
    func testTwoRefreshesWhileOneIsRunningShareOneRead() async throws {
        // Arrange
        let source = ControlledSource(connected())
        let model = makeModel(source)
        await model.restore().value

        // Act
        let first = try XCTUnwrap(model.refresh())
        _ = model.refresh()
        await settle { source.pendingRefreshes == 1 }
        source.finishRefresh(ProviderOutcome(snapshot: connected()))
        await first.value

        // Assert
        XCTAssertEqual(source.calls, ["snapshot", "refresh:refresh"])
        XCTAssertFalse(model.busy)
    }

    // Value: protects=a press during a refresh waits for it and then reads Chrome; fails_when=the press joins
    //   the refresh and never scans; why_new=found by the outside review; seam=none; no_claim=Chrome itself
    func testAPressDuringARefreshWaitsForItAndThenReadsChrome() async throws {
        // Arrange
        let source = ControlledSource(connected())
        let model = makeModel(source)
        await model.restore().value
        _ = try XCTUnwrap(model.refresh())
        await settle { source.pendingRefreshes == 1 }

        // Act
        let press = model.connect()
        let connectsBeforeTheRefreshEnded = source.pendingConnects
        source.finishRefresh(ProviderOutcome(snapshot: connected()))
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(["a", "b"]),
                                             result: .added(count: 1, overLimit: 0, unchecked: 0)))
        await press.value

        // Assert
        XCTAssertEqual(connectsBeforeTheRefreshEnded, 0)
        XCTAssertEqual(source.calls, ["snapshot", "refresh:refresh", "connect"])
        XCTAssertEqual(model.cards.map(\.id), ["a", "b"])
        XCTAssertEqual(model.notice, "Added 1 account.")
    }

    // Value: protects=after a press the popover comes back and still says what the press did;
    //   fails_when=the reopened popover clears the notice or reads again; why_new=found by the outside review;
    //   seam=none; no_claim=the real NSPopover
    func testAfterAPressThePopoverIsAskedBackAndKeepsThePressNotice() async {
        // Arrange
        let source = ControlledSource()
        let model = makeModel(source)
        await model.restore().value
        var shows = 0
        model.onShowRequested = {
            shows += 1
            // AppDelegate starts a visit whenever it shows the popover.
            model.willOpen()
        }

        // Act
        let press = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(), result: .added(count: 1, overLimit: 0, unchecked: 0)))
        await press.value

        // Assert
        XCTAssertEqual(shows, 1)
        XCTAssertEqual(model.notice, "Added 1 account.")
        XCTAssertEqual(source.calls, ["snapshot", "connect"])
        XCTAssertFalse(model.pressing)
    }

    /// Runs one press that ends in `result` and returns the model afterwards.
    private func press(endingIn result: ConnectResult) async -> ProviderModel {
        let source = ControlledSource()
        let model = makeModel(source)
        await model.restore().value
        let press = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: result))
        await press.value
        return model
    }

    // Value: protects=the notice says what was added, what the limit left out and what could not be checked;
    //   fails_when=a mixed press hides skipped accounts; why_new=found by the outside review; seam=none; no_claim=none beyond protects
    func testThePressNoticeSaysWhatWasAddedLeftOutAndNotChecked() async {
        // Arrange
        let results: [ConnectResult] = [.added(count: 2, overLimit: 1, unchecked: 1), .renewed(count: 1, unchecked: 0),
                                        .overLimit(count: 1)]

        // Act
        var notices: [String] = []
        for result in results { notices.append(await press(endingIn: result).notice) }

        // Assert
        XCTAssertEqual(notices, [
            "Added 2 accounts. 1 more was not added: the limit is 8 accounts. 1 sign-in could not be checked.",
            "No new account was found. The sign-in of 1 account was renewed.",
            "No account was added: the limit is 8 accounts. Remove one, then press Add Account."
        ])
    }

    // Value: protects=a press that finds no sign-in offers the sign-in page, and a blocked data folder offers
    //   System Settings; fails_when=the owner is left without a next step; why_new=new model; seam=none; no_claim=none beyond protects
    func testAPressThatCannotReadASignInOffersTheNextStep() async {
        // Arrange
        let results: [ConnectResult] = [.noSignIn, .signInEnded, .chromeDataBlocked, .permissionNeeded]

        // Act
        var offers: [ProviderOffer?] = []
        var notices: [String] = []
        for result in results {
            let model = await press(endingIn: result)
            offers.append(model.offer)
            notices.append(model.notice)
        }

        // Assert
        XCTAssertEqual(offers, [.signIn, .signIn, .openSystemSettings, nil])
        XCTAssertEqual(notices, [
            "No Fake Provider sign-in was found in Chrome. Sign in there, then press Add Account.",
            "The Fake Provider sign-in in Chrome has ended. Sign in again in Chrome, then press Add Account.",
            "macOS blocked MyUsage from Google Chrome’s data. In System Settings, open Privacy & Security, then Files & Folders, and turn on Google Chrome under MyUsage.",
            "MyUsage needs your permission to read the Fake Provider sign-in from Chrome. Press Add Account and choose Always Allow."
        ])
    }

    // Value: protects=opening the popover reads again only when the last read is older than a minute, and
    //   clears the notice of the last visit; fails_when=every open sends requests; why_new=new model; seam=none; no_claim=the network
    func testOpeningThePopoverReadsAgainOnlyWhenTheLastReadIsOlderThanAMinute() async throws {
        // Arrange
        let clock = ManualClock()
        let source = ControlledSource(connected())
        let model = makeModel(source, clock: clock)
        await model.restore().value
        let first = try XCTUnwrap(model.refresh())
        await settle { source.pendingRefreshes == 1 }
        source.finishRefresh(ProviderOutcome(snapshot: connected()))
        await first.value

        // Act
        clock.advance(30)
        model.willOpen()
        let readsAfterThirtySeconds = source.calls.filter { $0.hasPrefix("refresh") }.count
        clock.advance(31)
        model.willOpen()
        await settle { source.pendingRefreshes == 1 }

        // Assert
        XCTAssertEqual(readsAfterThirtySeconds, 1)
        XCTAssertEqual(source.calls, ["snapshot", "refresh:refresh", "refresh:popover"])
        XCTAssertEqual(model.notice, "")
        source.finishRefresh(ProviderOutcome(snapshot: connected()))
    }

    // Value: protects=after a wake a provider reads only when its last read is older than the schedule;
    //   fails_when=every wake sends requests; why_new=new model; seam=none; no_claim=the real wake notification
    func testAfterTheMacWakesAProviderReadsOnlyWhenItsLastReadIsOlderThanTheSchedule() async throws {
        // Arrange
        let clock = ManualClock()
        let source = ControlledSource(connected())
        let model = makeModel(source, clock: clock)
        await model.restore().value
        let first = try XCTUnwrap(model.refresh())
        await settle { source.pendingRefreshes == 1 }
        source.finishRefresh(ProviderOutcome(snapshot: connected()))
        await first.value

        // Act
        clock.advance(10 * 60)
        let soon = model.didWake(interval: 30 * 60)
        clock.advance(21 * 60)
        let late = model.didWake(interval: 30 * 60)
        await settle { source.pendingRefreshes == 1 }

        // Assert
        XCTAssertNil(soon)
        XCTAssertNotNil(late)
        XCTAssertEqual(source.calls, ["snapshot", "refresh:refresh", "refresh:scheduled"])
        source.finishRefresh(ProviderOutcome(snapshot: connected()))
    }

    // Value: protects=Remove takes exactly that account's card away; fails_when=another card goes or the card
    //   stays; why_new=new model; seam=none; no_claim=the Keychain (scripted source)
    func testRemovingAnAccountTakesItsCardAway() async {
        // Arrange
        let source = ControlledSource(connected(["a", "b"]))
        let model = makeModel(source)
        await model.restore().value

        // Act
        await model.remove("b").value

        // Assert
        XCTAssertEqual(model.cards.map(\.id), ["a"])
        XCTAssertEqual(source.calls, ["snapshot", "remove:b"])
    }

    // Value: protects=each account's read writes one line that starts with provider= and names nothing that
    //   identifies the owner; fails_when=a title, an id or a cookie reaches the log; why_new=new log fields;
    //   seam=none; no_claim=the unified log itself
    func testEveryReadWritesOneLineForEachAccountWithNothingIdentifying() async throws {
        // Arrange
        let log = DiagnosticSink()
        let source = ControlledSource(connected(["a", "b"]))
        let model = makeModel(source, log: log)
        await model.restore().value
        let read = try XCTUnwrap(model.refresh())
        await settle { source.pendingRefreshes == 1 }

        // Act
        source.finishRefresh(ProviderOutcome(
            snapshot: ProviderSnapshot(cards: [card("a"), card("b")], problems: ["b": .signInEnded], connected: true),
            events: [ProviderEvent(account: 1, code: .ready, detail: nil),
                     ProviderEvent(account: 2, code: .signInExpired, detail: nil)]))
        await read.value

        // Assert
        let lines = log.entries.map(\.line)
        let pattern = #"^provider=fake_provider account=[12] trigger=refresh outcome=(ready|sign_in_expired) duration_ms=\d+ request_id=[0-9A-F-]{36} version=9\.9\.9$"#
        XCTAssertEqual(lines.count, 2)
        for line in lines { XCTAssertNotNil(line.range(of: pattern, options: .regularExpression), line) }
        XCTAssertEqual(log.entries.map(\.account), [1, 2])
        XCTAssertFalse(lines.joined().contains("fake-account@example.invalid"))
        XCTAssertEqual(Set(log.entries.map(\.requestID)).count, 1)
    }

    // Value: protects=a card that could not be refreshed says what to do next; fails_when=a problem shows no
    //   next step, as the access-denied caption first did; why_new=found by the DX review; seam=none; no_claim=popover layout
    func testACardThatCouldNotBeRefreshedSaysWhatToDoNext() {
        // Arrange
        let problems: [QuotaProblem] = [.signInEnded, .accessDenied, .formatChanged(rule: "muse_action"),
                                        .unavailable(status: "503"), .offline, .unexpected(code: "keychain:locked")]

        // Act
        let captions = problems.map { ProviderModel.caption(for: $0, provider: "Muse", button: "Connect Muse") }

        // Assert
        XCTAssertEqual(captions, [
            "Sign-in ended. Sign in in Chrome, then press Connect Muse.",
            "This sign-in cannot read billing. Ask the organization’s owner for billing access, or remove this account.",
            "Muse changed its data. MyUsage needs an update. Rule: muse_action",
            "Muse couldn’t be read right now. Showing the last reading. Press Refresh to try again later.",
            "Couldn’t reach Muse. Showing the last reading. Check the connection, then press Refresh.",
            "Unexpected error. The log has the details. Press Refresh to try again."
        ])
    }

    // MARK: All providers together

    // Value: protects=a press that could not read says how to try again with the button, and never claims a
    //   "last reading" that a first press does not have; fails_when=a first press while offline reads
    //   "Showing the last reading", or points at Refresh, which is off before the first account;
    //   why_new=found while reading the drawn notices; seam=none; no_claim=the drawn text
    func testAPressThatCouldNotReadSaysHowToTryAgainWithTheButton() async {
        // Arrange
        let results: [ConnectResult] = [.problem(.offline), .problem(.unavailable(status: "503")),
                                        .unexpected(code: "keychain:add:-25299"),
                                        .problem(.formatChanged(rule: "console_amount"))]

        // Act
        var notices: [String] = []
        for result in results { notices.append(await press(endingIn: result).notice) }

        // Assert
        XCTAssertEqual(notices, [
            "Couldn’t reach Fake Provider. Check the connection, then press Add Account again.",
            "Fake Provider didn’t answer the request (503). Press Add Account again later.",
            "Unexpected error. The log has the details. Press Add Account to try again.",
            "Fake Provider changed its data. MyUsage needs an update. Rule: console_amount"
        ])
    }

    // Value: protects=a single-account provider shows its button again when its card says the sign-in ended,
    //   and hides it while the card reads; a provider with several accounts always shows it;
    //   fails_when=an ended Muse card names Connect Muse and the button is not there; why_new=named by the
    //   outside review of the plan (O10); seam=none; no_claim=the drawn section
    func testAnEndedSingleAccountCardBringsTheProvidersButtonBack() async {
        // Arrange: Muse has one account and no hint for adding more; the fake provider has several.
        let single = ProviderText(
            name: "Fake Single", logName: "fake_single", subtitle: "Usage", button: "Connect Fake Single",
            invitation: "Fake Single can be shown here.", addHint: nil, signInTitle: "Sign In to Fake Single",
            signInURL: URL(string: "https://example.invalid/sign-in")!, removeTitle: { _ in "Disconnect Fake Single" })
        func model(_ text: ProviderText, _ snapshot: ProviderSnapshot) async -> ProviderModel {
            let model = ProviderModel(source: ControlledSource(snapshot), text: text, openInChrome: { _ in .opened },
                                      openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in })
            await model.restore().value
            return model
        }
        let ended = ProviderSnapshot(cards: [card("a")], problems: ["a": .signInEnded], connected: true)
        let offline = ProviderSnapshot(cards: [card("a")], problems: ["a": .offline], connected: true)

        // Act
        let offers = [await model(single, ProviderSnapshot()).offersButton,
                      await model(single, connected()).offersButton,
                      await model(single, offline).offersButton,
                      await model(single, ended).offersButton,
                      await model(text, connected()).offersButton]

        // Assert
        XCTAssertEqual(offers, [true, false, false, true, true])
    }

    // Value: protects=the section's "Retrieved" line speaks for the cards that were refreshed; a card that
    //   could not be refreshed shows its own date once; fails_when=a stale card's date is shown twice, or the
    //   section claims a retrieval no card had; why_new=seen in the drawn popover; seam=none; no_claim=the drawn text
    func testTheRetrievedLineLeavesOutCardsThatCouldNotBeRefreshed() async {
        // Arrange: card a was read an hour before card b; one section has both, in the other b is stale.
        let early = Date(timeIntervalSince1970: 1_796_000_000)
        let late = Date(timeIntervalSince1970: 1_796_003_600)
        let cards = [QuotaCard(id: "a", title: "fake-a@example.invalid", badge: nil, lines: [], retrieved: early),
                     QuotaCard(id: "b", title: "fake-b@example.invalid", badge: nil, lines: [], retrieved: late)]
        let healthy = makeModel(ControlledSource(ProviderSnapshot(cards: cards, problems: [:], connected: true)))
        let mixed = makeModel(ControlledSource(ProviderSnapshot(cards: cards, problems: ["a": .signInEnded], connected: true)))
        let stale = makeModel(ControlledSource(ProviderSnapshot(cards: cards, problems: ["a": .offline, "b": .offline],
                                                                connected: true)))

        // Act
        for model in [healthy, mixed, stale] { await model.restore().value }

        // Assert
        XCTAssertEqual([healthy.retrieved, mixed.retrieved, stale.retrieved], [early, late, nil])
    }

    // Value: protects=Refresh is off while nothing holds a sign-in and on as soon as one provider does, also
    //   without CodeRabbit; fails_when=a Console-only owner cannot refresh, or Refresh reads at first launch;
    //   why_new=found by the outside review; seam=none; no_claim=the drawn button
    func testRefreshIsOfferedAsSoonAsAnyProviderHoldsASignIn() async {
        // Arrange
        let model = makeModel(ControlledSource(connected()))
        let hub = ProviderHub(models: [model])
        let before = hub.mayRefresh

        // Act
        await model.restore().value
        let enabled = [
            PopoverView.refreshEnabled(codeRabbitEnrolled: false, providersConnected: before, busy: false),
            PopoverView.refreshEnabled(codeRabbitEnrolled: false, providersConnected: hub.mayRefresh, busy: false),
            PopoverView.refreshEnabled(codeRabbitEnrolled: true, providersConnected: false, busy: false),
            PopoverView.refreshEnabled(codeRabbitEnrolled: true, providersConnected: true, busy: true)
        ]

        // Assert
        XCTAssertEqual(enabled, [false, true, true, false])
    }

    // Value: protects=on a screen 700 pt high the sections get 480 pt, and never less than 240 pt;
    //   fails_when=the popover grows past the screen; why_new=new cap; seam=none; no_claim=the drawn popover
    func testTheSectionsGetTheScreenHeightMinusItsMarginAndTheFixedParts() {
        // Arrange
        let heights: [CGFloat] = [700, 1_116, 300]

        // Act
        let caps = heights.map { ProviderHub.sectionsCap(forVisibleHeight: $0) }

        // Assert
        XCTAssertEqual(caps, [480, 896, 240])
    }

    // Value: protects=with many cards on a screen 700 pt high the popover stays within 580 pt and scrolls;
    //   fails_when=the popover is taller than the screen allows; why_new=new sections; seam=none;
    //   no_claim=a real NSPopover on a real screen (off-screen hosting view)
    func testWithManyCardsThePopoverStaysWithinTheScreen() async {
        // Arrange
        _ = NSApplication.shared
        let defaults = isolatedDefaults()
        let codeRabbit = UsageModel(session: ControlledSession(launchStatus: SessionStatus(enrolled: false, owner: nil,
                                                                                           signedInUntil: nil)),
                                    defaults: defaults, cacheFailureDirectory: testCacheDirectory(for: defaults),
                                    recordDiagnostic: { _ in })
        let model = makeModel(ControlledSource(connected((1...8).map { "account-\($0)" })))
        await model.restore().value
        let hub = ProviderHub(models: [model])
        hub.visibleHeight = 700

        // Act
        let height = laidOutHeight(of: PopoverView(model: codeRabbit, hub: hub))

        // Assert
        XCTAssertLessThanOrEqual(height, 580)
        XCTAssertGreaterThan(height, 480)
    }

    /// Lays the popover out off screen and returns the height it settles at.
    ///
    /// It is not `async`: SwiftUI measures the sections over a few turns of the run loop, and the run loop can
    /// only be turned from synchronous code.
    private func laidOutHeight(of view: PopoverView) -> CGFloat {
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 350, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = hosting
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        return hosting.fittingSize.height
    }
}
