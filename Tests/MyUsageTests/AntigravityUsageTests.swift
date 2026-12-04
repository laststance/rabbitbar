import XCTest
@testable import MyUsage

/// A reply shaped like the one Antigravity 2.38.0 sent on 2026-12-05, with round numbers. The second group's
/// five-hour limit has no `resetTime`, as in the real reply.
private let fakeReply = Data("""
{"response":{"groups":[{"displayName":"Gemini Models","description":"fake","buckets":[{"bucketId":"gemini-weekly","displayName":"Weekly Limit Remaining","window":"weekly","remainingFraction":0.25,"resetTime":"2026-12-09T06:28:32Z"},{"bucketId":"gemini-5h","displayName":"Five Hour Limit Remaining","window":"5h","remainingFraction":0.75,"resetTime":"2026-12-04T21:01:04Z"}]},{"displayName":"Claude and GPT models","buckets":[{"bucketId":"3p-weekly","window":"weekly","remainingFraction":0.5,"resetTime":"2026-12-09T10:10:03Z"},{"bucketId":"3p-5h","window":"5h","remainingFraction":1}]}]}}
""".utf8)

private func fakeHub(port: Int, token: String = "fake-csrf-token-one") -> AntigravityUsage.Hub {
    AntigravityUsage.Hub(pid: 4242, httpPort: port, csrfToken: token)
}

private func freshDefaults() -> UserDefaults {
    let name = "io.laststance.MyUsage.tests.antigravity.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

/// Lists the servers a test says are running.
private final class ScriptedHubs: AntigravityHubSource, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [AntigravityUsage.Hub]
    init(_ list: [AntigravityUsage.Hub]) { self.list = list }
    func set(_ list: [AntigravityUsage.Hub]) { lock.withLock { self.list = list } }
    func hubs() -> [AntigravityUsage.Hub] { lock.withLock { list } }
}

/// Answers every request itself, so no test reaches the loopback address.
private final class LoopbackProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class AntigravityUsageTests: XCTestCase {
    private let hubFile = Data(#"{"pid":19430,"httpsPort":51730,"httpPort":51731,"lsVersion":"2.38.0","csrfToken":"fake-csrf-token-one"}"#.utf8)

    // MARK: Hub file and request

    func testTheHubFileGivesTheProcessThePlainHTTPPortAndTheToken() {
        // Arrange: the file Antigravity's language server writes.

        // Act
        let hub = AntigravityUsage.hub(from: hubFile)

        // Assert
        XCTAssertEqual(hub, AntigravityUsage.Hub(pid: 19430, httpPort: 51731, csrfToken: "fake-csrf-token-one"))
    }

    func testAHubFileWithoutAUsablePortOrTokenIsNotAServer() {
        // Arrange
        let files = [#"{"pid":19430,"httpPort":51731}"#,
                     #"{"pid":19430,"csrfToken":"fake-csrf-token-one"}"#,
                     #"{"httpPort":51731,"csrfToken":"fake-csrf-token-one"}"#,
                     #"{"pid":19430,"httpPort":0,"csrfToken":"fake-csrf-token-one"}"#,
                     #"{"pid":19430,"httpPort":70000,"csrfToken":"fake-csrf-token-one"}"#,
                     #"{"pid":1,"httpPort":51731,"csrfToken":"fake-csrf-token-one"}"#,
                     #"{"pid":19430,"httpPort":51731,"csrfToken":"short"}"#,
                     #"{"pid":19430,"httpPort":51731,"csrfToken":"fake token\r\nX-Evil: 1"}"#,
                     #"{"pid":19430,"httpPort":"51731","csrfToken":"fake-csrf-token-one"}"#,
                     "not json"]

        // Act
        let hubs = files.map { AntigravityUsage.hub(from: Data($0.utf8)) }

        // Assert
        XCTAssertEqual(hubs, Array(repeating: nil, count: 10))
    }

    func testTheRequestPostsAnEmptyObjectToTheLoopbackPortWithTheToken() throws {
        // Arrange
        let hub = fakeHub(port: 51731)

        // Act
        let request = AntigravityUsage.request(hub: hub)

        // Assert
        XCTAssertEqual(request.url?.absoluteString,
                       "http://127.0.0.1:51731/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.httpBody, Data("{}".utf8))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Codeium-Csrf-Token"), "fake-csrf-token-one")
    }

    func testAHubIsNeverPrintedWithItsToken() {
        // Arrange
        let hub = fakeHub(port: 51731)

        // Act
        let printed = "\(hub) \(String(reflecting: hub))"

        // Assert
        XCTAssertEqual(printed, "Hub(pid: 4242, httpPort: 51731) Hub(pid: 4242, httpPort: 51731)")
    }

    // MARK: Reply

    func testTheReplyBecomesOneGroupForEachFamilyWithWeeklyBeforeFiveHour() throws {
        // Arrange: the five-hour limit comes first in the reply of the first group.
        let reply = Data(#"{"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"bucketId":"gemini-5h","window":"5h","remainingFraction":0.75},{"bucketId":"gemini-weekly","window":"weekly","remainingFraction":0.25}]}]}}"#.utf8)

        // Act
        let groups = try XCTUnwrap(AntigravityUsage.groups(from: reply))

        // Assert
        XCTAssertEqual(groups.map(\.name), ["Gemini Models"])
        XCTAssertEqual(groups.map(\.id), ["gemini"])
        XCTAssertEqual(groups[0].buckets.map(\.window), [.weekly, .fiveHour])
        XCTAssertEqual(groups[0].buckets.map(\.remaining), [0.25, 0.75])
    }

    func testALimitWithoutARemainingShareReadsAsUsedUpAndOneWithoutAResetTimeHasNoCountdown() throws {
        // Arrange: protobuf JSON leaves out a field that equals its default.
        let reply = Data(#"{"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"bucketId":"gemini-weekly","window":"weekly"},{"bucketId":"gemini-5h","window":"5h","remainingFraction":1}]}]}}"#.utf8)

        // Act
        let group = try XCTUnwrap(AntigravityUsage.groups(from: reply)?.first)
        let card = AntigravityUsage.card(group, now: Date(timeIntervalSince1970: 1_796_400_000))

        // Assert
        XCTAssertEqual(card.lines, [
            .meter(label: "Weekly", usedPercent: 100, value: "0% left", ends: nil, kind: .allowance),
            .meter(label: "5-hour", usedPercent: 0, value: "100% left", ends: nil, kind: .allowance)])
    }

    func testAWindowThatIsNeitherWeeklyNorFiveHourIsLeftOutAndAGroupWithNoLimitIsDropped() throws {
        // Arrange
        let reply = Data(#"{"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"bucketId":"gemini-daily","window":"daily","remainingFraction":0.5},{"bucketId":"gemini-weekly","window":"weekly","remainingFraction":0.5}]},{"displayName":"Other","buckets":[{"window":"monthly","remainingFraction":0.5}]}]}}"#.utf8)

        // Act
        let groups = try XCTUnwrap(AntigravityUsage.groups(from: reply))

        // Assert
        XCTAssertEqual(groups.map(\.name), ["Gemini Models"])
        XCTAssertEqual(groups[0].buckets.map(\.window), [.weekly])
    }

    func testAReplyWithoutAUsableGroupIsNotAReading() {
        // Arrange
        let replies = [#"{}"#, #"{"response":{}}"#, #"{"response":{"groups":[]}}"#,
                       #"{"response":{"groups":[{"displayName":"Gemini Models","buckets":[]}]}}"#,
                       #"{"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"window":"weekly","remainingFraction":"half"}]}]}}"#,
                       "[]"]

        // Act
        let groups = replies.map { AntigravityUsage.groups(from: Data($0.utf8)) }

        // Assert
        XCTAssertEqual(groups.count, 6)
        XCTAssertEqual(groups.compactMap { $0 }.count, 0)
    }

    func testAGroupWithoutABucketIdPrefixGetsASlugOfItsNameForItsCardId() throws {
        // Arrange
        let reply = Data(#"{"response":{"groups":[{"displayName":"Claude and GPT models","buckets":[{"window":"weekly","remainingFraction":0.5}]}]}}"#.utf8)

        // Act
        let group = try XCTUnwrap(AntigravityUsage.groups(from: reply)?.first)

        // Assert
        XCTAssertEqual(AntigravityUsage.card(group, now: Date(timeIntervalSince1970: 0)).id, "antigravity:claude-and-gpt-models")
    }

    func testTwoGroupsWithOneBucketPrefixKeepTwoCardsWithTwoIds() throws {
        // Arrange
        let reply = Data(#"{"response":{"groups":[{"displayName":"A","buckets":[{"bucketId":"x-weekly","window":"weekly","remainingFraction":0.5}]},{"displayName":"B","buckets":[{"bucketId":"x-weekly","window":"weekly","remainingFraction":0.5}]}]}}"#.utf8)

        // Act
        let ids = try XCTUnwrap(AntigravityUsage.groups(from: reply)).map(\.id)

        // Assert
        XCTAssertEqual(ids, ["x", "x-2"])
    }

    // MARK: Words

    @MainActor func testTheSentencesNameAntigravityAndNotChromeOrTheNetwork() {
        // Arrange
        let button = "Connect Antigravity"

        // Act
        let sentences = [
            ProviderModel.caption(for: .signInEnded, provider: "Antigravity", button: button),
            ProviderModel.caption(for: .unavailable(status: "not_running"), provider: "Antigravity", button: button),
            ProviderModel.pressCaption(for: .unavailable(status: "not_running"), provider: "Antigravity", button: button),
            ProviderModel.pressCaption(for: .offline, provider: "Antigravity", button: button),
            ProviderModel.caption(for: .signInEnded, provider: "Muse", button: "Connect Muse")]

        // Assert
        XCTAssertEqual(sentences, [
            "Sign in to Antigravity, then press Connect Antigravity.",
            "Antigravity isn’t open. Open Antigravity, then press Refresh.",
            "Antigravity isn’t open. Open Antigravity, then press Connect Antigravity again.",
            "Couldn’t reach Antigravity. Open Antigravity, then press Connect Antigravity again.",
            "Sign-in ended. Sign in in Chrome, then press Connect Muse."])
    }

    @MainActor func testTheMenuOffersOneDisconnectAntigravityWhateverTheNumberOfCards() async throws {
        // Arrange
        let groups = try XCTUnwrap(AntigravityUsage.groups(from: fakeReply))
        let cards = groups.map { AntigravityUsage.card($0, now: Date(timeIntervalSince1970: 1_796_400_000)) }
        let model = ProviderModel(source: ControlledSource(ProviderSnapshot(cards: cards, problems: [:], connected: true)),
                                  text: AntigravityUsage.text, openInChrome: { _ in .opened }, openSettings: { _ in true },
                                  version: "9.9.9", recordDiagnostic: { _ in })

        // Act
        await model.restore().value

        // Assert
        XCTAssertEqual(model.removals.map(\.title), ["Disconnect Antigravity"])
        XCTAssertEqual(model.removals.map(\.id), ["antigravity"])
    }

    // MARK: Hub folder

    func testOnlyTheHubFilesOfLiveProcessesCountAndTheNewestComesFirst() throws {
        // Arrange: two live servers, one dead one, a file that is not a hub file and a damaged one.
        let folder = FileManager.default.temporaryDirectory.appending(path: "myusage-test-hubs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func write(_ name: String, pid: Int, port: Int, modified: TimeInterval) throws {
            let text = #"{"pid":\#(pid),"httpPort":\#(port),"csrfToken":"fake-csrf-token-one"}"#
            let url = folder.appending(path: name)
            try Data(text.utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: url.path)
        }
        try write("hub_50001.json", pid: 111, port: 50001, modified: 1_000)
        try write("hub_50002.json", pid: 222, port: 50002, modified: 2_000)
        try write("hub_50003.json", pid: 333, port: 50003, modified: 3_000)
        try write("notes.json", pid: 222, port: 50004, modified: 4_000)
        try Data("damaged".utf8).write(to: folder.appending(path: "hub_50005.json"))
        let source = AntigravityHubFolder(folder: folder, isAlive: { $0 == 111 || $0 == 222 })

        // Act
        let ports = source.hubs().map(\.httpPort)

        // Assert
        XCTAssertEqual(ports, [50002, 50001])
    }

    func testAMissingHubFolderMeansAntigravityIsNotRunning() {
        // Arrange
        let source = AntigravityHubFolder(folder: FileManager.default.temporaryDirectory.appending(path: "myusage-no-such-\(UUID().uuidString)"),
                                          isAlive: { _ in true })

        // Act
        let hubs = source.hubs()

        // Assert
        XCTAssertEqual(hubs, [])
    }
}

final class AntigravityQuotaTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_400_000)

    func testConnectShowsBothGroupsWithTheShareLeftAndTheTimeUntilTheReset() async {
        // Arrange
        let transport = ScriptedSiteTransport { _ in HTTPReply(status: 200, body: fakeReply) }
        let quota = AntigravityQuota(defaults: freshDefaults(), hubs: ScriptedHubs([fakeHub(port: 51731)]), transport: transport)

        // Act
        let outcome = await quota.connect(now: now)

        // Assert
        XCTAssertEqual(outcome.result, .connected)
        XCTAssertEqual(outcome.events, [ProviderEvent(account: nil, code: .ready, detail: nil)])
        XCTAssertTrue(outcome.snapshot.connected)
        XCTAssertEqual(outcome.snapshot.cards.map(\.id), ["antigravity:gemini", "antigravity:3p"])
        XCTAssertEqual(outcome.snapshot.cards.map(\.title), ["Gemini Models", "Claude and GPT models"])
        XCTAssertEqual(outcome.snapshot.cards[0].lines, [
            .meter(label: "Weekly", usedPercent: 75, value: "25% left", ends: Date(timeIntervalSince1970: 1_796_797_712), kind: .allowance),
            .meter(label: "5-hour", usedPercent: 25, value: "75% left", ends: Date(timeIntervalSince1970: 1_796_418_064), kind: .allowance)])
        XCTAssertEqual(outcome.snapshot.cards[1].lines, [
            .meter(label: "Weekly", usedPercent: 50, value: "50% left", ends: Date(timeIntervalSince1970: 1_796_811_003), kind: .allowance),
            .meter(label: "5-hour", usedPercent: 0, value: "100% left", ends: nil, kind: .allowance)])
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(transport.requests.first?.value(forHTTPHeaderField: "X-Codeium-Csrf-Token"), "fake-csrf-token-one")
    }

    func testTheLastReadingSurvivesARestartWithoutAnyRequest() async {
        // Arrange
        let defaults = freshDefaults()
        let first = AntigravityQuota(defaults: defaults, hubs: ScriptedHubs([fakeHub(port: 51731)]),
                                     transport: ScriptedSiteTransport { _ in HTTPReply(status: 200, body: fakeReply) })
        _ = await first.connect(now: now)
        let transport = ScriptedSiteTransport()
        let second = AntigravityQuota(defaults: defaults, hubs: ScriptedHubs([]), transport: transport)

        // Act
        let snapshot = await second.snapshot()

        // Assert
        XCTAssertTrue(snapshot.connected)
        XCTAssertEqual(snapshot.cards.map(\.title), ["Gemini Models", "Claude and GPT models"])
        XCTAssertEqual(transport.requests.count, 0)
    }

    func testTheTokenIsNeverWrittenToPreferences() async {
        // Arrange
        let defaults = freshDefaults()
        let quota = AntigravityQuota(defaults: defaults, hubs: ScriptedHubs([fakeHub(port: 51731)]),
                                     transport: ScriptedSiteTransport { _ in HTTPReply(status: 200, body: fakeReply) })

        // Act
        _ = await quota.connect(now: now)
        _ = await quota.refresh(.refresh, now: now)

        // Assert
        XCTAssertFalse("\(defaults.dictionaryRepresentation())".contains("fake-csrf-token-one"))
    }

    func testConnectWhileAntigravityIsNotOpenAsksToOpenItAndSendsNothing() async {
        // Arrange
        let transport = ScriptedSiteTransport()
        let quota = AntigravityQuota(defaults: freshDefaults(), hubs: ScriptedHubs([]), transport: transport)

        // Act
        let outcome = await quota.connect(now: now)

        // Assert
        XCTAssertEqual(outcome.result, .problem(.unavailable(status: "not_running")))
        XCTAssertEqual(outcome.events, [ProviderEvent(account: nil, code: .unavailable, detail: "status=not_running")])
        XCTAssertFalse(outcome.snapshot.connected)
        XCTAssertEqual(transport.requests.count, 0)
    }

    func testConnectRefusedByAntigravityAsksToSignInToIt() async {
        // Arrange
        for status in [401, 403] {
            let quota = AntigravityQuota(defaults: freshDefaults(), hubs: ScriptedHubs([fakeHub(port: 51731)]),
                                         transport: ScriptedSiteTransport { _ in HTTPReply(status: status) })

            // Act
            let outcome = await quota.connect(now: now)

            // Assert
            XCTAssertEqual(outcome.result, .problem(.signInEnded), "status \(status)")
            XCTAssertEqual(outcome.events, [ProviderEvent(account: nil, code: .signInExpired, detail: nil)])
            XCTAssertFalse(outcome.snapshot.connected)
        }
    }

    func testConnectThatTimesOutIsOffline() async {
        // Arrange
        let quota = AntigravityQuota(defaults: freshDefaults(), hubs: ScriptedHubs([fakeHub(port: 51731)]),
                                     transport: ScriptedSiteTransport { _ in throw URLError(.timedOut) })

        // Act
        let outcome = await quota.connect(now: now)

        // Assert
        XCTAssertEqual(outcome.result, .problem(.offline))
        XCTAssertFalse(outcome.snapshot.connected)
    }

    func testAReplyWithoutGroupsIsAChangedFormatThatNamesItsRule() async {
        // Arrange
        let quota = AntigravityQuota(defaults: freshDefaults(), hubs: ScriptedHubs([fakeHub(port: 51731)]),
                                     transport: ScriptedSiteTransport { _ in HTTPReply(status: 200, body: Data(#"{"response":{}}"#.utf8)) })

        // Act
        let outcome = await quota.connect(now: now)

        // Assert
        XCTAssertEqual(outcome.result, .problem(.formatChanged(rule: "antigravity_response")))
        XCTAssertEqual(outcome.events, [ProviderEvent(account: nil, code: .formatChanged, detail: "rule=antigravity_response")])
    }

    func testARefreshAfterAntigravityClosedKeepsTheCardsAndMarksThemNotRefreshed() async {
        // Arrange
        let hubs = ScriptedHubs([fakeHub(port: 51731)])
        let quota = AntigravityQuota(defaults: freshDefaults(), hubs: hubs,
                                     transport: ScriptedSiteTransport { _ in HTTPReply(status: 200, body: fakeReply) })
        _ = await quota.connect(now: now)
        hubs.set([])

        // Act
        let outcome = await quota.refresh(.scheduled, now: now.addingTimeInterval(1_800))

        // Assert
        XCTAssertEqual(outcome.snapshot.cards.map(\.title), ["Gemini Models", "Claude and GPT models"])
        XCTAssertEqual(outcome.snapshot.cards.first?.retrieved, now)
        XCTAssertEqual(outcome.snapshot.problems, ["antigravity:gemini": .unavailable(status: "not_running"),
                                                   "antigravity:3p": .unavailable(status: "not_running")])
        XCTAssertEqual(outcome.events, [ProviderEvent(account: nil, code: .unavailable, detail: "status=not_running")])
    }

    func testARefreshAfterAntigravityRestartedUsesTheNewPortAndTheNewToken() async {
        // Arrange
        let hubs = ScriptedHubs([fakeHub(port: 51731)])
        let transport = ScriptedSiteTransport { _ in HTTPReply(status: 200, body: fakeReply) }
        let quota = AntigravityQuota(defaults: freshDefaults(), hubs: hubs, transport: transport)
        _ = await quota.connect(now: now)
        hubs.set([fakeHub(port: 52999, token: "fake-csrf-token-two")])

        // Act
        let outcome = await quota.refresh(.popover, now: now.addingTimeInterval(120))

        // Assert
        XCTAssertEqual(transport.requests.last?.url?.port, 52999)
        XCTAssertEqual(transport.requests.last?.value(forHTTPHeaderField: "X-Codeium-Csrf-Token"), "fake-csrf-token-two")
        XCTAssertEqual(outcome.snapshot.problems, [:])
        XCTAssertEqual(outcome.snapshot.cards.first?.retrieved, now.addingTimeInterval(120))
    }

    func testAnOlderServerThatRefusesDoesNotHideTheNewerOneThatAnswers() async {
        // Arrange: the first hub is a stale server whose token no longer matches.
        let transport = ScriptedSiteTransport { request in
            request.url?.port == 51731 ? HTTPReply(status: 401) : HTTPReply(status: 200, body: fakeReply)
        }
        let quota = AntigravityQuota(defaults: freshDefaults(),
                                     hubs: ScriptedHubs([fakeHub(port: 51731), fakeHub(port: 51800)]), transport: transport)

        // Act
        let outcome = await quota.connect(now: now)

        // Assert
        XCTAssertEqual(outcome.result, .connected)
        XCTAssertEqual(transport.requests.compactMap { $0.url?.port }, [51731, 51800])
    }

    func testARefreshBeforeAnyConnectSendsNothing() async {
        // Arrange
        let transport = ScriptedSiteTransport()
        let quota = AntigravityQuota(defaults: freshDefaults(), hubs: ScriptedHubs([fakeHub(port: 51731)]), transport: transport)

        // Act
        let outcome = await quota.refresh(.scheduled, now: now)

        // Assert
        XCTAssertFalse(outcome.snapshot.connected)
        XCTAssertEqual(transport.requests.count, 0)
    }

    func testDisconnectForgetsTheCardsAndTheMark() async {
        // Arrange
        let quota = AntigravityQuota(defaults: freshDefaults(), hubs: ScriptedHubs([fakeHub(port: 51731)]),
                                     transport: ScriptedSiteTransport { _ in HTTPReply(status: 200, body: fakeReply) })
        _ = await quota.connect(now: now)

        // Act
        let removed = await quota.remove("antigravity")

        // Assert
        XCTAssertEqual(removed.snapshot, ProviderSnapshot())
        XCTAssertNil(removed.kept)
    }

    func testAReadThatWasOnItsWayWhenTheOwnerDisconnectedStoresNothing() async {
        // Arrange
        let base = ScriptedSiteTransport { _ in HTTPReply(status: 200, body: fakeReply) }
        let hooked = HookedSiteTransport(base)
        let quota = AntigravityQuota(defaults: freshDefaults(), hubs: ScriptedHubs([fakeHub(port: 51731)]), transport: hooked)
        hooked.beforeAnswering { _ in _ = await quota.remove("antigravity") }

        // Act
        let outcome = await quota.connect(now: now)

        // Assert
        XCTAssertFalse(outcome.snapshot.connected)
        XCTAssertEqual(outcome.snapshot.cards, [])
    }
}

final class AntigravityTransportTests: XCTestCase {
    private func request(_ url: String, method: String = "POST") -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = method
        return request
    }

    private func isRefused(_ transport: URLSessionTransport, _ request: URLRequest) async -> Bool {
        do {
            _ = try await transport.send(request, timeout: 5)
            return false
        } catch {
            return (error as? URLError)?.code == .badURL
        }
    }

    func testAPostToTheLoopbackAddressInPlainHTTPIsSent() async throws {
        // Arrange
        let transport = URLSessionTransport(protocolClasses: [LoopbackProtocol.self], allowing: AntigravityUsage.rules)

        // Act
        let reply = try await transport.send(request("http://127.0.0.1:51731/call"), timeout: 5)

        // Assert
        XCTAssertEqual(reply.status, 200)
    }

    func testPlainHTTPToAnotherHostIsStillRefused() async {
        // Arrange
        let transport = URLSessionTransport(protocolClasses: [LoopbackProtocol.self], allowing: AntigravityUsage.rules)
        let urls = ["http://example.invalid:8080/call", "http://192.168.1.5:51731/call", "http://localhost:51731/call",
                    "http://127.0.0.2:51731/call"]

        // Act
        var refused: [Bool] = []
        for url in urls { refused.append(await isRefused(transport, request(url))) }

        // Assert
        XCTAssertEqual(refused, [true, true, true, true])
    }

    func testAGetToTheLoopbackAddressIsRefused() async {
        // Arrange
        let transport = URLSessionTransport(protocolClasses: [LoopbackProtocol.self], allowing: AntigravityUsage.rules)

        // Act
        let refused = await isRefused(transport, request("http://127.0.0.1:51731/call", method: "GET"))

        // Assert
        XCTAssertTrue(refused)
    }

    func testARuleWithoutTheLoopbackPermissionRefusesPlainHTTPToTheLoopbackAddress() async {
        // Arrange
        let rules = [URLSessionTransport.Rule(host: "127.0.0.1", methods: ["POST"])]
        let transport = URLSessionTransport(protocolClasses: [LoopbackProtocol.self], allowing: rules)

        // Act
        let refused = await isRefused(transport, request("http://127.0.0.1:51731/call"))

        // Assert
        XCTAssertTrue(refused)
    }

    func testTheOtherProvidersStayHTTPSOnly() async {
        // Arrange
        let muse = URLSessionTransport(protocolClasses: [LoopbackProtocol.self], allowing: MuseUsage.rules)
        let console = URLSessionTransport(protocolClasses: [LoopbackProtocol.self], allowing: ClaudeConsole.rules)
        let codeRabbit = URLSessionTransport(protocolClasses: [LoopbackProtocol.self])

        // Act
        let refused = [await isRefused(muse, request("http://muse.ai/", method: "GET")),
                       await isRefused(muse, request("http://127.0.0.1:51731/call")),
                       await isRefused(console, request("http://platform.claude.com/api/organizations", method: "GET")),
                       await isRefused(codeRabbit, request("http://127.0.0.1:51731/call"))]

        // Assert
        XCTAssertEqual(refused, [true, true, true, true])
    }
}
