import XCTest
@testable import MyUsage

/// How a stored sign-in of the Claude Console or Muse follows a cookie the service renews in a reply.
///
/// Replies, the Keychain and Chrome are scripted. Every cookie value and identity is fake.
final class CookieTakeOverTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_000_000)

    private func session(_ value: String, expires: Date? = nil) -> SiteCookieSession {
        SiteCookieSession(cookies: [SiteCookie(name: "sessionKey", value: value, expires: expires)])
    }

    // MARK: Which cookies are taken over

    // Value: protects=a cookie of the sign-in that a reply sets to a new value replaces the stored one, with its
    //   expiry; fails_when=MyUsage keeps sending the value it took from Chrome; why_new=issue #16 ("Take over
    //   Set-Cookie"); seam=none; no_claim=whether the Console or muse.ai renew their cookies at all
    func testACookieOfTheSignInThatAReplySetsAnewReplacesTheStoredValue() {
        // Arrange
        let stored = session("fake-old", expires: now.addingTimeInterval(86_400))
        let reply = [ReplyCookie(name: "sessionKey", value: "fake-new", expires: now.addingTimeInterval(30 * 86_400))]

        // Act
        let renewed = stored.renewed(by: reply, now: now)

        // Assert
        XCTAssertEqual(renewed, session("fake-new", expires: now.addingTimeInterval(30 * 86_400)))
    }

    // Value: protects=a deleted cookie, an expired one and a cookie the sign-in does not hold change nothing;
    //   fails_when=a reply that clears the cookie empties the stored sign-in, or a tracking cookie joins it;
    //   why_new=issue #16 ("Take over Set-Cookie"); seam=none; no_claim=the services' real replies
    func testADeletionAnExpiredCookieAndAForeignCookieChangeNothing() {
        // Arrange
        let stored = session("fake-old", expires: now.addingTimeInterval(86_400))
        let reply = [ReplyCookie(name: "sessionKey", value: "", expires: nil),
                     ReplyCookie(name: "sessionKey", value: "fake-expired", expires: now.addingTimeInterval(-1)),
                     ReplyCookie(name: "fake-tracker", value: "fake-tracking", expires: nil)]

        // Act
        let renewed = stored.renewed(by: reply, now: now)

        // Assert
        XCTAssertEqual(renewed, stored)
    }

    // Value: protects=a cookie whose value stays is taken over when its expiry moves a day or more later, and not
    //   for less, so a service that renews the expiry in every reply causes no Keychain write per read;
    //   fails_when=the stored sign-in ends at the old expiry, or every read writes the Keychain; why_new=issue #16
    //   ("Take over Set-Cookie"); seam=none; no_claim=how often the services renew an expiry
    func testTheSameValueIsTakenOverOnlyWhenItsExpiryMovesADayLater() {
        // Arrange
        let stored = session("fake-same", expires: now.addingTimeInterval(86_400))
        let hourLater = [ReplyCookie(name: "sessionKey", value: "fake-same", expires: now.addingTimeInterval(90_000))]
        let dayLater = [ReplyCookie(name: "sessionKey", value: "fake-same", expires: now.addingTimeInterval(172_800))]

        // Act
        let renewals = [stored.renewed(by: hourLater, now: now), stored.renewed(by: dayLater, now: now)]

        // Assert
        XCTAssertEqual(renewals, [stored, session("fake-same", expires: now.addingTimeInterval(172_800))])
    }

    // MARK: The Claude Console

    // Value: protects=a cookie the Console renews during a refresh is kept for every account of that sign-in, so
    //   the second organization is read with the new value; fails_when=the stored sign-in keeps the old value and
    //   the cards say the sign-in ended once the Console stops accepting it; why_new=issue #16 ("Take over
    //   Set-Cookie"); seam=none; no_claim=whether the real Console renews sessionKey (scripted replies)
    func testARefreshKeepsTheCookieTheConsoleRenewedForEveryAccountOfThatSignIn() async throws {
        // Arrange: one sign-in reads two organizations. At the refresh the Console renews it in its first answer
        // and refuses the old value from then on.
        let orgA = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let orgB = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
        let list = #"[{"uuid": "\#(orgA)", "name": "Fake Org A", "capabilities": ["api"]}, {"uuid": "\#(orgB)", "name": "Fake Org B", "capabilities": ["api"]}]"#
        let credits = #"{"amount": 0, "promo_tranches": [{"name": "API credit (Fake)", "granted_amount_minor_units": 20000, "remaining_amount_minor_units": 20000, "expires_at": "2099-01-01T00:00:00Z"}]}"#
        let renewedUntil = now.addingTimeInterval(30 * 86_400)
        // The press reads both organizations with the old value, before any renewal.
        let transport = ScriptedSiteTransport { request in
            let path = request.url?.path ?? ""
            if path == "/api/organizations" { return HTTPReply(status: 200, body: Data(list.utf8)) }
            if path.hasSuffix("/prepaid/credits") { return HTTPReply(status: 200, body: Data(credits.utf8)) }
            return HTTPReply(status: 404)
        }
        let secrets = CountingSecretStore()
        let clock = now
        let accounts = ClaudeConsoleAccounts(defaults: isolatedDefaults(), secrets: secrets,
                                             cookies: ScriptedSiteCookieStore([session("fake-session-a")]),
                                             transport: transport, userAgent: "MyUsage/9.9.9", clock: { clock })
        _ = await accounts.connect(now: now)
        transport.answer { request in
            switch (request.value(forHTTPHeaderField: "Cookie") ?? "", request.url?.path ?? "") {
            case ("sessionKey=fake-session-a", "/api/organizations/\(orgA)/prepaid/credits"):
                return HTTPReply(status: 200, cookies: [ReplyCookie(name: "sessionKey", value: "fake-session-a2",
                                                                    expires: renewedUntil)], body: Data(credits.utf8))
            case ("sessionKey=fake-session-a2", "/api/organizations/\(orgB)/prepaid/credits"):
                return HTTPReply(status: 200, body: Data(credits.utf8))
            case (_, "/api/bootstrap"):
                return HTTPReply(status: 404)
            default:
                return HTTPReply(status: 401)
            }
        }

        // Act
        let outcome = await accounts.refresh(.scheduled, now: now)

        // Assert
        XCTAssertEqual(outcome.snapshot.problems, [:])
        let stored = try [orgA, orgB].map { id -> String? in
            let data = try XCTUnwrap(secrets.load(ClaudeConsoleAccounts.secretName(id)))
            return try JSONDecoder().decode(SiteCookieSession.self, from: data).header(now: now)
        }
        XCTAssertEqual(stored, ["sessionKey=fake-session-a2", "sessionKey=fake-session-a2"])
    }

    // Value: protects=an account removed since the last press comes back with the cookie the Console renewed later
    //   in the same press; fails_when=it is stored with the cookie Chrome gave, which the Console may refuse from
    //   then on; why_new=the cookie take-over and the accounts that come back last (#16) meet in one press;
    //   seam=none; no_claim=whether the real Console renews sessionKey (scripted replies)
    func testAnAccountThatComesBackKeepsTheCookieTheConsoleRenewedLaterInThePress() async throws {
        // Arrange: one sign-in reads two organizations. The first was removed, so it comes back after the second,
        // and the reply for the second renews the cookie.
        let orgA = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let orgB = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
        let list = #"[{"uuid": "\#(orgA)", "name": "Fake Org A", "capabilities": ["api"]}, {"uuid": "\#(orgB)", "name": "Fake Org B", "capabilities": ["api"]}]"#
        let credits = #"{"amount": 0, "promo_tranches": [{"name": "API credit (Fake)", "granted_amount_minor_units": 20000, "remaining_amount_minor_units": 20000, "expires_at": "2099-01-01T00:00:00Z"}]}"#
        let renewedUntil = now.addingTimeInterval(30 * 86_400)
        let transport = ScriptedSiteTransport { request in
            let path = request.url?.path ?? ""
            if path == "/api/organizations" { return HTTPReply(status: 200, body: Data(list.utf8)) }
            if path.hasSuffix("/prepaid/credits") { return HTTPReply(status: 200, body: Data(credits.utf8)) }
            return HTTPReply(status: 404)
        }
        let secrets = CountingSecretStore()
        let clock = now
        let accounts = ClaudeConsoleAccounts(defaults: isolatedDefaults(), secrets: secrets,
                                             cookies: ScriptedSiteCookieStore([session("fake-session-a")]),
                                             transport: transport, userAgent: "MyUsage/9.9.9", clock: { clock })
        _ = await accounts.connect(now: now)
        _ = await accounts.remove(orgA)
        transport.answer { request in
            let path = request.url?.path ?? ""
            if path == "/api/organizations" { return HTTPReply(status: 200, body: Data(list.utf8)) }
            if path == "/api/organizations/\(orgB)/prepaid/credits" {
                return HTTPReply(status: 200, cookies: [ReplyCookie(name: "sessionKey", value: "fake-session-a2",
                                                                    expires: renewedUntil)], body: Data(credits.utf8))
            }
            if path.hasSuffix("/prepaid/credits") { return HTTPReply(status: 200, body: Data(credits.utf8)) }
            return HTTPReply(status: 404)
        }

        // Act
        _ = await accounts.connect(now: now)

        // Assert
        let stored = try [orgA, orgB].map { id -> String? in
            let data = try XCTUnwrap(secrets.load(ClaudeConsoleAccounts.secretName(id)))
            return try JSONDecoder().decode(SiteCookieSession.self, from: data).header(now: now)
        }
        XCTAssertEqual(stored, ["sessionKey=fake-session-a2", "sessionKey=fake-session-a2"])
    }
}
