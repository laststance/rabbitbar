import XCTest
@testable import MyUsage

/// What MyUsage reads from muse.ai: how the subscription action is found in the site's script files, how its
/// answer is read, and what the card shows.
///
/// Every script chunk and every response here is synthetic and shaped like the ones CodexBar's provider was
/// written against. Green tests do not show that today's muse.ai build still has these shapes.
final class MuseUsageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_000_000)

    private let appChunk = #"e.A(434304).then(({preloadHatchSettingsData:e})=>e({}))"#
    private let loaderChunk = #"},56115,s=>{s.v(t=>Promise.all(["static/chunks/other.js"]))},434304,s=>{s.v(t=>Promise.all(["static/chunks/settings.js"].map(t=>s.l(t))))}"#
    private let settingsChunk = #"(0,d.createServerReference)("0123456789abcdef0123456789abcdef01234567",d.callServer,void 0,d.findSourceMapURL,"fetchSubscriptionAction")"#

    /// A flight response whose success row carries the given subscription JSON.
    private func flight(_ subscription: String) -> Data {
        Data("0:{\"a\":\"$@1\",\"b\":\"fake-build\"}\n1:{\"success\":true,\"subscription\":\(subscription)}\n".utf8)
    }

    // MARK: Finding the action

    // Value: protects=the script files named by the page are found once each, in order, under both chunk
    //   folders; fails_when=a build that uses the immutable folder finds no chunk; why_new=new provider;
    //   seam=none; no_claim=today's muse.ai page (synthetic HTML)
    func testTheScriptFilesOfThePageAreFoundOnceEachUnderBothChunkFolders() {
        // Arrange
        let page = #"<script src="/_next/static/chunks/app.js"></script><script src="/_next/static/immutable/chunks/0_r6bk9hmz9bl.js"></script><link href="/_next/static/chunks/app.js">"#

        // Act
        let paths = MuseUsage.chunkPaths(in: page)

        // Assert
        XCTAssertEqual(paths, ["static/chunks/app.js", "static/immutable/chunks/0_r6bk9hmz9bl.js"])
    }

    // Value: protects=the settings module leads to its own script file, not to another module's;
    //   fails_when=the loader entry of a neighbouring module is taken; why_new=new provider; seam=none;
    //   no_claim=today's muse.ai build (synthetic chunks)
    func testTheSettingsModuleLeadsToItsOwnScriptFile() throws {
        // Arrange
        let text = appChunk + "\n" + loaderChunk

        // Act
        let module = try XCTUnwrap(MuseUsage.settingsModule(in: text))
        let paths = MuseUsage.loaderPaths(for: module, in: text)

        // Assert
        XCTAssertEqual(module, "434304")
        XCTAssertEqual(paths, ["static/chunks/settings.js"])
    }

    // Value: protects=the action id is read from the script file that names fetchSubscriptionAction, and a
    //   file without it gives none; fails_when=another server action's id is taken; why_new=new provider;
    //   seam=none; no_claim=today's muse.ai build (synthetic chunks)
    func testTheActionIdIsReadFromTheFileThatNamesTheSubscriptionAction() {
        // Arrange
        let other = #"(0,d.createServerReference)("ffffffffffffffffffffffffffffffffffffffff",d.callServer,void 0,d.findSourceMapURL,"fetchSomethingElse")"#

        // Act
        let ids = [MuseUsage.actionID(in: settingsChunk), MuseUsage.actionID(in: other), MuseUsage.actionID(in: appChunk)]

        // Assert
        XCTAssertEqual(ids, ["0123456789abcdef0123456789abcdef01234567", nil, nil])
    }

    // MARK: Reading the answer

    // Value: protects=a free plan's card is titled Free plan and has one Weekly row with the used share and the
    //   time to the reset; fails_when=the percentage, the plan or the reset is read from the wrong field;
    //   why_new=new provider; seam=none; no_claim=muse.ai's real answer (synthetic flight rows)
    func testAFreePlanShowsItsPlanTheUsedShareAndTheTimeToTheReset() throws {
        // Arrange: the reset is three days and two hours after now.
        let body = flight(#"{"tier":{"tierId":"hatch_free","name":"Muse Free","isPaid":false},"usage":{"state":"METERED","percentUsed":9,"resetsAt":1796266400,"quotaStatus":"SUFFICIENT"},"usageRowLabel":"Free plan","usageRowValueLabel":"9% used","topupBalance":0,"agreement":null}"#)

        // Act
        let card = MuseUsage.card(try MuseUsage.subscription(fromFlight: body, now: now), now: now)

        // Assert
        XCTAssertEqual(card.id, "muse")
        XCTAssertEqual(card.title, "Free plan")
        XCTAssertNil(card.badge)
        XCTAssertEqual(card.lines, [.meter(label: "Weekly", usedPercent: 9, value: "9% used",
                                           ends: Date(timeIntervalSince1970: 1_796_266_400), kind: .allowance)])
        XCTAssertEqual(Quota.countdown(to: Date(timeIntervalSince1970: 1_796_266_400), now: now), "3d 2h")
    }

    // Value: protects=a paid plan also shows the tokens that are left; fails_when=the only absolute number
    //   muse.ai reports is dropped; why_new=new provider; seam=none; no_claim=muse.ai's real answer (synthetic)
    func testAPaidPlanAlsoShowsTheTokensThatAreLeft() throws {
        // Arrange
        let body = flight(#"{"tier":{"name":"Maximum"},"usage":{"percentUsed":3.4,"resetsAt":1796266400},"usageRowValueLabel":"3% used (2.8B tokens left)"}"#)

        // Act
        let card = MuseUsage.card(try MuseUsage.subscription(fromFlight: body, now: now), now: now)

        // Assert
        XCTAssertEqual(card.title, "Maximum plan")
        XCTAssertEqual(card.lines, [
            .meter(label: "Weekly", usedPercent: 3.4, value: "3% used", ends: Date(timeIntervalSince1970: 1_796_266_400),
                   kind: .allowance),
            .amount(label: "Tokens left", value: "2.8B")
        ])
    }

    // Value: protects=tokens bought on top of the plan get their own row: muse.ai's name for them, what is left as
    //   it words it, and a bar for the share used; fails_when=the bought tokens are dropped or read from the wrong
    //   field; why_new=issue #16; seam=none; no_claim=muse.ai's real answer for an account with such tokens
    //   (synthetic, in the shape CodexBar reads)
    func testTokensBoughtOnTopOfThePlanShowAsTheirOwnRow() throws {
        // Arrange: 60 of 80 dollars' worth of bought tokens are left.
        let body = flight(#"{"tier":{"name":"Maximum"},"usage":{"percentUsed":3,"resetsAt":1796266400},"usageRowValueLabel":"3% used (2.8B tokens left)","topupBalance":60000000,"topupTotal":80000000,"topupRowLabel":"Additional tokens","topupRowValueLabel":"25% used (1.5B tokens left)"}"#)

        // Act
        let card = MuseUsage.card(try MuseUsage.subscription(fromFlight: body, now: now), now: now)

        // Assert
        XCTAssertEqual(card.lines.last, .meter(label: "Additional tokens", usedPercent: 25, value: "1.5B tokens left",
                                               ends: nil, kind: .credit))
        XCTAssertEqual(card.lines.count, 3)
    }

    // Value: protects=bought tokens that muse.ai words no amount for show their balance in dollars, read in
    //   millionths of a dollar, under a name of MyUsage's own; fails_when=the row shows micro-dollars as dollars, or
    //   no row; why_new=issue #16; seam=none; no_claim=muse.ai's real answer (synthetic, as CodexBar reads it)
    func testBoughtTokensWithoutWordingShowTheirBalanceInDollars() throws {
        // Arrange: none of the 80 dollars' worth is used, and the answer has no label for the row.
        let body = flight(#"{"tier":{"name":"Maximum"},"usage":{"percentUsed":3,"resetsAt":1796266400},"topupBalance":80000000,"topupTotal":80000000,"topupRowValueLabel":null}"#)

        // Act
        let card = MuseUsage.card(try MuseUsage.subscription(fromFlight: body, now: now), now: now)

        // Assert
        XCTAssertEqual(card.lines.last, .meter(label: "Additional tokens", usedPercent: 0, value: "$80.00 left",
                                               ends: nil, kind: .credit))
    }

    // Value: protects=an answer without bought tokens, or with a total of zero, has no row for them;
    //   fails_when=every free plan shows an empty "Additional tokens" row; why_new=issue #16; seam=none;
    //   no_claim=muse.ai's real answer (synthetic)
    func testAnAnswerWithoutBoughtTokensHasNoRowForThem() throws {
        // Arrange
        let bodies = [flight(#"{"usage":{"percentUsed":9},"topupBalance":0}"#),
                      flight(#"{"usage":{"percentUsed":9},"topupBalance":0,"topupTotal":0,"topupRowLabel":"Additional tokens"}"#)]

        // Act
        let topUps = try bodies.map { try MuseUsage.subscription(fromFlight: $0, now: now).topUp }

        // Assert
        XCTAssertEqual(topUps, [nil, nil])
    }

    // Value: protects=without a tier name the plan comes from the row label, a share above 100 is drawn as
    //   100, and an answer that names no plan gives a card without a title; fails_when=the title is wrong or
    //   reads " plan", or the bar overflows; why_new=new provider; seam=none; no_claim=muse.ai's real answer
    func testThePlanFallsBackToTheRowLabelAndTheShareStaysWithinTheBar() throws {
        // Arrange
        let labelled = flight(#"{"usage":{"percentUsed":140},"usageRowLabel":"Power plan"}"#)
        let unnamed = flight(#"{"usage":{"percentUsed":9}}"#)

        // Act
        let subscription = try MuseUsage.subscription(fromFlight: labelled, now: now)
        let titles = [MuseUsage.card(subscription, now: now).title,
                      MuseUsage.card(try MuseUsage.subscription(fromFlight: unnamed, now: now), now: now).title]

        // Assert
        XCTAssertEqual(subscription, MuseUsage.Subscription(percentUsed: 100, resetsAt: nil, plan: "Power", tokensLeft: nil))
        XCTAssertEqual(titles, ["Power plan", ""])
    }

    // Value: protects=a reset time that cannot be right draws no countdown; fails_when=milliseconds or a zero
    //   show as a countdown of years or "now"; why_new=engineering review; seam=none; no_claim=muse.ai's real units
    func testAResetTimeThatCannotBeRightDrawsNoCountdown() throws {
        // Arrange: milliseconds instead of seconds, a time long past, and one within the window.
        let bodies = [flight(#"{"usage":{"percentUsed":9,"resetsAt":1796266400000}}"#),
                      flight(#"{"usage":{"percentUsed":9,"resetsAt":0}}"#),
                      flight(#"{"usage":{"percentUsed":9,"resetsAt":1796003600}}"#)]

        // Act
        let resets = try bodies.map { try MuseUsage.subscription(fromFlight: $0, now: now).resetsAt }

        // Assert
        XCTAssertEqual(resets, [nil, nil, Date(timeIntervalSince1970: 1_796_003_600)])
    }

    // Value: protects=an answer without a success row or without a percentage names the rule muse_response;
    //   fails_when=a changed answer shows 0 % instead of "changed its data"; why_new=new provider; seam=none;
    //   no_claim=none beyond protects
    func testAnAnswerWithoutASuccessRowOrAPercentageNamesItsRule() {
        // Arrange
        let bodies = [Data("1:{\"success\":false}\n".utf8), flight(#"{"usage":{"percentUsed":"9"}}"#),
                      Data("<html>Just a moment</html>".utf8)]

        // Act
        let rules = bodies.map { body -> String? in
            do {
                _ = try MuseUsage.subscription(fromFlight: body, now: now)
                return nil
            } catch let error as MuseUsage.FormatError {
                return error.rule.rawValue
            } catch {
                return "other"
            }
        }

        // Assert
        XCTAssertEqual(rules, ["muse_response", "muse_response", "muse_response"])
    }

    // MARK: Requests

    // Value: protects=the subscription request looks like the page's own: a POST to the site's root with the
    //   action id, the same-origin headers and the sign-in; fails_when=muse.ai answers 403 to a request that
    //   does not look like a browser's; why_new=new provider; seam=none; no_claim=what muse.ai accepts today
    func testTheSubscriptionRequestLooksLikeThePagesOwn() {
        // Arrange
        let action = "0123456789abcdef0123456789abcdef01234567"

        // Act
        let request = MuseUsage.subscriptionRequest(action: action, cookie: "hatch_sess=fake-muse")

        // Assert
        XCTAssertEqual(request.url?.absoluteString, "https://muse.ai/")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.httpBody, Data(#"[{"includeAgreement":true}]"#.utf8))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Next-Action"), action)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/x-component")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://muse.ai")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "text/plain;charset=UTF-8")
        XCTAssertEqual([request.value(forHTTPHeaderField: "Sec-Fetch-Site"), request.value(forHTTPHeaderField: "Sec-Fetch-Mode"),
                        request.value(forHTTPHeaderField: "Sec-Fetch-Dest")], ["same-origin", "cors", "empty"])
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "hatch_sess=fake-muse")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent")?.contains("Chrome/"), true)
    }

    // Value: protects=a script file is fetched without the sign-in; fails_when=the cookies travel to static
    //   files that do not need them; why_new=new provider; seam=none; no_claim=none beyond protects
    func testAScriptFileIsFetchedWithoutTheSignIn() {
        // Arrange
        let path = "static/chunks/settings.js"

        // Act
        let request = MuseUsage.chunkRequest(path: path)

        // Assert
        XCTAssertEqual(request.url?.absoluteString, "https://muse.ai/_next/static/chunks/settings.js")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
    }

    // Value: protects=401 and a redirect to the sign-in host mean signed out, 400, 404 and 409 mean a stale
    //   action, and a 403 means neither, with a bot challenge or without one; fails_when=a deploy reads as
    //   signed out, a sign-out starts a discovery, or a request muse.ai refuses reads as an ended sign-in;
    //   why_new=new provider; the plain 403 by the pre-landing review; seam=none; no_claim=muse.ai's real status codes
    func testSignedOutAStaleActionAndAChallengeAreToldApart() {
        // Arrange
        let replies = [HTTPReply(status: 401), HTTPReply(status: 403),
                       HTTPReply(status: 307, headers: ["Location": "https://auth.muse.ai/login"]),
                       HTTPReply(status: 404), HTTPReply(status: 409), HTTPReply(status: 400),
                       HTTPReply(status: 403, headers: ["x-vercel-mitigated": "challenge"]), HTTPReply(status: 200)]

        // Act
        let signedOut = replies.map(MuseUsage.isSignedOut)
        let stale = replies.map(MuseUsage.isStale)

        // Assert
        XCTAssertEqual(signedOut, [true, false, true, false, false, false, false, false])
        XCTAssertEqual(stale, [false, false, false, true, true, true, false, false])
    }
}
