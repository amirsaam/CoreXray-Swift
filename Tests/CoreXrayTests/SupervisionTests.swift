import XCTest
@testable import CoreXray

// Supervision: recorder, uptime, log tailing, watchdog, preflight,
// remote start, subscription budget, feed sanitization.

final class SupervisionTests: XCTestCase {
    private var tempDir: URL!
    private let minimalJSON = #"{"log":{"loglevel":"warning"},"inbounds":[],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
    private let link = "vless://12345678-abcd-abcd-abcd-123456789abc@example.com:443?type=tcp&security=tls&encryption=none&sni=example.com#Node"

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreXraySupervisionTests")
            .appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() {
        try? Xray.shared.stop()
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func decoded(_ json: String) throws -> XrayJSONValue {
        try JSONDecoder().decode(XrayJSONValue.self, from: Data(json.utf8))
    }

    // MARK: - Flight recorder and uptime

    func testRecentLogsRecordLaunches() throws {
        let session = Xray.shared.newSession()
        XCTAssertTrue(session.recentLogs().isEmpty)
        try session.start(rawJSON: minimalJSON)
        defer { try? session.stop() }
        let entries = session.recentLogs()
        XCTAssertFalse(entries.isEmpty)
        XCTAssertTrue(entries.contains(where: { $0.contains("engine launched") }))
    }

    func testConnectedSinceTracksLifecycle() throws {
        let session = Xray.shared.newSession()
        XCTAssertNil(session.connectedSince)
        try session.start(rawJSON: minimalJSON)
        XCTAssertNotNil(session.connectedSince)
        try session.stop()
        XCTAssertNil(session.connectedSince)
    }

    // MARK: - Engine log tailing

    func testRecentEngineLogsThrowWithoutFilePaths() throws {
        let session = Xray.shared.newSession()
        _ = try session.build(.json(minimalJSON))
        XCTAssertThrowsError(try session.recentEngineLogs(.error)) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("file path"))
        }
    }

    func testRecentEngineLogsTailRecordedFiles() throws {
        // Log paths adopt at launch success, so tailing follows the run that
        // launched.
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let access = tempDir.appendingPathComponent("access.log")
        try (1 ... 10).map { "line \($0)\n" }.joined().write(to: access, atomically: true, encoding: .utf8)
        let json = #"{"log":{"loglevel":"warning","access":"\#(access.path)"},"inbounds":[],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        let session = Xray.shared.newSession()
        try session.start(rawJSON: json)
        defer { try? session.stop() }
        let tail = try session.recentEngineLogs(.access, lines: 3)
        XCTAssertEqual(tail, ["line 8", "line 9", "line 10"])
    }

    func testRawStartRecordsLogPaths() throws {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let errorLog = tempDir.appendingPathComponent("xray-error.log")
        try "boom\n".write(to: errorLog, atomically: true, encoding: .utf8)
        let json = #"{"log":{"loglevel":"warning","access":"\#(tempDir.path)/xray-access.log","error":"\#(errorLog.path)"},"inbounds":[],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        let session = Xray.shared.newSession()
        try session.start(rawJSON: json)
        defer { try? session.stop() }
        let tail = try session.recentEngineLogs(.error, lines: 5)
        XCTAssertTrue(tail.contains("boom"), "expected the seeded line, got \(tail)")
    }

    // MARK: - Stall watchdog

    func testWatchdogRejectsBadPort() {
        XCTAssertThrowsError(
            try Xray.shared.trafficWatchdog(port: 0, onStall: {})
        ) { error in
            guard case XrayError.invalidInput = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
        }
    }

    func testWatchdogFiresOnDeadEndpoint() async throws {
        let port = try Xray.shared.findAvailablePorts()[0]
        let fired = XCTestExpectation(description: "stall fires on a dead endpoint")
        let watchdog = try Xray.shared.trafficWatchdog(
            port: port, interval: 0.2, stalledAfter: 1
        ) { fired.fulfill() }
        watchdog.start()
        defer { watchdog.stop() }
        await fulfillment(of: [fired], timeout: 10)
    }

    func testWatchdogFiresOnIdleEngine() async throws {
        let port = try Xray.shared.findAvailablePorts()[0]
        let session = Xray.shared.newSession()
        let config = try session.build(.json(minimalJSON), options: Xray.shared.options(metricsPort: port))
        try session.start(config)
        defer { try? session.stop() }
        let fired = XCTestExpectation(description: "stall fires on an idle engine")
        let watchdog = try Xray.shared.trafficWatchdog(
            port: port, interval: 0.2, stalledAfter: 1
        ) { fired.fulfill() }
        watchdog.start()
        defer { watchdog.stop() }
        await fulfillment(of: [fired], timeout: 10)
    }

    // MARK: - Provider preflight

    func testPreflightRejectsProxyOnlyDocument() throws {
        XCTAssertThrowsError(
            try Xray.shared.newSession().preflightForProvider(.json(minimalJSON))
        ) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("no tun inbound"), "message should name the gap: \(message)")
        }
    }

    func testPreflightRejectsPublicListen() throws {
        let json = #"{"log":{"loglevel":"warning"},"inbounds":[{"tag":"x","protocol":"socks","listen":"0.0.0.0","port":1080}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        let tun = try Xray.shared.tun()
        XCTAssertThrowsError(
            try Xray.shared.newSession().preflightForProvider(
                .json(json), options: Xray.shared.options(tun: tun)
            )
        ) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("loopback"), "message should name the rule: \(message)")
            XCTAssertFalse(message.contains("no tun inbound"))
        }
    }

    func testPreflightPassesTunOnLoopback() throws {
        let tun = try Xray.shared.tun(fileDescriptor: 99)
        try Xray.shared.newSession().preflightForProvider(
            .json(minimalJSON), options: Xray.shared.options(tun: tun)
        )
    }

    func testPreflightRejectsTunWithoutDescriptor() throws {
        let tun = try Xray.shared.tun()
        XCTAssertThrowsError(
            try Xray.shared.newSession().preflightForProvider(
                .json(minimalJSON), options: Xray.shared.options(tun: tun)
            )
        ) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("file descriptor"), "message should name the gap: \(message)")
        }
    }

    func testPreflightIssuesReturnsProblemsAsValues() throws {
        let proxyOnly = try Xray.shared.newSession().preflightIssues(.json(minimalJSON))
        XCTAssertEqual(proxyOnly.count, 1)
        XCTAssertTrue(proxyOnly[0].contains("no tun inbound"), "unexpected: \(proxyOnly)")

        let tun = try Xray.shared.tun(fileDescriptor: 99)
        let clean = try Xray.shared.newSession().preflightIssues(
            .json(minimalJSON), options: Xray.shared.options(tun: tun)
        )
        XCTAssertTrue(clean.isEmpty, "unexpected: \(clean)")
    }

    // MARK: - One-call remote start

    func testRemoteStartFromFileURL() async throws {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let feed = tempDir.appendingPathComponent("feed.txt")
        try link.write(to: feed, atomically: true, encoding: .utf8)
        let session = Xray.shared.newSession()
        try await session.start(remoteSubscription: feed)
        defer { try? session.stop() }
        XCTAssertTrue(try session.isRunning())
        XCTAssertNotNil(session.connectedSince)
    }

    func testRemoteStartRejectsUnreachableFeed() async {
        let session = Xray.shared.newSession()
        do {
            try await session.start(
                remoteSubscription: URL(string: "https://invalid-domain-that-does-not-exist-12345.com/feed.txt")!
            )
            XCTFail("expected a throw")
        } catch let error as XrayError {
            guard case .bridgeFailed = error else {
                return XCTFail("expected .bridgeFailed, got \(error)")
            }
        } catch {
            XCTFail("expected XrayError, got \(error)")
        }
        XCTAssertNil(session.connectedSince)
    }

    func testRemoteStartRejectsOversizedFeed() async throws {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let feed = tempDir.appendingPathComponent("big.txt")
        try String(repeating: "vless://x\n", count: 2_000_000).write(to: feed, atomically: true, encoding: .utf8)
        let session = Xray.shared.newSession()
        do {
            try await session.start(remoteSubscription: feed)
            XCTFail("expected a throw")
        } catch let error as XrayError {
            guard case .invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("cap"), "message should name the cap: \(message)")
        } catch {
            XCTFail("expected XrayError, got \(error)")
        }
        XCTAssertNil(session.connectedSince)
    }

    func testRemoteStartRejectsServerError() async throws {
        HTTPStub.replies = [HTTPStub.stubFeed: HTTPStub.Reply(status: 404, body: Data("nope".utf8))]
        defer { HTTPStub.replies = [:] }
        let session = Xray.shared.newSession()
        session.urlSession = HTTPStub.session()
        do {
            try await session.start(remoteSubscription: HTTPStub.stubFeed)
            XCTFail("expected a throw")
        } catch let error as XrayError {
            guard case .bridgeFailed(let message) = error else {
                return XCTFail("expected .bridgeFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("404"), "message should name the status: \(message)")
        } catch {
            XCTFail("expected XrayError, got \(error)")
        }
        XCTAssertNil(session.connectedSince)
    }

    func testRemoteStartRejectsLyingContentLength() async throws {
        HTTPStub.replies = [HTTPStub.stubFeed: HTTPStub.Reply(
            status: 200,
            headers: ["Content-Length": "999999999"],
            body: Data("tiny".utf8)
        )]
        defer { HTTPStub.replies = [:] }
        let session = Xray.shared.newSession()
        session.urlSession = HTTPStub.session()
        do {
            try await session.start(remoteSubscription: HTTPStub.stubFeed)
            XCTFail("expected a throw")
        } catch let error as XrayError {
            guard case .invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("cap"), "message should name the cap: \(message)")
        } catch {
            XCTFail("expected XrayError, got \(error)")
        }
        XCTAssertNil(session.connectedSince)
    }

    func testSessionConformsToProviding() throws {
        let providing: XraySessionProviding = Xray.shared.newSession()
        let config = try providing.build(.json(minimalJSON))
        XCTAssertTrue(config.json.contains("freedom"))
        XCTAssertTrue(providing.recentLogs().contains(where: { $0.contains("assembled") }))
        XCTAssertNil(providing.connectedSince)
    }

    // MARK: - Preflight descriptors and collisions

    func testPreflightRejectsProcessEnvOnlyDescriptor() throws {
        setenv("xray.tun.fd", "5", 1)
        defer { unsetenv("xray.tun.fd") }
        let tun = try Xray.shared.tun(listen: "127.0.0.1")
        let config = try Xray.shared.newSession().build(
            .json(minimalJSON), options: Xray.shared.options(tun: tun)
        )
        let problems = try Xray.shared.newSession().preflightIssues(.json(config.json))
        XCTAssertTrue(
            problems.contains(where: { $0.contains("only in the process environment") }),
            "a process-only descriptor must be flagged for moving into the document, got: \(problems)"
        )
    }

    func testPreflightFlagsNativeMetricsCollision() throws {
        let json = """
        {"inbounds":[{"tag":"socks-in","protocol":"socks","listen":"127.0.0.1","port":1080}],"outbounds":[{"tag":"direct","protocol":"freedom"}],"metrics":{"listen":"127.0.0.1:1080"}}
        """
        let problems = try Xray.shared.newSession().preflightIssues(.json(json))
        XCTAssertTrue(
            problems.contains { $0.contains("metrics listener") && $0.contains("1080") },
            "got: \(problems)"
        )
    }

    func testPreflightFlagsDuplicateInboundPorts() throws {
        let json = """
        {"inbounds":[{"tag":"a","protocol":"socks","listen":"127.0.0.1","port":1080},{"tag":"b","protocol":"http","listen":"127.0.0.1","port":1080}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
        """
        let problems = try Xray.shared.newSession().preflightIssues(.json(json))
        XCTAssertTrue(
            problems.contains { $0.contains("both listen on") },
            "got: \(problems)"
        )
    }

    // MARK: - Log path adoption

    func testStderrLogPathRecordsNothing() async throws {
        let session = Xray.shared.newSession()
        session.launchOverride = { _ in }
        defer {
            session.launchOverride = nil
            try? session.stop()
        }
        // Deadline path honors `launchOverride`: no engine runs and no file is
        // touched; only path adoption is exercised.
        try await session.start(
            .json(#"{"log":{"error":"stderr"},"inbounds":[],"outbounds":[]}"#),
            deadline: 5
        )
        XCTAssertThrowsError(try session.recentEngineLogs(.error)) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("no error log file recorded"), message)
        }
    }

    func testFileLogPathIsRecordedOnLaunch() async throws {
        let session = Xray.shared.newSession()
        session.launchOverride = { _ in }
        defer {
            session.launchOverride = nil
            try? session.stop()
        }
        try await session.start(
            .json(#"{"log":{"error":"/tmp/does-not-exist-corexray.log"},"inbounds":[],"outbounds":[]}"#),
            deadline: 5
        )
        // Recorded-but-missing file fails at read, proving the path survived.
        XCTAssertThrowsError(try session.recentEngineLogs(.error)) { error in
            guard case XrayError.bridgeFailed(let message) = error else {
                return XCTFail("expected .bridgeFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("could not read engine log"), message)
        }
    }

    // MARK: - Remote subscription feeds

    func testRemoteStartCancellationStaysCancellation() async throws {
        let session = Xray.shared.newSession()
        guard let feed = URL(string: "http://10.255.255.1/feed") else {
            return XCTFail("test URL did not form")
        }
        let task = Task {
            try await session.start(
                remoteSubscription: feed,
                deadline: 30,
                timeoutSeconds: 30
            )
        }
        task.cancel()
        do {
            try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertNil(session.connectedSince)
    }

    func testRemoteStartRejectsMissingExternalFile() async throws {
        let feed = """
        {"routing":{"rules":[{"type":"field","outboundTag":"direct","domains":["ext:custom.dat"]}]},"outbounds":[{"tag":"direct","protocol":"freedom"}]}
        """
        HTTPStub.replies = [HTTPStub.stubFeed: HTTPStub.Reply(status: 200, body: Data(feed.utf8))]
        defer { HTTPStub.replies = [:] }
        let session = Xray.shared.newSession()
        session.urlSession = HTTPStub.session()
        do {
            try await session.start(
                remoteSubscription: HTTPStub.stubFeed,
                assetDirectory: FileManager.default.temporaryDirectory
            )
            XCTFail("expected a throw")
        } catch let error as XrayError {
            guard case .geoAssets(let message) = error else {
                return XCTFail("expected .geoAssets, got \(error)")
            }
            XCTAssertTrue(message.contains("custom.dat"), "got: \(message)")
        } catch {
            XCTFail("expected XrayError, got \(error)")
        }
        XCTAssertNil(session.connectedSince)
    }

    func testSlowDripFeedTimesOutWithinBudget() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DripFeedStub.self]
        let session = Xray.shared.newSession()
        session.urlSession = URLSession(configuration: config)
        let start = Date()
        do {
            try await session.start(
                remoteSubscription: DripFeedStub.url, deadline: 30, timeoutSeconds: 2
            )
            XCTFail("expected .timedOut")
        } catch let error as XrayError {
            guard case .timedOut(let message) = error else {
                return XCTFail("expected .timedOut, got \(error)")
            }
            XCTAssertTrue(message.contains("fetch and geo top-up"), "got: \(message)")
        }
        XCTAssertLessThan(
            Date().timeIntervalSince(start), 15,
            "the overall budget must bound a dripping feed, not the idle timer"
        )
    }

    func testSubscriptionErrorRedactsQueryToken() async throws {
        let tokenURL = URL(string: "http://127.0.0.1/empty-feed.txt?token=secret-token")!
        HTTPStub.replies[tokenURL] = HTTPStub.Reply(status: 200, body: Data())
        defer { HTTPStub.replies[tokenURL] = nil }
        let session = Xray.shared.newSession()
        session.urlSession = HTTPStub.session()
        do {
            try await session.start(
                remoteSubscription: tokenURL, deadline: 30, timeoutSeconds: 5
            )
            XCTFail("expected failure on an empty feed")
        } catch let error as XrayError {
            guard case .invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertFalse(message.contains("secret-token"), "error leaks the token: \(message)")
            XCTAssertFalse(message.contains("token="), "error leaks the query: \(message)")
        }
    }

    func testJSONFeedLaunchesAsDocument() async throws {
        let doc = #"{"log":{"loglevel":"warning"},"inbounds":[],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        HTTPStub.replies[HTTPStub.stubFeed] = HTTPStub.Reply(status: 200, body: Data(doc.utf8))
        defer { HTTPStub.replies[HTTPStub.stubFeed] = nil }
        let session = Xray.shared.newSession()
        session.urlSession = HTTPStub.session()
        session.launchOverride = { _ in }
        defer { session.launchOverride = nil }
        try await session.start(
            remoteSubscription: HTTPStub.stubFeed, deadline: 10, timeoutSeconds: 5
        )
        XCTAssertNotNil(session.connectedSince)
        try session.stop()
    }

    // MARK: - Feed sanitization

    func testSanitizeFeedDropsNonAllowlistedEnv() throws {
        let feed: XrayJSONObject = [
            "env": .object([
                "xray.location.asset": .string("/tmp/geo"),
                "EVIL": .string("1"),
                "xray.tun.fd": .string("9"),
            ]),
            "inbounds": .array([]),
            "outbounds": .array([.object(["tag": .string("direct"), "protocol": .string("freedom")])]),
        ]
        let (text, dropped) = try XraySession.sanitizeFeedDocument(feed)
        XCTAssertEqual(Set(dropped), ["EVIL", "xray.tun.fd"])
        let object = try decoded(text)
        XCTAssertEqual(
            object["env"],
            .object(["xray.location.asset": .string("/tmp/geo")])
        )
    }

    func testSanitizeFeedRejectsNonLoopbackInbound() throws {
        let feed: XrayJSONObject = [
            "inbounds": .array([.object([
                "tag": .string("socks-in"), "protocol": .string("socks"),
                "listen": .string("0.0.0.0"), "port": .int(1080),
            ])]),
            "outbounds": .array([.object(["tag": .string("direct"), "protocol": .string("freedom")])]),
        ]
        XCTAssertThrowsError(try XraySession.sanitizeFeedDocument(feed)) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("socks-in"), "got: \(message)")
            XCTAssertTrue(message.contains("loopback"), "got: \(message)")
        }
    }

    func testRemoteJSONFeedWithNonLoopbackInboundThrows() async throws {
        let doc = #"{"log":{"loglevel":"warning"},"inbounds":[{"tag":"socks-in","protocol":"socks","listen":"0.0.0.0","port":1080}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        HTTPStub.replies[HTTPStub.stubFeed] = HTTPStub.Reply(status: 200, body: Data(doc.utf8))
        defer { HTTPStub.replies[HTTPStub.stubFeed] = nil }
        let session = Xray.shared.newSession()
        session.urlSession = HTTPStub.session()
        session.launchOverride = { _ in XCTFail("must not launch an unsanitized document") }
        defer { session.launchOverride = nil }
        do {
            try await session.start(remoteSubscription: HTTPStub.stubFeed, deadline: 10, timeoutSeconds: 5)
            XCTFail("expected .invalidInput")
        } catch let error as XrayError {
            guard case .invalidInput = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
        }
        XCTAssertNil(session.connectedSince)
    }

    func testPreflightAcceptsUppercaseFD() throws {
        let doc = #"{"log":{"loglevel":"warning"},"env":{"XRAY_TUN_FD":"7"},"inbounds":[{"tag":"tunIn","protocol":"tun","listen":"127.0.0.1","settings":{"mtu":1500}}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        let problems = try Xray.shared.newSession().preflightIssues(.json(doc))
        XCTAssertTrue(problems.isEmpty, "unexpected problems: \(problems)")
    }

    // MARK: - Log survival and listen guards

    func testRecentEngineLogsSurviveStop() throws {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let errorLog = tempDir.appendingPathComponent("xray-error.log")
        try "boom\n".write(to: errorLog, atomically: true, encoding: .utf8)
        let json = #"{"log":{"loglevel":"warning","error":"\#(errorLog.path)"},"inbounds":[],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        let session = Xray.shared.newSession()
        try session.start(rawJSON: json)
        try session.stop()
        let tail = try session.recentEngineLogs(.error, lines: 5)
        XCTAssertTrue(tail.contains("boom"), "expected the seeded line, got \(tail)")
    }

    func testPreflightRejectsMissingListen() throws {
        let json = #"{"inbounds":[{"tag":"x","protocol":"socks","port":1080}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        let tun = try Xray.shared.tun(fileDescriptor: 99)
        let issues = try Xray.shared.newSession().preflightIssues(
            .json(json), options: Xray.shared.options(tun: tun)
        )
        XCTAssertTrue(issues.contains(where: { $0.contains("listen") }), "unexpected: \(issues)")
    }

    // MARK: - Watchdog restart

    func testWatchdogRestartFiresOnce() async throws {
        let port = try Xray.shared.findAvailablePorts()[0]
        let fired = XCTestExpectation(description: "single stall fire across restart")
        fired.expectedFulfillmentCount = 1
        fired.assertForOverFulfill = true
        let watchdog = try Xray.shared.trafficWatchdog(
            port: port, interval: 0.02, stalledAfter: 0.2
        ) { fired.fulfill() }
        watchdog.start()
        watchdog.start()
        defer { watchdog.stop() }
        await fulfillment(of: [fired], timeout: 5)
    }
}

// Feed answering headers plus one byte, then hanging: idle timer never
// fires, so only the overall budget ends the fetch.
private final class DripFeedStub: URLProtocol {
    static let url = URL(string: "http://127.0.0.1/drip-feed.txt")!

    override class func canInit(with request: URLRequest) -> Bool {
        request.url == url
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data([0x78]))
    }

    override func stopLoading() {}
}
